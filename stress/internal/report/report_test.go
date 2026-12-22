package report

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"redis-stress/internal/config"
	"redis-stress/internal/metrics"
	"redis-stress/internal/sampler"
	"redis-stress/internal/workload"
)

func fixture() Result {
	t0 := time.Date(2026, 9, 2, 10, 0, 0, 0, time.UTC)
	pct := func(p50, p99 float64) metrics.Percentiles {
		return metrics.Percentiles{Values: map[string]float64{"p50": p50, "p99": p99, "p99.9": p99 * 2}, Max: p99 * 3, Mean: p50, Count: 10}
	}
	client := metrics.ClientResult{
		Start: t0, End: t0.Add(2 * time.Second),
		Snapshots: []metrics.Snapshot{
			{At: t0.Add(time.Second), Elapsed: 1, Seconds: 1,
				Ops:     map[workload.Op]int64{workload.OpGet: 800, workload.OpSet: 200},
				Errors:  map[metrics.ErrorClass]int64{metrics.ErrTimeout: 1},
				Latency: map[workload.Op]metrics.Percentiles{workload.OpGet: pct(500, 2000), workload.OpSet: pct(600, 2500), metrics.OpAll: pct(520, 2100)}},
			{At: t0.Add(2 * time.Second), Elapsed: 2, Seconds: 1,
				Ops:     map[workload.Op]int64{workload.OpGet: 900, workload.OpSet: 100},
				Errors:  map[metrics.ErrorClass]int64{},
				Latency: map[workload.Op]metrics.Percentiles{workload.OpGet: pct(400, 1800), workload.OpSet: pct(500, 2200), metrics.OpAll: pct(420, 1900)}},
		},
		Histogram:   []metrics.HistBucket{{UpperMicros: 1000, Count: 1500}, {UpperMicros: 5000, Count: 500}},
		TotalOps:    map[workload.Op]int64{workload.OpGet: 1700, workload.OpSet: 300},
		TotalErrors: map[metrics.ErrorClass]int64{metrics.ErrTimeout: 1},
		Overall:     map[workload.Op]metrics.Percentiles{workload.OpGet: pct(450, 1900), workload.OpSet: pct(550, 2400)},
		OverallAll:  pct(470, 2000),
	}
	samples := []sampler.Sample{
		{At: t0, NodeID: "10.0.0.1:6379", Addr: "10.0.0.1:6379", Fields: sampler.ServerFields{Role: "master", RunID: "aaaa1111", UsedMemory: 1 << 20, UsedMemoryRSS: 2 << 20, MemFragmentationRatio: 1.1, LatestForkUsec: 800, OpsPerSec: 500, ConnectedClients: 50, ConnectedReplicas: 1, KeyspaceHits: 100, KeyspaceMisses: 0, Keys: 1000}},
		{At: t0.Add(2 * time.Second), NodeID: "10.0.0.1:6379", Addr: "10.0.0.1:6379", Fields: sampler.ServerFields{Role: "master", RunID: "aaaa1111", UsedMemory: 2 << 20, UsedMemoryRSS: 3 << 20, MemFragmentationRatio: 1.15, LatestForkUsec: 1500, OpsPerSec: 1000, ConnectedClients: 50, ConnectedReplicas: 1, KeyspaceHits: 190, KeyspaceMisses: 10, Keys: 1000}},
		{At: t0.Add(-time.Minute), NodeID: "old", Addr: "old"},
	}
	meta := Meta{Title: "fixture <run>", Version: "test", Start: t0, End: t0.Add(2 * time.Second), DurationS: 2, PreloadS: 0.5, ExitReason: "completed", GeneratedAt: t0}
	return Build(meta, config.Default(), client, samples)
}

