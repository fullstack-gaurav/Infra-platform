#!/usr/bin/env bash
# Install platform addons onto the kubeadm worker.
# Prerequisites: kubectl context pointing at the cluster, helm v3.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"
export KUBECONFIG="${KUBECONFIG:-${ROOT_DIR}/kubeconfig.yaml}"

MYSQL_ROOT_PASSWORD="${MYSQL_ROOT_PASSWORD:-ChangeMeRoot!}"
MYSQL_MLFLOW_PASSWORD="${MYSQL_MLFLOW_PASSWORD:-ChangeMeMlflow!}"
MYSQL_FEAST_PASSWORD="${MYSQL_FEAST_PASSWORD:-ChangeMeFeast!}"
# Floating tag published by Orate-AI/airflow-jobs CI. DAGs use image_pull_policy
# Always so a jobs push shows up without pinning a SHA in Airflow Variables.
AIRFLOW_JOBS_IMAGE_DEFAULT="${AIRFLOW_JOBS_IMAGE_DEFAULT:-898240539177.dkr.ecr.ap-south-1.amazonaws.com/airflow-jobs:main}"

need() { command -v "$1" >/dev/null 2>&1 || { echo "Missing required binary: $1" >&2; exit 1; }; }
need kubectl
need helm
need python3

kubectl get nodes -o wide

wait_for_ready_worker() {
  local timeout_seconds
  timeout_seconds="${WORKER_WAIT_SECONDS:-900}"
  local expected="${EXPECTED_WORKER_COUNT:-2}"
  local deadline=$((SECONDS + timeout_seconds))
  local ready
  while (( SECONDS < deadline )); do
    ready="$(kubectl get nodes --no-headers 2>/dev/null | awk '$2 == "Ready" && $3 !~ /control-plane/ { c++ } END { print c+0 }')"
    if [[ "${ready}" -ge "${expected}" ]]; then
      kubectl get nodes -o wide; return 0
    fi
    echo "$(date -u +%H:%M:%S) waiting for ${expected} Ready workers (have ${ready})..."
    sleep 15
  done
  echo "::error::Need ${expected} Ready worker nodes (platform + ML). Apply devops-infra worker_count=2 first." >&2
  kubectl get nodes -o wide || true
  kubectl get pods -A -o wide || true
  exit 1
}

wait_for_cni() {
  local timeout_seconds
  timeout_seconds="${CNI_WAIT_SECONDS:-300}"
  local deadline=$((SECONDS + timeout_seconds))
  while (( SECONDS < deadline )); do
    if kubectl -n kube-flannel get ds kube-flannel-ds >/dev/null 2>&1 && kubectl -n kube-flannel rollout status ds/kube-flannel-ds --timeout=20s >/dev/null 2>&1; then
      return 0
    fi
    sleep 10
  done
  kubectl -n kube-flannel get pods -o wide || true
  exit 1
}

# t3.small kube-apiserver stalls while applying large CRDs. Wait until /readyz
# succeeds before the next heavy install, and retry transient TLS/API timeouts.
wait_for_api() {
  local timeout_seconds="${1:-180}"
  local deadline=$((SECONDS + timeout_seconds))
  while (( SECONDS < deadline )); do
    if kubectl get --raw='/readyz' >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  echo "WARNING: kube-apiserver readyz did not succeed within ${timeout_seconds}s" >&2
  kubectl get --raw='/readyz?verbose' || true
  return 1
}

retry_cmd() {
  local attempts="$1"
  local delay_seconds="$2"
  shift 2
  local attempt=1
  while true; do
    if "$@"; then
      return 0
    fi
    if (( attempt >= attempts )); then
      echo "ERROR: command failed after ${attempts} attempts: $*" >&2
      return 1
    fi
    echo "WARNING: command failed (attempt ${attempt}/${attempts}); retrying in ${delay_seconds}s: $*" >&2
    sleep "${delay_seconds}"
    wait_for_api 120 || true
    attempt=$((attempt + 1))
  done
}

b64decode_str() {
  python3 -c 'import sys, base64; sys.stdout.write(base64.b64decode(sys.stdin.read()).decode())'
}

cnpg_primary_pod() {
  local pod
  pod="$(kubectl -n postgres get pod -l cnpg.io/cluster=postgres,role=primary -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  if [[ -z "${pod}" || "${pod}" == "null" ]]; then
    pod="$(kubectl -n postgres get pod -l cnpg.io/cluster=postgres,cnpg.io/instanceRole=primary -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  fi
  if [[ -z "${pod}" || "${pod}" == "null" ]]; then
    pod="$(kubectl -n postgres get pod -l cnpg.io/cluster=postgres --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  fi
  printf '%s' "${pod}"
}

apply_sql_file() {
  local file="$1" pod
  pod="$(cnpg_primary_pod)"
  if [[ -z "${pod}" ]]; then
    echo "::error::No CloudNativePG postgres pod found to apply $(basename "${file}")" >&2
    kubectl -n postgres get pods,cluster -o wide >&2 || true
    return 1
  fi
  echo "Applying $(basename "${file}") via pod/${pod} as postgres superuser"
  kubectl -n postgres exec -i "${pod}" -- \
    psql -U postgres -d app -v ON_ERROR_STOP=1 -f - < "${file}"
}

