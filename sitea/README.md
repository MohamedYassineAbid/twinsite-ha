# Site A (new architecture)

Folder: `sitea/`. Site B (replica side): read [`../siteb/README.md`](../siteb/README.md).

| | Value |
|---|---|
| LAN | `10.0.2.0/24` (`siteA-lan`, `enp0s8`) |
| OPNsense LAN gateway | `10.0.2.1` |
| VIP (HAProxy, Keepalived) | `10.0.2.100` |
| Site role | **primary** database, active site for writes |
| Peer (site B) | DB replica `10.15.15.8`, over IPsec |

---

## 1. Previous architecture (v1, single web VM)

```
Client -> OPNsense WAN (NAT 80/443) -> VIP 10.0.2.100 (Keepalived)
       -> HAProxy MASTER 10.0.2.5 / BACKUP 10.0.2.6
       -> Apache + PHP 10.0.2.7 (one VM)
       -> MySQL 10.0.2.8 (standalone, no copy anywhere)
```

| VM | IP | Role |
|---|---|---|
| `sitea-haproxy-master` | 10.0.2.5 | HAProxy + Keepalived, priority 110 |
| `sitea-haproxy-backup` | 10.0.2.6 | HAProxy + Keepalived, priority 100 |
| `sitea-web` | 10.0.2.7 | Apache + PHP, one copy of the app |
| `sitea-mysql` | 10.0.2.8 | MySQL, no replication |

Gaps: the app is a single VM, the database has no copy, there are no backups, no monitoring.

---

## 2. New architecture (`sitea/`)

```
Client -> OPNsense WAN (NAT 80/443) -> VIP 10.0.2.100 (Keepalived)
       -> HAProxy MASTER 10.0.2.5 / BACKUP 10.0.2.6  (backend: worker 10.0.2.7:80)
       -> k3s worker 10.0.2.7  (Traefik ingress, hostPort 80)
             -> app pod (php:8.3-apache, code from a ConfigMap)
             -> Prometheus + Grafana pods
       -> MySQL primary 10.0.2.8  --binlog/GTID-->  replica on site B (10.15.15.8, via IPsec)
       -> nightly dump + weekly restore check

k3s control plane 10.0.2.9   (API server, etcd; no workloads, tainted NoSchedule)
```

| VM | IP | RAM / vCPU | SSH port | Role |
|---|---|---|---|---|
| `sitea-haproxy-master` | 10.0.2.5 | 512 MB / 1 | 2304 | HAProxy + Keepalived, priority 110 |
| `sitea-haproxy-backup` | 10.0.2.6 | 512 MB / 1 | 2303 | HAProxy + Keepalived, priority 100 |
| `sitea-k3s-worker` | 10.0.2.7 | 3 GB / 2 | 2302 | k3s agent: app, ingress, monitoring (was `sitea-web`) |
| `sitea-mysql` | 10.0.2.8 | 1 GB / 1 | 2301 | MySQL primary, binlog + GTID, nightly backup |
| `sitea-k3s-cp` | 10.0.2.9 | 2 GB / 2 | 2305 | k3s server (control plane) (new) |

Five VMs per site. OPNsense is still a manual VM (not in Vagrant).

---

## 3. Changes made (what is different from v1)

