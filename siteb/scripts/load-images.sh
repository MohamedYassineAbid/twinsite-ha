#!/usr/bin/env bash
# Loads the container images the k3s cluster needs into this site's worker VM.
# Reason: the VMs' connection to Docker Hub is unreliable (TLS handshake timeouts),
# so pods fail with ImagePullBackOff. This script pulls on the host PC instead, where
# the connection works, and imports the images into the worker's containerd.
#
# Run from the site folder (sitea/ or siteb/) on the host PC:
#   ./scripts/load-images.sh
#
# Needs: docker, vagrant, scp (all on the host PC). Safe to run again.
set -euo pipefail

cd "$(dirname "$0")/.."

SITE=$(awk '/^site_name:/ {print $2}' ansible/group_vars/all/main.yml)
WORKER="${SITE}-k3s-worker"
TAR="$(mktemp -d)/k3s-images.tar"
SSH_CONF="$(mktemp)"

# Images the cluster uses (versions as seen on site A's control plane).
IMAGES=(
  "php:8.3-apache"                                  # the app
  "rancher/klipper-lb:v0.4.9"                       # load balancer pod (svclb) for port 80/443
  "rancher/mirrored-library-traefik:2.11.10"        # ingress controller
  "rancher/mirrored-coredns-coredns:1.12.0"         # cluster DNS
  "rancher/mirrored-metrics-server:v0.7.2"          # metrics
  "rancher/local-path-provisioner:v0.0.30"          # storage
)

pull_with_retry() {
  local img="$1" n
  for n in 1 2 3 4 5; do
    if docker pull "$img"; then return 0; fi
    echo "pull of $img failed (attempt $n/5), retrying in 15 s..." >&2
    sleep 15
  done
  echo "giving up on $img: check your internet connection" >&2
  return 1
}

echo "== site: $SITE, worker: $WORKER"
for img in "${IMAGES[@]}"; do
  if docker image inspect "$img" >/dev/null 2>&1; then
    echo "have $img"
  else
    echo "pulling $img"
    pull_with_retry "$img"
  fi
done

echo "== saving images to $TAR"
docker save --platform linux/amd64 -o "$TAR" "${IMAGES[@]}"

echo "== copying to $WORKER"
vagrant ssh-config "$WORKER" > "$SSH_CONF"
scp -F "$SSH_CONF" "$TAR" "$WORKER:/tmp/k3s-images.tar"

echo "== importing into k3s on $WORKER"
vagrant ssh "$WORKER" -c "sudo k3s ctr images import /tmp/k3s-images.tar >/dev/null && sudo rm -f /tmp/k3s-images.tar && sudo k3s ctr images ls -q | grep -c -E 'php|klipper|traefik|coredns|metrics-server|local-path'"

rm -f "$TAR" "$SSH_CONF"
echo "== done. Now run: ansible-playbook ansible/site.yml --tags k3s,app,monitoring"