apply_ml_schema() {
  apply_sql_file "${ROOT_DIR}/postgres/schema-ml.sql"
}

install_agent_schemas() {
  apply_sql_file "${ROOT_DIR}/postgres/schema-llm.sql" || return 1
  apply_sql_file "${ROOT_DIR}/postgres/schema-agents.sql" || return 1
}

install_logging() {
  local bucket="${LOKI_BUCKET:-orator-dev-loki}"
  local region="${AWS_REGION:-ap-south-1}"
  helm repo add grafana https://grafana.github.io/helm-charts >/dev/null || return 1
  helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts >/dev/null || return 1
  helm repo update grafana open-telemetry >/dev/null || return 1
  helm upgrade --install loki grafana/loki --namespace observability --version 7.3.0 \
    -f observability/loki-values.yaml \
    --set loki.storage.bucketNames.chunks="${bucket}" \
    --set loki.storage.bucketNames.ruler="${bucket}" \
    --set loki.storage.bucketNames.admin="${bucket}" \
    --set loki.storage.s3.region="${region}" \
    --timeout 10m || return 1
  if ! kubectl -n observability rollout status statefulset/loki --timeout=10m; then
    kubectl -n observability describe pod -l app.kubernetes.io/name=loki >&2 || true
    kubectl -n observability logs -l app.kubernetes.io/name=loki --tail=80 >&2 || true
    return 1
  fi
  helm upgrade --install otel-collector open-telemetry/opentelemetry-collector \
    --namespace observability --version 0.175.0 \
    -f observability/otel-collector-values.yaml --timeout 5m || return 1
  kubectl -n observability rollout status ds/otel-collector-opentelemetry-collector-agent --timeout=5m || return 1
}

install_external_secrets() {
  helm repo add external-secrets https://charts.external-secrets.io >/dev/null || return 1
  helm repo update external-secrets >/dev/null || return 1
  # Server-side apply: the ESO CRD bundle is too large for Helm's client-side apply
  # on this control-plane.
  retry_cmd 3 20 kubectl --request-timeout=120s apply --server-side --force-conflicts \
    -f https://raw.githubusercontent.com/external-secrets/external-secrets/v2.11.0/deploy/crds/bundle.yaml || return 1
  kubectl wait --for=condition=Established \
    crd/clustersecretstores.external-secrets.io \
    crd/externalsecrets.external-secrets.io \
    --timeout=180s || return 1
  helm upgrade --install external-secrets external-secrets/external-secrets \
    --namespace external-secrets --create-namespace --version 2.11.0 \
    -f external-secrets/values.yaml --set installCRDs=false --timeout 10m || return 1
  kubectl -n external-secrets rollout status deploy/external-secrets --timeout=5m || return 1
  kubectl apply -k external-secrets || return 1
}

install_redis() {
  kubectl apply -k redis || return 1
  kubectl -n redis rollout status deploy/redis --timeout=5m || return 1
}

# Agent platform add-ons are optional for the rest of the platform: warn and
# continue so Airflow/KServe/Kubeflow still install.
run_agent_addon() {
  local label="$1"
  shift
  if ! retry_cmd 2 30 "$@"; then
    echo "::warning::${label} failed; agent services that depend on it will not work until Deploy Platform is re-run." >&2
    return 0
  fi
}

install_prediction_store() {
  echo "==> 10c/14 prediction store (ml.ml_models)"
  kubectl apply -k "${ROOT_DIR}/postgres"
  kubectl -n postgres delete job postgres-schema-ml --ignore-not-found
  apply_ml_schema

  kubectl create namespace prediction-logger --dry-run=client -o yaml | kubectl apply -f -
  local user pass dbname
  user="$(kubectl -n postgres get secret postgres-app -o jsonpath='{.data.username}' | b64decode_str)"
  pass="$(kubectl -n postgres get secret postgres-app -o jsonpath='{.data.password}' | b64decode_str)"
  dbname="$(kubectl -n postgres get secret postgres-app -o jsonpath='{.data.dbname}' | b64decode_str)"
  kubectl -n prediction-logger create secret generic postgres-app \
    --from-literal=username="${user}" \
    --from-literal=password="${pass}" \
    --from-literal=dbname="${dbname}" \
    --dry-run=client -o yaml | kubectl apply -f -

  kubectl apply -k "${ROOT_DIR}/prediction-logger"
  kubectl -n prediction-logger delete pod -l app.kubernetes.io/name=prediction-logger --ignore-not-found --wait=false
  if ! kubectl -n prediction-logger rollout status deploy/prediction-logger --timeout=8m; then
    echo "==> prediction-logger diagnostics" >&2
    kubectl -n prediction-logger describe deploy/prediction-logger >&2 || true
    kubectl -n prediction-logger get pods -o wide >&2 || true
    kubectl -n prediction-logger logs -l app.kubernetes.io/name=prediction-logger --tail=80 >&2 || true
    return 1
  fi
  echo "ml.ml_models is in the CNPG app database. Barman WAL/base backups to s3://${POSTGRES_BACKUP_BUCKET:-orator-dev-cnpg-backups}/ include this schema after the next archive."
}

