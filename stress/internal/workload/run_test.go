package workload

import (
	"context"
	"sync"
	"testing"
	"time"

	"github.com/alicebob/miniredis/v2"

	"redis-stress/internal/config"
)

type countingRecorder struct {
	mu      sync.Mutex
	ops     map[Op]int
	errs    int
	batches int
	lat     []time.Duration
}

func (r *countingRecorder) Record(op Op, latency time.Duration, err error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.ops == nil {
		r.ops = map[Op]int{}
	}
	if err != nil {
		r.errs++
		return
	}
	r.ops[op]++
	r.lat = append(r.lat, latency)
}

func (r *countingRecorder) RecordBatch(ops []Op, errs []error, latency time.Duration) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.ops == nil {
		r.ops = map[Op]int{}
	}
	r.batches++
	var ok bool
	for i, op := range ops {
		if i < len(errs) && errs[i] != nil {
			r.errs++
			continue
		}
		r.ops[op]++
		ok = true
	}
	if ok {
		r.lat = append(r.lat, latency)
	}
}

func testTarget(addr string) config.Target {
	t := config.Default().Target
	t.Mode = config.ModeStandalone
	t.Addrs = []string{addr}
	t.PasswordEnv = ""
	return t
}

type testLogger struct {
	mu    sync.Mutex
	lines []string
}

func (l *testLogger) Printf(format string, args ...any) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.lines = append(l.lines, format)
}

func TestPreloadWritesEveryKeyAndAppliesTTL(t *testing.T) {
	srv := miniredis.RunT(t)
	client, err := NewClient(testTarget(srv.Addr()), 4)
	if err != nil {
		t.Fatalf("NewClient: %v", err)
	}
	defer client.Close()
	cfg := config.Default().Workload
	cfg.Concurrency = 4
	cfg.KeySpace = 2500
	cfg.ValueSize = 8
	cfg.TTL = 120
	log := &testLogger{}
	if err := Preload(context.Background(), client, cfg, log); err != nil {
		t.Fatalf("Preload: %v", err)
	}
	if n := len(srv.Keys()); n != 2500 {
		t.Fatalf("keys after preload = %d, want 2500", n)
	}
	if v, _ := srv.Get("stress:2499"); len(v) != 8 {
		t.Fatalf("value size = %d, want 8", len(v))
	}
	if ttl := srv.TTL("stress:0"); ttl <= 0 {
		t.Fatalf("preload did not apply TTL, got %v", ttl)
	}
	if len(log.lines) == 0 {
		t.Error("expected progress log lines")
	}
}

func TestRunRecordsEveryCommand(t *testing.T) {
	for _, pipeline := range []int{1, 4} {
		srv := miniredis.RunT(t)
		client, err := NewClient(testTarget(srv.Addr()), 4)
		if err != nil {
			t.Fatalf("NewClient: %v", err)
		}
		cfg := config.Default().Workload
		cfg.Concurrency = 2
		cfg.Pipeline = pipeline
		cfg.KeySpace = 50
		cfg.ReadRatio = 0.5
		cfg.TTL = 60
		recs := []Recorder{&countingRecorder{}, &countingRecorder{}}
		ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
		Run(ctx, client, cfg, recs)
		cancel()
		client.Close()
		total := 0
		for _, r := range recs {
			cr := r.(*countingRecorder)
			total += cr.ops[OpGet] + cr.ops[OpSet]
			if cr.errs != 0 {
				t.Errorf("pipeline=%d: unexpected errors: %d", pipeline, cr.errs)
			}
			if pipeline > 1 {
				if (cr.ops[OpGet]+cr.ops[OpSet])%pipeline != 0 {
					t.Errorf("pipeline=%d: ops %d not a multiple of pipeline", pipeline, cr.ops[OpGet]+cr.ops[OpSet])
				}
				if len(cr.lat) != cr.batches {
					t.Errorf("pipeline=%d: latency samples %d != batches %d", pipeline, len(cr.lat), cr.batches)
				}
			}
		}
		if total == 0 {
			t.Fatalf("pipeline=%d: no ops recorded", pipeline)
		}
		if ttl := srv.TTL("stress:1"); srv.Exists("stress:1") && ttl <= 0 {
			t.Errorf("pipeline=%d: SET did not apply TTL", pipeline)
		}
	}
}

func TestRunRecordsPipelineErrorsOnUnreachableServer(t *testing.T) {
	// Pipeline against a closed port must record per-command errors instead of
	// silently dropping pipe.Exec errors.
	srv := miniredis.RunT(t)
	addr := srv.Addr()
	srv.Close()
	target := testTarget(addr)
	target.DialTimeout = 50 * time.Millisecond
	target.ReadTimeout = 50 * time.Millisecond
	target.MaxRetries = -1
	client, err := NewClient(target, 2)
	if err != nil {
		t.Fatalf("NewClient: %v", err)
	}
	defer client.Close()

	cfg := config.Default().Workload
	cfg.Concurrency = 1
	cfg.Pipeline = 4
	cfg.KeySpace = 10
	rec := &countingRecorder{}
	ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	defer cancel()
	go func() {
		for ctx.Err() == nil {
			rec.mu.Lock()
			n := rec.errs
			rec.mu.Unlock()
			if n >= 4 {
				cancel()
				return
			}
			time.Sleep(10 * time.Millisecond)
		}
	}()
	Run(ctx, client, cfg, []Recorder{rec})
	if rec.errs == 0 || rec.errs%4 != 0 {
		t.Fatalf("expected non-zero multiple-of-4 pipeline errors, got errs=%d", rec.errs)
	}
}

func TestRunHonoursRateLimitOpenLoop(t *testing.T) {
	srv := miniredis.RunT(t)
	client, err := NewClient(testTarget(srv.Addr()), 4)
	if err != nil {
		t.Fatalf("NewClient: %v", err)
	}
	defer client.Close()
	cfg := config.Default().Workload
	cfg.Concurrency = 4
	cfg.KeySpace = 10
	cfg.RateLimit = 100
	rec := &countingRecorder{}
	recs := []Recorder{rec, rec, rec, rec}
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	Run(ctx, client, cfg, recs)
	if n := rec.ops[OpGet] + rec.ops[OpSet]; n < 30 || n > 70 {
		t.Fatalf("rate limit 100/s over 0.5s produced %d ops (want ~50)", n)
	}
}

func TestNewClientRejectsMissingCACert(t *testing.T) {
	target := testTarget("127.0.0.1:6379")
	target.TLS = true
	target.TLSCACert = "/nonexistent/ca.pem"
	if _, err := NewClient(target, 1); err == nil {
		t.Fatal("expected error for nonexistent tls_ca_cert")
	}
}
