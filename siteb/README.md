# Site B (new architecture)

Folder: `siteb/`. Site A (primary side): read [`../sitea/README.md`](../sitea/README.md).

| | Value |
|---|---|
| LAN | `10.15.15.0/24` (`siteB-lan`, `enp0s8`) |
| OPNsense LAN gateway | `10.15.15.1` |
| VIP (HAProxy, Keepalived) | `10.15.15.100` |
| Site role | **replica** database (read-only until promoted) |
| Peer (site A) | DB primary `10.0.2.8`, over IPsec |

---

## 1. Previous architecture (v1, single web VM)

```
Client -> OPNsense WAN (NAT 80/443) -> VIP 10.15.15.100 (Keepalived)
       -> HAProxy MASTER 10.15.15.10 / BACKUP 10.15.15.11
       -> Apache + PHP 10.15.15.7 (one VM)
       -> MySQL 10.15.15.8 (standalone, its own empty data, not a copy of site A)
```

| VM | IP | Role |
|---|---|---|
| `siteb-haproxy-master` | 10.15.15.10 | HAProxy + Keepalived, priority 150 |
| `siteb-haproxy-backup` | 10.15.15.11 | HAProxy + Keepalived, priority 100 |
| `siteb-web` | 10.15.15.7 | Apache + PHP, one copy of the app |
| `siteb-mysql` | 10.15.15.8 | MySQL, its own data, no link to site A |

Gaps: the app is a single VM, the database is not linked to site A (two separate databases), no backups, no monitoring.

---

## 2. New architecture (`siteb/`)

```
Client -> OPNsense WAN (NAT 80/443) -> VIP 10.15.15.100 (Keepalived)
       -> HAProxy MASTER 10.15.15.10 / BACKUP 10.15.15.11  (backend: worker 10.15.15.7:80)
       -> k3s worker 10.15.15.7  (Traefik ingress, hostPort 80)
             -> app pod (php:8.3-apache, code from a ConfigMap)
             -> Prometheus + Grafana pods
       -> MySQL replica 10.15.15.8  <--binlog/GTID--  primary on site A (10.0.2.8, via IPsec)
       -> nightly dump + weekly restore check

k3s control plane 10.15.15.9   (API server, etcd; no workloads, tainted NoSchedule)
```

| VM | IP | RAM / vCPU | SSH port | Role |
|---|---|---|---|---|
| `siteb-haproxy-master` | 10.15.15.10 | 512 MB / 1 | 2214 | HAProxy + Keepalived, priority 150 |
| `siteb-haproxy-backup` | 10.15.15.11 | 512 MB / 1 | 2213 | HAProxy + Keepalived, priority 100 |
| `siteb-k3s-worker` | 10.15.15.7 | 3 GB / 2 | 2212 | k3s agent: app, ingress, monitoring (was `siteb-web`) |
| `siteb-mysql` | 10.15.15.8 | 1 GB / 1 | 2211 | MySQL replica, binlog + GTID, nightly backup |
| `siteb-k3s-cp` | 10.15.15.9 | 2 GB / 2 | 2215 | k3s server (control plane) (new) |

Five VMs per site. OPNsense is still a manual VM (not in Vagrant).

---

## 3. Changes made (what is different from v1)

| File / folder | Change |
|---|---|
| `Vagrantfile` | 5 VMs. `siteb-web` becomes `siteb-k3s-worker` (3 GB, 2 vCPU). New `siteb-k3s-cp`. RAM and CPU are per VM. |
| `ansible/group_vars/all/main.yml` | New: `worker_ip`, `cp_ip`, `db_role: replica`, `db_peer_ip: 10.0.2.8`, `server_id: 2`, `lan_subnet`, `peer_lan_subnet`, `k3s_version`, `app_replicas`, `backup_retention_days`. Removed: `web_ip`. `vrrp_weight` -60, priority 150 (unchanged). |
| `ansible/group_vars/all/secrets.yml` | Added `repl_pass` and `grafana_pass` (placeholders). `repl_pass` must equal site A's. `db_pass` must equal site A's. |
| `ansible/inventory.ini` | `[web]` replaced by `[k3s_server]` (`siteb-k3s-cp`) and `[k3s_agent]` (`siteb-k3s-worker`). |
| `ansible/site.yml` | Same order as site A: db, k3s server, k3s agent, app and monitoring, HAProxy and Keepalived. |
| `roles/mysql` | Replica branch: local users with binlog off, then `CHANGE REPLICATION SOURCE` to `10.0.2.8` with GTID auto-position, `read_only = ON`. |
| `roles/mysql/templates/zz-lan.cnf.j2` | `server_id = 2`, binlog and GTID on, `read_only = ON` on the replica. |
| `roles/k3s_server`, `roles/k3s_agent` | New (same as site A). |
| `roles/app` | New (replaces `roles/web`). Same PHP code, now in pods. |
| `roles/monitoring` | New (same as site A). |
| `roles/backup` | New. Nightly dump on the replica (a backup of replicated data), weekly restore check. |
| `roles/haproxy/templates/haproxy.cfg.j2` | Backend `web1` replaced by `worker1` at `worker_ip`. |
| `roles/web` | Removed. |
| `scripts/cluster-crud-test.sh` | **Not updated yet.** Same as site A: still targets `siteb-web`. |

