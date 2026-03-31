#!/usr/bin/env bash
# Fetch kubeconfig from the kubeadm control-plane via AWS SSM.
# Requires: aws cli, PLATFORM_AWS credentials (or default chain).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_PATH="${1:-${ROOT_DIR}/kubeconfig.yaml}"
AWS_REGION="${AWS_REGION:-ap-south-1}"
NAME_TAG="${CONTROL_PLANE_NAME_TAG:-orator-dev-k8s-control-plane}"
# kubeadm user-data can take several minutes after instance launch. Allow enough
# time for the control-plane bootstrap to complete before failing the workflow.
WAIT_SECONDS="${KUBECONFIG_WAIT_SECONDS:-1800}"
POLL_SECONDS="${KUBECONFIG_POLL_SECONDS:-15}"

echo "Looking up control-plane instance (Name=${NAME_TAG}) in ${AWS_REGION}..."
INSTANCE_ID="$(aws ec2 describe-instances \
  --region "${AWS_REGION}" \
  --filters \
    "Name=tag:Name,Values=${NAME_TAG}" \
    "Name=instance-state-name,Values=running" \
  --query 'Reservations[0].Instances[0].InstanceId' \
  --output text)"

if [[ -z "${INSTANCE_ID}" || "${INSTANCE_ID}" == "None" ]]; then
  echo "No running control-plane instance found with Name=${NAME_TAG}" >&2
  exit 1
fi

echo "Found ${INSTANCE_ID}. Waiting up to ${WAIT_SECONDS}s for kubeadm admin.conf..."

DEADLINE=$((SECONDS + WAIT_SECONDS))
KUBECONFIG_CONTENT=""
while (( SECONDS < DEADLINE )); do
  COMMAND_ID="$(aws ssm send-command \
    --region "${AWS_REGION}" \
    --instance-ids "${INSTANCE_ID}" \
    --document-name "AWS-RunShellScript" \
    --comment "Fetch kubeadm admin.conf for platform install" \
    --parameters 'commands=["if [ -f /etc/orator/k8s-ready ] && [ -f /etc/kubernetes/admin.conf ]; then sudo cat /etc/kubernetes/admin.conf; elif [ -f /home/ubuntu/admin.conf ]; then sudo cat /home/ubuntu/admin.conf; else echo NOT_READY; ls -la /etc/kubernetes /etc/orator /home/ubuntu/admin.conf 2>&1 || true; exit 42; fi"]' \
    --query 'Command.CommandId' \
    --output text)"

  STATUS="Pending"
  for _ in $(seq 1 40); do
    STATUS="$(aws ssm get-command-invocation \
      --region "${AWS_REGION}" \
      --command-id "${COMMAND_ID}" \
      --instance-id "${INSTANCE_ID}" \
      --query 'Status' \
      --output text 2>/dev/null || echo "Pending")"
    if [[ "${STATUS}" == "Success" || "${STATUS}" == "Failed" || "${STATUS}" == "Cancelled" || "${STATUS}" == "TimedOut" ]]; then
      break
    fi
    sleep 3
  done

  OUT="$(aws ssm get-command-invocation \
    --region "${AWS_REGION}" \
    --command-id "${COMMAND_ID}" \
    --instance-id "${INSTANCE_ID}" \
    --query 'StandardOutputContent' \
    --output text 2>/dev/null || true)"
  ERR="$(aws ssm get-command-invocation \
    --region "${AWS_REGION}" \
    --command-id "${COMMAND_ID}" \
    --instance-id "${INSTANCE_ID}" \
    --query 'StandardErrorContent' \
    --output text 2>/dev/null || true)"

  if [[ "${STATUS}" == "Success" && "${OUT}" == apiVersion* ]]; then
    KUBECONFIG_CONTENT="${OUT}"
    break
  fi

  echo "$(date -u +%H:%M:%S) kubeconfig not ready yet (ssm=${STATUS}). Retry in ${POLL_SECONDS}s..."
  if [[ -n "${OUT}" && "${OUT}" != apiVersion* ]]; then
    echo "--- ssm stdout (truncated) ---"
    echo "${OUT}" | tail -n 20
  fi
  if [[ -n "${ERR}" ]]; then
    echo "--- ssm stderr (truncated) ---"
    echo "${ERR}" | tail -n 20
  fi
  sleep "${POLL_SECONDS}"
done

if [[ -z "${KUBECONFIG_CONTENT}" || "${KUBECONFIG_CONTENT}" != apiVersion* ]]; then
  echo "::error::Timed out waiting for /etc/kubernetes/admin.conf on ${INSTANCE_ID}." >&2
  echo "Control-plane kubeadm bootstrap may still be running or stuck (check /var/log/kubeadm-control-plane.log)." >&2
  exit 1
fi

PUBLIC_IP="$(aws ec2 describe-instances \
  --region "${AWS_REGION}" \
  --instance-ids "${INSTANCE_ID}" \
  --query 'Reservations[0].Instances[0].PublicIpAddress' \
  --output text)"

printf '%s\n' "${KUBECONFIG_CONTENT}" \
  | sed -E "s#server: https://127.0.0.1:6443#server: https://${PUBLIC_IP}:6443#" \
  | sed -E "s#server: https://[^:]+:6443#server: https://${PUBLIC_IP}:6443#" \
  > "${OUT_PATH}"

chmod 600 "${OUT_PATH}"
echo "Wrote ${OUT_PATH} (API https://${PUBLIC_IP}:6443)"
echo "Try: export KUBECONFIG=${OUT_PATH} && kubectl get nodes"