install_kube_prometheus_stack() {
  if helm status kube-prometheus-stack -n observability >/dev/null 2>&1; then
    if helm status kube-prometheus-stack -n observability | grep -Eq 'STATUS: (pending-install|pending-upgrade|failed)'; then
      echo "Removing stuck kube-prometheus-stack release before retry..." >&2
      helm uninstall kube-prometheus-stack -n observability --timeout 5m || true
    fi
  fi
  helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack \
    --namespace observability --create-namespace --version 70.3.0 \
    -f observability/values.yaml --skip-crds --disable-openapi-validation --timeout 20m
}

wait_for_ready_worker
wait_for_cni

echo "==> ML worker label/taint"
chmod +x "${ROOT_DIR}/scripts/ensure-ml-worker.sh"
"${ROOT_DIR}/scripts/ensure-ml-worker.sh"

echo "==> ECR pull on kubeadm nodes"
chmod +x "${ROOT_DIR}/scripts/configure-ecr-pull.sh"
if command -v aws >/dev/null 2>&1; then
  "${ROOT_DIR}/scripts/configure-ecr-pull.sh"
else
  echo "WARNING: aws CLI not found; kubelet will not be able to pull private ECR images." >&2
fi

echo "==> 1/14 local-path StorageClass"
kubectl apply -f storage/local-path/install.yaml
kubectl -n local-path-storage rollout restart deploy/local-path-provisioner
kubectl -n local-path-storage rollout status deploy/local-path-provisioner --timeout=300s

echo "==> 2/14 ingress-nginx"
helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx >/dev/null
helm repo update ingress-nginx >/dev/null
helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx --namespace ingress-nginx --create-namespace --version 4.12.1 -f ingress/values.yaml --wait --timeout 10m

echo "==> 3/14 Argo CD"
helm repo add argo https://argoproj.github.io/argo-helm >/dev/null
helm repo update argo >/dev/null
if kubectl get ns argocd >/dev/null 2>&1; then kubectl delete ingress argocd-server -n argocd --ignore-not-found; fi
helm upgrade --install argocd argo/argo-cd --namespace argocd --create-namespace --version 7.8.28 -f argocd/values.yaml --wait --timeout 10m
if [[ -n "${ARGOCD_GITHUB_TOKEN:-}" ]]; then
  kubectl -n argocd create secret generic repo-orate-ai --from-literal=type=git --from-literal=url=https://github.com/Orate-AI/deployment-service.git --from-literal=username=git --from-literal=password="${ARGOCD_GITHUB_TOKEN}" --dry-run=client -o yaml | kubectl apply -f -
  kubectl -n argocd label secret repo-orate-ai argocd.argoproj.io/secret-type=repository --overwrite
else
  echo "WARNING: ARGOCD_GITHUB_TOKEN is not set; private deployment-service access will not work." >&2
fi
# The deployment-service ApplicationSet is applied only after KServe is ready.
# This prevents Argo CD from syncing InferenceServices before the CRD/controller exists.

echo "==> 4/14 Argo Rollouts"
kubectl create namespace argo-rollouts --dry-run=client -o yaml | kubectl apply -f -
# Argo Rollouts v1.10.0 ships large CRDs whose client-side apply annotation can exceed
# Kubernetes' 256 KiB annotation limit. Server-side apply avoids that limit.
kubectl apply --server-side --force-conflicts -n argo-rollouts -f https://github.com/argoproj/argo-rollouts/releases/download/v1.10.0/install.yaml
kubectl -n argo-rollouts rollout status deploy/argo-rollouts --timeout=10m
kubectl apply --server-side --force-conflicts -n argo-rollouts -f https://github.com/argoproj/argo-rollouts/releases/download/v1.10.0/dashboard-install.yaml
kubectl -n argo-rollouts rollout status deploy/argo-rollouts-dashboard --timeout=5m

echo "==> 5/14 Istio service mesh + ingress gateway"
# Istio 1.31 charts are published from the new blob.istio.io chart repository.
helm repo add istio https://blob.istio.io/istio-release/charts >/dev/null
helm repo update istio >/dev/null
helm upgrade --install istio-base istio/base --namespace istio-system --create-namespace --version 1.31.0 --set defaultRevision=default --wait --timeout 10m
helm upgrade --install istiod istio/istiod --namespace istio-system --version 1.31.0 -f istio/istiod-values.yaml --wait --timeout 10m
helm upgrade --install istio-ingress istio/gateway --namespace istio-ingress --create-namespace --version 1.31.0 -f istio/gateway-values.yaml --wait --timeout 10m

