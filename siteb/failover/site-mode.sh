#!/usr/bin/env bash
# Choose which site this PC's proxy sends clients to:  ./failover/site-mode.sh auto|a|b
set -euo pipefail
. "$(dirname "$0")/lib.sh"
load_env
mode=${1:-}
case $mode in auto|a|b) ;; *) echo "Usage: $0 auto|a|b" >&2; exit 1 ;; esac
mkdir -p "$FAILOVER_DIR/run"
render_haproxy "$mode" > "$FAILOVER_DIR/run/haproxy.cfg.new"
docker run --rm -v "$FAILOVER_DIR/run:/cfg:ro" "$IMAGE" haproxy -c -q -f /cfg/haproxy.cfg.new
mv "$FAILOVER_DIR/run/haproxy.cfg.new" "$FAILOVER_DIR/run/haproxy.cfg"
if [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" = true ]; then
  docker exec "$CONTAINER" sh -c 'kill -USR2 "$(cat /run/haproxy.pid)"'
fi
echo "Proxy mode: $mode"