func TestBuildSummary(t *testing.T) {
	r := fixture()
	s := r.Summary
	if s.TotalOps != 2000 || s.MeanOpsPerSec != 1000 || s.TotalErrors != 1 {
		t.Errorf("summary counts = %+v", s)
	}
	if s.P50Micros != 470 || s.P99Micros != 2000 || s.P999Micros != 4000 || s.MaxMicros != 6000 {
		t.Errorf("summary latency = %+v", s)
	}
	if s.MaxForkMicros != 1500 || s.Failovers != 0 {
		t.Errorf("fork/failover = %+v", s)
	}
	if s.HitRatio < 0.89 || s.HitRatio > 0.91 {
		t.Errorf("hit ratio = %v, want 0.9", s.HitRatio)
	}
	if len(r.Server) != 1 || r.Server[0].Role != "master" || len(r.Server[0].Samples) != 2 {
		t.Errorf("server series = %+v (samples before start must be dropped)", r.Server)
	}
}

func TestHitRatioHandlesRunIDFailover(t *testing.T) {
	t0 := time.Date(2026, 9, 2, 12, 0, 0, 0, time.UTC)
	node := "valkey-sentinel-sentinel:26379"
	samples := []sampler.Sample{
		// Old primary (RunID=old1): +90 hits, +10 misses
		{At: t0, NodeID: node, Addr: node, Fields: sampler.ServerFields{RunID: "old1", KeyspaceHits: 1000, KeyspaceMisses: 100}},
		{At: t0.Add(time.Second), NodeID: node, Addr: node, Fields: sampler.ServerFields{RunID: "old1", KeyspaceHits: 1090, KeyspaceMisses: 110}},
		// Failover to new primary (RunID=new2) whose counters start low: +90 hits, +10 misses
		{At: t0.Add(2 * time.Second), NodeID: node, Addr: node, Fields: sampler.ServerFields{RunID: "new2", KeyspaceHits: 10, KeyspaceMisses: 0}},
		{At: t0.Add(3 * time.Second), NodeID: node, Addr: node, Fields: sampler.ServerFields{RunID: "new2", KeyspaceHits: 100, KeyspaceMisses: 10}},
	}
	meta := Meta{Start: t0, End: t0.Add(3 * time.Second), DurationS: 3}
	r := Build(meta, config.Default(), metrics.ClientResult{}, samples)
	if r.Summary.Failovers != 1 {
		t.Fatalf("failovers = %d, want 1", r.Summary.Failovers)
	}
	if r.Summary.HitRatio < 0.89 || r.Summary.HitRatio > 0.91 {
		t.Fatalf("hit ratio across failover = %v, want 0.9", r.Summary.HitRatio)
	}
}

func TestRenderIsSelfContained(t *testing.T) {
	html, err := Render(fixture())
	if err != nil {
		t.Fatalf("Render: %v", err)
	}
	s := string(html)
	if strings.Contains(s, "<script src=") || strings.Contains(s, "<link ") {
		t.Fatal("report references external assets")
	}
	if n := strings.Count(s, "<canvas"); n != 9 {
		t.Errorf("canvas count = %d, want 9", n)
	}
	if !strings.Contains(s, "fixture &lt;run&gt;") {
		t.Error("title not HTML-escaped")
	}
	if !strings.Contains(s, "Chart.js") {
		t.Error("Chart.js not embedded")
	}
}

func TestWriteAndJSONRoundTrip(t *testing.T) {
	dir := t.TempDir()
	r := fixture()
	if err := Write(dir, r); err != nil {
		t.Fatalf("Write: %v", err)
	}
	raw, err := os.ReadFile(filepath.Join(dir, "report.json"))
	if err != nil {
		t.Fatal(err)
	}
	var back Result
	if err := json.Unmarshal(raw, &back); err != nil {
		t.Fatalf("unmarshal: %v", err)
	}
	if back.Summary != r.Summary || back.Meta.Title != r.Meta.Title || len(back.Client.Snapshots) != 2 {
		t.Errorf("round trip mismatch: %+v", back.Summary)
	}
	if _, err := os.Stat(filepath.Join(dir, "report.html")); err != nil {
		t.Fatal("report.html missing")
	}
}