echo "==> 6/14 Kong API gateway"
helm repo add kong https://charts.konghq.com >/dev/null
helm repo update kong >/dev/null
install_kong() {
  kubectl create namespace kong --dry-run=client -o yaml | kubectl apply -f -
  kubectl label namespace kong istio-injection=disabled --overwrite
  # Failed installs leave Pending ReplicaSets that keep reserving CPU. Scale to
  # zero first so Recreate + lower requests can actually schedule one pod.
  kubectl -n kong scale deploy --all --replicas=0 --timeout=30s 2>/dev/null || true
  kubectl -n kong delete pod --all --force --grace-period=0 --ignore-not-found || true
  local chart_dir
  chart_dir="$(mktemp -d)"
  helm pull kong/kong --version 2.46.0 --untar --untardir "${chart_dir}"
  if [[ -d "${chart_dir}/kong/crds" ]]; then
    kubectl apply --server-side --force-conflicts -f "${chart_dir}/kong/crds/"
  fi
  helm upgrade --install kong "${chart_dir}/kong" --namespace kong \
    -f kong/values.yaml --skip-crds --disable-openapi-validation --timeout 5m
  local deadline=$((SECONDS + 180))
  while (( SECONDS < deadline )); do
    if kubectl -n kong rollout status deploy --timeout=15s; then
      return 0
    fi
    if kubectl -n kong get pods -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="PodScheduled")].message}{"\n"}{end}' \
      | grep -q 'Insufficient cpu'; then
      echo "ERROR: Kong cannot schedule; worker CPU requests are exhausted." >&2
      kubectl describe nodes || true
      return 1
    fi
  done
  return 1
}
if ! retry_cmd 3 30 install_kong; then
  echo "==> Kong helm diagnostics" >&2
  helm status kong -n kong || true
  kubectl -n kong get deploy,po,svc,events || true
  kubectl -n kong describe pods || true
  kubectl -n kong logs --all-containers --tail=80 -l app.kubernetes.io/name=kong || true

  if kubectl -n kong get pods -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="PodScheduled")].message}{"\n"}{end}' \
    | grep -q 'Insufficient cpu'; then
    echo "WARNING: Kong is Pending only because the single worker is CPU saturated; continuing platform install so Airflow can be upgraded." >&2
    kubectl -n kong scale deploy/kong --replicas=0 || true
  else
    exit 1
  fi
fi

echo "==> 7/14 cert-manager"
helm repo add jetstack https://charts.jetstack.io >/dev/null
helm repo update jetstack >/dev/null
helm upgrade --install cert-manager jetstack/cert-manager --namespace cert-manager --create-namespace --version v1.17.1 -f cert-manager/values.yaml --wait --timeout 10m

echo "==> 8/14 MySQL"
kubectl create namespace mysql --dry-run=client -o yaml | kubectl apply -f -
kubectl -n mysql create secret generic mysql-auth --from-literal=mysql-root-password="${MYSQL_ROOT_PASSWORD}" --from-literal=mysql-password="${MYSQL_MLFLOW_PASSWORD}" --from-literal=mysql-feast-password="${MYSQL_FEAST_PASSWORD}" --dry-run=client -o yaml | kubectl apply -f -
cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: mysql-init
  namespace: mysql
data:
  00-init.sql: |
    CREATE DATABASE IF NOT EXISTS mlflow;
    CREATE DATABASE IF NOT EXISTS feast;
    CREATE USER IF NOT EXISTS 'mlflow'@'%' IDENTIFIED BY '${MYSQL_MLFLOW_PASSWORD}';
    CREATE USER IF NOT EXISTS 'feast'@'%' IDENTIFIED BY '${MYSQL_FEAST_PASSWORD}';
    GRANT ALL PRIVILEGES ON mlflow.* TO 'mlflow'@'%';
    GRANT ALL PRIVILEGES ON feast.* TO 'feast'@'%';
    FLUSH PRIVILEGES;
EOF
kubectl apply -k mysql/manifests
kubectl -n mysql rollout status deploy/mysql --timeout=300s

echo "==> 9/14 Airflow"
helm repo add apache-airflow https://airflow.apache.org >/dev/null
helm repo update apache-airflow >/dev/null
kubectl create namespace airflow --dry-run=client -o yaml | kubectl apply -f -
if [[ -z "${AIRFLOW_DAG_REPO_TOKEN:-}" ]]; then
  echo "ERROR: AIRFLOW_DAG_REPO_TOKEN is required for the private Orate-AI/airflow-dag repository." >&2
  exit 1
fi
# Chart 1.21.0 ships git-sync v4, which reads GITSYNC_*. Keep GIT_SYNC_* too
# so a future chart downgrade still starts.
kubectl -n airflow create secret generic airflow-dag-git-credentials \
  --from-literal=GITSYNC_USERNAME=x-access-token \
  --from-literal=GITSYNC_PASSWORD="${AIRFLOW_DAG_REPO_TOKEN}" \
  --from-literal=GIT_SYNC_USERNAME=x-access-token \
  --from-literal=GIT_SYNC_PASSWORD="${AIRFLOW_DAG_REPO_TOKEN}" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f airflow/kpo-rbac.yaml
# Migration cleanup: older platform revisions created airflow-metadata manually
# for the shared MySQL backend. The current Airflow chart owns this Secret for
# its PostgreSQL metadata connection, and Helm will not adopt an unowned Secret.
if kubectl -n airflow get secret airflow-metadata >/dev/null 2>&1; then
  managed_by="$(kubectl -n airflow get secret airflow-metadata -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>/dev/null || true)"
  release_name="$(kubectl -n airflow get secret airflow-metadata -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}' 2>/dev/null || true)"
  if [[ "${managed_by}" != "Helm" || "${release_name}" != "airflow" ]]; then
    echo "Removing stale non-Helm airflow-metadata Secret from previous MySQL setup..."
    kubectl -n airflow delete secret airflow-metadata
  fi
