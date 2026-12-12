#!/usr/bin/env bash
# Prepares the monitoring stack (Prometheus, Grafana) for a site whose VMs cannot reach
# the chart repository or the image registries reliably.
#   1. downloads the kube-prometheus-stack chart on the host PC
#   2. pulls its images on the host PC and loads them into the control plane and worker
#   3. copies the chart file to the control plane, where the playbook installs it
#
# Run from the site folder on the host PC:  ./scripts/load-monitoring.sh
# Safe to run again. Needs: docker, helm, vagrant, scp, curl.
set -euo pipefail

cd "$(dirname "$0")/.."

SITE=$(awk '/^site_name:/ {print $2}' ansible/group_vars/all/main.yml)
CP="${SITE}-k3s-cp"
WORKER="${SITE}-k3s-worker"
CHART_VERSION="94.6.0"
CHART="kube-prometheus-stack-${CHART_VERSION}.tgz"
CHART_DIR="$(mktemp -d)"
SSH_CONF="$(mktemp)"

# Every image the chart uses (from helm template); bats/bats is only for helm test.
IMAGES=(
  "docker.io/grafana/grafana:13.4.0-distroless"
  "ghcr.io/jkroepke/kube-webhook-certgen:1.11.2"
  "quay.io/kiwigrid/k8s-sidecar:2.14.3"
  "quay.io/prometheus/node-exporter:v1.13.1-distroless"
  "quay.io/prometheus-operator/prometheus-operator:v0.95.2"
  "quay.io/prometheus-operator/prometheus-config-reloader:v0.95.2"
  "quay.io/prometheus/prometheus:v3.16.0-distroless"
  "quay.io/thanos/thanos:v0.42.5"
  "registry.k8s.io/kube-state-metrics/kube-state-metrics:v2.20.0"
)

pull_with_retry() {
  local img="$1" n
  for n in 1 2 3 4 5; do
    if docker pull --platform linux/amd64 "$img"; then return 0; fi
    echo "pull of $img failed (attempt $n/5), retrying in 15 s..." >&2
    sleep 15
  done
  echo "giving up on $img: check your internet connection" >&2
  return 1
}

echo "== 1. chart ${CHART_VERSION} on the host"
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update >/dev/null
helm pull prometheus-community/kube-prometheus-stack --version "$CHART_VERSION" --destination "$CHART_DIR"

echo "== 2. images"
for img in "${IMAGES[@]}"; do
  if docker image inspect "$img" >/dev/null 2>&1; then
    echo "have $img"
  else
    echo "pulling $img"
    pull_with_retry "$img"
  fi
done

TAR="$CHART_DIR/monitoring-images.tar"
docker save --platform linux/amd64 -o "$TAR" "${IMAGES[@]}"

for node in "$CP" "$WORKER"; do
  echo "== loading images into $node"
  vagrant ssh-config "$node" > "$SSH_CONF"
  scp -F "$SSH_CONF" "$TAR" "$node:/tmp/monitoring-images.tar"
  vagrant ssh "$node" -c "sudo k3s ctr images import /tmp/monitoring-images.tar >/dev/null && sudo rm -f /tmp/monitoring-images.tar && echo imported"
done

echo "== 3. chart file to $CP"
vagrant ssh-config "$CP" > "$SSH_CONF"
scp -F "$SSH_CONF" "$CHART_DIR/$CHART" "$CP:/tmp/$CHART"
vagrant ssh "$CP" -c "sudo mkdir -p /root/charts && sudo install -m 0644 /tmp/$CHART /root/charts/$CHART && sudo rm -f /tmp/$CHART && echo chart-in-place"

rm -rf "$CHART_DIR" "$SSH_CONF"
echo "== done. Next: ansible-playbook ansible/site.yml --tags monitoring"
