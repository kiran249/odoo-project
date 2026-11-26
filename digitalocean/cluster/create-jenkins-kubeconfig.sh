#!/usr/bin/env bash
# Create a ServiceAccount for Jenkins and write a kubeconfig that uses its
# token. Upload the file to Jenkins as a "Secret file" credential.
#
# The pipeline installs the cluster-wide monitoring stack (CRDs, cluster
# roles), so the account is bound to cluster-admin. Revoke access by deleting
# the token Secret: kubectl -n kube-system delete secret jenkins-deployer-token
#
# Usage: KUBECONFIG=ansible/artifacts/admin.conf \
#          cluster/create-jenkins-kubeconfig.sh <api-lb-ip> [output-file]
set -euo pipefail

API_IP="${1:?usage: $0 <api-load-balancer-ip> [output-file]}"
OUT="${2:-jenkins-kubeconfig.yaml}"
NS=kube-system
SA=jenkins-deployer

kubectl -n "$NS" create serviceaccount "$SA" --dry-run=client -o yaml | kubectl apply -f -
kubectl create clusterrolebinding "$SA" --clusterrole=cluster-admin --serviceaccount="$NS:$SA" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f - <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: ${SA}-token
  namespace: ${NS}
  annotations:
    kubernetes.io/service-account.name: ${SA}
type: kubernetes.io/service-account-token
YAML

for _ in $(seq 1 30); do
  token="$(kubectl -n "$NS" get secret "${SA}-token" -o jsonpath='{.data.token}' 2>/dev/null | base64 -d)"
  [ -n "$token" ] && break
  sleep 2
done
[ -n "${token:-}" ] || { echo "Token was not issued"; exit 1; }
ca="$(kubectl -n "$NS" get secret "${SA}-token" -o jsonpath='{.data.ca\.crt}')"

umask 077
cat > "$OUT" <<YAML
apiVersion: v1
kind: Config
clusters:
  - name: odoo-k8s
    cluster:
      server: https://${API_IP}:6443
      certificate-authority-data: ${ca}
users:
  - name: ${SA}
    user:
      token: ${token}
contexts:
  - name: jenkins@odoo-k8s
    context:
      cluster: odoo-k8s
      user: ${SA}
current-context: jenkins@odoo-k8s
YAML
echo "Wrote $OUT"
KUBECONFIG="$OUT" kubectl get nodes