fi
airflow_diagnostics() {
  echo "==> Airflow diagnostics" >&2
  helm status airflow -n airflow || true
  kubectl -n airflow get deploy,statefulset,job,pod,pvc,svc -o wide || true
  kubectl get pods -A --field-selector=status.phase=Pending -o wide || true
  kubectl describe nodes | sed -n '/Allocated resources:/,/Events:/p' || true
  kubectl -n airflow get events --field-selector reason=FailedScheduling --sort-by=.lastTimestamp | tail -50 || true
  kubectl -n airflow get events --sort-by=.lastTimestamp | tail -50 || true
  kubectl -n airflow logs -l component=run-airflow-migrations --all-containers --tail=200 --prefix || true
  kubectl -n airflow logs -l component=api-server --all-containers --tail=100 --prefix || true
  kubectl -n airflow logs -l component=scheduler --all-containers --tail=100 --prefix || true
  kubectl -n airflow logs -l component=dag-processor --all-containers --tail=100 --prefix || true
}

# Bitnami PostgreSQL only creates auth.database on first init. An existing PVC
# can leave role/database "airflow" missing. The custom user cannot always
# connect to database "postgres", so DDL uses the postgres superuser.
airflow_pg() {
  local user="$1" db="$2" stmt="$3" pw=""
  if [[ "${user}" == "postgres" ]]; then
    pw="$(kubectl -n airflow get secret airflow-postgresql -o jsonpath='{.data.postgres-password}' 2>/dev/null | base64 -d || true)"
  else
    pw="$(kubectl -n airflow get secret airflow-postgresql -o jsonpath='{.data.password}' 2>/dev/null | base64 -d || true)"
  fi
  pw="${pw:-airflow}"
  kubectl -n airflow exec sts/airflow-postgresql -c postgresql -- \
    env PGPASSWORD="${pw}" psql -U "${user}" -h 127.0.0.1 -d "${db}" -v ON_ERROR_STOP=1 -tAc "${stmt}" \
    | tr -d '[:space:]'
}

ensure_airflow_metadata_db() {
  local admin
  if ! kubectl -n airflow rollout status statefulset/airflow-postgresql --timeout=5m; then
    echo "ERROR: Airflow PostgreSQL did not become ready." >&2
    return 1
  fi
  admin=""
  if [[ "$(airflow_pg postgres postgres 'SELECT 1' || true)" == "1" ]]; then
    admin=postgres
  elif [[ "$(airflow_pg airflow postgres 'SELECT 1' || true)" == "1" ]]; then
    admin=airflow
  else
    echo "ERROR: cannot connect to Airflow PostgreSQL as postgres or airflow." >&2
    kubectl -n airflow logs sts/airflow-postgresql -c postgresql --tail=200 || true
    return 1
  fi
  if [[ "$(airflow_pg "${admin}" postgres "SELECT 1 FROM pg_roles WHERE rolname='airflow'" || true)" != "1" ]]; then
    echo "Creating Airflow PostgreSQL role..."
    airflow_pg "${admin}" postgres "CREATE USER airflow WITH LOGIN PASSWORD 'airflow'"
  fi
  if [[ "$(airflow_pg "${admin}" postgres "SELECT 1 FROM pg_database WHERE datname='airflow'" || true)" != "1" ]]; then
    echo "Creating missing Airflow metadata database on existing PostgreSQL volume..."
    airflow_pg "${admin}" postgres "CREATE DATABASE airflow OWNER airflow"
  fi
  airflow_pg "${admin}" postgres "GRANT ALL PRIVILEGES ON DATABASE airflow TO airflow" >/dev/null || true
  if [[ "${admin}" == "postgres" ]]; then
    airflow_pg postgres airflow "GRANT ALL ON SCHEMA public TO airflow" >/dev/null || true
  fi
  if [[ "$(airflow_pg airflow airflow 'SELECT 1' || true)" != "1" ]]; then
    echo "ERROR: airflow user cannot connect to database airflow." >&2
    return 1
  fi
}


# A failed/pending Helm release can otherwise make repeated bootstrap attempts
# spend the full timeout again. Jobs are recreated explicitly below.
if helm status airflow -n airflow >/dev/null 2>&1; then
  if helm status airflow -n airflow | grep -Eq 'STATUS: (pending-install|pending-upgrade|failed)'; then
    echo "Removing stuck Airflow Helm release before retry..." >&2
    helm uninstall airflow -n airflow --timeout 3m || true
  fi
fi
kubectl -n airflow delete job -l component=run-airflow-migrations --ignore-not-found || true
kubectl -n airflow delete job -l component=create-user-job --ignore-not-found || true
# Chart logs PVC is hardcoded ReadWriteMany. local-path cannot provision it, so
# api-server/scheduler/dag-processor stay Pending. Remove a leftover claim
# before helm applies emptyDir logs.
kubectl -n airflow delete pvc airflow-logs --ignore-not-found || true

