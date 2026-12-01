# GCP GKE: all commands, in order (northamerica-northeast2, zone -a)

Rules: Docker Desktop must be running (kind is needed to copy Slack/LLM/chatbot secrets). Always check `kubectl config current-context` (must start with gke_) before any delete. 2 x e2-standard-4 bill hourly while running. GKE has no stop button: scale the node pool to 0 to pause.

## 0. Tooling and login (once)
```bash
curl -sSL https://sdk.cloud.google.com | bash -s -- --disable-prompts      # no apt
echo 'source $HOME/google-cloud-sdk/path.bash.inc' >> ~/.bashrc && source ~/.bashrc
cat /proc/sys/net/ipv6/conf/all/disable_ipv6                                # must be 1 (see AZURE-COMMANDS section 0)
gcloud auth login --no-launch-browser
gcloud auth application-default login --no-launch-browser                   # tick EVERY permission box or it crashes with a scope error
gcloud components install gke-gcloud-auth-plugin --quiet
```
Never paste verification codes in chat.

## 1. Project, billing, APIs (once)
```bash
gcloud billing accounts list
gcloud projects create bank-platform-gcp --name="bank-platform"
gcloud billing projects link bank-platform-gcp --billing-account=<ACCOUNT_ID>
gcloud config set project bank-platform-gcp
gcloud services enable compute.googleapis.com container.googleapis.com monitoring.googleapis.com logging.googleapis.com
```
A dedicated project means deleting it removes everything inside. The console shows "My First Project" by default: switch the project picker.

## 2. Check quota and machine types BEFORE apply
```bash
gcloud compute regions describe northamerica-northeast2 --flatten=quotas --format="table(quotas.metric,quotas.limit,quotas.usage)" | grep -E "METRIC|^CPUS |IN_USE_ADDRESSES|DISKS_TOTAL_GB"
gcloud compute machine-types list --filter="name=e2-standard-4 AND zone~northamerica-northeast2" --format="value(zone)"
```
New account: CPUS 32 is fine, but IN_USE_ADDRESSES is only 4 and Adjustable = No in the console. Budget: 2 node IPs + frontend LB + Grafana LB = 4. Alertmanager and Kibana use kubectl port-forward.

## 3. Plan and apply (about 8 min)
```bash
cd ~/projects/bank-platform/infra/gcp
echo 'project_id = "bank-platform-gcp"' > terraform.tfvars       # git-ignored
terraform init && terraform validate
terraform plan -out=tfplan        # expect: 2 to add (cluster + node pool)
terraform apply tfplan
```
Zonal cluster on purpose: a regional one creates the node count in every zone (6 nodes). Cloud Logging and Monitoring are enabled in the cluster block, so destroy removes the integration.

## 4. Connect and deploy the app
```bash
cd ~/projects/bank-platform
gcloud container clusters get-credentials bank-gke --zone northamerica-northeast2-a --project bank-platform-gcp
kubectl config current-context        # gke_bank-platform-gcp_..._bank-gke
kubectl get nodes                     # expect 2 Ready
scripts/create-secrets.sh bank-gke
kubectl apply -k deploy/overlays/gke  # app + PGDATA patch (default class standard-rwo works)
kubectl get pods                      # expect 9 x 1/1
kubectl get svc frontend              # EXTERNAL-IP is a bare IP
```

## 5. Monitoring
```bash
sed 's/cloud: azure/cloud: gcp/; s/cluster: bank-aks/cluster: bank-gke/; s/on AKS/on GKE/' monitoring/values-aks.yaml > monitoring/values-gke.yaml
helm install kps prometheus-community/kube-prometheus-stack -n monitoring --create-namespace \
  -f monitoring/kube-prometheus-values.yaml -f monitoring/values-gke.yaml -f monitoring/alertmanager-values.yaml
kubectl apply -f monitoring/bank-alerts.yaml
```
Alertmanager stays in Init until the alertmanager-slack secret exists (next section).

## 6. Secrets from kind (kind must be RUNNING)
Copy alertmanager-slack, aiops-llm and aiops-chat-slack from kind (same commands as AWS-COMMANDS sections 3 and 6).
If kind is down, the kubectl reads fail quietly and the secrets are created EMPTY. That caused "unsupported protocol scheme" in Alertmanager and "token is invalid / not_authed" in the chatbot. Always check lengths (not values):
```bash
kubectl get secret alertmanager-slack -n monitoring -o jsonpath='{.data.critical-url}' | wc -c      # must be > 0
kubectl get secret aiops-chat-slack -n monitoring -o jsonpath='{.data.SLACK_APP_TOKEN}' | wc -c
```
`kind export kubeconfig` switches your default context to kind. Switch back to gke_ before continuing. After recreating a secret, restart the pods that read it (alertmanager, aiops, aiops-chat).

## 7. AIOps, logs, chatbot
```bash
kubectl create configmap aiops-code -n monitoring --from-file=aiops/app.py --from-file=aiops/llm.py
kubectl apply -f aiops/aiops.yaml
helm install loki grafana/loki -n monitoring -f monitoring/logging/loki-values.yaml
helm install alloy grafana/alloy -n monitoring -f monitoring/logging/alloy-values.yaml
kubectl apply -f monitoring/logging/loki-datasource.yaml
kubectl --context kind-bank scale deploy/aiops-chat -n monitoring --replicas=0     # one Slack bot per app token
kubectl apply -f aiops-chat/aiops-chat.yaml
kubectl logs -n monitoring deploy/aiops-chat --tail=3                                # Bolt app is running!
```

