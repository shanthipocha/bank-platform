# AWS EKS: all commands, in order (ap-south-1)

Rules: Docker Desktop must be running (it provides kubectl in WSL). Always check `kubectl config current-context` before any delete. Billing is about $0.25-0.30/hour while the cluster runs.

## 0. Tooling and login (once)
```bash
sudo apt update && sudo apt install -y terraform awscli      # terraform via HashiCorp apt repo
aws configure
aws sts get-caller-identity --query Arn --output text        # must be user/..., not root
aws ec2 describe-instance-types --region ap-south-1 --filters Name=free-tier-eligible,Values=true --query 'InstanceTypes[].InstanceType' --output text
```
Free plan blocks t3.medium. Use m7i-flex.large (set in infra/aws/variables.tf).

## 1. Plan and apply (15-30 min, do not Ctrl+C)
```bash
cd ~/projects/bank-platform && git status --short
cd infra/aws
terraform init && terraform validate
terraform plan -no-color -var 'console_principal_arn=arn:aws:iam::<account-id>:root' -out=tfplan 2>&1 | tail -5
terraform apply -no-color tfplan 2>&1 | tee /tmp/apply.log | grep -E "aws_eks_cluster.this|node_group.*Creation complete|aws_eks_addon|Apply complete|Error"
```
If apply times out waiting for ACTIVE:
```bash
aws eks describe-cluster --name bank-eks --region ap-south-1 --query cluster.status --output text
terraform untaint 'module.eks.aws_eks_cluster.this[0]'
terraform plan -no-color -var 'console_principal_arn=arn:aws:iam::<account-id>:root' -out=tfplan
terraform apply tfplan
```

## 2. Connect and deploy the app
```bash
cd ~/projects/bank-platform
aws eks update-kubeconfig --region ap-south-1 --name bank-eks
kubectl config current-context        # must be the bank-eks ARN
kubectl get nodes                     # expect 2 Ready
scripts/create-secrets.sh bank-eks    # ledger-db, accounts-db, jwt-key
kubectl apply -k deploy/overlays/eks  # app + gp3 StorageClass + PGDATA patch
sleep 120 && kubectl get pods         # expect 9 x 1/1
kubectl get svc frontend              # EXTERNAL-IP = ELB hostname, open over http
```
Console view of the ELB: EC2 > Load Balancers (region Mumbai).

## 3. Monitoring (Prometheus, Grafana, Alertmanager)
```bash
helm install kps prometheus-community/kube-prometheus-stack -n monitoring --create-namespace \
  -f monitoring/kube-prometheus-values.yaml -f monitoring/values-eks.yaml -f monitoring/alertmanager-values.yaml
kubectl apply -f monitoring/bank-alerts.yaml
```
Copy Slack and LLM secrets from kind without printing them:
```bash
K=kind-bank
CRIT=$(kubectl --context $K get secret alertmanager-slack -n monitoring -o jsonpath='{.data.critical-url}' | base64 -d)
WARN=$(kubectl --context $K get secret alertmanager-slack -n monitoring -o jsonpath='{.data.warning-url}' | base64 -d)
kubectl create secret generic alertmanager-slack -n monitoring --from-literal=critical-url="$CRIT" --from-literal=warning-url="$WARN"
g() { kubectl --context $K get secret aiops-llm -n monitoring -o jsonpath="{.data.$1}" | base64 -d; }
kubectl create secret generic aiops-llm -n monitoring --from-literal=LLM_PROVIDER="$(g LLM_PROVIDER)" \
  --from-literal=LLM_BASE_URL="$(g LLM_BASE_URL)" --from-literal=LLM_MODEL="$(g LLM_MODEL)" --from-literal=LLM_API_KEY="$(g LLM_API_KEY)"
unset CRIT WARN
```

## 4. AIOps alert assistant
```bash
kubectl create configmap aiops-code -n monitoring --from-file=aiops/app.py --from-file=aiops/llm.py
kubectl apply -f aiops/aiops.yaml
```

## 5. Logs: Loki + Alloy
```bash
helm install loki grafana/loki -n monitoring -f monitoring/logging/loki-values.yaml
helm install alloy grafana/alloy -n monitoring -f monitoring/logging/alloy-values.yaml
kubectl apply -f monitoring/logging/loki-datasource.yaml
```
Grafana Explore: `{namespace="default", app="frontend"}`.

## 6. Chatbot (stop the kind bot first: one Slack bot per app token)
```bash
kubectl --context kind-bank scale deploy/aiops-chat -n monitoring --replicas=0
K=kind-bank
g() { kubectl --context $K get secret aiops-chat-slack -n monitoring -o jsonpath="{.data.$1}" | base64 -d; }
kubectl create secret generic aiops-chat-slack -n monitoring --from-literal=SLACK_APP_TOKEN="$(g SLACK_APP_TOKEN)" --from-literal=SLACK_BOT_TOKEN="$(g SLACK_BOT_TOKEN)"
kubectl apply -f aiops-chat/aiops-chat.yaml
kubectl logs -n monitoring deploy/aiops-chat --tail=3        # Bolt app is running!
```

