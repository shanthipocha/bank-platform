# Azure AKS: all commands, in order (canadacentral)

Rules: Docker Desktop must be running (it provides kubectl in WSL). Always check `kubectl config current-context` (must be `bank-aks`) before any delete. 2 x Standard_D2as_v4 bill hourly while running. To pause, use `az aks stop` instead of destroy.

## 0. Tooling and login (once)
Linux az CLI in WSL (apt can hang, use pipx or the install script), then:
```bash
echo 'export RES_OPTIONS=single-request-reopen' >> ~/.bashrc
echo 'precedence ::ffff:0:0/96  100' | sudo tee -a /etc/gai.conf
sudo sysctl -w net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1   # resets on WSL restart
which az                                   # must be ~/.local/bin/az, not the Windows one
az login --use-device-code
for p in ContainerService Compute Network OperationalInsights; do az provider show -n Microsoft.$p --query registrationState -o tsv; done
```
WSL IPv6 made az and terraform hang with no output. If a command hangs, check IPv6 first.

## 1. Check capacity and quota BEFORE apply
```bash
az vm list-usage -l canadacentral --query "[?name.value=='standardDASv4Family'].{used:currentValue,limit:limit}" -o table
```
New subscriptions have 0 quota for most families except the one requested (standardDASv4Family = 10). A plan cannot detect `AllocationFailed`. Central India failed on D2as_v4, canadacentral worked.

## 2. Plan and apply (about 5-10 min)
```bash
cd ~/projects/bank-platform/infra/azure
terraform init && terraform validate
terraform plan -out=tfplan        # expect: 2 to add (RG + AKS)
terraform apply tfplan
```
terraform.tfvars (subscription_id) is git-ignored. If apply fails with AllocationFailed:
```bash
az group delete -n bank-aks-rg --yes --no-wait
terraform state rm azurerm_resource_group.rg      # then change location in variables.tf and retry
```

## 3. Connect and deploy the app
```bash
cd ~/projects/bank-platform
az aks get-credentials --resource-group bank-aks-rg --name bank-aks --overwrite-existing
kubectl config current-context        # bank-aks
kubectl get nodes                     # expect 2 Ready
scripts/create-secrets.sh bank-aks
kubectl apply -k deploy/overlays/aks  # app + PGDATA patch + DNS label (default storage class works)
kubectl get pods                      # expect 9 x 1/1
curl -s -o /dev/null -w "%{http_code}\n" http://bank-shanthi-aks.canadacentral.cloudapp.azure.com
```
Azure gives a bare IP; the endpoint name comes from the annotation `service.beta.kubernetes.io/azure-dns-label-name` (deploy/overlays/aks/frontend-dns-patch.yaml). Labels must be unique per region.

## 4. Monitoring (Prometheus, Grafana, Alertmanager)
```bash
helm install kps prometheus-community/kube-prometheus-stack -n monitoring --create-namespace \
  -f monitoring/kube-prometheus-values.yaml -f monitoring/values-aks.yaml -f monitoring/alertmanager-values.yaml
kubectl apply -f monitoring/bank-alerts.yaml
```
Copy Slack and LLM secrets from kind (same commands as AWS-COMMANDS section 3, context stays bank-aks).

## 5. AIOps, logs, chatbot
```bash
kubectl create configmap aiops-code -n monitoring --from-file=aiops/app.py --from-file=aiops/llm.py
kubectl apply -f aiops/aiops.yaml
helm install loki grafana/loki -n monitoring -f monitoring/logging/loki-values.yaml
helm install alloy grafana/alloy -n monitoring -f monitoring/logging/alloy-values.yaml
kubectl apply -f monitoring/logging/loki-datasource.yaml
kubectl --context kind-bank scale deploy/aiops-chat -n monitoring --replicas=0   # one Slack bot per app token
# copy aiops-chat-slack secret from kind (AWS-COMMANDS section 6), then:
kubectl apply -f aiops-chat/aiops-chat.yaml
```