| File / folder | Change |
|---|---|
| `Vagrantfile` | 5 VMs. `sitea-web` becomes `sitea-k3s-worker` (3 GB, 2 vCPU). New `sitea-k3s-cp`. RAM and CPU are per VM. The SSH port is still `ssh_port_base + index`. |
| `ansible/group_vars/all/main.yml` | New: `worker_ip`, `cp_ip`, `db_role`, `db_peer_ip`, `server_id`, `lan_subnet`, `peer_lan_subnet`, `k3s_version`, `app_replicas`, `backup_retention_days`. Removed: `web_ip`. |
| `ansible/group_vars/all/secrets.yml` | Added `repl_pass` and `grafana_pass` (placeholders, must be changed). `db_pass` must be **identical** on both sites (the app user is replicated). |
| `ansible/inventory.ini` | `[web]` replaced by `[k3s_server]` (`sitea-k3s-cp`) and `[k3s_agent]` (`sitea-k3s-worker`). |
| `ansible/site.yml` | New order: db (mysql, backup), k3s server, k3s agent, app and monitoring, then HAProxy and Keepalived. |
| `roles/mysql` | Rewritten. Primary: schema, app users for both LAN subnets, replication user for site B, sample data. Replica: local users with binlog off, then `CHANGE REPLICATION SOURCE`. |
| `roles/mysql/templates/zz-lan.cnf.j2` | New. Bind address, `server_id`, binlog, GTID, `log_replica_updates`, `read_only` on the replica. |
| `roles/k3s_server` | New. Installs the k3s server, taints the control plane, saves the join token. |
| `roles/k3s_agent` | New. Joins the worker to the control plane. |
| `roles/app` | New (replaces `roles/web`). ConfigMap with the PHP code, Deployment (`php:8.3-apache`), Service, Ingress (Traefik). Restarts the pod when the code changes. |
| `roles/monitoring` | New. Helm and `kube-prometheus-stack` (Prometheus, Grafana, no Alertmanager). |
| `roles/backup` | New. Nightly `mysqldump` at 02:15, 7-day retention. Weekly restore check on Sunday at 03:00. |
| `roles/haproxy/templates/haproxy.cfg.j2` | Backend `web1` at `web_ip` replaced by `worker1` at `worker_ip`. |
| `roles/web` | Removed. |
| `roles/network`, `roles/keepalived`, `roles/haproxy` (tasks) | Unchanged. |
| `scripts/cluster-crud-test.sh` | **Not updated yet.** It still targets `sitea-web` and stops `apache2`. It will fail until it is rewritten for the worker (see section 10). |

### Design decisions

- **Grants use subnets, not the worker IP.** With k3s's default flannel VXLAN, pod traffic leaving a node is SNATed to the node IP. The app user is granted on `10.0.2.%` and `10.15.15.%`.
- **Control plane is tainted.** Application pods, the ingress and monitoring run only on the worker. HAProxy points only at the worker, so the taint keeps the backend predictable.
- **Replica has binlog and GTID too.** A promoted replica can serve as the primary without a rebuild.
- **Replica's local user creation uses `sql_log_bin = 0`.** This keeps local transactions from diverging from the primary, which would break a later switchback.
- **One control plane and one worker per site.** The diagram shows the same. It is not HA inside a site: see section 11.

---

## 4. OPNsense steps (site A)

Site A's OPNsense (`10.0.2.1`) keeps everything it had. Check these; change only what is listed.

1. **IPsec tunnel still up.** VPN, IPsec, Status Overview: both phase 1 and phase 2 *installed*. The subnets are the same as before (`10.0.2.0/24` <-> `10.15.15.0/24`), so no child change is needed.
2. **IPsec firewall rule for replication.** Firewall, Rules, IPsec: the rule *pass any from `10.15.15.0/24` to `10.0.2.0/24`* must exist (added in the previous setup, section 9 of the root README). MySQL replication uses TCP 3306 from `10.15.15.8` to `10.0.2.8`, so it is covered. Nothing else needed.
3. **No NAT between the LANs.** Firewall, NAT, Source NAT: the *Do not NAT* behaviour between `10.0.2.0/24` and `10.15.15.0/24` must stay (the previous setup already does this).
4. **Intra-LAN traffic needs no rule.** Flannel VXLAN (UDP 8472) runs between VMs on the same `siteA-lan` internal network. OPNsense does not see it, so no firewall change is needed.
5. **Optional DNS names.** Services > Unbound DNS > Overrides > Host, add:
   - `db.sitea.lan` -> `10.0.2.8`
   - `app.sitea.lan` -> `10.0.2.100` (the VIP)
   This lets the app and the runbook use names. Not required for the lab.
6. **WAN NAT 80/443** to `10.0.2.100` stays as it is. The target is still the VIP, not a worker.

---

## 5. VM steps (site A), in order

Run everything from `sitea/`.

### 5.0 Before you start

- **Host RAM.** Site A needs about 7 GB for its five VMs. Site B needs the same. With both OPNsense VMs (2 GB each), the host needs about 18 GB free. Check with `free -h`.
- **Secrets.** Create `ansible/group_vars/all/secrets.yml` from `secrets.yml.example` and edit it:
  - `repl_pass`: a strong password. Must be the same value on site B.
  - `grafana_pass`: Grafana admin password.
  - `db_pass`: must be the same value on site A and site B.
