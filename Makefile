# Valkey on GKE — official valkey-io/valkey-operator + bare-metal GKE tuning.
# Default topology is Valkey Cluster (sharded). See README.md.

.PHONY: all gke operator cluster sentinel demo scale verify-topology alerts \
        status password backup-setup backup-deploy backup-run clean-valkey \
        destroy-cluster clean demo-all demo-gke stress-pool stress-build stress-run

# One-shot production: regional C4 GKE (Dataplane V2 + kernel tuning + CA) + operator + Valkey Cluster
all: gke operator cluster

gke:
	./bin/gke.sh create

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
