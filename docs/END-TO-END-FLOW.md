# bank-platform: end-to-end flow (GitHub > Terraform > Deploy > Monitoring)

Application: Bank of Anthos (9 workloads). Clouds done: kind (local), AWS EKS, Azure AKS. Next: GCP GKE.
Principle: one app, one monitoring stack, one folder per cloud. Only the cloud layer changes.

## 0. The whole picture

```mermaid
flowchart LR
  Dev[Developer push] --> GH[GitHub repo]
  GH --> CI[GitHub Actions: build, scan, gate]
  CI --> GHCR[(GHCR: 8 images, tagged by commit SHA)]
  GH --> TF[Terraform infra/cloud]
  TF --> K8S[Managed Kubernetes: EKS / AKS / GKE]
  GH --> KZ[Kustomize base + overlay]
  KZ --> K8S
  GHCR -->|image pull| K8S
  K8S --> APP[Bank of Anthos: 7 services + 2 DBs]
  K8S --> MON[Monitoring stack: Helm]
  MON --> SL[Slack: alerts, AIOps analysis, chatbot]
```

Order of operations on any cloud: **CI publishes images > Terraform builds the cluster > secrets > Kustomize deploys the app > Helm installs monitoring > tests > destroy.**

## 1. GitHub and CI (how code becomes a deployable image)

| Step | What happens | Why |
|---|---|---|
| Push to `main` | GitHub Actions workflow runs | Every change is built the same way, no "works on my machine" |
| Build | One image per service, 8 images | Each service deploys and rolls back on its own |
| Scan + gate | Security scans run, the build fails on findings above the threshold | Vulnerable images never reach the registry |
| Publish | Images pushed to GHCR, tagged with the commit SHA | The SHA tag ties a running pod to an exact commit (visible in Kibana as `kubernetes.container_image`) |

Public repo, so nothing sensitive is committed: `*.tfstate`, `*.tfvars`, `tfplan`, `.terraform/` and files containing a home IP are in `.gitignore`.

## 2. Terraform (infrastructure, one folder per cloud)

Folder layout: `infra/aws`, `infra/azure`, `infra/gcp`. Terraform creates only the cloud pieces. It never deploys the app.

### Azure resources (infra/azure/main.tf)

| Resource | What it is | Why it is needed |
|---|---|---|
| `azurerm_resource_group` (`bank-aks-rg`) | Container for everything | One delete removes the lot, which is what makes teardown safe |
| `azurerm_kubernetes_cluster` (`bank-aks`) | Managed Kubernetes, Free tier control plane, 2 x Standard_D2as_v4 | The control plane is Azure's, we pay only for the 2 VMs |
| `identity: SystemAssigned` | Identity the cluster uses to manage Azure resources (load balancers, disks) | No keys to store or rotate |
| `network_profile`: Azure CNI overlay, standard load balancer | Pod networking and public load balancers | Overlay keeps pod IPs out of the VNet, and the standard LB gives each Service a public IP |
| `azurerm_log_analytics_workspace` (`bank-aks-law`) | Log store, 30 days retention, 1 GB/day cap | Azure Monitor needs somewhere to write, the cap prevents a surprise bill |
| `oms_agent` block | Enables the `ama-logs` agent pods | Collects container logs and metrics |
| `azurerm_monitor_data_collection_rule` + association | Tells the agent what to collect and where to send it | Without it the agent runs but sends nothing (the lesson from this build) |

Everything monitoring-related is in Terraform on purpose, so `terraform destroy` removes it and nothing keeps billing.

### Same idea on each cloud

| Layer | AWS | Azure | GCP (next) |
|---|---|---|---|
| Terraform folder | `infra/aws` | `infra/azure` | `infra/gcp` |
| Cluster | EKS | AKS | GKE |
| Default disk class | gp3 (extra StorageClass in overlay) | `default` (Azure Disk CSI, no patch) | pd-balanced (to verify) |
| Public endpoint | ELB hostname (automatic) | Bare IP, so a DNS label annotation is added | Bare IP, so a DNS name is needed |
| Cloud-native monitoring | CloudWatch add-on | Container Insights + DCR | Cloud Monitoring/Logging |
| Overlay | `deploy/overlays/eks` | `deploy/overlays/aks` | `deploy/overlays/gke` |
| Monitoring values | `monitoring/values-eks.yaml` | `monitoring/values-aks.yaml` | `monitoring/values-gke.yaml` |
| Runbook | `docs/AWS-COMMANDS.md` | `docs/AZURE-COMMANDS.md` | `docs/GCP-COMMANDS.md` |

### Checks before every apply
Quota and capacity. A plan cannot detect `AllocationFailed` (Central India failed, canadacentral worked). WSL IPv6 must be off or `az` and `terraform` hang silently.

## 3. Deployment (what is created, why, and how it maps)

### 3.1 Secrets first: `scripts/create-secrets.sh <context>`
Secrets are created in the cluster and never stored in git.

| Secret | Used by | Purpose |
|---|---|---|
| `ledger-db-secret` | ledger-db, ledgerwriter, balancereader, transactionhistory | Postgres password and datasource password |
| `accounts-db-secret` | accounts-db, userservice, contacts | Postgres password and connection URI |
| `jwt-key` | userservice, others | RSA key pair: userservice signs login tokens, the other services verify them |

