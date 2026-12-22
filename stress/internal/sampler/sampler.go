// Package sampler polls INFO on each Valkey/Redis primary during a run.
package sampler

import (
	"context"
	"strconv"
	"strings"
	"time"

	"github.com/redis/go-redis/v9"
)

// ServerFields is the subset of INFO the report uses (plus key count).
type ServerFields struct {
	Role                  string  `json:"role"`
	RunID                 string  `json:"run_id"`
	UsedMemory            int64   `json:"used_memory"`
	UsedMemoryRSS         int64   `json:"used_memory_rss"`
	MemFragmentationRatio float64 `json:"mem_fragmentation_ratio"`
	OpsPerSec             int64   `json:"ops_per_sec"`
	ConnectedClients      int64   `json:"connected_clients"`
	ConnectedReplicas     int64   `json:"connected_replicas"`
	RejectedConnections   int64   `json:"rejected_connections"`
	LatestForkUsec        int64   `json:"latest_fork_usec"`
	RDBBgsaveInProgress   int64   `json:"rdb_bgsave_in_progress"`
	AOFRewriteInProgress  int64   `json:"aof_rewrite_in_progress"`
	UsedCPUSys            float64 `json:"used_cpu_sys"`
	UsedCPUUser           float64 `json:"used_cpu_user"`
	KeyspaceHits          int64   `json:"keyspace_hits"`
	KeyspaceMisses        int64   `json:"keyspace_misses"`
	EvictedKeys           int64   `json:"evicted_keys"`
	NetInBytes            int64   `json:"net_in_bytes"`
	NetOutBytes           int64   `json:"net_out_bytes"`
	Keys                  int64   `json:"keys"`
}

// Sample is one observation of one node. NodeID is the node address.
type Sample struct {
	At     time.Time    `json:"at"`
	NodeID string       `json:"node_id"`
	Addr   string       `json:"addr"`
	Fields ServerFields `json:"fields"`
	Err    string       `json:"err,omitempty"`
}

// ParseInfo extracts ServerFields from INFO output, including total keys from
// the Keyspace section (db0:keys=...).
func ParseInfo(info string) ServerFields {
	f, _ := parseInfoWithKeyspace(info)
	return f
}

func parseInfoWithKeyspace(info string) (ServerFields, bool) {
	var f ServerFields
	var sawKeyspace bool
	for _, line := range strings.Split(info, "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		k, v, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		switch k {
		case "run_id":
			f.RunID = v
			if len(v) > 8 {
				f.RunID = v[:8]
			}
		case "role":
			f.Role = v
		case "used_memory":
			f.UsedMemory = atoi(v)
		case "used_memory_rss":
			f.UsedMemoryRSS = atoi(v)
		case "mem_fragmentation_ratio":
			f.MemFragmentationRatio = atof(v)
		case "instantaneous_ops_per_sec":
			f.OpsPerSec = atoi(v)
		case "connected_clients":
			f.ConnectedClients = atoi(v)
		case "connected_slaves":
			f.ConnectedReplicas = atoi(v)
		case "rejected_connections":
			f.RejectedConnections = atoi(v)
		case "latest_fork_usec":
			f.LatestForkUsec = atoi(v)
		case "rdb_bgsave_in_progress":
			f.RDBBgsaveInProgress = atoi(v)
		case "aof_rewrite_in_progress":
			f.AOFRewriteInProgress = atoi(v)
		case "used_cpu_sys":
			f.UsedCPUSys = atof(v)
		case "used_cpu_user":
			f.UsedCPUUser = atof(v)
		case "keyspace_hits":
			f.KeyspaceHits = atoi(v)
		case "keyspace_misses":
			f.KeyspaceMisses = atoi(v)
		case "evicted_keys":
			f.EvictedKeys = atoi(v)
		case "total_net_input_bytes":
			f.NetInBytes = atoi(v)
		case "total_net_output_bytes":
			f.NetOutBytes = atoi(v)
		default:
			if strings.HasPrefix(k, "db") && len(k) > 2 && k[2] >= '0' && k[2] <= '9' {
				if n, ok := parseDBKeys(v); ok {
					f.Keys += n
					sawKeyspace = true
				}
			}
		}
	}
	return f, sawKeyspace
}

func parseDBKeys(v string) (int64, bool) {
	for _, part := range strings.Split(v, ",") {
		if val, ok := strings.CutPrefix(part, "keys="); ok {
			n, err := strconv.ParseInt(val, 10, 64)
			return n, err == nil
		}
	}
	return 0, false
}

func atoi(s string) int64 {
	n, _ := strconv.ParseInt(s, 10, 64)
	return n
}

func atof(s string) float64 {
	n, _ := strconv.ParseFloat(s, 64)
	return n
}

// Run samples immediately and then every interval until ctx is done. In
// cluster mode every primary is sampled; otherwise the client itself, labelled
// with fallbackAddr. The channel is closed when the goroutine exits.
func Run(ctx context.Context, client redis.UniversalClient, interval time.Duration, fallbackAddr string) <-chan Sample {
	ch := make(chan Sample, 64)
	go func() {
		defer close(ch)
		t := time.NewTicker(interval)
		defer t.Stop()
		collect := func() {
			if cc, ok := client.(*redis.ClusterClient); ok {
				err := cc.ForEachMaster(ctx, func(ctx context.Context, c *redis.Client) error {
					send(ctx, ch, sample(ctx, c, c.Options().Addr))
					return nil
				})
				if err != nil && ctx.Err() == nil {
					send(ctx, ch, Sample{At: time.Now(), NodeID: fallbackAddr, Addr: fallbackAddr, Err: err.Error()})
				}
				return
			}
			send(ctx, ch, sample(ctx, client, fallbackAddr))
		}
		collect()
		for {
			select {
			case <-ctx.Done():
				return
			case <-t.C:
				collect()
			}
		}
	}()
	return ch
}

func send(ctx context.Context, ch chan<- Sample, s Sample) {
	select {
	case ch <- s:
	case <-ctx.Done():
	}
}

func sample(ctx context.Context, c redis.Cmdable, addr string) Sample {
	s := Sample{At: time.Now(), NodeID: addr, Addr: addr}
	info, err := c.Info(ctx).Result()
	if err != nil {
		s.Err = err.Error()
		return s
	}
	var sawKeyspace bool
	s.Fields, sawKeyspace = parseInfoWithKeyspace(info)
	if !sawKeyspace {
		// Fallback for servers that omit Keyspace in INFO (e.g. miniredis or empty DB).
		n, err := c.DBSize(ctx).Result()
		if err != nil {
			s.Err = err.Error()
			return s
		}
		s.Fields.Keys = n
	}
	return s
}
