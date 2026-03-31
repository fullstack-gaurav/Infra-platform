#!/usr/bin/env bash
# Configure kubelet on existing kubeadm nodes to pull private ECR images
# using the instance IAM role. User-data installs the same provider on new nodes.
set -euo pipefail

AWS_REGION="${AWS_REGION:-ap-south-1}"
NAME_PREFIX="${CLUSTER_NAME_PREFIX:-orator-dev-k8s}"

need() { command -v "$1" >/dev/null 2>&1 || { echo "Missing required binary: $1" >&2; exit 1; }; }
need aws
need python3

INSTANCE_IDS="$(aws ec2 describe-instances \
  --region "${AWS_REGION}" \
  --filters \
    "Name=tag:Name,Values=${NAME_PREFIX}-control-plane,${NAME_PREFIX}-worker-*" \
    "Name=instance-state-name,Values=running" \
  --query 'Reservations[].Instances[].InstanceId' \
  --output text)"

if [[ -z "${INSTANCE_IDS}" || "${INSTANCE_IDS}" == "None" ]]; then
  echo "::error::No running kubeadm instances matching ${NAME_PREFIX}-*" >&2
  exit 1
fi

# shellcheck disable=SC2206
IDS=(${INSTANCE_IDS})
echo "Configuring ECR kubelet credential provider on: ${IDS[*]}"

ECR_SCRIPT="$(cat <<'EOF'
set -eu
echo "==> configure-ecr-pull $(date -u)"
mkdir -p /opt/kubernetes/bin /etc/kubernetes /etc/systemd/system/kubelet.service.d
curl -fsSL -o /opt/kubernetes/bin/ecr-credential-provider \
  https://artifacts.k8s.io/binaries/cloud-provider-aws/v1.31.0/linux/amd64/ecr-credential-provider-linux-amd64
chmod +x /opt/kubernetes/bin/ecr-credential-provider
cat >/etc/kubernetes/credential-provider-config.yaml <<'YAML'
apiVersion: kubelet.config.k8s.io/v1
kind: CredentialProviderConfig
providers:
  - name: ecr-credential-provider
    matchImages:
      - "*.dkr.ecr.*.amazonaws.com"
      - "*.dkr.ecr.*.amazonaws.com.cn"
      - "*.dkr.ecr-fips.*.amazonaws.com"
    defaultCacheDuration: "12h"
    apiVersion: credentialprovider.kubelet.k8s.io/v1
YAML
cat >/etc/systemd/system/kubelet.service.d/20-ecr.conf <<'UNIT'
[Service]
Environment="KUBELET_EXTRA_ARGS=--image-credential-provider-bin-dir=/opt/kubernetes/bin --image-credential-provider-config=/etc/kubernetes/credential-provider-config.yaml"
UNIT
# kubeadm /etc/default/kubelet sets empty KUBELET_EXTRA_ARGS and overrides the drop-in.
cat >/etc/default/kubelet <<'UNIT'
KUBELET_EXTRA_ARGS=--image-credential-provider-bin-dir=/opt/kubernetes/bin --image-credential-provider-config=/etc/kubernetes/credential-provider-config.yaml
UNIT
systemctl daemon-reload
systemctl restart kubelet
systemctl is-active kubelet
echo "==> configure-ecr-pull complete"
EOF
)"

COMMAND_ID="$(aws ssm send-command \
  --region "${AWS_REGION}" \
  --instance-ids "${IDS[@]}" \
  --document-name AWS-RunShellScript \
  --comment "Configure kubelet ECR credential provider" \
  --parameters "$(python3 -c 'import json,sys; print(json.dumps({"commands":[sys.argv[1]]}))' "${ECR_SCRIPT}")" \
  --query 'Command.CommandId' \
  --output text)"

echo "SSM command ${COMMAND_ID}"
FAILED=0
for instance_id in "${IDS[@]}"; do
  STATUS="Pending"
  for _ in $(seq 1 60); do
    STATUS="$(aws ssm get-command-invocation \
      --region "${AWS_REGION}" \
      --command-id "${COMMAND_ID}" \
      --instance-id "${instance_id}" \
      --query 'Status' \
      --output text 2>/dev/null || echo "Pending")"
    if [[ "${STATUS}" == "Success" || "${STATUS}" == "Failed" || "${STATUS}" == "Cancelled" || "${STATUS}" == "TimedOut" ]]; then
      break
    fi
    sleep 5
  done
  echo "${instance_id}: ${STATUS}"
  if [[ "${STATUS}" != "Success" ]]; then
    FAILED=1
    aws ssm get-command-invocation \
      --region "${AWS_REGION}" \
      --command-id "${COMMAND_ID}" \
      --instance-id "${instance_id}" \
      --query 'StandardErrorContent' \
      --output text 2>/dev/null || true
  fi
done

if [[ "${FAILED}" -ne 0 ]]; then
  echo "::error::Failed to configure ECR pull on one or more nodes." >&2
  exit 1
fi

if command -v kubectl >/dev/null 2>&1; then
  kubectl delete pods -n model-dummy --field-selector=status.phase=Pending --ignore-not-found 2>/dev/null || true
fi

echo "ECR kubelet credential provider installed."
