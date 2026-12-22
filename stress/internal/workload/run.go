package workload

import (
	"context"
	"errors"
	"fmt"
	"math/rand/v2"
	"sync"
	"sync/atomic"
	"time"

	"github.com/redis/go-redis/v9"

	"redis-stress/internal/config"
)

// Logger is the subset of *log.Logger the workload needs.
type Logger interface {
	Printf(format string, args ...any)
}

const (
	preloadBatch      = 1000
	maxPreloadWorkers = 16
)

// Preload SETs every key in [0, key_space) in parallel pipelined batches so
// that GETs during the run hit existing keys. Honours cfg.TTL and logs every 10%.
func Preload(ctx context.Context, client redis.UniversalClient, cfg config.Workload, log Logger) error {
	value := RandomValue(rand.New(rand.NewPCG(0, 0)), cfg.ValueSize)
	ttl := time.Duration(cfg.TTL) * time.Second
	total := cfg.KeySpace
	workers := min(max(cfg.Concurrency, 1), maxPreloadWorkers)

	pctx, cancel := context.WithCancel(ctx)
	defer cancel()

	var nextIdx atomic.Int64
	var completed atomic.Int64
	var lastPct atomic.Int64
	var firstErr atomic.Pointer[error]

	var wg sync.WaitGroup
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func(seed uint64) {
			defer wg.Done()
			kg := NewKeyGen(cfg, seed)
			for pctx.Err() == nil {
				start := int(nextIdx.Add(preloadBatch) - preloadBatch)
				if start >= total {
					return
				}
				end := min(start+preloadBatch, total)
				pipe := client.Pipeline()
				for i := start; i < end; i++ {
					pipe.Set(pctx, kg.Key(uint64(i)), value, ttl)
				}
				if _, err := pipe.Exec(pctx); err != nil {
					if pctx.Err() == nil {
						wrapped := fmt.Errorf("preload keys %d-%d: %w", start, end-1, err)
						firstErr.CompareAndSwap(nil, &wrapped)
						cancel()
					}
					return
				}
				done := completed.Add(int64(end - start))
				decile := (done * 10) / int64(total)
				for {
					prev := lastPct.Load()
					if decile <= prev {
						break
					}
					if lastPct.CompareAndSwap(prev, decile) {
						log.Printf("preload: %d/%d keys (%d%%)", done, total, done*100/int64(total))
						break
					}
				}
			}
		}(uint64(w + 1))
	}
	wg.Wait()
	if errPtr := firstErr.Load(); errPtr != nil {
		return *errPtr
	}
	return ctx.Err()
}

// Run starts cfg.Concurrency workers and blocks until ctx is done and every
// worker has exited. recs[i] receives worker i's observations.
//
// When cfg.RateLimit > 0, each worker runs an independent open-loop schedule
// (zero shared limiter mutex contention) and measures latency from the intended
// scheduled issue time rather than after waiting, eliminating Coordinated
// Omission during server pauses.
func Run(ctx context.Context, client redis.UniversalClient, cfg config.Workload, recs []Recorder) {
	var step time.Duration
	if cfg.RateLimit > 0 {
		ns := float64(time.Second) * float64(cfg.Pipeline) * float64(cfg.Concurrency) / float64(cfg.RateLimit)
		step = max(time.Duration(ns), time.Nanosecond)
	}
	baseTime := time.Now()
	var wg sync.WaitGroup
	for i := 0; i < cfg.Concurrency; i++ {
		wg.Add(1)
		// Stagger workers evenly across the first step to avoid a thundering herd.
		var initialSchedule time.Time
		if step > 0 {
			offset := time.Duration(int64(step) * int64(i) / int64(cfg.Concurrency))
			initialSchedule = baseTime.Add(offset)
		}
		go func(i int, sched time.Time) {
			defer wg.Done()
			worker(ctx, client, cfg, recs[i], step, sched, uint64(i+1))
		}(i, initialSchedule)
	}
	wg.Wait()
}

func worker(ctx context.Context, client redis.UniversalClient, cfg config.Workload, rec Recorder, step time.Duration, scheduled time.Time, seed uint64) {
	rng := rand.New(rand.NewPCG(seed, seed*7919))
	kg := NewKeyGen(cfg, seed)
	value := RandomValue(rng, cfg.ValueSize)
	ttl := time.Duration(cfg.TTL) * time.Second
	ops := make([]Op, cfg.Pipeline)
	keys := make([]string, cfg.Pipeline)
	errs := make([]error, cfg.Pipeline)

	var timer *time.Timer
	defer func() {
		if timer != nil {
			timer.Stop()
		}
	}()

	for ctx.Err() == nil {
		var issueTime time.Time
		if step > 0 {
			if wait := time.Until(scheduled); wait > 0 {
				if timer == nil {
					timer = time.NewTimer(wait)
				} else {
					timer.Reset(wait)
				}
				select {
				case <-timer.C:
				case <-ctx.Done():
					return
				}
			}
			// Open-loop latency origin: includes queueing delay if the previous
			// request stalled past `scheduled` (no Coordinated Omission).
			issueTime = scheduled
			scheduled = scheduled.Add(step)
		}

		for j := range ops {
			ops[j] = PickOp(rng, cfg.ReadRatio)
			keys[j] = kg.Next()
		}
		if cfg.Pipeline == 1 {
			if step == 0 {
				issueTime = time.Now()
			}
			err := execOne(ctx, client, ops[0], keys[0], value, ttl)
			if ctx.Err() != nil {
				return
			}
			rec.Record(ops[0], time.Since(issueTime), err)
			continue
		}
		pipe := client.Pipeline()
		for j := range ops {
			queue(ctx, pipe, ops[j], keys[j], value, ttl)
		}
		if step == 0 {
			issueTime = time.Now()
		}
		cmds, execErr := pipe.Exec(ctx)
		lat := time.Since(issueTime)
		if ctx.Err() != nil {
			return
		}
		for j := range ops {
			if j < len(cmds) {
				errs[j] = normalize(cmds[j].Err())
			} else if execErr != nil {
				errs[j] = normalize(execErr)
			} else {
				errs[j] = errors.New("pipeline returned fewer responses than queued commands")
			}
		}
		rec.RecordBatch(ops, errs, lat)
	}
}

func execOne(ctx context.Context, c redis.Cmdable, op Op, key string, value []byte, ttl time.Duration) error {
	if op == OpGet {
		return normalize(c.Get(ctx, key).Err())
	}
	return normalize(c.Set(ctx, key, value, ttl).Err())
}

func queue(ctx context.Context, pipe redis.Pipeliner, op Op, key string, value []byte, ttl time.Duration) {
	if op == OpGet {
		pipe.Get(ctx, key)
		return
	}
	pipe.Set(ctx, key, value, ttl)
}

// normalize treats a GET miss as success.
func normalize(err error) error {
	if errors.Is(err, redis.Nil) {
		return nil
	}
	return err
}