## 8. Grafana endpoint, Alertmanager and Kibana via port-forward
```bash
MYIP=$(curl -4 -s https://api.ipify.org)
echo "grafana: { service: { type: LoadBalancer, loadBalancerSourceRanges: [\"$MYIP/32\"] } }" > monitoring/values-gke-access.yaml   # git-ignored, holds your IP
helm upgrade kps prometheus-community/kube-prometheus-stack -n monitoring -f monitoring/kube-prometheus-values.yaml \
  -f monitoring/values-gke.yaml -f monitoring/alertmanager-values.yaml -f monitoring/values-gke-access.yaml
kubectl get svc kps-grafana -n monitoring
kubectl get secret -n monitoring kps-grafana -o jsonpath='{.data.admin-password}' | base64 -d; echo   # user: admin
kubectl port-forward -n monitoring svc/kps-alertmanager 9093:9093      # http://localhost:9093
```
Every later `helm upgrade kps` must include values-gke-access.yaml. Slack alert links point at the internal Alertmanager name until an externalUrl is set.

## 9. Hostname for the frontend (Cloud Endpoints, free)
GCP gives no hostname with a load balancer. Reserve the LB IP, then point a cloud.goog name at it:
```bash
gcloud services enable servicemanagement.googleapis.com servicecontrol.googleapis.com endpoints.googleapis.com
gcloud compute addresses create bank-frontend-ip --addresses=<FRONTEND_IP> --region=northamerica-northeast2
# infra/gcp/endpoints/openapi.yaml (git-ignored, has the IP): host and x-google-endpoints name = bank.endpoints.bank-platform-gcp.cloud.goog, target = <FRONTEND_IP>
gcloud endpoints services deploy openapi.yaml        # quiet for 1-2 min
nslookup bank.endpoints.bank-platform-gcp.cloud.goog
```
HTTP only. The reserved address and the Endpoints service are NOT in Terraform: delete the address on teardown (section 12).

## 10. ELK (Kibana via port-forward)
```bash
helm install eck elastic/eck-operator --version 3.5.0 -n elastic-system --create-namespace
kubectl create namespace logging
kubectl apply -f monitoring/elk/elastic-stack.yaml
helm install fb fluent/fluent-bit -n logging -f monitoring/elk/fluent-bit-values.yaml
kubectl port-forward -n logging svc/kibana-kb-http 5601:5601       # https://localhost:5601, user elastic
kubectl get secret elasticsearch-es-elastic-user -n logging -o go-template='{{.data.elastic | base64decode}}'; echo
```
Create data view `bank-logs-*` (time field @timestamp), then search `kubernetes.labels.app : "frontend"`.

## 11. Tests
```bash
kubectl scale statefulset/ledger-db --replicas=0 ; sleep 150 ; kubectl scale statefulset/ledger-db --replicas=1
```
Expect in Slack: `[gcp] CRITICAL: BankDatabaseDown`, then the AIOps message with Loki errors, then RESOLVED.
Run the label check about 90 s in (not after the alert resolved): `curl -s http://localhost:9093/api/v2/alerts` shows cloud=gcp, cluster=bank-gke.
Cloud Logging and Monitoring (built in, no agent or rule needed):
```bash
gcloud logging read 'resource.type="k8s_container" AND resource.labels.namespace_name="default"' --limit=3 --freshness=30m --format="value(timestamp,resource.labels.container_name)"
kubectl get pod -l app=contacts -o jsonpath='{.items[0].spec.initContainers[*].name}'     # must print nothing
```
Console: Logging > Logs Explorer; Monitoring > Metrics Explorer, metric "Kubernetes Container - CPU usage time", aggregation by cluster_name.

## 12. Destroy (order matters)
Things Kubernetes or you created are not in Terraform state. Stop port-forwards first.
```bash
kubectl config current-context        # MUST be gke_
helm uninstall fb -n logging
kubectl delete -f monitoring/elk/elastic-stack.yaml
helm uninstall eck -n elastic-system
kubectl delete pvc --all -n logging
kubectl delete -k deploy/overlays/gke
helm uninstall alloy loki kps -n monitoring
kubectl delete -f aiops-chat/aiops-chat.yaml -f aiops/aiops.yaml
kubectl delete pvc --all -n default
kubectl delete pvc --all -n monitoring
sleep 90
gcloud compute addresses delete bank-frontend-ip --region=northamerica-northeast2 --quiet     # only after the frontend Service is gone
cd infra/gcp && terraform destroy                                                              # do not pipe through tail
```
Verify (all must be empty) and restore kind:
```bash
for c in "container clusters" "compute disks" "compute addresses" "compute forwarding-rules" "compute instances"; do echo "== $c"; gcloud $c list; done
kubectl config use-context kind-bank
kubectl scale deploy/aiops-chat -n monitoring --replicas=1
```
The Endpoints service is free and keeps the hostname. Delete with `gcloud endpoints services delete bank.endpoints.bank-platform-gcp.cloud.goog --quiet` if not reusing. Written logs stay in the _Default bucket for 30 days.
