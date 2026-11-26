#!/usr/bin/env bash
# Cluster add-ons for the self-managed DigitalOcean cluster. Run once after
# ansible/site.yml, and again to upgrade (every step is idempotent):
#   - DigitalOcean CSI driver: PersistentVolumes on DigitalOcean Volumes
#     (StorageClasses do-block-storage and do-block-storage-retain)
#   - metrics-server: kubectl top, HorizontalPodAutoscaler
#   - Traefik: ingress controller on NodePorts 30080/30443
#   - cert-manager + Let's Encrypt ClusterIssuers
#
# Env: KUBECONFIG          admin kubeconfig (ansible/artifacts/admin.conf)
#      DIGITALOCEAN_TOKEN  API token with read/write access to volumes and droplets (stored in kube-system/digitalocean)
#      ACME_EMAIL          contact address for Let's Encrypt
#      Optional version pins: DO_CSI_VERSION, TRAEFIK_CHART_VERSION,
#      CERT_MANAGER_VERSION, METRICS_SERVER_CHART_VERSION
set -euo pipefail

: "${KUBECONFIG:?set KUBECONFIG to the cluster admin kubeconfig}"
: "${DIGITALOCEAN_TOKEN:?set DIGITALOCEAN_TOKEN (used by the CSI driver)}"
: "${ACME_EMAIL:?set ACME_EMAIL (contact address for the Lets Encrypt account)}"

DIR="$(cd "$(dirname "$0")" && pwd)"
DO_CSI_VERSION="${DO_CSI_VERSION:-v4.21.0}"
TRAEFIK_CHART_VERSION="${TRAEFIK_CHART_VERSION:-42.2.0}"
CERT_MANAGER_VERSION="${CERT_MANAGER_VERSION:-v1.21.1}"
METRICS_SERVER_CHART_VERSION="${METRICS_SERVER_CHART_VERSION:-}"

for tool in kubectl helm envsubst; do
  command -v "$tool" >/dev/null || { echo "Missing tool: $tool"; exit 1; }
done

echo "==> DigitalOcean CSI driver ${DO_CSI_VERSION}"
kubectl -n kube-system create secret generic digitalocean \
  --from-literal=access-token="$DIGITALOCEAN_TOKEN" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
csi_base="https://raw.githubusercontent.com/digitalocean/csi-digitalocean/master/deploy/kubernetes/releases/csi-digitalocean-${DO_CSI_VERSION}"
kubectl apply --server-side --force-conflicts -f "${csi_base}/crds.yaml"
kubectl wait --for condition=established --timeout=120s crd/volumesnapshotclasses.snapshot.storage.k8s.io
kubectl apply --server-side --force-conflicts -f "${csi_base}/driver.yaml"
kubectl apply --server-side --force-conflicts -f "${csi_base}/snapshot-controller.yaml"
kubectl -n kube-system rollout status statefulset/csi-do-controller --timeout=5m
kubectl -n kube-system rollout status daemonset/csi-do-node --timeout=5m

helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/ >/dev/null 2>&1 || true
helm repo add traefik https://traefik.github.io/charts >/dev/null 2>&1 || true
helm repo add jetstack https://charts.jetstack.io >/dev/null 2>&1 || true
helm repo update metrics-server traefik jetstack >/dev/null

echo "==> metrics-server"
# Kubelets use self-signed serving certificates (kubeadm default)
helm upgrade --install metrics-server metrics-server/metrics-server \
  --namespace kube-system \
  ${METRICS_SERVER_CHART_VERSION:+--version "$METRICS_SERVER_CHART_VERSION"} \
  --set 'args={--kubelet-insecure-tls,--kubelet-preferred-address-types=InternalIP}' \
  --wait --timeout 5m

echo "==> Traefik ${TRAEFIK_CHART_VERSION}"
kubectl create namespace traefik --dry-run=client -o yaml | kubectl apply -f - >/dev/null
helm upgrade --install traefik traefik/traefik \
  --namespace traefik \
  --version "$TRAEFIK_CHART_VERSION" \
  -f "$DIR/traefik-values.yaml" \
  --wait --timeout 10m

echo "==> cert-manager ${CERT_MANAGER_VERSION}"
helm upgrade --install cert-manager jetstack/cert-manager \
  --namespace cert-manager --create-namespace \
  --version "$CERT_MANAGER_VERSION" \
  --set crds.enabled=true \
  --wait --timeout 10m
ACME_EMAIL="$ACME_EMAIL" envsubst '${ACME_EMAIL}' < "$DIR/cluster-issuers.yaml" | kubectl apply -f -

echo
kubectl get storageclass
kubectl get ingressclass
kubectl get clusterissuer
echo "Add-ons installed."