install_airflow() {
  # Do not use Helm --wait here. The chart's migration job and component readiness
  # are waited on explicitly below so a failure is visible instead of appearing as
  # an opaque 15-minute context deadline exceeded.
  helm upgrade --install airflow apache-airflow/airflow \
    --namespace airflow --create-namespace --version 1.21.0 \
    -f airflow/values.yaml --timeout 5m
}

airflow_job_status() {
  local field="$1"
  kubectl -n airflow get jobs -l component=run-airflow-migrations \
    -o "jsonpath={.items[0].status.${field}}" 2>/dev/null || true
}

if ! install_airflow; then
  airflow_diagnostics
  exit 1
fi

echo "==> Verify Airflow PostgreSQL metadata database"
if ! ensure_airflow_metadata_db; then
  airflow_diagnostics
  exit 1
fi

# Recreate the migration Job only when it already failed (typical when the
# metadata database was missing). A second helm upgrade on a healthy install
# rolls a second api-server replica and starves the single worker.
migration_succeeded="$(airflow_job_status succeeded)"
migration_failed="$(airflow_job_status failed)"
if [[ "${migration_succeeded}" == "1" ]]; then
  echo "Airflow migrations already complete; skipping job recreate."
elif [[ -n "${migration_failed}" && "${migration_failed}" != "0" ]]; then
  echo "Airflow migration Job failed before the database was ready; recreating it."
  kubectl -n airflow delete job -l component=run-airflow-migrations --ignore-not-found || true
  if ! install_airflow; then
    airflow_diagnostics
    exit 1
  fi
  if ! ensure_airflow_metadata_db; then
    airflow_diagnostics
    exit 1
  fi
else
  echo "Airflow migration Job is still running; waiting for it to complete."
fi

migration_job=""
for _ in {1..30}; do
  migration_job="$(kubectl -n airflow get jobs -l component=run-airflow-migrations -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  if [[ -n "${migration_job}" ]]; then
    break
  fi
  sleep 2
done
if [[ -z "${migration_job}" ]]; then
  echo "ERROR: Airflow migration Job was not created." >&2
  airflow_diagnostics
  exit 1
fi

if ! kubectl -n airflow wait --for=condition=complete "job/${migration_job}" --timeout=5m; then
  echo "ERROR: Airflow database migration did not complete." >&2
  airflow_diagnostics
  exit 1
fi

create_user_job=""
for _ in {1..30}; do
  create_user_job="$(kubectl -n airflow get jobs -l component=create-user-job -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  if [[ -n "${create_user_job}" ]]; then
    break
  fi
  sleep 2
done
if [[ -z "${create_user_job}" ]]; then
  echo "ERROR: Airflow FAB admin user Job was not created." >&2
  airflow_diagnostics
  exit 1
fi
if ! kubectl -n airflow wait --for=condition=complete "job/${create_user_job}" --timeout=5m; then
  echo "ERROR: Airflow FAB admin user creation did not complete." >&2
  airflow_diagnostics
  exit 1
fi
echo "Airflow FAB login: username=admin password=admin"

wait_airflow_component() {
  local component="$1"
  local timeout="${2:-10m}"
  local resources=""
  resources="$(kubectl -n airflow get deploy,statefulset -l "component=${component}" -o name 2>/dev/null || true)"
  if [[ -z "${resources}" ]]; then
    echo "ERROR: Airflow component ${component} was not created." >&2
    return 1
  fi
  while IFS= read -r resource; do
    [[ -z "${resource}" ]] && continue
    kubectl -n airflow rollout status "${resource}" --timeout="${timeout}" || return 1
  done <<< "${resources}"
}

if ! wait_airflow_component api-server \
  || ! wait_airflow_component scheduler \
  || ! wait_airflow_component dag-processor; then
  echo "ERROR: One or more Airflow components did not become ready." >&2
  airflow_diagnostics
  exit 1
fi

echo "Airflow is ready."

# dummy-dag / platform_housekeeping template image="{{ var.value.airflow_jobs_image }}".
# That variable is not chart-managed; without it KubernetesPodOperator fails at render
# with VARIABLE_NOT_FOUND before any pod is created.
ensure_airflow_jobs_image_variable() {
  local image="${AIRFLOW_JOBS_IMAGE:-}"
  local region="${AWS_REGION:-ap-south-1}"
  local account="" sched=""
  if [[ -z "${image}" ]]; then
    account="$(aws sts get-caller-identity --query Account --output text 2>/dev/null || true)"
    if [[ -n "${account}" && "${account}" != "None" ]]; then
      image="${account}.dkr.ecr.${region}.amazonaws.com/airflow-jobs:main"
    fi
  fi
  image="${image:-${AIRFLOW_JOBS_IMAGE_DEFAULT}}"
  sched="$(kubectl -n airflow get pods -l component=scheduler -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  if [[ -z "${sched}" ]]; then
    echo "WARNING: Airflow scheduler pod not found; cannot set airflow_jobs_image." >&2
    return 0
  fi
  kubectl -n airflow exec "${sched}" -c scheduler -- airflow variables set airflow_jobs_image "${image}"
  echo "Airflow variable airflow_jobs_image=${image}"
}
ensure_airflow_jobs_image_variable
# LocalExecutor serves logs from the scheduler pod hostname on :8793. CoreDNS
# does not resolve raw pod names, so alias that name to the scheduler Service.
ensure_airflow_scheduler_log_dns() {
  local sched
  kubectl -n airflow delete svc -l orate.ai/airflow-log-alias=true --ignore-not-found >/dev/null
  sched="$(kubectl -n airflow get pods -l component=scheduler -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  if [[ -z "${sched}" ]]; then
    return 0
  fi
  kubectl -n airflow apply -f - <<EOF
apiVersion: v1
kind: Service
metadata:
  name: ${sched}
  namespace: airflow
  labels:
    orate.ai/airflow-log-alias: "true"
spec:
  ports:
    - name: task-logs
      port: 8793
      targetPort: 8793
  selector:
    component: scheduler
    release: airflow
    tier: airflow
EOF
}
ensure_airflow_scheduler_log_dns

