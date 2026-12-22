# Valkey on GKE — official valkey-io/valkey-operator + bare-metal GKE tuning.
# Default topology is Valkey Cluster (sharded). See README.md.

.PHONY: all gke tls-install tls-setup operator cluster sentinel demo scale \
        verify-topology alerts status password backup-setup backup-deploy \
        backup-run backup-restore chaos-failover chaos-hard-failover chaos-drain \
        clean-valkey destroy-cluster clean demo-all demo-gke \
        stress-pool stress-build stress-run

# One-shot production: GKE (system pool + tainted C4 valkey-pool) + operator + Valkey Cluster
# Supports SINGLE_ZONE=true (single-AZ low-latency prod) and TLS_ENABLED=true (after make tls-install tls-setup).
all: gke operator cluster

gke:
	./bin/gke.sh create

# Optional cert-manager TLS PKI (for TLS_ENABLED=true)
tls-install:
	./bin/tls.sh install

tls-setup:
	./bin/tls.sh setup

# One-shot demo: single-zone E2 GKE + standalone Valkey
demo-all: demo-gke demo

demo-gke:
	./bin/gke.sh create demo

operator:
	./bin/operator.sh install

cluster:
	./bin/valkey.sh deploy cluster

sentinel:
	./bin/valkey.sh deploy sentinel

demo:
	./bin/valkey.sh deploy demo

# usage: make scale N=5
scale:
	./bin/valkey.sh scale $(N)

verify-topology:
	./bin/valkey.sh verify-topology

alerts:
	./bin/valkey.sh alerts

status:
	./bin/valkey.sh status

password:
	./bin/valkey.sh password

backup-setup:
	./bin/backup.sh setup

backup-deploy:
	./bin/backup.sh deploy

backup-run:
	./bin/backup.sh run

# usage: make backup-restore PREFIX=gs://<bucket>/<timestamp>
backup-restore:
	./bin/backup.sh restore "$(PREFIX)" --apply

# Chaos verification drills under live open-loop load
chaos-failover:
	./bin/chaos.sh failover

chaos-hard-failover:
	./bin/chaos.sh failover --hard

chaos-drain:
	./bin/chaos.sh drain

clean-valkey:
	./bin/valkey.sh clean

destroy-cluster:
	./bin/gke.sh clean

# Alias kept for symmetry; prefer destroy-cluster.
clean: destroy-cluster

# --- stress test (see stress/README.md) ---
# Dedicated tainted node for the load generator (required on the prod profile)
stress-pool:
	./bin/gke.sh stress-pool create

stress-build:
	./stress/run.sh build

# usage: make stress-run [CONFIG=stress/my.yaml]
stress-run:
	./stress/run.sh run $(CONFIG)
