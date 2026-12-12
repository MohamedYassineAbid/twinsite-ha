#!/usr/bin/env bash
# Site B only, when site A is down:  ./failover/promote.sh   (from siteb/)
# Makes site B's database writable and keeps clients on site B.
set -euo pipefail
cd "$(dirname "$0")/.."
. failover/lib.sh
load_env
[ "$SITE" = b ] || { echo "promote.sh runs on site B only" >&2; exit 1; }

if curl -s -m 5 "http://$SITEA_WAN" | grep -q "Add a Student"; then
  echo "WARNING: site A still answers. Promoting now gives two writable databases."
fi
echo "Replica status (writes not yet received from A are lost):"
vagrant ssh siteb-mysql -c "sudo mysql -e 'SHOW REPLICA STATUS\G' | grep -E 'Running|Behind|Gtid_Set|Error:'" || true
read -rp "Type PROMOTE to continue: " answer
[ "$answer" = PROMOTE ] || { echo "Aborted"; exit 1; }

vagrant ssh siteb-mysql -c "sudo mysql -e 'STOP REPLICA; RESET REPLICA ALL; SET GLOBAL super_read_only=OFF; SET GLOBAL read_only=OFF;'"
# zz-lan.cnf still says read_only for a replica: persist so a reboot does not undo the promotion.
vagrant ssh siteb-mysql -c "sudo mysql -e 'SET PERSIST read_only=OFF;'"
./failover/site-mode.sh b
echo
echo "Site B is primary. BEFORE site A's VMs start again, run on site A's PC:"
echo "    ./failover/site-mode.sh b"
echo "Then follow 'Failback' in failover/README.md."