## 6. IP-restricted endpoints for Grafana and Alertmanager
These files hold your public IP and are git-ignored. Recreate with your current IP:
```bash
MYIP=$(curl -4 -s https://checkip.amazonaws.com)
cat > monitoring/values-aks-access.yaml << EOT
grafana: { service: { type: LoadBalancer, annotations: { service.beta.kubernetes.io/azure-dns-label-name: bank-shanthi-grafana }, loadBalancerSourceRanges: ["$MYIP/32"] } }
alertmanager: { service: { type: LoadBalancer, annotations: { service.beta.kubernetes.io/azure-dns-label-name: bank-shanthi-alerts }, loadBalancerSourceRanges: ["$MYIP/32"] } }
EOT
helm upgrade kps prometheus-community/kube-prometheus-stack -n monitoring -f monitoring/kube-prometheus-values.yaml \
  -f monitoring/values-aks.yaml -f monitoring/alertmanager-values.yaml -f monitoring/values-aks-access.yaml -f monitoring/values-aks-urls.yaml
kubectl get secret -n monitoring kps-grafana -o jsonpath='{.data.admin-password}' | base64 -d; echo   # user: admin
```
Endpoints: http://bank-shanthi-grafana.canadacentral.cloudapp.azure.com and http://bank-shanthi-alerts.canadacentral.cloudapp.azure.com:9093
Every later `helm upgrade kps` must include both access and urls files. If your IP changes, rerun this section.
externalLabels (cloud=azure, cluster=bank-aks) show on alerts only, not on local `up` queries.

## 7. ELK (ECK + Fluent Bit)
```bash
helm install eck elastic/eck-operator --version 3.5.0 -n elastic-system --create-namespace
kubectl create namespace logging
kubectl apply -f monitoring/elk/elastic-stack-aks.yaml     # git-ignored copy of elastic-stack.yaml with LB + your IP + DNS label
helm install fb fluent/fluent-bit -n logging -f monitoring/elk/fluent-bit-values.yaml
kubectl get secret elasticsearch-es-elastic-user -n logging -o go-template='{{.data.elastic | base64decode}}'; echo
```
Kibana: https://bank-shanthi-kibana.canadacentral.cloudapp.azure.com:5601 (user elastic, self-signed cert warning).
Create data view `bank-logs-*` (time field @timestamp) once, then search `kubernetes.labels.app : "frontend"`.
Do not `kubectl apply` a partial Kibana spec (spec.version is required). Use `kubectl patch kibana ... --type merge`.

## 8. Tests
```bash
kubectl scale statefulset/ledger-db --replicas=0 ; sleep 150 ; kubectl scale statefulset/ledger-db --replicas=1
```
Expect in Slack: `[azure] CRITICAL: BankDatabaseDown`, then the AIOps message with Loki errors, then RESOLVED.
Alert labels: `curl -s http://bank-shanthi-alerts.canadacentral.cloudapp.azure.com:9093/api/v2/alerts` (cloud=azure, cluster=bank-aks).

## 9. Azure Monitor (Container Insights, the CloudWatch equivalent)
Defined in infra/azure/main.tf: Log Analytics workspace (30 days, 1 GB/day cap) + `oms_agent` on the cluster. Destroy removes it too.
```bash
kubectl get pods -n kube-system | grep ama                                    # ama-logs-* Running
kubectl get pod -l app=contacts -o jsonpath='{.items[0].spec.initContainers[*].name}'   # must print nothing
```
Portal: bank-aks > Monitor (Insights). First data takes 5-15 min. Logs: `Heartbeat | take 5`, then `ContainerLogV2 | where PodNamespace == "default" | take 10`.

## 10. Pause, resume, destroy
Pause (keeps everything, stops VM billing; disks and public IPs cost cents/day):
```bash
az aks stop -g bank-aks-rg -n bank-aks
az aks show -g bank-aks-rg -n bank-aks --query powerState.code -o tsv      # Stopped
az aks start -g bank-aks-rg -n bank-aks                                    # about 5 min
```
Destroy (check context first):
```bash
kubectl config current-context        # MUST be bank-aks
cd infra/azure && terraform destroy
```
If destroy complains the RG still contains resources:
```bash
az group delete -n bank-aks-rg --yes
terraform state rm azurerm_resource_group.rg
az group list --query "[?starts_with(name,'bank-aks') || starts_with(name,'MC_bank-aks')].name" -o tsv    # must print nothing
```

## 11. Azure Monitor lesson (no data after apply)
Terraform's `oms_agent` enables the agent but does not create a data collection rule. Without the DCR and its association (both in infra/azure/main.tf), `ama-logs` runs but sends nothing. Check with:
```bash
az monitor data-collection rule list -g bank-aks-rg -o table      # must list MSCI-canadacentral-bank-aks
```
After the DCR is created, restart the agent so it picks the rule up:
```bash
kubectl rollout restart daemonset/ama-logs -n kube-system
kubectl rollout restart deployment/ama-logs-rs -n kube-system
```
Verify (first rows take about 10 min): `ContainerLogV2 | summarize count() by PodNamespace` in Log Analytics workspace bank-aks-law.
