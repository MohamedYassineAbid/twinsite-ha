#!/bin/bash
# HA cluster test through the CRUD app (index.php on appdb.students).
# Same script on site-a and site-b: every value comes from ansible/group_vars/all/main.yml.
#
#   ./scripts/cluster-crud-test.sh              # run, clean up afterwards
#   ./scripts/cluster-crud-test.sh --keep       # leave the zz- rows for inspection
#
# Requires: OPNsense up, the four VMs up and provisioned (network.yml + site.yml).
# Restores every service it stops and deletes every row it creates; the
# "Sarah Ben Ali" row is never modified.

set -u
cd "$(dirname "$0")/.." || exit 1

var() { awk -v k="$1:" '$1==k {print $2}' ansible/group_vars/all/main.yml | tr -d '"'; }

SITE=$(var site_name)
IFACE=$(var lan_iface)
VIP=$(var vip)
HA1=$(var ha_master_ip)
HA2=$(var ha_backup_ip)
DBNAME=$(var db_name)
MASTER=$SITE-haproxy-master
BACKUP=$SITE-haproxy-backup
WEB=$SITE-web
DB=$SITE-mysql
KEEP=0
[ "${1:-}" = "--keep" ] && KEEP=1

INV=(ansible -i ansible/inventory.ini)
remote() { local h="$1"; shift; "${INV[@]}" "$h" -b -m shell -a "$*" 2>&1 | sed -n '2,$p'; }
owner()  { remote "$1" "ip -o a show $IFACE | grep -c 'inet $VIP/' || true"; }
dbq()    { remote "$DB" "mysql -N -e \"$1\""; }
code()   { remote "$WEB" "curl -s -o /dev/null -m5 -w '%{http_code}' $1"; }
seen()   { remote "$WEB" "curl -s -m5 http://$1/ | grep -c '>$2<' || true"; }

PASS=0; FAIL=0
ok()  { printf 'PASS  %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf 'FAIL  %s\n' "$1"; FAIL=$((FAIL+1)); }
chk() { if [ "$2" = "$3" ]; then ok "$1 ($2)"; else bad "$1 (got '$2', want '$3')"; fi; }
wrote_ok() { case "$2" in 302|200) ok "$1 (http $2)";; *) bad "$1 (http $2)";; esac; }

restore() {
  [ "$KEEP" = "1" ] && { echo "--keep: leaving services as they are, rows in place"; return; }
  remote "$MASTER" "systemctl start keepalived; systemctl start haproxy" >/dev/null
  remote "$WEB"    "systemctl start apache2" >/dev/null
  remote "$DB"     "mysql -e \"DELETE FROM $DBNAME.students WHERE name LIKE 'zz-%'\"" >/dev/null
}
trap restore EXIT

TS=$(date +%s)
M="zz-cluster-$TS"

echo "== T0 baseline ($SITE, VIP $VIP) =="
chk "master owns the VIP"  "$(owner "$MASTER")" "1"
chk "backup does not"      "$(owner "$BACKUP")" "0"
chk "VIP answers 200"      "$(code "http://$VIP/")" "200"

echo
echo "== T1 create via VIP, read from all three addresses =="
wrote_ok "create via VIP" "$(code "-X POST -d action=add --data-urlencode name=$M -d age=20 -d major=Networking http://$VIP/")"
for u in "$HA1" "$HA2" "$VIP"; do
  chk "row visible via $u" "$(seen "$u" "$M")" "1"
done
sums=$(remote "$WEB" "for u in $HA1 $HA2 $VIP; do curl -s -m5 http://\$u/ | grep -v 'Reached through' | md5sum; done | sort -u | wc -l")
chk "all three pages identical" "$sums" "1"