## 7. IP-restricted load balancers for Grafana and Alertmanager
```bash
MYIP=$(curl -s https://checkip.amazonaws.com)     # must match the IP your browser uses
cat > /tmp/values-eks-access.yaml << EOT
grafana: { service: { type: LoadBalancer, loadBalancerSourceRanges: ["$MYIP/32"] } }
alertmanager: { service: { type: LoadBalancer, loadBalancerSourceRanges: ["$MYIP/32"] } }
EOT
helm upgrade kps prometheus-community/kube-prometheus-stack -n monitoring -f monitoring/kube-prometheus-values.yaml \
  -f monitoring/values-eks.yaml -f monitoring/alertmanager-values.yaml -f /tmp/values-eks-access.yaml
GH=$(kubectl get svc kps-grafana -n monitoring -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
AH=$(kubectl get svc kps-alertmanager -n monitoring -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
cat > /tmp/values-eks-urls.yaml << EOT
grafana: { grafana.ini: { server: { root_url: "http://$GH/" } } }
alertmanager: { alertmanagerSpec: { externalUrl: "http://$AH:9093" } }
EOT
helm upgrade kps prometheus-community/kube-prometheus-stack -n monitoring -f monitoring/kube-prometheus-values.yaml \
  -f monitoring/values-eks.yaml -f monitoring/alertmanager-values.yaml -f /tmp/values-eks-access.yaml -f /tmp/values-eks-urls.yaml
kubectl get svc -A | grep LoadBalancer
kubectl get secret -n monitoring kps-grafana -o jsonpath='{.data.admin-password}' | base64 -d; echo   # user: admin
```
Every later `helm upgrade kps` must include both /tmp files, or the services revert to ClusterIP.

## 8. Tests
```bash
kubectl scale statefulset/ledger-db --replicas=0 ; sleep 150 ; kubectl scale statefulset/ledger-db --replicas=1
```
Expect in Slack: `[aws] CRITICAL: BankDatabaseDown`, then the AIOps message with Loki errors, then RESOLVED.
Alert labels: `curl -s http://<alertmanager-elb>:9093/api/v2/alerts` (cloud=aws, cluster=bank-eks).

## 9. CloudWatch (tested; log groups not confirmed)
```bash
NODE_ROLE=$(aws eks describe-nodegroup --cluster-name bank-eks --region ap-south-1 --nodegroup-name $(aws eks list-nodegroups --cluster-name bank-eks --region ap-south-1 --query 'nodegroups[0]' --output text) --query nodegroup.nodeRole --output text | awk -F/ '{print $NF}')
aws iam attach-role-policy --role-name $NODE_ROLE --policy-arn arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy
aws eks create-addon --cluster-name bank-eks --addon-name amazon-cloudwatch-observability --region ap-south-1 \
  --configuration-values '{"manager":{"applicationSignals":{"autoMonitor":{"monitorAllServices":false}}}}'
aws eks describe-addon --cluster-name bank-eks --addon-name amazon-cloudwatch-observability --region ap-south-1 --query addon.status --output text
kubectl delete pod -l app=contacts ; kubectl delete pod -l app=userservice ; sleep 75
kubectl get pod -l app=contacts -o jsonpath='{.items[0].spec.initContainers[*].name}'   # must print nothing
```
If `opentelemetry-auto-instrumentation-*` appears, run `aws eks delete-addon --cluster-name bank-eks --addon-name amazon-cloudwatch-observability --region ap-south-1` at once.

## 10. Cleanup and destroy (order matters)
```bash
kubectl config current-context        # MUST be bank-eks. If kind-bank, STOP.
aws eks delete-addon --cluster-name bank-eks --addon-name amazon-cloudwatch-observability --region ap-south-1
kubectl delete -f aiops-chat/aiops-chat.yaml
helm uninstall alloy loki kps -n monitoring
kubectl delete -f aiops/aiops.yaml
kubectl delete pvc --all -n monitoring
kubectl delete -k deploy/overlays/eks
kubectl delete pvc --all
# if ELK was installed: kubectl delete elasticsearch,kibana --all -n <ns>; kubectl delete pvc --all -n <ns>; helm uninstall <operator> -n <ns>
sleep 150
aws elb describe-load-balancers --region ap-south-1 --query 'LoadBalancerDescriptions[].LoadBalancerName' --output text   # must be empty
aws ec2 describe-volumes --region ap-south-1 --filters Name=tag:kubernetes.io/created-for/pvc/name,Values=* --query 'Volumes[].VolumeId' --output text   # must be empty
aws iam detach-role-policy --role-name $NODE_ROLE --policy-arn arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy   # NoSuchEntity is fine
cd infra/aws
terraform destroy -var 'console_principal_arn=arn:aws:iam::<account-id>:root'     # do NOT pipe through tail; type yes
```

## 11. Verify nothing is left (all must print nothing)
```bash
for c in "eks list-clusters --output text" \
  "ec2 describe-nat-gateways --filter Name=state,Values=available,pending --query NatGateways[].NatGatewayId --output text" \
  "ec2 describe-volumes --query Volumes[].VolumeId --output text" \
  "ec2 describe-addresses --query Addresses[].PublicIp --output text" \
  "elb describe-load-balancers --query LoadBalancerDescriptions[].LoadBalancerName --output text" \
  "logs describe-log-groups --query logGroups[].logGroupName --output text"; do echo "== $c" | cut -c1-40; aws $c --region ap-south-1; done
aws logs delete-log-group --region ap-south-1 --log-group-name "<name>"   # for any leftover group
kubectl config use-context kind-bank
kubectl scale deploy/aiops-chat -n monitoring --replicas=1
```

## Gotchas seen
- t3.medium blocked on free plan: use m7i-flex.large. Interrupted apply leaves an orphan node group (`aws eks delete-nodegroup`).
- kubectl missing in WSL means Docker Desktop is not running.
- CloudWatch addon with default config injects OpenTelemetry init containers and evicts small pods.
- A hand-attached IAM policy blocks `terraform destroy`: detach it first.
- Check the console region (Mumbai ap-south-1, not Hyderabad ap-south-2).
