# Failover between site A and site B

```
client -> VIP 192.168.1.250 (held by one of the two PCs, Keepalived)
            -> HAProxy on that PC
                 -> site A OPNsense WAN 192.168.1.110   (normal)
                 -> site B OPNsense WAN 192.168.1.22    (only while A is unhealthy)
```

This runs on the two **PCs**, because a PC that is off takes its VMs and OPNsense with it.
It works over Wi-Fi (the address uses the card's real MAC). Both PCs and the clients must be
on the same home network.

| What fails | What happens | Time |
|---|---|---|
| Site A PC off | Site B's PC takes the VIP and serves site B | about 10 s |
| Site A VMs, app or database down | Site A's proxy sends clients to site B | about 6 s |
| Site B down | Nothing visible | - |

**Reads fail over automatically. Writes need `promote.sh`**, because site B's database is a
read-only replica until promoted.

## Install (both PCs)

Needs only Docker Engine (not Docker Desktop). HAProxy and Keepalived run in one container,
`failover`, which starts again after a reboot. If `ufw` is on, allow ports 80, 443 and VRRP
from the other PC.

```bash
cd ~/sitea                                   # friend: cd ~/siteb
cp failover/failover.env.example failover/failover.env
nano failover/failover.env                   # SITE, IFACE, SELF_IP, PEER_IP, VRRP_PASS
ping -c2 -W1 192.168.1.250                   # must NOT answer before the first install
./failover/setup.sh
```

Reserve both PCs' addresses in the router. Both OPNsense boxes need the port 80 and 443
Destination NAT to their own VIP (section 7 of the setup guide).

## Test

```bash
ip -br a show wlp3s0                          # on each PC: who holds the VIP
while true; do curl -s -m 3 http://192.168.1.250 | grep -o 'Site [AB]' | head -1 || echo DOWN; sleep 1; done
```

Run the loop on a third device or on site B's PC, then: stop site A's app, then power off
site A's PC. HTTPS works too, but each site has its own self-signed certificate, so browsers
warn again after a switch.

## Site A is down for real: allow writes (site B's PC)

```bash
cd ~/siteb && ./failover/promote.sh
```

If site A's PC is still on (only its VMs failed), also run `./failover/site-mode.sh b`
there **before** its VMs come back. Otherwise it sends clients to the old database.

## Failback

Only needed after `promote.sh`. Without a promotion, site A takes traffic again by itself.
A returning PC does not take the VIP back; that is intended and changes nothing for clients.

1. Site A's PC, before starting VMs: `./failover/site-mode.sh b`, then `vagrant up` and
   `ansible-playbook ansible/network.yml`.
2. Site B: freeze writes and dump.
   ```bash
   vagrant ssh siteb-mysql -c "sudo mysql -e 'SET GLOBAL super_read_only=ON;'"
   vagrant ssh siteb-mysql -c "sudo mysqldump --single-transaction --routines --triggers --set-gtid-purged=ON --databases appdb" > appdb-failback.sql
   ```
3. Copy `appdb-failback.sql` to site A's PC, then load it. `RESET MASTER` erases site A's
   binary log and any write that never reached B: keep `/var/backups/mysql` first
   (`vagrant ssh sitea-mysql -c "sudo /usr/local/bin/db-backup.sh"`).
   ```bash
   vagrant ssh sitea-mysql -c "sudo mysql -e 'RESET MASTER;'"
   vagrant ssh sitea-mysql -c "sudo mysql" < appdb-failback.sql
   ```
4. Site B: become a replica again.
   ```bash
   vagrant ssh siteb-mysql -c "sudo mysql -e 'RESET PERSIST read_only; SET GLOBAL read_only=ON;'"
   ansible-playbook ansible/site.yml --tags mysql
   vagrant ssh siteb-mysql -c "sudo mysql -e 'SHOW REPLICA STATUS\G' | grep -E 'Running|Error'"
   ```
5. Both PCs: `./failover/site-mode.sh auto`.

## Undo

```bash
docker stop failover && docker rm failover     # stop first: it releases the shared address
```