echo "==> Airflow login credentials"
airflow_api_pod="$(kubectl -n airflow get pods -l component=api-server -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
if [[ -n "${airflow_api_pod}" ]]; then
  airflow_passwords="$(kubectl -n airflow exec "${airflow_api_pod}" -- \
    cat /opt/airflow/simple_auth_manager_passwords.json.generated 2>/dev/null || true)"
  if [[ -n "${airflow_passwords}" ]]; then
    echo "Airflow Simple Auth Manager users/passwords: ${airflow_passwords}"
  else
    echo "WARNING: Airflow Simple Auth Manager password file was not found in the API server pod." >&2
  fi
fi

echo "==> 10/14 Prometheus + Grafana"
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null
helm repo update prometheus-community >/dev/null
wait_for_api 180 || true
# CRDs live in the chart's crds subchart (not helm show crds). Apply the matching
# Prometheus Operator CRDs with server-side apply, then install the chart with
# crds.enabled=false so Helm does not push 1MB+ CRDs through kube-apiserver again.
kubectl create namespace observability --dry-run=client -o yaml | kubectl apply -f -
retry_cmd 3 20 kubectl --request-timeout=120s apply --server-side --force-conflicts \
  -f https://github.com/prometheus-operator/prometheus-operator/releases/download/v0.81.0/stripped-down-crds.yaml
kubectl wait --for=condition=Established \
  crd/prometheuses.monitoring.coreos.com \
  crd/servicemonitors.monitoring.coreos.com \
  crd/podmonitors.monitoring.coreos.com \
  crd/prometheusrules.monitoring.coreos.com \
  --timeout=180s
wait_for_api 180 || true
# Do not --wait on the chart. Admission webhooks and Grafana dashboards previously
# made Helm's client-side wait the bootstrap bottleneck. Retry if apiserver
# returns context deadline exceeded / TLS handshake timeout on a fresh node.
if ! retry_cmd 3 30 install_kube_prometheus_stack; then
  echo "==> Prometheus helm diagnostics" >&2
  helm status kube-prometheus-stack -n observability || true
  kubectl get pods -A -o wide || true
  kubectl get --raw='/readyz?verbose' || true
  exit 1
fi
kubectl -n observability rollout status deploy/kube-prometheus-stack-operator --timeout=10m
kubectl -n observability rollout status deploy/kube-prometheus-stack-grafana --timeout=10m
kubectl -n observability rollout status deploy/kube-prometheus-stack-kube-state-metrics --timeout=10m
kubectl -n observability rollout status statefulset/prometheus-kube-prometheus-stack-prometheus --timeout=10m
# Grafana's dashboard sidecar watches ConfigMaps labelled grafana_dashboard=1.
# The standard model dashboard is managed as code under observability/grafana.
kubectl apply -k observability

echo "==> 10a/14 Loki + OpenTelemetry Collector (cluster logs for the RCA agent)"
run_agent_addon "Loki/OpenTelemetry Collector" install_logging

echo "==> 10b/14 PostgreSQL (CloudNativePG)"
helm repo add cnpg https://cloudnative-pg.github.io/charts >/dev/null
helm repo update cnpg >/dev/null
install_cnpg() {
  helm upgrade --install cnpg cnpg/cloudnative-pg --namespace cnpg-system --create-namespace \
    --version 0.23.2 -f postgres/operator-values.yaml --timeout 5m
  kubectl -n cnpg-system rollout status deploy --timeout=5m
  kubectl create namespace postgres --dry-run=client -o yaml | kubectl apply -f -
  kubectl apply -k postgres
  kubectl -n postgres wait --for=condition=Ready cluster/postgres --timeout=10m
  local bucket="${POSTGRES_BACKUP_BUCKET:-orator-dev-cnpg-backups}"
  local region="${AWS_REGION:-ap-south-1}"
  kubectl -n postgres patch cluster postgres --type merge -p "$(cat <<EOF
spec:
  backup:
    retentionPolicy: "7d"
    barmanObjectStore:
      destinationPath: s3://${bucket}/
      endpointURL: https://s3.${region}.amazonaws.com
      s3Credentials:
        inheritFromIAMRole: true
      wal:
        compression: gzip
      data:
        compression: gzip
EOF
)"
  kubectl apply -f postgres/scheduled-backup.yaml
}
if ! retry_cmd 3 30 install_cnpg; then
  echo "==> CloudNativePG diagnostics" >&2
  kubectl -n cnpg-system get pods,deploy,events || true
  kubectl -n postgres get cluster,pods,pvc,svc,events || true
  kubectl -n postgres describe cluster postgres || true
  exit 1