func TestHitRatioIgnoresFailedSamples(t *testing.T) {
	t0 := time.Date(2026, 9, 2, 12, 0, 0, 0, time.UTC)
	node := "10.0.0.1:6379"
	samples := []sampler.Sample{
		{At: t0, NodeID: node, Addr: node, Err: "dial tcp: connection refused"},
		{At: t0.Add(time.Second), NodeID: node, Addr: node, Fields: sampler.ServerFields{RunID: "r1", KeyspaceHits: 100, KeyspaceMisses: 0}},
		{At: t0.Add(2 * time.Second), NodeID: node, Addr: node, Fields: sampler.ServerFields{RunID: "r1", KeyspaceHits: 190, KeyspaceMisses: 10}},
		{At: t0.Add(3 * time.Second), NodeID: node, Addr: node, Err: "i/o timeout"},
	}
	meta := Meta{Start: t0, End: t0.Add(3 * time.Second), DurationS: 3}
	r := Build(meta, config.Default(), metrics.ClientResult{}, samples)
	if r.Summary.HitRatio < 0.89 || r.Summary.HitRatio > 0.91 {
		t.Errorf("hit ratio = %v, want 0.9 from the two valid samples", r.Summary.HitRatio)
	}
}

func TestClusterPrimarySwapCountsFailoverNotScaleOut(t *testing.T) {
	t0 := time.Date(2026, 9, 2, 12, 0, 0, 0, time.UTC)
	cfg := config.Default()
	cfg.Target.Mode = config.ModeCluster
	cfg.Metrics.ServerInterval = 2 * time.Second
	meta := Meta{Start: t0, End: t0.Add(10 * time.Second), DurationS: 10}

	// Failover: shard-0 swaps from 0-0 to 0-1 mid-run -> failovers = 1.
	failoverSamples := []sampler.Sample{
		{At: t0, NodeID: "0-0:6379", Addr: "0-0:6379", Fields: sampler.ServerFields{Role: "master", RunID: "r00"}},
		{At: t0, NodeID: "1-0:6379", Addr: "1-0:6379", Fields: sampler.ServerFields{Role: "master", RunID: "r10"}},
		{At: t0.Add(4 * time.Second), NodeID: "0-0:6379", Addr: "0-0:6379", Fields: sampler.ServerFields{Role: "master", RunID: "r00"}},
		{At: t0.Add(4 * time.Second), NodeID: "1-0:6379", Addr: "1-0:6379", Fields: sampler.ServerFields{Role: "master", RunID: "r10"}},
		{At: t0.Add(8 * time.Second), NodeID: "0-1:6379", Addr: "0-1:6379", Fields: sampler.ServerFields{Role: "master", RunID: "r01"}},
		{At: t0.Add(8 * time.Second), NodeID: "1-0:6379", Addr: "1-0:6379", Fields: sampler.ServerFields{Role: "master", RunID: "r10"}},
	}
	r := Build(meta, cfg, metrics.ClientResult{}, failoverSamples)
	if r.Summary.Failovers != 1 {
		t.Fatalf("cluster failover count = %d, want 1", r.Summary.Failovers)
	}

	// Pure scale-out: new primary 2-0 appears while 0-0 and 1-0 stay -> failovers = 0.
	scaleSamples := []sampler.Sample{
		{At: t0, NodeID: "0-0:6379", Addr: "0-0:6379", Fields: sampler.ServerFields{Role: "master", RunID: "r00"}},
		{At: t0, NodeID: "1-0:6379", Addr: "1-0:6379", Fields: sampler.ServerFields{Role: "master", RunID: "r10"}},
		{At: t0.Add(8 * time.Second), NodeID: "0-0:6379", Addr: "0-0:6379", Fields: sampler.ServerFields{Role: "master", RunID: "r00"}},
		{At: t0.Add(8 * time.Second), NodeID: "1-0:6379", Addr: "1-0:6379", Fields: sampler.ServerFields{Role: "master", RunID: "r10"}},
		{At: t0.Add(8 * time.Second), NodeID: "2-0:6379", Addr: "2-0:6379", Fields: sampler.ServerFields{Role: "master", RunID: "r20"}},
	}
	rs := Build(meta, cfg, metrics.ClientResult{}, scaleSamples)
	if rs.Summary.Failovers != 0 {
		t.Fatalf("cluster scale-out failover count = %d, want 0", rs.Summary.Failovers)
	}
}
