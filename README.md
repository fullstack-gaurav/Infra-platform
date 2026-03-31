# Orate AI Platform — EC2 + kubeadm (Gen 3.0)

Day-2 platform addons for the **EC2 kubeadm** cluster from
[devops-infra](https://github.com/Orate-AI/devops-infra).

Schedules **platform** workloads on **worker-1** (control-plane stays tainted).
**Kubeflow Pipelines** runs on **worker-2** (`Role=ml-worker`, taint `orate.ai/workload=ml:NoSchedule`).

Also installs: **local-path** StorageClass, **ingress-nginx** (NodePort 30080/30443), **Kong** (NodePort 30081), **Istio** (ClusterIP, canary), **Argo Rollouts**, **cert-manager**, **Argo CD**, **PostgreSQL** (CloudNativePG).

| Addon | How |
|-------|-----|
| **Argo CD** | Helm `argo/argo-cd` 7.8.28 — GitOps onto this kubeadm cluster |
| **Argo Rollouts** | Upstream `v1.10.0` (canary / blue-green + analysis abort). Dashboard on nginx. |
| **Kong** | Helm `kong/kong` 2.46.0 DB-less + Ingress Controller — public model API on **30081** |
| **Istio** | Helm 1.31.0 — ClusterIP ingress Gateway. Kong forwards here so Rollouts can split canary/stable. |
| **MySQL** | Official `mysql:8.4` Deployment (`mysql` ns) — backend for MLflow + Feast |
| **PostgreSQL** | CloudNativePG **1 instance** (`postgres` ns) — `postgres-rw.postgres.svc.cluster.local:5432`. Backups to S3 (`orator-dev-cnpg-backups`). Schema `ml.ml_models` stores model predictions. |
| **Prediction logger** | ClusterIP service in `prediction-logger`. Kong/KServe POST inference payloads here; it inserts into `ml.ml_models`. No NodePort. |
| **Prometheus + Grafana** | kube-prometheus-stack (slim). Alertmanager routes every alert (`observability/rules/platform-alerts.yaml`) to the RCA agent webhook. Grafana has a Loki datasource. |
| **Loki + OpenTelemetry Collector** | Loki `7.3.0` single binary, chunks/index in S3 (`orator-dev-loki`, 7d retention). OTel Collector DaemonSet tails every pod's logs on all nodes and ships them over OTLP. Log source for the RCA agent. |
| **External Secrets** | ESO `2.11.0`. `ClusterSecretStore/aws-secrets-manager` (reads `orator/dev/agents/*` with the node instance profile) and `ClusterSecretStore/platform-postgres` (CNPG `postgres-app` only). |
| **Redis** | `redis` ns, cache-only (LLM router cache/rate limits, agent session memory). ClusterIP. |
| **Agent schemas** | `llm.requests` (one row per LLM call), `litellm` (router keys/budgets), `agents.*` (tasks, RCA reports, pgvector memory, evals) in the CNPG `app` database. |
| **NVIDIA device plugin** | DaemonSet pinned to `orate.ai/workload=gpu`; idle until devops-infra `gpu_worker_count > 0`. |
| **KServe** | `v0.14.1`, RawDeployment (no Knative). The install waits for the InferenceService CRD/controller before enabling the Argo CD ApplicationSet. |
| **Airflow** | Official Helm chart `1.21.0`, Airflow `3.3.2`, LocalExecutor + isolated chart-managed PostgreSQL metadata DB |
| **Kubeflow Pipelines** | Standalone KFP `2.17.0` on the ML worker (own MySQL + SeaweedFS). No second Istio/KServe/Knative. Notebooks, Hub, Katib, Trainer, and Spark are not installed. Pipeline graphs live in [`Orate-AI/kubeflow-pipelines`](https://github.com/Orate-AI/kubeflow-pipelines); step images in [`Orate-AI/kubeflow-jobs`](https://github.com/Orate-AI/kubeflow-jobs). Not git-synced (compile YAML, then upload a PipelineVersion). Separate from Airflow (`airflow-dag` / `airflow-jobs`). |
| **MLflow** | Deployment + MySQL backend store |
| **Feast** | Feature server + MySQL online store |

Agent services themselves (LLM router, RCA agent, MCP tools, memory, eval) live in
[`Orate-AI/agents-platform`](https://github.com/Orate-AI/agents-platform) and are deployed by Argo CD from `deployment-service`.

## Prerequisites

1. `devops-infra` applied — 1× control-plane (`t3.medium`) + 1× platform worker (`t3.large`) + 1× ML worker (`t3.xlarge`), both workers Ready.
2. GitHub secret `PLATFORM_AWS_ROLE_ARN` — IAM role via OIDC that can:
   - `ec2:DescribeInstances`
   - `ssm:SendCommand`, `ssm:GetCommandInvocation` on the control-plane
3. IAM trust allows `repo:Orate-AI/devops-platform:*` (same pattern as infra). Pipeline upload CI in `kubeflow-pipelines` uses the same `PLATFORM_AWS_ROLE_ARN` secret — add `repo:Orate-AI/kubeflow-pipelines:*` to that role.
4. Optional secrets (defaults are fine for a private lab only):
   - `MYSQL_ROOT_PASSWORD`
   - `MYSQL_MLFLOW_PASSWORD`
   - `MYSQL_FEAST_PASSWORD`
   - `ARGOCD_GITHUB_TOKEN` — GitHub PAT so Argo CD can clone private `deployment-service`

## Install (GitHub Actions — preferred)

1. Open **Actions → Deploy Platform → Run workflow**
2. Defaults: region `ap-south-1`, control-plane Name tag `orator-dev-k8s-control-plane`
3. Workflow: fetch kubeconfig via SSM → `scripts/install-platform.sh`

## Install (local)

```bash
export AWS_REGION=ap-south-1
./scripts/fetch-kubeconfig-ssm.sh
export KUBECONFIG=$PWD/kubeconfig.yaml
kubectl get nodes   # expect 1 control-plane (tainted) + 2 workers Ready

./scripts/install-platform.sh
```

## Access

Infra security group already allows NodePorts `30000–32767` and `80/443`.

```bash
# Worker public IP (from AWS console or):
aws ec2 describe-instances --region ap-south-1 \
  --filters "Name=tag:Role,Values=worker" "Name=instance-state-name,Values=running" \
  --query 'Reservations[].Instances[].PublicIpAddress' --output text

curl -H 'Host: mlflow.local'   http://<WORKER_IP>:30080/
curl -H 'Host: grafana.local'  http://<WORKER_IP>:30080/   # admin / admin
curl -H 'Host: feast.local'    http://<WORKER_IP>:30080/
curl -H 'Host: airflow.local'  http://<WORKER_IP>:30080/
curl -H 'Host: kubeflow.local' http://<WORKER_IP>:30080/
curl -H 'Host: argocd.local'   http://<WORKER_IP>:30080/   # admin / kubectl -n argocd get secret argocd-initial-admin-secret
curl -H 'Host: api.local' http://<WORKER_IP>:30081/models/model-dummy/health
curl -H 'Host: api.local' http://<WORKER_IP>:30081/models/risk-model-short-term/health
```

After `publish-ingress-urls.sh` (part of platform install) the browser URLs are:

```text
http://argocd.<WORKER_IP>.nip.io:30080/      Argo CD
http://rollouts.<WORKER_IP>.nip.io:30080/    Argo Rollouts dashboard
http://airflow.<WORKER_IP>.nip.io:30080/     Airflow UI
http://kubeflow.<WORKER_IP>.nip.io:30080/    Kubeflow Pipelines UI
http://api.<WORKER_IP>.nip.io:30081/models/model-dummy/
http://api.<WORKER_IP>.nip.io:30081/models/risk-model-short-term/
http://model-dummy.<WORKER_IP>.nip.io:30081/
http://risk-model-short-term.<WORKER_IP>.nip.io:30081/
```

Kong is the public model entrypoint (NodePort **30081**). Production KServe models route directly from Kong to the KServe-generated `<app>-predictor` Service. Istio/Argo Rollouts remain installed for non-KServe workloads and future traffic-management use. Platform UIs stay on nginx **30080**.

Prometheus stays ClusterIP — port-forward when needed:

```bash
kubectl -n observability port-forward svc/kube-prometheus-stack-prometheus 9090:9090
```

## Layout

```
storage/local-path/     Default StorageClass (no EBS CSI required)
ingress/                ingress-nginx NodePort values
cert-manager/           KServe webhook certs
mysql/                  Official MySQL 8.4 manifests (MLflow + Feast)
postgres/               CloudNativePG operator values + Cluster (1 instance) + ml schema Job
prediction-logger/      Async HTTP ingest → ml.ml_models
observability/          kube-prometheus-stack values (1 replica, local-path)
kserve/                 Helm values + ClusterServingRuntime
argocd/                 Helm values + ApplicationSet (watches deployment-service)
istio/                  Ingress gateway (ClusterIP; Kong is public)
kong/                   Kong DB-less + Ingress Controller (NodePort 30081)
airflow/                Official Airflow Helm values (MySQL metadata, LocalExecutor)
mlflow/                 Kustomize Deployment (MySQL backend)
feast/                  Kustomize feature-server (MySQL online store)
scripts/                fetch-kubeconfig-ssm.sh, install-platform.sh, install-kubeflow.sh
environments/dev/       Target tags / region
```

## Sync / re-install

`helm upgrade --install` + `kubectl apply` are idempotent. Re-run the workflow or
`./scripts/install-platform.sh` after changing values.

## Notes

- Sized for **one t3.large platform worker** plus **one t3.xlarge ML worker**. Alertmanager off, Prometheus retention 7d.
- PostgreSQL is **1 replica** on `local-path`. Do not set `instances: 3` until infra has more workers and EBS CSI.
- Apply **devops-infra** (S3 bucket + node IAM, IMDS hop limit 2) before the first WAL backup will succeed.
- Superuser secret: `kubectl -n postgres get secret postgres-superuser`. App DB `app` / secret `postgres-app`.
- Prediction log: `SELECT model_name, created_at, request_body, prediction FROM ml.ml_models ORDER BY created_at DESC LIMIT 20;` (inside database `app`). Durability is CNPG Barman to `orator-dev-cnpg-backups`, not the local-path PVC.
- Airflow currently uses Airflow 3 Simple Auth Manager for this small private platform. Retrieve the generated `admin` password with `kubectl -n airflow exec deploy/airflow-api-server -- cat /opt/airflow/simple_auth_manager_passwords.json.generated`. Move to a production-grade auth manager before shared/public production use.
- Change default MySQL passwords before any shared/prod use.
- Gen 2.0 (`platform/gen-2.0`) was the older **EKS + Argo CD** stack. This `main` branch installs Argo CD with Helm on **kubeadm on EC2**.
