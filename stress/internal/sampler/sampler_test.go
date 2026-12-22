package sampler

import (
	"context"
	"testing"
	"time"

	"github.com/alicebob/miniredis/v2"
	"github.com/redis/go-redis/v9"
)

const infoFixture = "# Server\r\nvalkey_version:9.2.2\r\nrun_id:abcdef0123456789\r\n\r\n# Clients\r\nconnected_clients:12\r\n\r\n# Memory\r\nused_memory:1048576\r\nused_memory_rss:2097152\r\nmem_fragmentation_ratio:1.25\r\n\r\n# Persistence\r\nrdb_bgsave_in_progress:1\r\naof_rewrite_in_progress:0\r\n\r\n# Stats\r\ntotal_net_input_bytes:100\r\ntotal_net_output_bytes:200\r\ninstantaneous_ops_per_sec:4321\r\nrejected_connections:2\r\nlatest_fork_usec:750\r\nevicted_keys:3\r\nkeyspace_hits:90\r\nkeyspace_misses:10\r\n\r\n# Replication\r\nrole:master\r\nconnected_slaves:1\r\n\r\n# CPU\r\nused_cpu_sys:12.5\r\nused_cpu_user:34.25\r\n\r\n# Keyspace\r\ndb0:keys=12345,expires=10,avg_ttl=0\r\n"

func TestParseInfo(t *testing.T) {
	f := ParseInfo(infoFixture)
	want := ServerFields{
		Role:                  "master",
		RunID:                 "abcdef01",
		UsedMemory:            1048576,
		UsedMemoryRSS:         2097152,
		MemFragmentationRatio: 1.25,
		OpsPerSec:             4321,
		ConnectedClients:      12,
		ConnectedReplicas:     1,
		RejectedConnections:   2,
		LatestForkUsec:        750,
		RDBBgsaveInProgress:   1,
		AOFRewriteInProgress:  0,
		UsedCPUSys:            12.5,
		UsedCPUUser:           34.25,
		KeyspaceHits:          90,
		KeyspaceMisses:        10,
		EvictedKeys:           3,
		NetInBytes:            100,
		NetOutBytes:           200,
		Keys:                  12345,
	}
	if f != want {
		t.Fatalf("ParseInfo =\n%+v\nwant:\n%+v", f, want)
	}
}

func TestRunEmitsSamplesAndCloses(t *testing.T) {
	srv := miniredis.RunT(t)
	srv.Set("k", "v")
	client := redis.NewClient(&redis.Options{Addr: srv.Addr()})
	defer client.Close()
	ctx, cancel := context.WithCancel(context.Background())
	ch := Run(ctx, client, 20*time.Millisecond, srv.Addr())
	var got []Sample
	timeout := time.After(2 * time.Second)
	for len(got) < 3 {
		select {
		case s := <-ch:
			got = append(got, s)
		case <-timeout:
			t.Fatalf("only %d samples", len(got))
		}
	}
	cancel()
	for range ch { // drains until close
	}
	if got[0].Addr != srv.Addr() || got[0].NodeID != srv.Addr() {
		t.Errorf("sample identity = %+v", got[0])
	}
	if got[0].Err == "" && got[0].Fields.Keys != 1 {
		t.Errorf("Keys = %d, want 1 (DBSIZE fallback)", got[0].Fields.Keys)
	}
}
