#!/usr/bin/env bash
# Label/taint the ML worker so Kubeflow stays off the platform node.
# Flannel must tolerate the taint or pods on worker-2 have no CNI.
set -euo pipefail

AWS_REGION="${AWS_REGION:-ap-south-1}"
WAIT_SECONDS="${ML_WORKER_WAIT_SECONDS:-600}"

private_ips_for_role() {
  aws ec2 describe-instances \
    --region "${AWS_REGION}" \
    --filters \
      "Name=instance-state-name,Values=running" \
      "Name=tag:Role,Values=$1" \
    --query 'Reservations[].Instances[].PrivateIpAddress' \
    --output text 2>/dev/null | tr '\t' '\n' | sed '/^$/d; /^None$/d'
}

ml_private_ips() {
  private_ips_for_role ml-worker
}

node_name_for_ip() {
  local ip="$1"
  kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{range .status.addresses[?(@.type=="InternalIP")]}{.address}{"\n"}{end}{end}' \
    | awk -F '\t' -v ip="${ip}" '$2 == ip { print $1; exit }'
}

echo "==> Waiting for an ML worker node (EC2 Role=ml-worker)..."
DEADLINE=$((SECONDS + WAIT_SECONDS))
ML_NODE=""
while (( SECONDS < DEADLINE )); do
  ips="$(ml_private_ips || true)"
  for ip in ${ips}; do
    name="$(node_name_for_ip "${ip}" || true)"
    if [[ -n "${name}" ]]; then
      ML_NODE="${name}"
      break
    fi
  done
  if [[ -n "${ML_NODE}" ]]; then
    break
  fi
  echo "$(date -u +%H:%M:%S) ML worker EC2 not in the cluster yet..."
  kubectl get nodes -o wide || true
  sleep 10
done

if [[ -z "${ML_NODE}" ]]; then
  echo "::error::No Kubernetes node matches a running EC2 with Role=ml-worker." >&2
  echo "Apply devops-infra with worker_count=2, then re-run Deploy Platform." >&2
  aws ec2 describe-instances --region "${AWS_REGION}" \
    --filters "Name=instance-state-name,Values=running" "Name=tag:Role,Values=ml-worker" \
    --query 'Reservations[].Instances[].[InstanceId,PrivateIpAddress,Tags]' \
    --output table || true
  kubectl get nodes -o wide || true
  exit 1
fi

echo "ML worker node: ${ML_NODE}"
kubectl label node "${ML_NODE}" orate.ai/workload=ml --overwrite
kubectl taint node "${ML_NODE}" orate.ai/workload=ml:NoSchedule --overwrite

# GPU workers (EC2 Role=gpu-worker, optional) register with this label/taint
# from kubelet flags; re-assert it so they never join the platform pool.
GPU_NODES=()
for ip in $(private_ips_for_role gpu-worker || true); do
  name="$(node_name_for_ip "${ip}" || true)"
  [[ -z "${name}" ]] && continue
  GPU_NODES+=("${name}")
  echo "GPU worker node: ${name}"
  kubectl label node "${name}" orate.ai/workload=gpu --overwrite
  kubectl taint node "${name}" orate.ai/workload=gpu:NoSchedule --overwrite
done

is_gpu_node() {
  local n
  for n in ${GPU_NODES[@]+"${GPU_NODES[@]}"}; do
    [[ "${n}" == "$1" ]] && return 0
  done
  return 1
}

# Remaining Ready workers are the platform pool.
while read -r node; do
  [[ -z "${node}" || "${node}" == "${ML_NODE}" ]] && continue
  is_gpu_node "${node}" && continue
  [[ "$(kubectl get node "${node}" -o jsonpath='{.metadata.labels.orate\.ai/workload}')" == "gpu" ]] && continue
  kubectl label node "${node}" orate.ai/workload=platform --overwrite
done < <(kubectl get nodes --no-headers | awk '$2 == "Ready" && $3 !~ /control-plane/ { print $1 }')

if kubectl -n kube-flannel get ds kube-flannel-ds >/dev/null 2>&1; then
  for workload in ml gpu; do
    if kubectl -n kube-flannel get ds kube-flannel-ds -o jsonpath='{.spec.template.spec.tolerations}' | grep -q "\"value\":\"${workload}\""; then
      echo "Flannel already tolerates orate.ai/workload=${workload}"
    else
      echo "Patching kube-flannel-ds to tolerate orate.ai/workload=${workload}"
      kubectl -n kube-flannel patch ds kube-flannel-ds --type=json \
        -p="[{\"op\":\"add\",\"path\":\"/spec/template/spec/tolerations/-\",\"value\":{\"key\":\"orate.ai/workload\",\"operator\":\"Equal\",\"value\":\"${workload}\",\"effect\":\"NoSchedule\"}}]"
    fi
  done
  kubectl -n kube-flannel rollout status ds/kube-flannel-ds --timeout=180s || true
fi

kubectl get nodes -o wide --show-labels
echo "ML worker ${ML_NODE} is labeled and tainted"
