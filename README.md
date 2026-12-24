# Valkey on GKE

Deploy, tune, harden, and elastically scale **Valkey 9.2.2 Cluster** on Google
Kubernetes Engine using the official
[valkey-io/valkey-operator](https://github.com/valkey-io/valkey-operator)
(chart `0.10.1` / `v0.10.0`) and
[valkey-io/valkey-helm](https://github.com/valkey-io/valkey-helm) (chart `1.1.1`
/ Valkey `9.2.2`) charts (BSD-3-Clause).

Engineered for **bare-metal-class latency**, **multi-AZ (or ultra-low-latency
single-zone) production stability**, **optional end-to-end TLS**, and **safe
horizontal elasticity** on GKE.

## Architecture Highlights

- **Dedicated Data Pool & Bare-Metal GKE Tuning**:
  - **Physical workload isolation**: production clusters split into a
    lightweight `default-pool` (`e2-standard-2`, `pd-balanced` for `kube-dns`,
    GMP, `valkey-operator`, `cert-manager`, Sentinel quorum pods, and
    backup/restore Jobs) and a dedicated tainted `valkey-pool` (`c4-standard-4`,
    `hyperdisk-balanced`, label `workload=valkey`, taint
    `dedicated=valkey:NoSchedule`) reserved 100% for Valkey data pods.
  - **Node system config** ([templates/gke.node-system-config.yml](templates/gke.node-system-config.yml)
    for `valkey-pool`, [templates/gke.system-pool-config.yml](templates/gke.system-pool-config.yml)
    for `default-pool`/`demo`): disables Transparent Huge Pages
    (`TRANSPARENT_HUGEPAGE_ENABLED_NEVER` / `DEFRAG_NEVER`), sets
    `vm.overcommit_memory=1`, `cpuManagerPolicy: static`, `cpuCFSQuota: false`,
    `allowedUnsafeSysctls: [net.core.somaxconn, net.ipv4.tcp_rmem, net.ipv4.tcp_wmem]`,
    `diskIoScheduler.nodeAttachedDiskIoScheduler: none`, and TCP/socket backlog
    tuning.
  - **Guaranteed QoS + exclusive CPU pinning**: each Valkey pod gets `3` integer
    pinned cores and `10Gi` RAM (`requests == limits`) on dedicated `c4-standard-4`
    nodes (1 Valkey pod/node via hard `podAntiAffinity`).
  - **Valkey 9.2.2 tuning**: async multi-threaded `io-threads 3`,
    `no-appendfsync-on-rewrite yes`, `repl-backlog-size 128mb`, `lazyfree-*`,
    `activedefrag yes`, `tcp-backlog 32768` (paired with pod-netns
    `net.core.somaxconn=32768` and 16 MiB `net.ipv4.tcp_rmem`/`tcp_wmem`), and
    `GKE Dataplane V2` (eBPF).
- **Multi-AZ HA or Single-Zone Ultra-Low-Latency (`SINGLE_ZONE=true`)**:
  - **Default (Multi-AZ)**: regional GKE cluster across 3 zones with
    `scheduling.zone.spread.shard: Required` (0% single-AZ shard loss), verified
    by `./bin/valkey.sh verify-topology`.
  - **Single-Zone Prod (`SINGLE_ZONE=true`)**: keeps the **regional 3-AZ HA
    control plane** (zero master-upgrade downtime, same management fee) while
    pinning all worker pools (`default-pool`, `valkey-pool`, `valkey-stress`)
    into `${ZONE}` for ultra-low same-AZ RTT and $0 cross-AZ traffic—keeping
    strict 1-Valkey-pod-per-node physical separation.
  - **Cluster-wide PDB + graceful failover**: operator-managed `Cluster` PDB and
    `terminationGracePeriodSeconds: 60` (`shutdown-on-sigterm failover`),
    running on GKE `regular` release channel with weekly off-peak maintenance
    windows and `max-surge=1, max-unavailable=0`.
- **Configurable End-to-End TLS (`TLS_ENABLED=true`)**:
  - Backed by `cert-manager` `v1.22.0` (`./bin/tls.sh install && ./bin/tls.sh setup`)
    with auto-rotated ECDSA certificates (live-reloaded by `valkey-operator`
    without restarts) or a BYO `valkey-tls` Secret (`ca.crt`, `tls.crt`, `tls.key`).
  - Automatically wired into `ValkeyCluster` (`spec.networking.tls`),
    `valkey-sentinel`, `valkey-standalone`, `bin/valkey.sh`, `bin/backup.sh`
    (mounts only `ca.crt`), `templates/restore.job.yml`, `bin/chaos.sh`, and
    `stress/run.sh`.
- **Safe Horizontal Elasticity**:
  - GKE Cluster Autoscaler (`BALANCED`) on `valkey-pool` paired with
    `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"` on Valkey pods:
    scale-out auto-provisions C4 nodes, active Valkey pods are never evicted by
    CA, and empty nodes are reclaimed after scale-in.
  - Valkey 9 atomic `CLUSTER MIGRATESLOTS` resharding via `./bin/valkey.sh scale <n>`
    with preflight health, open-slot, memory-headroom, and single-shard scale-in
    safety guards, plus `persistence.reclaimPolicy: Delete` backed by `Retain`
    Hyperdisk StorageClass.
- **Security, Observability, Replica-First Backups, Automated Restore & Chaos Drills**:
  - Private GKE nodes (Cloud Router + Cloud NAT + DNS control-plane endpoint),
    default-deny `NetworkPolicy` locking unauthenticated `cluster-bus` (`16379`)
    to cluster peers only, ACL with 30-day internal rotation, PSS `restricted`.
  - Single deduplicated GMP `PodMonitoring` + `Rules` SLO alerts.
  - Replica-first RDB backup CronJob (`roles/storage.objectCreator` write-only
    GCS resumable upload with `ifGenerationMatch=0`) + separate read-only
    `valkey-restore` identity (`roles/storage.objectViewer`) for automated
    cluster-aware restore (`--apply`).
  - Built-in chaos drills (`./bin/chaos.sh failover [--hard]` and `drain`) under
    live open-loop read/write traffic.

## Layout

```
├── Makefile                               # primary workflow targets
├── bin/
│   ├── config.sh                          # shared config, SINGLE_ZONE, TLS_ENABLED, context guard
│   ├── gke.sh                             # GKE cluster (system + tainted valkey-pool), NAT, CA, stress-pool
│   ├── tls.sh                             # optional cert-manager + Valkey PKI lifecycle
│   ├── operator.sh                        # official valkey-operator Helm lifecycle
│   ├── valkey.sh                          # deploy | scale | verify-topology | alerts | status | password | clean
│   ├── backup.sh                          # hardened GCS backup + automated cluster-aware restore
│   └── chaos.sh                           # live graceful/hard failover & node-drain chaos drills
├── templates/
│   ├── gke.node-system-config.yml         # kubelet static CPU, no-THP, allowedUnsafeSysctls, NVMe I/O
│   ├── gke.system-pool-config.yml         # minimal sysctl allowlist for default-pool & demo pool
│   ├── tls.certificates.yml               # cert-manager CA Issuer + auto-rotated valkey-tls Certificate
│   ├── operator.values.yml                # HA valkey-operator values (GKE API 443 + NodeLocal DNS)
│   ├── valkey.cluster.yml                 # PRIMARY: ValkeyCluster (3 shards + 3 replicas)
│   ├── valkey.sentinel.values.yml         # HA without sharding (3 data pods on valkey-pool + 3 Sentinels on default-pool)
│   ├── valkey.demo.values.yml             # single standalone node (dev/PoC)
│   ├── networkpolicy.cluster.yml          # default-deny NetPol locking 16379 to peers
│   ├── podmonitoring.yml                  # GKE Managed Prometheus scraping (deduplicated)
│   ├── alerts.rules.yml                   # GMP SLO alerting rules
│   ├── backup.cronjob.yml                 # nightly replica-first RDB → GCS (write-only resumable)
│   ├── restore.job.yml                    # cluster-aware RDB restore Job (read-only WI)
│   ├── storageclass.hyperdisk-retain.yml  # prod Hyperdisk Balanced (6000 IOPS / 280Mi/s, Retain)
│   └── storageclass.pd-balanced.yml       # demo pd-balanced (Delete)
└── stress/                                # Go load generator + HTML/JSON report (see stress/README.md)
```

## Prerequisites

- `gcloud`, `kubectl`, `helm` 3.8+ (OCI registry support for `cert-manager`)
- GKE **1.31+** (uses `regular` release channel by default)
- APIs enabled in the project (`cloudbuild` and `artifactregistry` only needed for `stress/`):

  ```bash
  gcloud services enable container.googleapis.com \
      cloudbuild.googleapis.com artifactregistry.googleapis.com
  ```

## Key Environment Variables

All defaults live in [bin/config.sh](bin/config.sh) and can be overridden via environment variables:

| Variable | Default (`prod`) | Purpose |
|---|---|---|
| `PROJECT_ID` | `GOOGLE_CLOUD_PROJECT` / `gcloud` default | Target GCP project |
| `REGION` / `ZONE` | `us-central1` / `${REGION}-a` | Cluster region and primary/single zone |
| `NODE_LOCATIONS` | *(auto 3 zones; `${ZONE}` if `SINGLE_ZONE=true`)* | Comma-separated zones for regional pools (e.g. zones with C4 capacity) |
| `PROFILE` | `prod` | `prod` (split system + tainted C4 `valkey-pool`) or `demo` (1× `e2-standard-4`) |
| `SINGLE_ZONE` | `false` | `true` pins all `prod` worker pools into `${ZONE}` behind a regional HA control plane |
| `TLS_ENABLED` / `TLS_SECRET_NAME` | `false` / `valkey-tls` | `TLS_ENABLED=true` enables end-to-end TLS using `TLS_SECRET_NAME` (`ca.crt`, `tls.crt`, `tls.key`) |
| `NETWORK` / `SUBNETWORK` / `CREATE_CLOUD_NAT` | `default` / *(auto)* / `true` | Custom/Shared VPC network and subnetwork (supports `--mtu=8896` VPCs; set `CREATE_CLOUD_NAT=false` if VPC already has Cloud NAT) |
| `NODE_SERVICE_ACCOUNT` | *(GCE default)* | Optional least-privilege IAM Service Account for GKE nodes |
| `GKE_RELEASE_CHANNEL` | `regular` | GKE release channel (`rapid`, `regular`, `stable`) |
| `MACHINE_TYPE` / `SYSTEM_MACHINE_TYPE` | `c4-standard-4` / `e2-standard-2` | Node machine types for `valkey-pool` and `default-pool` (`SYSTEM_DISK_SIZE=100` GiB) |
| `NUM_NODES` / `MIN_NODES` / `MAX_NODES` | `2` / `2` / `6` per zone (`6` / `6` / `18` if `SINGLE_ZONE=true`) | `valkey-pool` initial size and Cluster Autoscaler bounds |

## Quickstart (Multi-AZ Production Cluster)

```bash
export PROJECT_ID=my-project   # or rely on gcloud default
export REGION=us-central1      # optional, default
# Optional: restrict to zones with C4 capacity:
# export NODE_LOCATIONS=us-central1-a,us-central1-b,us-central1-c

make all              # = make gke + make operator + make cluster
make status
make verify-topology  # verify 16384 slots + distinct node & AZ per shard
make alerts           # install GMP alerting rules
make password         # prints the 'default' ACL password
```

## Single-Zone Production Mode (Ultra-Low Latency / Zero Cross-AZ Traffic)

Deploy the full bare-metal C4 + Hyperdisk + tainted `valkey-pool` stack inside a
single zone (`${ZONE}`, default `${REGION}-a`) behind a regional HA GKE control
plane:

```bash
export PROJECT_ID=my-project
export REGION=us-central1
export ZONE=us-central1-a
export SINGLE_ZONE=true

make all              # regional HA control plane + single-zone default-pool (2) & valkey-pool (6 C4)
make verify-topology  # asserts 16384 slots + distinct physical node per shard
```

## Enabling In-Transit TLS (`TLS_ENABLED=true`)

Provision auto-rotated certificates with `cert-manager` (or pre-create Secret
`valkey/valkey-tls` with keys `ca.crt`, `tls.crt`, `tls.key` from your corporate
CA / Google Cloud CAS):

```bash
export TLS_ENABLED=true

make gke              # create cluster (supports SINGLE_ZONE=true too)
make tls-install      # install cert-manager v1.22.0 onto default-pool
make tls-setup        # create CA Issuer + auto-rotated valkey-tls Certificate
make operator         # install HA valkey-operator onto default-pool
make cluster          # deploy ValkeyCluster with spec.networking.tls enabled
./bin/tls.sh status   # inspect certificate SANs and expiry
```

All scripts (`bin/valkey.sh`, `bin/backup.sh`, `bin/chaos.sh`, `stress/run.sh`)
auto-detect TLS on the live cluster and mount only `ca.crt` for client, backup,
and stress verification.

### Connecting from Inside the Cluster

Label client pods `app.kubernetes.io/part-of=valkey-client` so the cluster
`NetworkPolicy` admits them:

```bash
# Plaintext:
kubectl run valkey-cli --rm -it --restart=Never -n valkey \
  --labels="app.kubernetes.io/part-of=valkey-client" \
  --image=valkey/valkey:9.2.2-alpine \
  --env="VALKEYCLI_AUTH=$(./bin/valkey.sh password)" -- \
  valkey-cli -c -h valkey-cluster --no-auth-warning

# With TLS enabled (mounts only ca.crt from valkey-tls):
kubectl run valkey-cli --rm -it --restart=Never -n valkey \
  --labels="app.kubernetes.io/part-of=valkey-client" \
  --image=valkey/valkey:9.2.2-alpine \
  --overrides='{"spec":{"containers":[{"name":"valkey-cli","image":"valkey/valkey:9.2.2-alpine","stdin":true,"tty":true,"env":[{"name":"VALKEYCLI_AUTH","valueFrom":{"secretKeyRef":{"name":"valkey-secret","key":"default"}}}],"volumeMounts":[{"name":"tls-ca","mountPath":"/tls","readOnly":true}],"command":["valkey-cli","-c","-h","valkey-cluster.valkey.svc.cluster.local","--tls","--cacert","/tls/ca.crt","--no-auth-warning"]}],"volumes":[{"name":"tls-ca","secret":{"secretName":"valkey-tls","items":[{"key":"ca.crt","path":"ca.crt"}]}}]}}'
```

Application clients should use `valkey-cluster.valkey.svc.cluster.local:6379` as
the cluster seed address with cluster mode enabled (e.g. `redis.NewClusterClient`
in go-redis, `ValkeyCluster` in valkey-py).

> **Pure low-latency cache profile**: persistence (AOF + RDB with
> `no-appendfsync-on-rewrite yes`) is enabled by default. For pure in-memory
> cache workloads, uncomment the cache profile overrides in
> `templates/valkey.cluster.yml` (`appendonly: "no"`, `save: ""`,
> `maxmemory: "8589934592"`, `maxmemory-policy: "allkeys-lru"`).

## Demo Mode (Low-Cost Single-Zone)

One zonal `e2-standard-4` node in `us-central1-a` with `pd-balanced` storage and
a standalone Valkey 9.2.2 pod (no HA, no sharding, no operator required):

```bash
export PROJECT_ID=my-project
export PROFILE=demo

make demo-all         # = ./bin/gke.sh create demo + deploy demo
make status
make password

# Connect:
kubectl run valkey-cli --rm -it --restart=Never -n valkey \
  --image=valkey/valkey:9.2.2-alpine \
  --env="VALKEYCLI_AUTH=$(./bin/valkey.sh password)" -- \
  valkey-cli -h valkey-standalone --no-auth-warning ping

# Stress test:
make stress-build
make stress-run CONFIG=stress/config.demo.yaml
```

## Scaling (Horizontal Elasticity)

```bash
make scale N=5        # or: ./bin/valkey.sh scale 5
make verify-topology
```

- **Scale-out**: `bin/valkey.sh scale` validates cluster health and capacity
  against the `valkey-pool` Cluster Autoscaler ceiling, then patches `spec.shards`.
  New pods land on fresh C4 nodes auto-provisioned by CA, and `valkey-operator`
  rebalances slots atomically via Valkey 9 `CLUSTER MIGRATESLOTS`.
- **Scale-in**: drains slots off removed shards before deleting `ValkeyNode`s
  and their PVCs (`persistence.reclaimPolicy: Delete`), and CA reclaims the
  resulting empty nodes. `bin/valkey.sh scale` enforces 1 shard per scale-in
  step and >= 30% remaining memory headroom (pass `--force` only if intentional).
- **Vertical**: edit `resources` / `persistence.size` in `templates/valkey.cluster.yml`
  and re-run `./bin/valkey.sh deploy cluster` (preserves live `spec.shards`).

## Stress Testing

Run in-cluster benchmarks from a dedicated tainted load-generator node so client
CPU never competes with Valkey pods (auto-detects TLS; see
[stress/README.md](stress/README.md) for all knobs and HTML/JSON reports):

```bash
make stress-pool                                     # once: 1x C4 node in ${ZONE}
make stress-build                                    # Cloud Build → Artifact Registry
make stress-run                                      # Valkey Cluster (stress/config.yaml)
make stress-run CONFIG=stress/config.sentinel.yaml   # Valkey Sentinel HA
```

## Backups & Automated Restore (Replica-First RDB → GCS)

```bash
make backup-setup     # UBLA+PAP bucket + lifecycle + write-only backup WI + read-only restore WI
make backup-deploy    # nightly CronJob (03:00 UTC, runs on default-pool, auto-detects TLS)
make backup-run       # trigger immediate backup
./bin/backup.sh status

# Read-only inspection of a backup prefix:
./bin/backup.sh restore gs://$PROJECT_ID-valkey-backups/<timestamp>

# Automated cluster-aware restore (validates RDBs, replays all keys, data types & TTLs into live cluster):
make backup-restore PREFIX=gs://$PROJECT_ID-valkey-backups/<timestamp>
```

## Chaos Failover & Node-Drain Verification

Validate real failover behavior and error windows under continuous open-loop
read/write load (requires `make stress-pool stress-build` once; auto-detects TLS):

```bash
make chaos-failover       # graceful primary deletion (shutdown-on-sigterm failover)
make chaos-hard-failover  # forced SIGKILL crash (cluster-node-timeout automatic election)
make chaos-drain          # cordon & drain a primary's C4 node (PDB + Hyperdisk reattach)
```

## Performance Tuning Guide (Workload-Specific Knobs)

The default production profile is tuned as a universal bare-metal-class baseline
on `c4-standard-4` (3 shards × 2 pods, AOF + RDB persistence enabled,
`pipeline=1`, 100 concurrent clients):

- **Multi-AZ plaintext baseline** (live-measured): `~151k ops/s`, `p50 0.62 ms`,
  `p99 1.69 ms`, `p99.9 3.27 ms`, `max_fork 6.99 ms`.
- **Single-zone end-to-end TLS baseline** (live-measured): `~124k ops/s`,
  `p50 0.78 ms`, `p99 1.54 ms`, `p99.9 3.69 ms`, `max_fork 0.86 ms`.

Beyond this baseline, further tuning involves workload-specific trade-offs. Apply
only the knobs that match bottlenecks observed in your workload:

### Scenario Optimization Matrix

| Workload / Bottleneck | Recommended Change | Where to Configure | Expected Benefit | Trade-off / Requirement |
|---|---|---|---|---|
| **Pure in-memory cache** (no durability needed) | `appendonly: "no"`, `save: ""`, `maxmemory: "8589934592"` (80% of 10 GiB), `maxmemory-policy: "allkeys-lru"` (or `allkeys-lfu`) | `templates/valkey.cluster.yml` (`spec.config`) | Eliminates all `fork()`/CoW overhead & disk fsync; +33% usable memory per shard | Data is volatile across full-shard restarts |
| **AOF + replica GCS backup** (reduce primary fork jitter) | Keep `appendonly: "yes"` (Valkey 9 defaults to `aof-use-rdb-preamble yes`) + `bin/backup.sh` replica `BGSAVE`; set `save: ""` | `templates/valkey.cluster.yml` (`spec.config`) | Eliminates redundant periodic RDB `fork()` / CoW spikes on primaries; explicit replica `BGSAVE` still works | Relies on AOF + scheduled replica RDB backups for recovery |
| **Large values (> 1.4 KB), heavy pipelining (`MGET`/`MSET`), fast replication & resharding** | Create a custom GCP VPC with **Jumbo Frames (`--mtu=8896`)** and deploy into it via `NETWORK=<vpc> SUBNETWORK=<subnet>` | `gcloud compute networks create ... --mtu=8896` + `bin/gke.sh` env vars | GKE Dataplane V2 + C4 gVNIC inherit MTU 8896 onto pods; up to ~6× fewer packets/interrupts for large transfers, `repl-diskless-sync`, and `CLUSTER MIGRATESLOTS` | Keep clients and Valkey in the same 8896 VPC; allow ICMP PMTUD for 1460-MTU external paths |
| **Ultra-low single-zone tail latency** (`SINGLE_ZONE=true`) | Add `--placement-type=COMPACT` to `valkey-pool` creation (compatible with `--enable-autoscaling` on single-zone C4 pools, up to 1,500 nodes/group) | `bin/gke.sh` (`pool_args`) | Physically co-locates C4 VMs on nearby racks/ToR switches, lowering gossip, replication RTT, and `p99`/`p99.9` jitter | Single-zone only; rapid large scale-ups may face tighter zonal rack density |
| **Strict sub-ms `p99.9` SLA** (eliminate SMT sibling jitter) | Use `MACHINE_TYPE=c4-standard-8` (or larger) with `--threads-per-core=1` (disables Intel Hyper-Threading; immutable at pool creation) | `bin/gke.sh` (`pool_args`) + `bin/config.sh` | On `c4-standard-4` (2 physical cores × 2 SMT), pinned vCPUs `1–3` share 1 physical core with vCPU `0` (kubelet/Cilium/softirq). `c4-standard-8 --threads-per-core=1` gives 4 dedicated physical cores (3 pure cores for Valkey + 1 for OS) | Billed for the full machine shape (~2× compute cost per node) |
| **Read-heavy multi-AZ workloads** (cut RTT & cross-AZ egress cost) | Enable **`ReadOnly` + `RouteByLatency`** in your Valkey/Redis client (`go-redis`, Lettuce, Jedis, valkey-glide; also `read_only` / `route_by_latency` in `stress/config.yaml`) | Application client config | Routes reads to the same-AZ replica, cutting read latency ~40–50% (~0.5 ms cross-AZ RTT saved) and reducing cross-AZ traffic fees ($0.01/GB) by 50–80% | Eventual consistency (microsecond–millisecond replication lag) |
| **TLS handshake & crypto overhead** (`TLS_ENABLED=true`) | Set `tls-protocols: "TLSv1.3"` and keep `io-threads >= 3` (Valkey 8/9 offloads TLS handshakes & crypto to I/O threads) | `templates/valkey.cluster.yml` (`spec.config`) | 1-RTT TLS 1.3 handshakes + Intel C4 AES-NI/VAES hardware AEAD ciphers | Requires TLS 1.3-capable clients (Go 1.13+, Java 11+, Python 3.7+, OpenSSL 1.1.1+) |
| **High connection churn / burst sockets / older GKE 1.31–1.33** | Add `net.core.rmem_default: '262144'`, `net.core.wmem_default: '262144'`, `net.core.optmem_max: '65536'`, `net.netfilter.nf_conntrack_max: '524288'` (GKE >= 1.32); pass `--addons=NodeLocalDNS` on GKE 1.31–1.33 (default on >= 1.34.1); on client/stress pools set `net.ipv4.ip_local_port_range: '32768 60999'` | `templates/gke.node-system-config.yml` & `bin/gke.sh` | Faster socket buffer ramp-up on new connections, conntrack headroom for host/NAT churn, local DNS cache on older GKE; avoids GKE NodePort range `30000–32767` | Low risk; `nf_conntrack_max` requires GKE >= 1.32 |
| **Vertical large shards (`>= 48 vCPU`, multi-NUMA C4)** | Change `topologyManager.policy` to `single-numa-node`; add `--network-performance-configs=total-egress-bandwidth-tier=TIER_1` (scales 100 → 200 Gbps); scale `io-threads` up to `min(pinned_cores, 8)` (leave 1–2 cores for OS/forks) | `templates/gke.node-system-config.yml`, `bin/gke.sh`, `templates/valkey.cluster.yml` | Keeps Valkey memory & CPU within 1 NUMA domain and unlocks 200 Gbps egress on large shapes | `TIER_1` on C4 requires `>= 48 vCPU` (`c4-standard-48`+); additional network tier billing |
| **Write-heavy persistence (> 50 GiB/shard with AOF)** | Raise `provisioned-iops-on-create` (up to `500 × GiB`) and `provisioned-throughput-on-create` above default `6000 IOPS / 280 MiB/s` | `templates/storageclass.hyperdisk-retain.yml` | Prevents disk queueing during concurrent `appendfsync everysec` + AOF rewrite + RDB `BGSAVE` | Billed per provisioned IOPS and MiB/s |
| **Active defragmentation micro-stutters** | Set `active-defrag-cycle-min: "1"` and `active-defrag-cycle-max: "15"` (down from default `25`) | `templates/valkey.cluster.yml` (`spec.config`) | Bounds background defrag CPU budget under latency-sensitive bursts | Slower memory fragmentation reclamation |
| **Low-concurrency microsecond polling** | Set `net.core.busy_poll: '50'` and `net.core.busy_read: '50'` | `templates/gke.node-system-config.yml` (`linuxConfig.sysctl`) | Can shave 20–50 µs off p50/p99 by polling NIC Rx queues before sleeping | Burns continuous CPU and can reduce peak QPS under saturation; always A/B test |

### GKE Pitfalls & Anti-Patterns (Do Not Enable)

- **`net.ipv4.tcp_congestion_control: 'bbr'`**: Explicitly **unsupported when GKE Dataplane V2 is enabled**. Disabling Dataplane V2 (reverting to `iptables`) causes a major net regression, and default `cubic` already saturates low-loss sub-ms GCP VPC links.
- **`hostNetwork: true`**: Bypasses Kubernetes `NetworkPolicy` isolation (breaking port `16379` cluster-bus lockdown), conflicts with pod-scoped `securityContext.sysctls`, breaks Headless Service pod DNS assumptions, and causes host port collisions (`6379`/`16379`/`9121`). Unnecessary with Dataplane V2 eBPF.
- **`TIER_1` on `c4-standard-4` through `c4-standard-32`**: Not supported by GCE (`>= 48 vCPU` required on C4); `c4-standard-4` already provides 23 Gbps via gVNIC.
- **`io-threads-do-reads yes`**: Deprecated/no-op in Valkey 8 & 9—Valkey's redesigned async I/O threads automatically handle reads, writes, RESP parsing, and TLS whenever `io-threads > 1`.
- **Valkey 9 RDMA (`valkey-rdma.so`) / Multipath TCP (MPTCP)**: C4 VMs do not expose RoCEv2/InfiniBand RDMA (limited to AI/HPC A3 Ultra/A4/H4D shapes), and single-NIC gVNIC pods do not gain from MPTCP.

## Other Topologies

| Target | Template | Stack | When |
|---|---|---|---|
| `make cluster` | `templates/valkey.cluster.yml` | Official `valkey-operator` `ValkeyCluster` | Sharded dataset, horizontal elastic scale (default) |
| `make sentinel` | `templates/valkey.sentinel.values.yml` | Official `valkey/valkey` chart (3 data pods on `valkey-pool` + 3 Sentinels on `default-pool`) | HA without sharding, multi-key ops unrestricted |
| `make demo` | `templates/valkey.demo.values.yml` | Official `valkey/valkey` chart (standalone) | Dev/PoC |

For Sentinel password retrieval: `./bin/valkey.sh password sentinel` (ACL user
`sentinel`, separate from the Valkey data password `./bin/valkey.sh password default`).

## Teardown

```bash
./bin/valkey.sh clean          # delete workloads, keep PVCs and secret
./bin/valkey.sh clean --purge  # delete workloads, PVCs, backups, restore/stress jobs, secret — DATA LOSS
./bin/tls.sh uninstall --all   # optional: remove Valkey PKI and cert-manager
make destroy-cluster           # delete GKE cluster (all pools + Cloud NAT/Router)
```

Production topologies use `valkey-hyperdisk-retain` (`reclaimPolicy: Retain`), so
underlying GCE disks survive `--purge` as `Released` PVs; `clean --purge` prints
their disk handles for explicit `gcloud compute disks delete` once data is no
longer needed. If you also ran backups or stress builds, remove the optional
project-level resources (`gs://$PROJECT_ID-valkey-backups`, `valkey-backup` &
`valkey-restore` service accounts, and the `valkey-on-gke` Artifact Registry repo)
when decommissioning completely.