The script checks that the kubectl context contains the expected name, so it cannot write secrets into the wrong cluster.

### 3.2 Kustomize: base + overlay
`kubernetes-manifests/` is the cloud-neutral base. The overlay `deploy/overlays/aks` adds only what is cloud-specific:

| Overlay file | Why |
|---|---|
| `pgdata-patch.yaml` | Sets `PGDATA` to a subdirectory of the mounted disk. Cloud block volumes come with a root-level directory that Postgres refuses to initialise in, so a subdirectory is the standard fix |
| `frontend-dns-patch.yaml` | Annotation `azure-dns-label-name` gives the frontend load balancer a hostname (`bank-shanthi-aks.canadacentral.cloudapp.azure.com`) |

Apply with `kubectl apply -k deploy/overlays/aks`.

### 3.3 Workloads and how they connect

| Workload | Kind | Role | Talks to |
|---|---|---|---|
| frontend | Deployment + LoadBalancer Service | Web UI, the only public entry point | userservice, contacts, balancereader, ledgerwriter, transactionhistory |
| userservice | Deployment | Sign-up, login, issues JWT | accounts-db |
| contacts | Deployment | Saved payees | accounts-db |
| balancereader | Deployment | Reads account balance | ledger-db |
| ledgerwriter | Deployment | Validates and writes payments | ledger-db |
| transactionhistory | Deployment | Reads transaction list | ledger-db |
| accounts-db | StatefulSet + PVC | Users and contacts | persistent disk |
| ledger-db | StatefulSet + PVC | Ledger of all transactions | persistent disk |
| loadgenerator | Deployment | Creates constant traffic so dashboards and logs always have data | frontend |

Why StatefulSets for the databases: stable name (`ledger-db-0`) and a PVC that survives pod restarts. The PVC is bound by the cloud's default storage class (Azure Disk).

Request path for "send payment": browser > frontend > ledgerwriter (checks JWT, balance) > ledger-db, then balancereader and transactionhistory read it back.

## 4. Monitoring (every tool, what it does, how it connects)

Namespace `monitoring` (Helm), plus `logging` for ELK. Cloud tags come from `monitoring/values-<cloud>.yaml` (`cloud: azure`, `cluster: bank-aks`).

| Tool | Installed by | What it does | Feeds |
|---|---|---|---|
| Prometheus | `kps` (kube-prometheus-stack) | Scrapes metrics from nodes, pods, kube-state-metrics, node-exporter | Grafana, Alertmanager |
| `bank-alerts.yaml` (PrometheusRule) | kubectl | Bank-specific rules such as `BankDatabaseDown` | Prometheus |
| Alertmanager | `kps` | Groups alerts, routes critical and warning to Slack, adds `cloud`/`cluster` labels | Slack, AIOps |
| Grafana | `kps` | Dashboards, with Prometheus and Loki as data sources | You |
| Loki + Alloy | Helm | Alloy ships pod logs, Loki stores and indexes them | Grafana, AIOps |
| AIOps assistant | `aiops/aiops.yaml` | Receives the Alertmanager webhook (`POST /alert`), pulls pod state and recent Loki errors, asks the LLM for a likely cause, posts to Slack | Slack |
| AIOps chatbot | `aiops-chat/aiops-chat.yaml` | Slack bot (Socket Mode): ask "what pods are running in default" and it answers from live cluster data and Loki | Slack |
| ELK: ECK, Elasticsearch, Kibana, Fluent Bit | Helm + ECK manifests | Second log pipeline for comparison (index `bank-logs-*`) | Kibana |
| Azure Monitor (Container Insights) | Terraform | Cloud-native view: `ama-logs` agent > DCR > Log Analytics (`ContainerLogV2`) and portal Insights charts | Azure portal |

### Alert flow (what happens when ledger-db goes down)
1. `kubectl scale statefulset/ledger-db --replicas=0`
2. Prometheus rule `BankDatabaseDown` fires after its wait period.
3. Alertmanager sends `[azure] CRITICAL: BankDatabaseDown` to Slack and POSTs the alert to AIOps.
4. AIOps collects pod state and Loki errors (SQL errors in balancereader, ledgerwriter and others), the LLM adds likely cause and next steps, posted to Slack.
5. After `ledger-db` returns, Alertmanager sends RESOLVED.

### Access
Grafana, Alertmanager and Kibana use public load balancers restricted to the owner's IP (`loadBalancerSourceRanges`) with DNS labels. The files holding the IP are git-ignored and recreated per session. If the home IP changes, rerun the access step.

## 5. Teardown and lessons

Pause: `az aks stop` (keeps everything, stops VM billing). Destroy: `terraform destroy`, then check `az group list` and `az resource list`.

| Lesson | Fix |
|---|---|
| az and terraform hang with no output in WSL | Disable IPv6, prefer IPv4 |
| `AllocationFailed` in a region | Check quota and SKU, pick another region, clean up the half-created group |
| Terraform refuses to delete a group with a leftover cluster | `az group delete`, then `terraform state rm` |
| Azure Monitor shows no data | Terraform must create the DCR and its association, then restart `ama-logs` |
| Partial Kibana spec rejected | `spec.version` is required, use `kubectl patch --type merge` |
| Azure gives IPs, not hostnames | DNS label annotations on each LoadBalancer Service |
