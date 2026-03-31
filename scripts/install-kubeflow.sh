#!/usr/bin/env bash
# Standalone Kubeflow Pipelines on the ML worker. Does not install Istio, KServe,
# Knative, Notebooks, Hub, Katib, Trainer, or Spark.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PIPELINE_VERSION="${KFP_VERSION:-2.17.0}"
KFP_NS="${KFP_NAMESPACE:-kubeflow}"

PYTHON_INJECT="${ROOT_DIR}/scripts/inject-ml-node-scheduling.py"

need() { command -v "$1" >/dev/null 2>&1 || { echo "Missing required binary: $1" >&2; exit 1; }; }
need kubectl
need python3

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
    attempt=$((attempt + 1))
  done
}

clear_stale_argo_config_key() {
  # A previous install wrote data.config (Argo v3 blob). KFP 2.17 / Argo v4
  # uses split keys; a leftover config blob crash-loops workflow-controller.
  if ! kubectl -n "${KFP_NS}" get configmap workflow-controller-configmap >/dev/null 2>&1; then
    return 0
  fi
  if kubectl -n "${KFP_NS}" get configmap workflow-controller-configmap \
      -o jsonpath='{.data.config}' 2>/dev/null | grep -q .; then
    echo "Removing leftover workflow-controller-configmap data.config"
    kubectl -n "${KFP_NS}" patch configmap workflow-controller-configmap --type=json \
      -p='[{"op":"remove","path":"/data/config"}]' >/dev/null || true
  fi
}

kfp_diagnostics() {
  echo "ERROR: Kubeflow Pipelines did not become Ready." >&2
  kubectl -n "${KFP_NS}" get deploy,pod,pvc,event -o wide || true
  kubectl -n "${KFP_NS}" describe deploy/workflow-controller || true
  kubectl -n "${KFP_NS}" logs deploy/workflow-controller --tail=120 || true
  kubectl get nodes -o wide || true
  kubectl describe nodes | awk '/Name:|Taints:|Allocated resources:/,/Events:/' || true
}

echo "==> Kubeflow Pipelines ${PIPELINE_VERSION} (namespace ${KFP_NS})"
kubectl create namespace "${KFP_NS}" --dry-run=client -o yaml | kubectl apply -f -
kubectl label namespace "${KFP_NS}" istio-injection=disabled --overwrite

CLUSTER_SCOPED="github.com/kubeflow/pipelines/manifests/kustomize/cluster-scoped-resources?ref=${PIPELINE_VERSION}"
KFP_ENV="github.com/kubeflow/pipelines/manifests/kustomize/env/platform-agnostic?ref=${PIPELINE_VERSION}"

retry_cmd 8 20 kubectl apply --server-side --force-conflicts -k "${CLUSTER_SCOPED}"
kubectl wait --for condition=established --timeout=120s crd/applications.app.k8s.io

echo "Rendering KFP manifests and pinning them to the ML worker..."
python3 -m pip install --quiet pyyaml
TMP_YAML="$(mktemp)"
render_kfp() {
  kubectl kustomize "${KFP_ENV}" >"${TMP_YAML}"
}
retry_cmd 8 20 render_kfp
apply_pinned_kfp() {
  set -o pipefail
  python3 "${PYTHON_INJECT}" <"${TMP_YAML}" | kubectl apply --server-side --force-conflicts -f -
}
retry_cmd 8 20 apply_pinned_kfp
rm -f "${TMP_YAML}"
clear_stale_argo_config_key

# Safety net if a controller was created without the injector (Jobs, later RS).
pin_patch='{"spec":{"template":{"spec":{"nodeSelector":{"orate.ai/workload":"ml"},"tolerations":[{"key":"orate.ai/workload","operator":"Equal","value":"ml","effect":"NoSchedule"}]}}}}'
while read -r resource; do
  [[ -z "${resource}" ]] && continue
  kubectl -n "${KFP_NS}" patch "${resource}" --type merge -p "${pin_patch}" >/dev/null || true
done < <(kubectl -n "${KFP_NS}" get deploy,sts,daemonset -o name 2>/dev/null || true)

echo "Waiting for Kubeflow Pipelines deployments..."
if ! kubectl -n "${KFP_NS}" get deploy >/dev/null 2>&1; then
  echo "ERROR: no Deployments in ${KFP_NS}" >&2
  kubectl -n "${KFP_NS}" get all,pvc -o wide || true
  exit 1
fi

while read -r deploy; do
  [[ -z "${deploy}" ]] && continue
  if ! kubectl -n "${KFP_NS}" rollout status "${deploy}" --timeout=10m; then
    kfp_diagnostics
    exit 1
  fi
done < <(kubectl -n "${KFP_NS}" get deploy -o name)

echo "Kubeflow Pipelines is installed on the ML worker"
kubectl -n "${KFP_NS}" get deploy,sts,pod,pvc,svc -o wide
