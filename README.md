# twinsite-ha

**Two-site, active/standby web platform with a cross-site database replica, built entirely from code.**

Two identical sites, each on its own PC, are joined by an IPsec tunnel between two OPNsense firewalls. Each site runs a small k3s cluster behind a redundant HAProxy + Keepalived pair. A MySQL primary on site A streams its binlog (GTID) to a replica on site B. A host-level failover container shares one address between both PCs, so clients keep the same URL when a site fails.

![Vagrant](https://img.shields.io/badge/Vagrant-VirtualBox-1868F2?logo=vagrant&logoColor=white)
![Ansible](https://img.shields.io/badge/Ansible-roles-EE0000?logo=ansible&logoColor=white)
![k3s](https://img.shields.io/badge/k3s-v1.31-FFC61C?logo=k3s&logoColor=black)
![MySQL](https://img.shields.io/badge/MySQL-8%20GTID%20replication-4479A1?logo=mysql&logoColor=white)
![HAProxy](https://img.shields.io/badge/HAProxy-%2B%20Keepalived-106DA9)
![OPNsense](https://img.shields.io/badge/OPNsense-IPsec%20IKEv2-D94F00?logo=opnsense&logoColor=white)

---

## Architecture

### Global view

![Two-site architecture, global view](assets/architecture-global.png)

### Detailed view with failover paths

![Detailed architecture with failover](assets/architecture-failover.png)

### Request path (simplified)

```mermaid
flowchart TB
    C([Clients on the LAN]) --> VIP{{"Shared VIP 192.168.1.250<br/>Keepalived + HAProxy in Docker<br/>on both PCs"}}

    VIP -- normal --> FWA
    VIP -. "site A unhealthy" .-> FWB

    subgraph A["Site A: 10.0.2.0/24 (primary)"]
        FWA["OPNsense A<br/>DNAT 80/443"] --> VA(("VIP 10.0.2.100"))
        VA --> HA1["haproxy-master<br/>10.0.2.5"]
        VA -.-> HA2["haproxy-backup<br/>10.0.2.6"]
        HA1 --> WA
        HA2 -.-> WA
        subgraph WA["k3s worker 10.0.2.7"]
            TA[Traefik] --> PA["App pod<br/>php:8.3-apache"]
            MA["Prometheus + Grafana"]
        end
        CPA["k3s control plane 10.0.2.9"] -.- WA
        PA --> DBA[("MySQL PRIMARY<br/>10.0.2.8")]
    end

    subgraph B["Site B: 10.15.15.0/24 (standby)"]
        FWB["OPNsense B<br/>DNAT 80/443"] --> VB(("VIP 10.15.15.100"))
        VB --> HB1["haproxy-master<br/>10.15.15.10"]
        VB -.-> HB2["haproxy-backup<br/>10.15.15.11"]
        HB1 --> WB
        HB2 -.-> WB
        subgraph WB["k3s worker 10.15.15.7"]
            TB[Traefik] --> PB["App pod<br/>php:8.3-apache"]
            MB["Prometheus + Grafana"]
        end
        CPB["k3s control plane 10.15.15.9"] -.- WB
        PB --> DBB[("MySQL REPLICA<br/>10.15.15.8<br/>read-only until promoted")]
    end

    FWA <== "IPsec IKEv2 tunnel" ==> FWB
    DBA == "binlog / GTID replication over IPsec" ==> DBB
```

### Failover behaviour

| What fails | What happens | Time to recover |
|---|---|---|
| HAProxy master VM in a site | Keepalived moves the site VIP to the backup HAProxy | ~3 s |
| App pod | Kubernetes recreates it | seconds |
| Site A's app, VMs or database | The failover proxy sends clients to site B (reads) | ~6 s |
| Site A's whole PC | Site B's PC takes the shared VIP | ~10 s |
| Writes after losing site A | Run `siteb/failover/promote.sh` to promote the replica | manual |
| Site B | Nothing visible to clients | - |

---

## Repository layout

```
twinsite-ha/
├── assets/                     architecture diagrams
├── sitea/                      Site A: primary (10.0.2.0/24)
│   ├── Vagrantfile             5 VMs: mysql, k3s-cp, k3s-worker, haproxy-master/backup
│   ├── ansible.cfg
│   ├── ansible/
│   │   ├── network.yml         default route through OPNsense
│   │   ├── site.yml            db → k3s server → k3s agent → app/monitoring → LB
│   │   ├── inventory.ini
│   │   ├── group_vars/all/     main.yml (site values) + secrets.yml.example
│   │   └── roles/              mysql, backup, k3s_server, k3s_agent, app,
│   │                           monitoring, haproxy, keepalived, network
│   ├── failover/               host-level HAProxy + Keepalived container (shared VIP)
│   ├── docker/php-app/         app image
│   └── scripts/                image/monitoring loaders, CRUD cluster test
└── siteb/                      Site B: replica (10.15.15.0/24), same layout
```

The two site folders share the same roles. Only `group_vars/all/`, `inventory.ini`, the `Vagrantfile` values and the failover env differ.

---

## Stack

| Layer | Technology |
|---|---|
| Virtualisation | VirtualBox + Vagrant (Ubuntu 22.04), 5 VMs per site |
| Configuration | Ansible roles, one run per site |
| Firewall / VPN | OPNsense (manual VM), IPsec IKEv2, AES-256 / SHA-256 / MODP2048 |
| Load balancing | HAProxy (HTTP + TLS) and Keepalived VRRP inside each site |
| Cross-site failover | HAProxy + Keepalived in one Docker container on each PC (unicast VRRP) |
| Orchestration | k3s (1 control plane, tainted, + 1 worker per site), Traefik ingress |
| Application | PHP 8.3 + Apache CRUD app, code delivered via ConfigMap |
| Database | MySQL 8: GTID primary on A, read-only replica on B, nightly dump + weekly restore check |
| Monitoring | kube-prometheus-stack (Prometheus, Grafana, node-exporter, kube-state-metrics) |

---

## Quick start

Requirements: VirtualBox, Vagrant, Ansible, Docker Engine (for the failover container), about 9 GB of free RAM per PC, plus one OPNsense VM per site.

```bash
git clone <this-repo> && cd twinsite-ha/sitea        # on PC B: cd twinsite-ha/siteb

# 1. Secrets (db_pass and repl_pass must match on both sites)
cp ansible/group_vars/all/secrets.yml.example ansible/group_vars/all/secrets.yml
$EDITOR ansible/group_vars/all/secrets.yml

# 2. VMs and network
vagrant up
ansible-playbook ansible/network.yml

# 3. Everything else, in order
ansible-playbook ansible/site.yml --tags mysql,backup
ansible-playbook ansible/site.yml --tags k3s,app,monitoring
ansible-playbook ansible/site.yml --tags haproxy,keepalived

# 4. Cross-site failover (on each PC)
cp failover/failover.env.example failover/failover.env && $EDITOR failover/failover.env
./failover/setup.sh
```

Full step-by-step guides, checks and troubleshooting:

- [`sitea/README.md`](sitea/README.md): primary site, OPNsense steps, tests
- [`siteb/README.md`](siteb/README.md): replica site, replication setup, promotion
- [`sitea/failover/README.md`](sitea/failover/README.md): shared VIP, promote and failback

---

## Addressing

| | Site A | Site B |
|---|---|---|
| LAN | `10.0.2.0/24` | `10.15.15.0/24` |
| OPNsense LAN / WAN | `10.0.2.1` / `192.168.1.110` | `10.15.15.1` / `192.168.1.22` |
| Site VIP (VRRP id) | `10.0.2.100` (51) | `10.15.15.100` (52) |
| HAProxy master / backup | `10.0.2.5` / `10.0.2.6` | `10.15.15.10` / `10.15.15.11` |
| k3s worker / control plane | `10.0.2.7` / `10.0.2.9` | `10.15.15.7` / `10.15.15.9` |
| MySQL | `10.0.2.8` (primary) | `10.15.15.8` (replica) |
| SSH ports from the host | 2301-2305 | 2211-2215 |
| Shared client VIP | `192.168.1.250` (VRRP id 60) | ← same |

---

## Known limits

- One control plane and one worker per site: not HA *inside* a site.
- Promoting site B for writes is manual (`promote.sh`), and so is failback.
- Backups stay on the database VM; no off-box copy yet.
- Self-signed TLS on each site, so browsers warn again after a switch.
- OPNsense is installed and configured by hand (not in Vagrant).