- **Check the k3s version.** `k3s_version` in `main.yml` must still be published. Check with `curl -sI https://github.com/k3s-io/k3s/releases/tag/<version>`.

### 5.1 Remove the old site A VMs (only if upgrading from v1)

Skip this on a fresh machine.

The new VMs have the same VirtualBox names as the old ones (`sitea-mysql`, `sitea-haproxy-master`, ...). VirtualBox refuses to create a second VM with the same name, so the old ones must go first. The old VMs hold no production data (nothing was deployed), but make sure before you run this.

```bash
cd ../site-a
vagrant status                # list the old VMs
vagrant destroy -f            # removes the old 4 VMs
cd ../sitea
```

### 5.2 Create the five VMs

```bash
vagrant validate
vagrant up
vagrant status                # 5 VMs, running
```

Check the new VM at `10.0.2.9` and the ports:

```bash
vagrant ssh sitea-k3s-cp -c "ip -br a show enp0s8"        # 10.0.2.9/24
```

### 5.3 Network (default route through OPNsense)

```bash
ansible-playbook ansible/network.yml
```

OPNsense A must be up for this. Check: `vagrant ssh sitea-k3s-worker -c "ip route get 1.1.1.1"` shows `via 10.0.2.1`.

### 5.4 Database (primary) first

```bash
ansible-playbook ansible/site.yml --tags mysql,backup
```

Check:

```bash
vagrant ssh sitea-mysql -c "sudo mysql -e \"SELECT @@server_id, @@gtid_mode, @@log_bin, @@read_only;\""
# expected: 1 | ON | 1 | 0
vagrant ssh sitea-mysql -c "sudo mysql -e \"SELECT user,host FROM mysql.user WHERE user IN ('app','repl');\""
# expected: app for 10.0.2.% and 10.15.15.%, repl for 10.15.15.8
```

### 5.5 Kubernetes, application, monitoring

```bash
ansible-playbook ansible/site.yml --tags k3s,app,monitoring
```

This takes 10 to 20 minutes (Helm waits for Prometheus and Grafana).

Check:

```bash
vagrant ssh sitea-k3s-cp -c "sudo k3s kubectl get nodes -o wide"
# expected: sitea-k3s-cp (control plane, tainted) and sitea-k3s-worker, both Ready

vagrant ssh sitea-k3s-cp -c "sudo k3s kubectl get pods -A -o wide"
# expected: app and traefik on sitea-k3s-worker, monitoring pods on the worker

vagrant ssh sitea-k3s-worker -c "curl -s http://localhost/ | grep -c 'Sarah Ben Ali'"
# expected: 1
```

### 5.6 HAProxy and Keepalived

```bash
ansible-playbook ansible/site.yml --tags haproxy,keepalived
```

Check (same as before):

```bash
vagrant ssh sitea-haproxy-master -c "ip a show enp0s8 | grep 10.0.2.100"   # VIP present
vagrant ssh sitea-haproxy-backup -c "ip a show enp0s8 | grep 10.0.2.100"   # nothing
vagrant ssh sitea-k3s-worker -c "curl -sI -m 5 http://10.0.2.100 | head -1"   # HTTP/1.1 200 OK
```

Note: the backend must answer on the worker's port 80. If it returns 503, the Traefik pod is not on the worker: `kubectl get pods -A -o wide`.

### 5.7 Grafana access

Grafana is not exposed. Use port-forward from the control plane:

```bash
vagrant ssh sitea-k3s-cp -- -L 3000:127.0.0.1:3000
# inside that shell:
sudo k3s kubectl -n monitoring port-forward svc/kps-grafana 3000:80
# then open http://127.0.0.1:3000 on your PC, user admin, password grafana_pass
```

---

## 6. Replication (site A is the primary)

Site A is the primary. Its role is done when section 5.4 passes and the `repl` user exists.

Before site B's replica can connect, the replication user must match the replica's IP (`10.15.15.8`). That is set by section 5.4.

Initial data for site B (done on the site B side, see `siteb/README.md`):

- Fresh lab: the binlog still holds all transactions since MySQL was installed, so the replica replays them and no dump is needed.
- If the binlog has been purged, take a dump from site A and load it into site B (commands in `siteb/README.md`).

---

## 7. Tests (site A)

