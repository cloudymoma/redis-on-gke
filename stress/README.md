# redis-stress (Valkey / Redis Load Generator)

Standalone Go load generator for the Valkey deployments in this repo. One YAML
file drives it; the output is a self-contained `report.html` (embedded Chart.js,
no external assets) and a `report.json` twin.

## Quick start (in-cluster)

    make stress-pool                                     # once: dedicated load-generator node (prod profile)
    make stress-build                                    # Cloud Build → Artifact Registry, writes stress/.image
    make stress-run                                      # Valkey Cluster: uses stress/config.yaml
    make stress-run CONFIG=stress/config.sentinel.yaml   # Valkey Sentinel HA
    make stress-run CONFIG=stress/config.demo.yaml       # Demo standalone

The Job runs on the `valkey-stress` node pool (`./bin/gke.sh stress-pool
create`): one node in `${ZONE}` with the taint `dedicated=valkey-stress:NoSchedule`,
using Guaranteed QoS so the load generator never competes with Valkey pods and
never suffers client-side CFS jitter. The Job pod carries the
`app.kubernetes.io/part-of: valkey-client` label required by the cluster
`NetworkPolicy`.

> Note: the single stress node sits in `${ZONE}`. In multi-AZ mode, traffic to
> shards in the other two zones includes cross-zone RTT (realistic for a zonal
> app); in `SINGLE_ZONE=true` mode, all Valkey pods and the stress node share
> `${ZONE}` for same-AZ RTT. Delete the pool when done:
> `./bin/gke.sh stress-pool delete`.

`run.sh run` checks `kubectl` context alignment, creates an ephemeral ConfigMap,
launches the Job in `valkey` with `VALKEY_PASSWORD` and `SENTINEL_PASSWORD`
injected from `valkey-secret`, streams logs (auto-reconnecting on long-test API
stream timeouts), copies the report to `stress/reports/<timestamp>/`, and cleans
up. When `TLS_ENABLED=true` or TLS is active on the live target (`ValkeyCluster`,
`valkey-sentinel`, or `valkey-standalone`), `run.sh run` automatically mounts
**only** `ca.crt` from `valkey-tls` at `/tls/ca.crt` (never `tls.key`) and
injects `tls: true` + `tls_ca_cert: /tls/ca.crt` into the ephemeral job
ConfigMap without modifying your checked-in YAML file.

For chaos failover and node-drain drills driven by this load generator, see
`../bin/chaos.sh` (`make chaos-failover`, `make chaos-hard-failover`,
`make chaos-drain`).

## Local use (standalone only)

Cluster and sentinel modes hand out pod DNS/IPs that are unreachable outside the
cluster. For the demo standalone topology:

    kubectl port-forward -n valkey svc/valkey-standalone 6379:6379 &
    export VALKEY_PASSWORD="$(./bin/valkey.sh password)"
    sed 's|valkey-standalone:6379|127.0.0.1:6379|' stress/config.demo.yaml > stress/local.yaml
    cd stress && go run ./cmd/redis-stress -config local.yaml -out ./out

## Configuration

See `config.yaml`; every field has a default. Key knobs:

| Field | Meaning |
|---|---|
| `target.mode`, `addrs`, `sentinel_master` | `cluster`, `standalone`, or `sentinel` |
| `target.username`, `password_env`, `sentinel_username`, `sentinel_password_env` | ACL usernames & env var names for data & Sentinel passwords |
| `target.tls`, `tls_ca_cert` | TLS + optional custom CA PEM path (auto-injected by `run.sh` when cluster TLS is active) |
| `target.max_retries`, `read_only`, `route_by_latency` | Retry control (`-1` disables) and replica read routing |
| `workload.concurrency` | Worker goroutines |
| `workload.pipeline` | Commands per round trip; latency is recorded once per round trip |
| `workload.read_ratio` | GET share, rest SET |
| `workload.key_space`, `key_distribution`, `zipf_s` | Key range and skew |
| `workload.preload`, `ttl` | Parallel pipelined preload (honours TTL) |
| `workload.rate_limit` | Target ops/s using per-worker open-loop pacing (eliminates Coordinated Omission and limiter lock contention); `0` = unlimited |
| `metrics.server_interval` | `INFO` sampling period per primary |

## Report contents

Summary tiles (including **Max fork** latency and detected **Failovers** across
both Sentinel/Standalone `run_id` changes and Cluster primary-node swaps),
config echo, throughput over time, latency percentiles over time, round-trip
latency distribution, errors per interval and by class, per-node ops/s, keys,
used/RSS memory, fragmentation ratio, max fork latency, replicas, clients, and
failover-safe hit ratio.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | completed (or stopped by signal), report written |
| 2 | invalid config |
| 3 | preflight ping or preload failed |
| 4 | aborted: no successful commands for 10 intervals (report still written) |
| 5 | could not write the report |

## Development

    cd stress && go vet ./... && go test -race ./...