### Design decisions

- **Replica is read-only.** `read_only = ON` makes the site B app fail on writes until promotion. This is intended: site B cannot write while site A is primary.
- **Replica's local users are created with binlog off.** The primary creates the same users and they are replicated later. Local writes would otherwise diverge.
- **Replica takes backups too.** Its dumps are a second copy of the data, not a copy of site A's backups.

---

## 4. OPNsense steps (site B)

Site B's OPNsense (`10.15.15.1`) keeps its configuration. Check these; change only what is listed.

1. **IPsec tunnel up.** VPN, IPsec, Status Overview: phase 1 and phase 2 *installed* to site A. Subnets unchanged (`10.15.15.0/24` <-> `10.0.2.0/24`).
2. **IPsec firewall rules for replication.** The replica (`10.15.15.8`) opens the TCP 3306 connection to the primary (`10.0.2.8`). That traffic leaves site B's LAN and enters the tunnel, so the outbound direction needs no extra rule (the LAN allows it). The return traffic is stateful. The rule *pass any from `10.0.2.0/24` to `10.15.15.0/24`* (on the IPsec tab) is only needed for connections started from site A, which is what failback and the promotion runbook use. Keep it.
3. **No NAT between the LANs.** The previous *Do not NAT* setup stays.
4. **Intra-LAN traffic needs no rule.** Flannel VXLAN (UDP 8472) runs inside `siteB-lan`. OPNsense does not see it.
5. **WAN NAT 80/443** to `10.15.15.100` stays as it is (site B's own public entry).
6. **Optional DNS names.** Services > Unbound DNS > Overrides > Host:
   - `db.siteb.lan` -> `10.15.15.8`
   - `app.siteb.lan` -> `10.15.15.100`
   - `db.sitea.lan` -> `10.0.2.8` (the primary, useful during a promotion)

---

## 5. VM steps (site B), in order

Run everything from `siteb/`. **Site A must be running first** (`sitea/README.md`, section 5.4 done, so the `repl` user exists on the primary).

### 5.0 Before you start

- **Host RAM.** About 7 GB for site B's five VMs. See `sitea/README.md`, section 5.0.
- **Secrets.** `repl_pass` and `db_pass` in `siteb/ansible/group_vars/all/secrets.yml` (copy it from `secrets.yml.example`) must be **identical** to site A's. `grafana_pass` is local to site B.

### 5.1 Remove the old site B VMs (only if upgrading from v1)

Skip this on a fresh machine.

```bash
cd ../site-b
vagrant status
vagrant destroy -f
cd ../siteb
```

### 5.2 Create the five VMs

```bash
vagrant validate
vagrant up
vagrant status
```

### 5.3 Network

```bash
ansible-playbook ansible/network.yml
```

Check: `vagrant ssh siteb-k3s-worker -c "ip route get 1.1.1.1"` shows `via 10.15.15.1`.

### 5.4 Database (replica)

Check first that site A's primary is reachable and has the `repl` user:

```bash
vagrant ssh siteb-mysql -c "nc -zv -w3 10.0.2.8 3306"     # succeeded
```

Then:

```bash
ansible-playbook ansible/site.yml --tags mysql,backup
```

The replication start (`START REPLICA`) runs at the end of this play. Check it:

```bash
vagrant ssh siteb-mysql -c "sudo mysql -e \"SHOW REPLICA STATUS\G\" | grep -E 'Replica_IO_Running|Replica_SQL_Running|Seconds_Behind_Source|Last_.*Error'"
# expected: Replica_IO_Running: Yes, Replica_SQL_Running: Yes, Seconds_Behind_Source: 0, errors empty
vagrant ssh siteb-mysql -c "sudo mysql -e \"SELECT @@server_id, @@read_only, @@gtid_mode;\""
# expected: 2 | 1 | ON
vagrant ssh siteb-mysql -c "sudo mysql -N -e \"SELECT name FROM appdb.students;\""
# expected: Sarah Ben Ali (replicated from site A)
```

If the replica does not start, see section 9 (initial data). Do not continue until `Replica_IO_Running` and `Replica_SQL_Running` are both `Yes`.

### 5.5 Kubernetes, application, monitoring

```bash
ansible-playbook ansible/site.yml --tags k3s,app,monitoring
```

Check:

```bash
vagrant ssh siteb-k3s-cp -c "sudo k3s kubectl get nodes -o wide"
vagrant ssh siteb-k3s-cp -c "sudo k3s kubectl get pods -A -o wide"
vagrant ssh siteb-k3s-worker -c "curl -s http://localhost/ | grep -c 'Sarah Ben Ali'"    # 1
```

The app on site B reads from the replica, so the page shows site A's data.

### 5.6 HAProxy and Keepalived

```bash
ansible-playbook ansible/site.yml --tags haproxy,keepalived
```

Check:

```bash
vagrant ssh siteb-haproxy-master -c "ip a show enp0s8 | grep 10.15.15.100"    # VIP present
vagrant ssh siteb-haproxy-backup -c "ip a show enp0s8 | grep 10.15.15.100"    # nothing
vagrant ssh siteb-k3s-worker -c "curl -sI -m 5 http://10.15.15.100 | head -1"   # 200 OK
```

### 5.7 Grafana

Same as site A (`sitea/README.md`, section 5.7), with `siteb-k3s-cp` and `grafana_pass` of site B.

---

## 6. Tests (site B)

```bash
# Reads through the VIP work (replicated data)
vagrant ssh siteb-k3s-worker -c "curl -s -m 5 http://10.15.15.100/ | grep -c 'Sarah Ben Ali'"    # 1

# Writes are refused on the replica (expected until promotion)
vagrant ssh siteb-k3s-worker -c "curl -s -m 5 -X POST -d action=add -d name=zz-test -d age=20 -d major=Test http://10.15.15.100/ >/dev/null"
vagrant ssh siteb-mysql -c "sudo mysql -N -e \"SELECT COUNT(*) FROM appdb.students WHERE name='zz-test';\""   # 0 (refused, read-only)

# Replication: a row written on site A reaches site B
# (write it through site A's VIP, then check it here)
vagrant ssh sitea-k3s-worker -c "curl -s -m 5 -X POST -d action=add -d name=zz-repl -d age=21 -d major=Repl http://10.0.2.100/ >/dev/null"
vagrant ssh siteb-mysql -c "sudo mysql -N -e \"SELECT name FROM appdb.students WHERE name='zz-repl';\""   # zz-repl

# Backup and restore check on the replica
vagrant ssh siteb-mysql -c "sudo /usr/local/bin/db-backup.sh"
vagrant ssh siteb-mysql -c "sudo /usr/local/bin/db-restore-check.sh"   # restore check OK
```

---

## 7. Failover tests (site B)

```bash
# HAProxy: stop keepalived on the master, the VIP moves to the backup
vagrant ssh siteb-haproxy-master -c "sudo systemctl stop keepalived"
sleep 5
vagrant ssh siteb-haproxy-backup -c "ip a show enp0s8 | grep 10.15.15.100"
vagrant ssh siteb-haproxy-master -c "sudo systemctl start keepalived"

# Application pod: delete it, Kubernetes recreates it
vagrant ssh siteb-k3s-cp -c "sudo k3s kubectl delete pod -l app=app"
```

Single worker per site: stopping `k3s-agent` on `siteb-k3s-worker` takes the site's web tier down until it starts again (same limit as site A).

---

## 8. Promotion (site A is down, site B becomes the primary)

Use this only when site A is lost. **Make sure site A cannot accept writes first**, or both sites will write and the data will split. Stop the primary:

```bash
vagrant halt sitea-mysql          # from sitea/, or cut the IPsec tunnel
```

Then, on site B:

```bash
# 1. Stop replicating and allow writes
vagrant ssh siteb-mysql -c "sudo mysql -e \"STOP REPLICA; RESET REPLICA ALL; SET GLOBAL read_only = OFF;\""

# 2. Check the app (reads and writes now work)
vagrant ssh siteb-k3s-worker -c "curl -s -m 5 -X POST -d action=add -d name=zz-promote -d age=30 -d major=Promote http://10.15.15.100/ >/dev/null"
vagrant ssh siteb-mysql -c "sudo mysql -N -e \"SELECT name FROM appdb.students WHERE name='zz-promote';\""
```

Make the change survive a MySQL restart. Set `db_role: primary` in `siteb/ansible/group_vars/all/main.yml`, then run:

```bash
ansible-playbook ansible/site.yml --tags mysql
```

That removes `read_only` from the config. The primary block creates the replication user for site A (`db_peer_ip`), so site A can replicate back later.

Site A's app stays down until site A is rebuilt. Failing back is a separate task (rebuild site A as a replica of site B, then promote it back).

---

## 9. Initial data (only if replication fails to start)

Replication replays the primary's binlog from the beginning, so a fresh lab needs no dump. If site A's binlog was purged, the replica cannot catch up and `Replica_IO_Running` stays `No` with a *GTID* error.

Fix it from the host, one step at a time:

```bash
# 1. Dump site A (this makes a consistent snapshot with the GTID position)
vagrant ssh sitea-mysql -c "sudo mysqldump --single-transaction --set-gtid-purged=ON --databases appdb" > ~/appdb-seed.sql

# 2. The replica must have no transactions yet, or the load is refused
vagrant ssh siteb-mysql -c "sudo mysql -N -e \"SELECT @@gtid_executed;\""     # must be empty

# 3. Load the dump into site B
vagrant ssh siteb-mysql -c "sudo mysql" < ~/appdb-seed.sql

# 4. Start replication from the position in the dump
ansible-playbook ansible/site.yml --tags mysql       # run from siteb/
```

If step 2 is not empty, the replica has already applied something. Stop, then rebuild site B's database VM (`vagrant destroy -f siteb-mysql`, `vagrant up siteb-mysql`) and start again from step 1.

---

## 10. Troubleshooting

| Symptom | Check |
|---|---|
| `Replica_IO_Running: Connecting` | The IPsec tunnel is down, or `10.0.2.8:3306` is not reachable: `nc -zv -w3 10.0.2.8 3306`. |
| `Access denied for user 'repl'` | `repl_pass` differs from site A's. Set it to the same value and rerun `--tags mysql` on both sites. |
| `Replica_SQL_Running: No` with a duplicate-key or missing-table error | Data already exists on the replica, or it was loaded from a dump that does not match. See section 9. |
| `Last_IO_Error: ... GTID ... purged` | Section 9 (initial data). |
| App shows DB errors on write | Expected on a replica (`read_only = ON`). Promote only when site A is really down (section 8). |
| HAProxy returns 503 | The worker's port 80 is not answering. `kubectl get pods -A -o wide`, the Traefik pod must be on the worker. |

---

## 11. Checklist

- [x] New Vagrantfile, inventory, group vars, playbooks and roles written.
- [ ] Site A is running and verified (`sitea/README.md`).
- [ ] Old v1 VMs destroyed and new VMs created (section 5.1, 5.2).
- [ ] Secrets set: `repl_pass` and `db_pass` identical to site A's.
- [ ] Replication running: `Replica_IO_Running: Yes`, `Replica_SQL_Running: Yes` (section 5.4).
- [ ] `cluster-crud-test.sh` rewritten for the worker (it still targets `siteb-web` and Apache).
- [ ] Promotion and failback tested in a planned window (section 8).

---

## 12. Known limits (accepted for now)

- **Promotion is manual.** Nothing switches site B to primary automatically. A split-brain is possible if site A comes back and still accepts writes. Always stop site A first.
- **One control plane and one worker per site.** Same as site A.
- **Backups are local.** Dumps stay on `siteb-mysql`. An off-box copy is still to do.
- **Secrets are in plain text in git.** `ansible-vault encrypt` before the repo is shared.
- **Self-signed TLS.** HAProxy keeps the old self-signed certificate.
