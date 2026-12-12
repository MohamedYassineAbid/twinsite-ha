#!/usr/bin/env bash
# Run once on each PC (the host, not a VM):  ./failover/setup.sh
# Builds the image and starts HAProxy + Keepalived in one container on the PC's network.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
load_env
ip -4 addr show "$IFACE" | grep -qw "$SELF_IP" || { echo "$IFACE does not have $SELF_IP" >&2; exit 1; }
case $(docker info --format '{{.OperatingSystem}}') in
  *"Docker Desktop"*) echo "Docker Desktop cannot hold the shared address: use Docker Engine" >&2; exit 1 ;;
esac

docker build -t "$IMAGE" "$FAILOVER_DIR"
docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
"$FAILOVER_DIR/site-mode.sh" auto
(umask 077; render_keepalived > "$FAILOVER_DIR/run/keepalived.conf")
docker run -d --name "$CONTAINER" --init --restart unless-stopped --network host \
  --cap-add NET_ADMIN --cap-add NET_RAW --cap-add NET_BROADCAST \
  -v "$FAILOVER_DIR/run:/cfg:ro" "$IMAGE"
echo "Done. Clients use http://$VIP    (logs: docker logs $CONTAINER)"
