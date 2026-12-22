# Valkey on GKE

Deploy, tune, harden, and elastically scale **Valkey 9.2 Cluster** on Google
Kubernetes Engine using the official
[valkey-io/valkey-operator](https://github.com/valkey-io/valkey-operator) and
[valkey-io/valkey-helm](https://github.com/valkey-io/valkey-helm) charts
(BSD-3-Clause).

Engineered for **bare-metal-class latency**, **multi-AZ (or ultra-low-latency
single-zone) production stability**, **optional end-to-end TLS**, and **safe
horizontal elasticity** on GKE.

## Architecture Highlights

- **Dedicated Data Pool & Bare-Metal GKE Tuning**:
  - **Physical workload isolation**: production clusters split into a
    lightweight `default-pool` (`e2-standard-2` for `kube-dns`, GMP,
    `valkey-operator`, `cert-manager`, Sentinel quorum pods, and backup/restore
    Jobs) and a dedicated tainted `valkey-pool` (`c4-standard-4`,
    `workload=valkey`, taint `dedicated=valkey:NoSchedule`) reserved 100% for
    Valkey data pods.
  - **Node system config** ([templates/gke.node-system-config.yml](templates/gke.node-system-config.yml)):
    disables Transparent Huge Pages (`TRANSPARENT_HUGEPAGE_ENABLED_NEVER` /
    `DEFRAG_NEVER`), sets `vm.overcommit_memory=1`, `cpuManagerPolicy: static`,
    `cpuCFSQuota: false`, `allowedUnsafeSysctls: [net.core.somaxconn]`,
    `diskIoScheduler.nodeAttachedDiskIoScheduler: none`, and TCP/socket backlog
    tuning.
  - **Guaranteed QoS + exclusive CPU pinning**: each Valkey pod gets `3` integer
    pinned cores and `10Gi` RAM (`requests == limits`) on dedicated `c4-standard-4`
    nodes (1 Valkey pod/node via hard `podAntiAffinity`).
  - **Valkey 9.2.2 tuning**: async multi-threaded `io-threads 3`,
    `no-appendfsync-on-rewrite yes`, `repl-backlog-size 128mb`, `lazyfree-*`,
    `activedefrag yes`, `tcp-backlog 32768` (paired with pod
    `net.core.somaxconn=32768`), and `GKE Dataplane V2` (eBPF).
- **Multi-AZ HA or Single-Zone Ultra-Low-Latency (`SINGLE_ZONE=true`)**:
  - **Default (Multi-AZ)**: regional GKE cluster across 3 zones with
    `scheduling.zone.spread.shard: Required` (0% single-AZ shard loss), verified
    by `./bin/valkey.sh verify-topology`.
  - **Single-Zone Prod (`SINGLE_ZONE=true`)**: keeps the **regional 3-AZ HA
    control plane** (zero master-upgrade downtime, same $0.10/hr fee) while
    pinning all worker pools (`default-pool`, `valkey-pool`, `valkey-stress`)
    into `${ZONE}` for ~0.15ms same-AZ RTT and $0 cross-AZ traffic—keeping
    strict 1-Valkey-pod-per-node physical separation.
  - **Cluster-wide PDB + graceful failover**: operator-managed `Cluster` PDB and
    `terminationGracePeriodSeconds: 60` (`CLUSTER FAILOVER` on `SIGTERM`),
    running on GKE `regular` release channel with weekly off-peak maintenance
    windows and `max-surge=1, max-unavailable=0`.
- **Configurable End-to-End TLS (`TLS_ENABLED=true`)**:
  - Backed by `cert-manager` (`./bin/tls.sh install && ./bin/tls.sh setup`) with
    auto-rotated ECDSA certificates (live-reloaded by `valkey-operator` without
    restarts) or a BYO `valkey-tls` Secret (`ca.crt`, `tls.crt`, `tls.key`).
  - Automatically wired into `ValkeyCluster`, `valkey-sentinel`, `valkey-standalone`,
    `bin/valkey.sh`, `bin/backup.sh` (backup mounts only `ca.crt`),
    `templates/restore.job.yml`, and `stress/run.sh`.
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
    resumable upload with `ifGenerationMatch=0`) + separate read-only
    `valkey-restore` identity for automated cluster-aware restore (`--apply`).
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
│   ├── tls.certificates.yml               # cert-manager CA Issuer + auto-rotated valkey-tls Certificate
│   ├── operator.values.yml                # HA valkey-operator values (GKE API 443 + NodeLocal DNS)
│   ├── valkey.cluster.yml                 # PRIMARY: ValkeyCluster (3 shards + 3 replicas)
│   ├── valkey.sentinel.values.yml         # HA without sharding (3 data pods on valkey-pool + 3 Sentinels on system-pool)
│   ├── valkey.demo.values.yml             # single standalone node (dev/PoC)
│   ├── networkpolicy.cluster.yml          # default-deny NetPol locking 16379 to peers
│   ├── podmonitoring.yml                  # GKE Managed Prometheus scraping (deduplicated)
│   ├── alerts.rules.yml                   # GMP SLO alerting rules
│   ├── backup.cronjob.yml                 # nightly replica-first RDB → GCS (write-only resumable)
│   ├── restore.job.yml                    # cluster-aware RDB restore Job (read-only WI)
│   ├── storageclass.hyperdisk-retain.yml  # prod Hyperdisk Balanced (6000 IOPS / 280Mi/s, Retain)
│   └── storageclass.pd-balanced.yml       # demo pd-balanced (Delete)
└── stress/                                # Go load generator + HTML/JSON report
```

## Prerequisites

- `gcloud`, `kubectl`, `helm` 3.8+ (OCI support for `cert-manager`)
- GKE **1.31+** (uses `regular` release channel by default)
- APIs enabled in the project (`cloudbuild` and `artifactregistry` only needed for `stress/`):

  ```bash
  gcloud services enable container.googleapis.com \
      cloudbuild.googleapis.com artifactregistry.googleapis.com
  ```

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

make all              # creates regional control plane + single-zone system & valkey-pool (6 C4 nodes)
make verify-topology  # asserts 16384 slots + distinct physical node per shard
```

## Enabling In-Transit TLS (`TLS_ENABLED=true`)

Provision auto-rotated certificates with `cert-manager` (or pre-create Secret
`valkey/valkey-tls` with keys `ca.crt`, `tls.crt`, `tls.key` from your corporate
CA / Google Cloud CAS):

```bash
export TLS_ENABLED=true

make tls-install      # installs cert-manager v1.22.0 onto system-pool
make tls-setup        # creates CA Issuer + auto-rotated valkey-tls Certificate
make cluster          # deploys ValkeyCluster with spec.networking.tls enabled
./bin/tls.sh status   # inspect certificate SANs and expiry
```

All scripts (`bin/valkey.sh`, `bin/backup.sh`, `bin/chaos.sh`, `stress/run.sh`)
auto-detect TLS on the live cluster and mount only `ca.crt` for client/backup/stress
verification.

Connect from inside the cluster (label client pods `app.kubernetes.io/part-of=valkey-client` so the `NetworkPolicy` admits them):

```bash
# Plaintext:
kubectl run valkey-cli --rm -it --restart=Never -n valkey \
  --labels="app.kubernetes.io/part-of=valkey-client" \
  --image=valkey/valkey:9.2.2-alpine -- \
  valkey-cli -c -h valkey-cluster -a "$(./bin/valkey.sh password)"
```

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

## Backups & Automated Restore (Replica-First RDB → GCS)

```bash
make backup-setup     # UBLA+PAP bucket + lifecycle + write-only backup WI + read-only restore WI
make backup-deploy    # nightly CronJob (03:00 UTC, auto-detects TLS)
make backup-run       # trigger immediate backup
./bin/backup.sh status

# Read-only inspection of a backup prefix:
./bin/backup.sh restore gs://$PROJECT_ID-valkey-backups/<timestamp>

# Automated cluster-aware restore (validates RDBs, replays all keys & TTLs into live cluster):
make backup-restore PREFIX=gs://$PROJECT_ID-valkey-backups/<timestamp>
```

## Chaos Failover & Node-Drain Verification

Validate real failover behavior and error windows under continuous open-loop
read/write load (requires `make stress-pool stress-build` once):

```bash
make chaos-failover       # graceful primary deletion (shutdown-on-sigterm failover)
make chaos-hard-failover  # forced SIGKILL crash (cluster-node-timeout automatic election)
make chaos-drain          # cordon & drain a primary's C4 node (PDB + Hyperdisk reattach)
```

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
make destroy-cluster           # delete GKE cluster (all pools + Cloud NAT/Router)
```

Production topologies use `valkey-hyperdisk-retain` (`reclaimPolicy: Retain`), so
underlying GCE disks survive `--purge` as `Released` PVs; `clean --purge` prints
their disk handles for explicit deletion once data is no longer needed.
