# Valkey on GKE

Deploy, tune, and elastically scale **Valkey 9.2 Cluster** on Google Kubernetes
Engine using the official
[valkey-io/valkey-operator](https://github.com/valkey-io/valkey-operator) and
[valkey-io/valkey-helm](https://github.com/valkey-io/valkey-helm) charts
(BSD-3-Clause).

Engineered for **bare-metal-class latency**, **multi-AZ production stability**,
and **safe horizontal elasticity** on GKE.

## Architecture Highlights

- **Bare-Metal Performance on GKE**:
  - Node system config ([templates/gke.node-system-config.yml](templates/gke.node-system-config.yml)):
    disables Transparent Huge Pages (`TRANSPARENT_HUGEPAGE_ENABLED_NEVER` /
    `DEFRAG_NEVER`), sets `vm.overcommit_memory=1`, `cpuManagerPolicy: static`,
    `cpuCFSQuota: false`, `diskIoScheduler.nodeAttachedDiskIoScheduler: none`,
    and TCP/socket backlog tuning.
  - **Guaranteed QoS + exclusive CPU pinning**: each Valkey pod gets `3` integer
    pinned cores and `10Gi` RAM (`requests == limits`) on dedicated `c4-standard-4`
    nodes (1 Valkey pod/node via hard `podAntiAffinity`).
  - **Valkey 9.2.2 tuning**: async multi-threaded `io-threads 3`, `no-appendfsync-on-rewrite yes`,
    `repl-backlog-size 128mb`, `lazyfree-*`, `activedefrag yes`, `tcp-backlog 32768`
    (paired with pod `net.core.somaxconn=32768`), and `GKE Dataplane V2` (eBPF).
- **Multi-AZ Stability & High Availability**:
  - **Zero single-AZ shard loss**: `scheduling.zone.spread.shard: Required`
    guarantees every shard's primary and replica reside in **different zones**,
    backed by `./bin/valkey.sh verify-topology`.
  - **Cluster-wide PDB + graceful failover**: operator-managed `Cluster` PDB and
    `terminationGracePeriodSeconds: 60` (`CLUSTER FAILOVER` on `SIGTERM`),
    running on GKE `regular` release channel with weekly off-peak maintenance
    windows and `max-surge=1, max-unavailable=0`.
  - **Stable Hostname cluster discovery**: `preferredEndpointType: Hostname`
    prevents stale Pod IP churn across restarts.
  - **HA Operator**: 2 replicas with leader election, PDB, zone spread,
    namespace-scoped RBAC, and NetworkPolicy.
- **Safe Horizontal Elasticity**:
  - GKE Cluster Autoscaler (`min=2`, `max=6` nodes/zone, `location-policy=BALANCED`)
    paired with `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"` on
    Valkey pods: scale-out automatically provisions new C4 nodes, active Valkey
    pods are never evicted by CA, and empty nodes are reclaimed after scale-in.
  - Valkey 9 atomic `CLUSTER MIGRATESLOTS` resharding via `./bin/valkey.sh scale <n>`
    with preflight health, open-slot, memory-headroom, and single-shard scale-in
    safety guards, plus `persistence.reclaimPolicy: Delete` (preventing stale
    `nodes.conf` on scale-in → scale-out) backed by `Retain` Hyperdisk StorageClass.
- **Security, Observability & Replica-First Backups**:
  - Private GKE nodes (with Cloud Router + Cloud NAT), default-deny `NetworkPolicy`
    locking unauthenticated `cluster-bus` (`16379`) to cluster peers only, ACL
    with 30-day automatic internal credential rotation, PSS `restricted` containers.
  - GKE Managed Service for Prometheus (`PodMonitoring` + `Rules` SLO alerts).
  - Dynamic `CLUSTER NODES` backup CronJob streaming RDBs from **healthy replicas**
    with 16384-slot coverage assertion, `valkey-check-rdb` verification, and
    write-only (`roles/storage.objectCreator`) GCS upload with UBLA + PAP + lifecycle.

## Layout

```
├── Makefile                               # primary workflow targets
├── bin/
│   ├── config.sh                          # shared config + kubectl context guard
│   ├── gke.sh                             # GKE cluster, Cloud NAT, CA, stress-pool
│   ├── operator.sh                        # official valkey-operator Helm lifecycle
│   ├── valkey.sh                          # deploy | scale | verify-topology | alerts | status | password | clean
│   └── backup.sh                          # hardened GCS backups: setup | deploy | run | status | restore
├── templates/
│   ├── gke.node-system-config.yml         # kubelet static CPU, no-THP, sysctl, NVMe I/O
│   ├── operator.values.yml                # HA valkey-operator values
│   ├── valkey.cluster.yml                 # PRIMARY: ValkeyCluster (3 shards + 3 replicas)
│   ├── valkey.sentinel.values.yml         # HA without sharding (valkey/valkey chart + Sentinel)
│   ├── valkey.demo.values.yml             # single standalone node (dev/PoC)
│   ├── networkpolicy.cluster.yml          # default-deny NetPol locking 16379 to peers
│   ├── podmonitoring.yml                  # GKE Managed Prometheus scraping
│   ├── alerts.rules.yml                   # GMP SLO alerting rules
│   ├── backup.cronjob.yml                 # nightly replica-first RDB → GCS
│   ├── storageclass.hyperdisk-retain.yml  # prod Hyperdisk Balanced (6000 IOPS / 280Mi/s, Retain)
│   └── storageclass.pd-balanced.yml       # demo pd-balanced (Delete)
└── stress/                                # Go load generator + HTML/JSON report
```

## Prerequisites

- `gcloud`, `kubectl`, `helm` 3.5+
- GKE **1.31+** (uses `regular` release channel by default — no `rapid` required)
- APIs enabled in the project (`cloudbuild` and `artifactregistry` only needed for `stress/`):

  ```bash
  gcloud services enable container.googleapis.com \
      cloudbuild.googleapis.com artifactregistry.googleapis.com
  ```

## Quickstart (Cluster Mode)

```bash
export PROJECT_ID=my-project   # or rely on gcloud default
export REGION=us-central1      # optional, default

make all              # = make gke + make operator + make cluster
make status
make verify-topology  # verify 16384 slots + distinct node & AZ per shard
make alerts           # install GMP alerting rules
make password         # prints the 'default' ACL password
```

Connect from inside the cluster (label client pods `app.kubernetes.io/part-of=valkey-client` so the `NetworkPolicy` admits them):

```bash
kubectl run valkey-cli --rm -it --restart=Never -n valkey \
  --labels="app.kubernetes.io/part-of=valkey-client" \
  --image=valkey/valkey:9.2.2-alpine -- \
  valkey-cli -c -h valkey-cluster -a "$(./bin/valkey.sh password)"
```

Application clients should use `valkey-cluster.valkey.svc:6379` as the cluster
seed address with cluster mode enabled (e.g. `redis.NewClusterClient` in
go-redis, `ValkeyCluster` / `RedisCluster` in valkey-py).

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

Connect:

```bash
kubectl run valkey-cli --rm -it --restart=Never -n valkey \
  --image=valkey/valkey:9.2.2-alpine -- \
  valkey-cli -h valkey-standalone -a "$(./bin/valkey.sh password)" ping
```

Stress test:

```bash
make stress-build
make stress-run CONFIG=stress/config.demo.yaml
```

Tear down:

```bash
./bin/valkey.sh clean --purge
make destroy-cluster
```

## Scaling (Horizontal Elasticity)

```bash
make scale N=5        # or: ./bin/valkey.sh scale 5
make verify-topology
```

- **Scale-out**: `bin/valkey.sh scale` validates cluster health and capacity against
  the Cluster Autoscaler ceiling, then patches `spec.shards`. New pods land on
  fresh C4 nodes auto-provisioned by CA, and `valkey-operator` rebalances slots
  atomically via Valkey 9 `CLUSTER MIGRATESLOTS`.
- **Scale-in**: drains slots off removed shards before deleting `ValkeyNode`s and
  their PVCs (`persistence.reclaimPolicy: Delete`), and CA automatically reclaims
  the resulting empty nodes. `bin/valkey.sh scale` enforces 1 shard per scale-in
  step and >= 30% remaining memory headroom (pass `--force` only if intentional).
- **Vertical**: edit `resources` / `persistence.size` in `templates/valkey.cluster.yml`
  and re-run `./bin/valkey.sh deploy cluster` (preserves live `spec.shards`).

## Backups & Restore (Replica-First RDB → GCS)

```bash
make backup-setup     # UBLA+PAP bucket + lifecycle + write-only GSA + Workload Identity
make backup-deploy    # nightly CronJob (03:00 UTC)
make backup-run       # trigger immediate backup
./bin/backup.sh status
./bin/backup.sh restore gs://$PROJECT_ID-valkey-backups/<timestamp>
```

## Other Topologies

| Target | Template | Stack | When |
|---|---|---|---|
| `make cluster` | `templates/valkey.cluster.yml` | Official `valkey-operator` `ValkeyCluster` | Sharded dataset, horizontal elastic scale (default) |
| `make sentinel` | `templates/valkey.sentinel.values.yml` | Official `valkey/valkey` chart (3 replicas + 3 Sentinels) | HA without sharding, multi-key ops unrestricted |
| `make demo` | `templates/valkey.demo.values.yml` | Official `valkey/valkey` chart (standalone) | Dev/PoC |

For Sentinel password retrieval: `./bin/valkey.sh password sentinel` (separate
from the Valkey data password `./bin/valkey.sh password default`).

## Teardown

```bash
./bin/valkey.sh clean          # delete workloads, keep PVCs and secret
./bin/valkey.sh clean --purge  # delete workloads, PVCs, backups, stress jobs, secret — DATA LOSS
make destroy-cluster           # delete GKE cluster (and Cloud NAT/Router)
```

Production topologies use `valkey-hyperdisk-retain` (`reclaimPolicy: Retain`), so
underlying GCE disks survive `--purge` as `Released` PVs; `clean --purge` prints
their disk handles for explicit deletion once data is no longer needed.
