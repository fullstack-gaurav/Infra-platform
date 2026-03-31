#!/usr/bin/env bash
# If worker EC2s are up but not in the cluster, retry kubeadm join via SSM.
# The worker instance profile reads the join command from SSM Parameter Store.
set -euo pipefail

AWS_REGION="${AWS_REGION:-ap-south-1}"
EXPECTED_WORKER_COUNT="${EXPECTED_WORKER_COUNT:-2}"
JOIN_PARAM="${JOIN_PARAMETER_NAME:-/orator/dev/k8s/join-command}"
WAIT_SECONDS="${WORKER_JOIN_WAIT_SECONDS:-600}"

ready_worker_count() {
  kubectl get nodes --no-headers 2>/dev/null \
    | awk '$2 == "Ready" && $3 !~ /control-plane/ { c++ } END { print c+0 }'
}

if [[ "$(ready_worker_count)" -ge "${EXPECTED_WORKER_COUNT}" ]]; then
  echo "Already have ${EXPECTED_WORKER_COUNT}+ Ready worker node(s)"
  kubectl get nodes -o wide
  exit 0
fi

echo "Ready workers: $(ready_worker_count)/${EXPECTED_WORKER_COUNT}. Looking up worker EC2s..."
# shellcheck disable=SC2207
WORKER_IDS=($(aws ec2 describe-instances \
  --region "${AWS_REGION}" \
  --filters \
    "Name=instance-state-name,Values=running" \
    "Name=tag:Role,Values=worker,ml-worker" \
  --query 'Reservations[].Instances[].InstanceId' \
  --output text | tr '\t' ' '))

if [[ "${#WORKER_IDS[@]}" -eq 0 || -z "${WORKER_IDS[0]:-}" ]]; then
  echo "::error::No running worker instances with Role=worker or Role=ml-worker" >&2
  kubectl get nodes -o wide || true
  exit 1
fi

echo "Worker EC2s: ${WORKER_IDS[*]}"

JOIN_SCRIPT="$(cat <<EOF
set -eu
exec >>/var/log/kubeadm-worker.log 2>&1
echo "==> ensure-worker-joined \$(date -u)"

# Wait for worker user-data to finish installing kubeadm/containerd/kubelet.
# Do not assume cloud-init is complete because this command can run concurrently
# with cloud-init user-data.
for _ in \$(seq 1 120); do
  if command -v kubeadm >/dev/null 2>&1 && command -v aws >/dev/null 2>&1; then
    break
  fi
  echo "waiting for kubeadm/aws installation..."
  sleep 5
done

if ! command -v kubeadm >/dev/null 2>&1; then
  echo "kubeadm is not installed after waiting; check cloud-init/user-data" >&2
  exit 1
fi

if systemctl is-active --quiet kubelet && [ -f /etc/orator/k8s-ready ]; then
  echo already joined
  exit 0
fi

JOIN_CMD="\$(aws ssm get-parameter --region ${AWS_REGION} --name ${JOIN_PARAM} --with-decryption --query Parameter.Value --output text)"
if [ -z "\${JOIN_CMD}" ] || [ "\${JOIN_CMD}" = "None" ]; then
  echo "missing join command ${JOIN_PARAM}" >&2
  exit 1
fi

echo "==> joining cluster"
# shellcheck disable=SC2086
\${JOIN_CMD}
mkdir -p /etc/orator
touch /etc/orator/k8s-ready
systemctl is-active kubelet
echo "==> ensure-worker-joined complete"
EOF
)"

join_instance() {
  local worker_id="$1"
  echo "Retrying kubeadm join on ${worker_id} (join param ${JOIN_PARAM})..."
  local command_id
  if ! command_id="$(aws ssm send-command \
    --region "${AWS_REGION}" \
    --instance-ids "${worker_id}" \
    --document-name AWS-RunShellScript \
    --comment "Retry kubeadm join for platform install" \
    --parameters "$(python3 -c 'import json,sys; print(json.dumps({"commands":[sys.argv[1]]}))' "${JOIN_SCRIPT}")" \
    --query 'Command.CommandId' \
    --output text 2>/dev/null)"; then
    echo "WARNING: SSM send-command failed on ${worker_id} (agent may still be starting)" >&2
    return 1
  fi

  local status="Pending"
  for _ in $(seq 1 140); do
    status="$(aws ssm get-command-invocation \
      --region "${AWS_REGION}" \
      --command-id "${command_id}" \
      --instance-id "${worker_id}" \
      --query 'Status' \
      --output text 2>/dev/null || echo "Pending")"
    if [[ "${status}" == "Success" || "${status}" == "Failed" || "${status}" == "Cancelled" || "${status}" == "TimedOut" ]]; then
      break
    fi
    sleep 5
  done

  if [[ "${status}" != "Success" ]]; then
    local err out
    err="$(aws ssm get-command-invocation \
      --region "${AWS_REGION}" \
      --command-id "${command_id}" \
      --instance-id "${worker_id}" \
      --query 'StandardErrorContent' \
      --output text 2>/dev/null || true)"
    out="$(aws ssm get-command-invocation \
      --region "${AWS_REGION}" \
      --command-id "${command_id}" \
      --instance-id "${worker_id}" \
      --query 'StandardOutputContent' \
      --output text 2>/dev/null || true)"
    echo "::error::kubeadm join retry failed on ${worker_id} (ssm=${status})." >&2
    echo "--- SSM stdout (tail) ---" >&2
    echo "${out}" | tail -n 40 >&2
    echo "--- SSM stderr (tail) ---" >&2
    echo "${err}" | tail -n 40 >&2
    echo "Check /var/log/kubeadm-worker.log on the worker." >&2
    return 1
  fi
  echo "Join command succeeded on ${worker_id}"
}

join_failed=0
for worker_id in "${WORKER_IDS[@]}"; do
  joined=0
  for _ in 1 2 3 4 5; do
    if join_instance "${worker_id}"; then
      joined=1
      break
    fi
    echo "Retrying SSM join on ${worker_id} in 20s..."
    sleep 20
  done
  if [[ "${joined}" -ne 1 ]]; then
    join_failed=1
  fi
done
if [[ "${join_failed}" -ne 0 && "$(ready_worker_count)" -lt "${EXPECTED_WORKER_COUNT}" ]]; then
  exit 1
fi

echo "Waiting up to ${WAIT_SECONDS}s for ${EXPECTED_WORKER_COUNT} Ready worker node(s)..."
DEADLINE=$((SECONDS + WAIT_SECONDS))
while (( SECONDS < DEADLINE )); do
  if [[ "$(ready_worker_count)" -ge "${EXPECTED_WORKER_COUNT}" ]]; then
    echo "Workers are Ready ($(ready_worker_count)/${EXPECTED_WORKER_COUNT})"
    kubectl get nodes -o wide
    exit 0
  fi
  echo "$(date -u +%H:%M:%S) workers joined but not Ready yet ($(ready_worker_count)/${EXPECTED_WORKER_COUNT}). Retry in 10s..."
  kubectl get nodes -o wide || true
  sleep 10
done

echo "::error::Did not reach ${EXPECTED_WORKER_COUNT} Ready worker node(s) after join retry." >&2
kubectl get nodes -o wide || true
exit 1
