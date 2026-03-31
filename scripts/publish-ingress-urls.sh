#!/usr/bin/env bash
# Point ingress Host rules at <ip>.nip.io so browsers work without /etc/hosts.
set -euo pipefail

AWS_REGION="${AWS_REGION:-ap-south-1}"
WORKER_NAME_TAG="${WORKER_NAME_TAG:-orator-dev-k8s-worker-1}"
HTTP_PORT="${INGRESS_HTTP_PORT:-30080}"

PUBLIC_IP="${INGRESS_PUBLIC_IP:-}"
if [[ -z "${PUBLIC_IP}" ]]; then
  PUBLIC_IP="$(aws ec2 describe-instances \
    --region "${AWS_REGION}" \
    --filters \
      "Name=tag:Name,Values=${WORKER_NAME_TAG}" \
      "Name=instance-state-name,Values=running" \
    --query 'Reservations[0].Instances[0].PublicIpAddress' \
    --output text)"
fi

if [[ -z "${PUBLIC_IP}" || "${PUBLIC_IP}" == "None" ]]; then
  echo "::error::Could not resolve worker public IP for nip.io hosts." >&2
  exit 1
fi

DOMAIN="${PUBLIC_IP}.nip.io"

apply_host_ingress() {
  local ns="$1"
  local name="$2"
  local svc="$3"
  local port="$4"
  local host="$5"
  local extra_anno="${6:-}"

  cat <<EOF | kubectl apply -f -
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: ${name}
  namespace: ${ns}
  annotations:
    nginx.ingress.kubernetes.io/proxy-body-size: "100m"
    ${extra_anno}
spec:
  ingressClassName: nginx
  rules:
    - host: ${host}
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: ${svc}
                port:
                  number: ${port}
    - http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: ${svc}
                port:
                  number: ${port}
EOF
}

# Default (no Host) rule on MLflow so http://IP:30080/ works in a browser.
apply_host_ingress mlflow mlflow mlflow 5000 "mlflow.${DOMAIN}"

cat <<EOF | kubectl apply -f -
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: feast
  namespace: feast
spec:
  ingressClassName: nginx
  rules:
    - host: feast.${DOMAIN}
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: feast
                port:
                  number: 6566
EOF

if kubectl -n airflow get svc airflow-api-server >/dev/null 2>&1; then
  cat <<EOF | kubectl apply -f -
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: airflow
  namespace: airflow
spec:
  ingressClassName: nginx
  rules:
    - host: airflow.${DOMAIN}
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: airflow-api-server
                port:
                  number: 8080
EOF
fi

if kubectl -n observability get ingress kube-prometheus-stack-grafana >/dev/null 2>&1; then
  cat <<EOF | kubectl apply -f -
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: kube-prometheus-stack-grafana
  namespace: observability
spec:
  ingressClassName: nginx
  rules:
    - host: grafana.${DOMAIN}
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: kube-prometheus-stack-grafana
                port:
                  number: 80
EOF
fi

if kubectl -n argocd get svc argocd-server >/dev/null 2>&1; then
  cat <<EOF | kubectl apply -f -
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: argocd-server
  namespace: argocd
  annotations:
    nginx.ingress.kubernetes.io/backend-protocol: HTTP
spec:
  ingressClassName: nginx
  rules:
    - host: argocd.${DOMAIN}
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: argocd-server
                port:
                  number: 80
EOF
fi

if kubectl -n kubeflow get svc ml-pipeline-ui >/dev/null 2>&1; then
  cat <<EOF | kubectl apply -f -
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: kubeflow-pipelines
  namespace: kubeflow
  annotations:
    nginx.ingress.kubernetes.io/proxy-body-size: "100m"
spec:
  ingressClassName: nginx
  rules:
    - host: kubeflow.${DOMAIN}
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: ml-pipeline-ui
                port:
                  number: 80
EOF
fi

if kubectl -n argo-rollouts get svc argo-rollouts-dashboard >/dev/null 2>&1; then
  cat <<EOF | kubectl apply -f -
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: argo-rollouts-dashboard
  namespace: argo-rollouts
spec:
  ingressClassName: nginx
  rules:
    - host: rollouts.${DOMAIN}
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: argo-rollouts-dashboard
                port:
                  number: 3100
EOF
fi

echo
echo "Internet URLs (no hosts file needed):"
echo "  MLflow   http://mlflow.${DOMAIN}:${HTTP_PORT}/"
echo "  Feast    http://feast.${DOMAIN}:${HTTP_PORT}/"
echo "  Airflow  http://airflow.${DOMAIN}:${HTTP_PORT}/"
echo "  Grafana  http://grafana.${DOMAIN}:${HTTP_PORT}/"
echo "  Argo CD  http://argocd.${DOMAIN}:${HTTP_PORT}/"
echo "  Rollouts http://rollouts.${DOMAIN}:${HTTP_PORT}/"
echo "  Kubeflow http://kubeflow.${DOMAIN}:${HTTP_PORT}/"
echo "  MLflow   http://${PUBLIC_IP}:${HTTP_PORT}/"

MODEL_PORT="${INGRESS_MODEL_PORT:-30081}"
export DOMAIN MODEL_PORT
if kubectl get crd ingresses.networking.k8s.io >/dev/null 2>&1; then
  python3 - <<'PY'
import json, os, subprocess, sys

domain = os.environ["DOMAIN"]
model_port = os.environ["MODEL_PORT"]

def kubectl_json(*args):
    p = subprocess.run(["kubectl", *args, "-o", "json"], capture_output=True, text=True)
    if p.returncode != 0:
        return None
    return json.loads(p.stdout)

data = kubectl_json("get", "ingress", "-A", "-l", "app.kubernetes.io/part-of=orate")
if not data or not data.get("items"):
    sys.exit(0)

seen_api = False
for item in data["items"]:
    ns = item["metadata"]["namespace"]
    name = item["metadata"]["name"]
    rules = item.get("spec", {}).get("rules") or []
    changed = False
    for rule in rules:
        host = rule.get("host") or ""
        if host == "api.local":
            rule["host"] = f"api.{domain}"
            changed = True
            seen_api = True
        elif host.endswith(".local"):
            prefix = host[: -len(".local")]
            rule["host"] = f"{prefix}.{domain}"
            changed = True
    if not changed:
        continue
    patch = json.dumps({"spec": {"rules": rules}})
    subprocess.run(
        ["kubectl", "-n", ns, "patch", "ingress", name, "--type", "merge", "-p", patch],
        check=True,
        capture_output=True,
        text=True,
    )
    for rule in rules:
        host = rule.get("host") or ""
        for path in (rule.get("http") or {}).get("paths") or []:
            pth = path.get("path") or "/"
            if pth != "/":
                print(f"  {name}  http://{host}:{model_port}{pth}/")
            else:
                print(f"  {name}  http://{host}:{model_port}/")
if seen_api:
    print(f"  api      http://api.{domain}:{model_port}/models/<app>/")
PY
fi