```bash
# Application through the VIP (from a VM on site A)
vagrant ssh sitea-k3s-worker -c "curl -sI -m 5 http://10.0.2.100 | head -1"                  # 200 OK
vagrant ssh sitea-k3s-worker -c "curl -s -m 5 http://10.0.2.100/ | grep -c 'Sarah Ben Ali'"  # 1

# Insert a row through the VIP, read it back
vagrant ssh sitea-k3s-worker -c "curl -s -m 5 -X POST -d action=add -d name=zz-test -d age=20 -d major=Test http://10.0.2.100/ >/dev/null"
vagrant ssh sitea-mysql -c "sudo mysql -N -e \"SELECT COUNT(*) FROM appdb.students WHERE name='zz-test';\""   # 1

# Backup
vagrant ssh sitea-mysql -c "sudo /usr/local/bin/db-backup.sh"                  # backup ok
vagrant ssh sitea-mysql -c "sudo /usr/local/bin/db-restore-check.sh"           # restore check OK
```

---

## 8. Failover tests (site A)

```bash
# HAProxy: stop keepalived on the master, the VIP moves to the backup
vagrant ssh sitea-haproxy-master -c "sudo systemctl stop keepalived"
sleep 5
vagrant ssh sitea-haproxy-backup -c "ip a show enp0s8 | grep 10.0.2.100"    # VIP here
vagrant ssh sitea-k3s-worker -c "curl -sI -m 5 http://10.0.2.100 | head -1"   # still 200
vagrant ssh sitea-haproxy-master -c "sudo systemctl start keepalived"

# Application pod: delete it, Kubernetes recreates it
vagrant ssh sitea-k3s-cp -c "sudo k3s kubectl delete pod -l app=app"
vagrant ssh sitea-k3s-cp -c "sudo k3s kubectl rollout status deploy/app --timeout=120s"
```

**Known limit:** there is one worker per site. If `k3s-agent` stops on the worker, the whole site's web tier is down until it starts again. That is expected for a single worker. Test it only to confirm the behaviour:

```bash
vagrant ssh sitea-k3s-worker -c "sudo systemctl stop k3s-agent"
vagrant ssh sitea-k3s-worker -c "curl -sI -m 5 http://10.0.2.100 | head -1"   # 503 or no answer: expected
vagrant ssh sitea-k3s-worker -c "sudo systemctl start k3s-agent"
```

Database failover (promoting site B) is in `siteb/README.md`, section 8.

---

## 9. Troubleshooting

| Symptom | Check |
|---|---|
| `vagrant up` fails with "VM already exists" | Section 5.1 was skipped. Destroy the old v1 VMs first. |
| `k3s` join fails | The worker cannot reach `10.0.2.9:6443`. Test `nc -zv 10.0.2.9 6443` from the worker. |
| Pods stuck `Pending` | The worker has too little RAM, or the taint was not applied. `kubectl describe pod`. |
| App gives "DB error" | The app user's host pattern. Check `SELECT user,host FROM mysql.user WHERE user='app';` |
| HAProxy returns 503 | The worker's port 80 is not answering. Check `kubectl get pods -A -o wide`, the Traefik pod must be on the worker. |
| Replication `Last_IO_Error` on site B | See `siteb/README.md`. Usually the IPsec tunnel or `repl_pass` mismatch. |

---

## 10. Checklist of what is done and what is not

- [x] New Vagrantfile, inventory, group vars, playbooks and roles written.
- [ ] Old v1 VMs destroyed and new VMs created (section 5).
- [ ] Secrets set (`repl_pass`, `grafana_pass`, identical `db_pass`).
- [ ] Run and verified: network, mysql, k3s, app, monitoring, haproxy.
- [ ] `cluster-crud-test.sh` rewritten for the worker (it still targets `sitea-web` and Apache).
- [ ] Site B replication set up and verified (see `siteb/README.md`).

---

## 11. Known limits (accepted for now)

- **One control plane per site.** If `sitea-k3s-cp` is down, the workload keeps running but cannot be changed. HA needs 3 servers.
- **One worker per site.** A worker outage takes the site's app down. Add a second worker VM later.
- **Backups are local.** Dumps are kept on `sitea-mysql` only. An off-box copy is still to do.
- **DNS failover is manual.** Nothing switches clients to site B automatically.
- **Secrets are in plain text in git.** `ansible-vault encrypt` before the repo is shared.
- **Self-signed TLS.** HAProxy keeps the old self-signed certificate.
