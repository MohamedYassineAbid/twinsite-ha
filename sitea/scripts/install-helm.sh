#!/usr/bin/env bash
# Installs the Helm binary on this site's control plane, and reschedules the Traefik pod
# onto the worker. Needed because the VMs cannot download Helm from the internet reliably.
#
# Run from the site folder (sitea/ or siteb/) on the host PC:
#   ./scripts/install-helm.sh
set -euo pipefail

cd "$(dirname "$0")/.."

SITE=$(awk '/^site_name:/ {print $2}' ansible/group_vars/all/main.yml)
CP="${SITE}-k3s-cp"
HELM_VERSION="v3.16.4"
WORK="$(mktemp -d)"
SSH_CONF="$(mktemp)"

echo "== downloading Helm ${HELM_VERSION} on the host"
curl -fsSL --retry 5 --retry-delay 10 -o "$WORK/helm.tgz" \
  "https://get.helm.sh/helm-${HELM_VERSION}-linux-amd64.tar.gz"
tar -xzf "$WORK/helm.tgz" -C "$WORK"

echo "== copying to $CP"
vagrant ssh-config "$CP" > "$SSH_CONF"
scp -F "$SSH_CONF" "$WORK/linux-amd64/helm" "$CP:/tmp/helm"

echo "== installing on $CP and rescheduling Traefik onto the worker"
vagrant ssh "$CP" -c "sudo install -m 0755 /tmp/helm /usr/local/bin/helm && helm version --short && sudo k3s kubectl -n kube-system delete pod -l app.kubernetes.io/name=traefik --wait=false"

rm -rf "$WORK" "$SSH_CONF"
echo "== done. Check: vagrant ssh $CP -c \"sudo k3s kubectl get pods -A\""