fi

install_prediction_store

echo "==> 10d/14 agent platform schemas (llm, litellm, agents + pgvector)"
run_agent_addon "Agent schemas" install_agent_schemas

echo "==> 10e/14 External Secrets Operator (AWS Secrets Manager + CNPG credentials)"
run_agent_addon "External Secrets Operator" install_external_secrets

echo "==> 10f/14 Redis (agent cache + session memory)"
run_agent_addon "Redis" install_redis

echo "==> 11/14 KServe"
# KServe documents a release manifest with server-side apply as the supported
# installation path because the InferenceService CRD is very large. Applying the
# complete release atomically avoids streaming individual deeply nested CRDs through
# Helm/kubectl and is more reliable on a fresh two-node kubeadm control-plane.
wait_for_api 180 || true
retry_cmd 5 20 kubectl --request-timeout=120s apply --server-side --force-conflicts -f https://github.com/kserve/kserve/releases/download/v0.14.1/kserve.yaml
kubectl -n kserve rollout status deploy/kserve-controller-manager --timeout=10m
# This platform uses RawDeployment mode and does not let KServe create its own
# ingress resources. Kong is the public API. RawKubeReconciler still requires
# ingressGateway to be set or every InferenceService stays Progressing and
# Kong returns 503 (no predictor Service).
kubectl -n kserve patch configmap/inferenceservice-config --type=merge --patch "$(cat <<'EOF'
{
  "data": {
    "deploy": "{\"defaultDeploymentMode\":\"RawDeployment\"}",
    "ingress": "{\"ingressGateway\":\"istio-ingress/istio-ingress\",\"ingressService\":\"istio-ingress.istio-ingress.svc.cluster.local\",\"localGateway\":\"istio-ingress/istio-ingress\",\"localGatewayService\":\"istio-ingress.istio-ingress.svc.cluster.local\",\"disableIngressCreation\":true,\"disableIstioVirtualHost\":true,\"urlScheme\":\"http\"}"
  }
}
EOF
)"
# LocalModel is unused. Its controller's 100m request leaves no room on the
# t3.large worker for InferenceService predictors.
kubectl -n kserve scale deploy/kserve-localmodel-controller-manager --replicas=0
# Ingress config is read at process start. Delete (do not RollingUpdate) so a
# second 100m replica does not Pending for CPU on the packed worker.
kubectl -n kserve delete pod -l control-plane=kserve-controller-manager --wait=false
kubectl -n kserve rollout status deploy/kserve-controller-manager --timeout=5m
# Keep platform-owned built-in runtime configuration in Git rather than pulling
# the full default runtime set from the KServe release.
kubectl apply -k kserve/config
# No-op until a GPU worker (devops-infra gpu_worker_count > 0) joins.
kubectl apply -k gpu

echo "==> KServe readiness gate"
kubectl wait --for=condition=Established crd/inferenceservices.serving.kserve.io --timeout=180s
kubectl -n kserve wait --for=condition=Available deployment/kserve-controller-manager --timeout=300s

# Argo CD may now safely reconcile model applications that render InferenceService.
kubectl apply -f argocd/applicationset.yaml

echo "==> 12/14 MLflow"
kubectl create namespace mlflow --dry-run=client -o yaml | kubectl apply -f -
kubectl -n mlflow create secret generic mlflow-db --from-literal=backend-store-uri="mysql+pymysql://mlflow:${MYSQL_MLFLOW_PASSWORD}@mysql.mysql.svc.cluster.local:3306/mlflow" --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -k mlflow
kubectl -n mlflow rollout status deploy/mlflow --timeout=420s

echo "==> 13/14 Feast"
kubectl create namespace feast --dry-run=client -o yaml | kubectl apply -f -
cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: feast-feature-store
  namespace: feast
data:
  feature_store.yaml: |
    project: orator_platform
    registry: data/registry.db
    provider: local
    online_store:
      type: mysql
      host: mysql.mysql.svc.cluster.local
      port: 3306
      database: feast
      user: feast
      password: ${MYSQL_FEAST_PASSWORD}
    offline_store:
      type: file
    entity_key_serialization_version: 2
EOF
kubectl apply -k feast
kubectl -n feast rollout status deploy/feast-feature-server --timeout=420s

echo "==> 14/14 Kubeflow Pipelines"
chmod +x "${ROOT_DIR}/scripts/install-kubeflow.sh" "${ROOT_DIR}/scripts/inject-ml-node-scheduling.py"
"${ROOT_DIR}/scripts/install-kubeflow.sh"

chmod +x "${ROOT_DIR}/scripts/publish-ingress-urls.sh"
"${ROOT_DIR}/scripts/publish-ingress-urls.sh"

echo "==> Platform install complete"
kubectl get nodes
kubectl get pods -A | grep -E 'mysql|airflow|postgres|cnpg|observability|kserve|mlflow|feast|ingress|cert-manager|local-path|argocd|argo-rollouts|istio|kong|kubeflow|prediction-logger|external-secrets|redis' || true