echo
echo "== T2 data survives failover; writes work on the new master =="
ID=$(dbq "SELECT id FROM $DBNAME.students WHERE name='$M'")
echo "row id = $ID"
remote "$MASTER" "systemctl stop keepalived" >/dev/null
for i in $(seq 1 15); do [ "$(owner "$BACKUP")" = "1" ] && break; sleep 1; done
chk "backup took the VIP"   "$(owner "$BACKUP")" "1"
chk "master released it"    "$(owner "$MASTER")" "0"
chk "row survived failover" "$(seen "$VIP" "$M")" "1"
wrote_ok "update via new master" "$(code "-X POST -d action=update -d id=$ID --data-urlencode name=$M-upd -d age=21 -d major=Networking http://$VIP/")"
chk "update persisted in DB" "$(dbq "SELECT COUNT(*) FROM $DBNAME.students WHERE name='$M-upd' AND major='Networking'")" "1"

echo
echo "== T3 20 writes across a failover =="
remote "$WEB" "rm -f /tmp/load.log; nohup bash -c 'for i in \$(seq 1 20); do c=\$(curl -s -o /dev/null -m 3 -w %{http_code} -X POST -d action=add --data-urlencode name=zz-load-$TS-\$i -d age=20 -d major=Load http://$VIP/); echo \"\$i \$c\" >> /tmp/load.log; sleep 0.2; done' >/dev/null 2>&1 & echo started" >/dev/null
sleep 3
remote "$MASTER" "systemctl start keepalived" >/dev/null
sleep 10
remote "$MASTER" "systemctl stop keepalived" >/dev/null
for i in $(seq 1 15); do [ "$(owner "$BACKUP")" = "1" ] && break; sleep 1; done
sleep 4
log=$(remote "$WEB" "cat /tmp/load.log")
sent=$(printf '%s\n' "$log" | wc -l | tr -d ' ')
wrote=$(printf '%s\n' "$log" | awk '$2==302 || $2==200' | wc -l | tr -d ' ')
rows=$(dbq "SELECT COUNT(*) FROM $DBNAME.students WHERE name LIKE 'zz-load-$TS-%'")
distinct=$(dbq "SELECT COUNT(DISTINCT name) FROM $DBNAME.students WHERE name LIKE 'zz-load-$TS-%'")
echo "responses=$sent successful=$wrote rows=$rows distinct=$distinct"
chk "every successful write has a row" "$rows" "$wrote"
chk "no duplicated rows" "$distinct" "$rows"

echo
echo "== T4 HAProxy health check vs a dead backend =="
remote "$MASTER" "systemctl start keepalived" >/dev/null; sleep 6
remote "$WEB" "systemctl stop apache2" >/dev/null; sleep 8
chk "VIP 503 with backend down"   "$(remote "$MASTER" "curl -s -o /dev/null -m5 -w '%{http_code}' http://$VIP/")" "503"
chk "$HA1 503 with backend down"  "$(remote "$MASTER" "curl -s -o /dev/null -m5 -w '%{http_code}' http://$HA1/")" "503"
remote "$WEB" "systemctl start apache2" >/dev/null; sleep 8
chk "VIP recovers to 200"         "$(remote "$MASTER" "curl -s -o /dev/null -m5 -w '%{http_code}' http://$VIP/")" "200"

echo
echo "== T5 restore and integrity of the sample data =="
for i in $(seq 1 15); do [ "$(owner "$MASTER")" = "1" ] && break; sleep 1; done
chk "master preempted the VIP back" "$(owner "$MASTER")" "1"
restore
trap - EXIT
chk "test rows removed"    "$(dbq "SELECT COUNT(*) FROM $DBNAME.students WHERE name LIKE 'zz-%'")" "0"
chk "Sarah row intact"     "$(dbq "SELECT COUNT(*) FROM $DBNAME.students WHERE name='Sarah Ben Ali' AND major='Computer Science'")" "1"
chk "final VIP serves 200" "$(code "http://$VIP/")" "200"
chk "keepalived active on master" "$(remote "$MASTER" 'systemctl is-active keepalived')" "active"
chk "keepalived active on backup" "$(remote "$BACKUP" 'systemctl is-active keepalived')" "active"

echo
echo "================ $PASS passed, $FAIL failed ================"
[ "$FAIL" = "0" ]
