package workload

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"os"

	"github.com/redis/go-redis/v9"

	"redis-stress/internal/config"
)

// NewClient builds the go-redis client matching target.mode. Passwords are
// read from the env vars named by target.password_env / sentinel_password_env.
func NewClient(t config.Target, poolSize int) (redis.UniversalClient, error) {
	password := ""
	if t.PasswordEnv != "" {
		password = os.Getenv(t.PasswordEnv)
		// Fallback to REDIS_PASSWORD if default VALKEY_PASSWORD is unset.
		if password == "" && t.PasswordEnv == "VALKEY_PASSWORD" {
			password = os.Getenv("REDIS_PASSWORD")
		}
	}
	sentinelPassword := ""
	if t.SentinelPasswordEnv != "" {
		sentinelPassword = os.Getenv(t.SentinelPasswordEnv)
	}

	opts := &redis.UniversalOptions{
		Addrs:            t.Addrs,
		MasterName:       t.SentinelMaster,
		Username:         t.Username,
		Password:         password,
		SentinelUsername: t.SentinelUsername,
		SentinelPassword: sentinelPassword,
		DialTimeout:      t.DialTimeout,
		ReadTimeout:      t.ReadTimeout,
		WriteTimeout:     t.ReadTimeout,
		PoolTimeout:      t.ReadTimeout,
		MaxRetries:       t.MaxRetries,
		PoolSize:         poolSize,
		MinIdleConns:     0, // warmup populates PoolSize connections without background dial storms on unreachable targets
		ReadOnly:         t.ReadOnly,
		RouteByLatency:   t.RouteByLatency,
	}
	if t.TLS {
		tlsCfg := &tls.Config{MinVersion: tls.VersionTLS12}
		if t.TLSCACert != "" {
			pemBytes, err := os.ReadFile(t.TLSCACert)
			if err != nil {
				return nil, fmt.Errorf("read tls_ca_cert %q: %w", t.TLSCACert, err)
			}
			pool, err := x509.SystemCertPool()
			if err != nil || pool == nil {
				pool = x509.NewCertPool()
			}
			if !pool.AppendCertsFromPEM(pemBytes) {
				return nil, fmt.Errorf("parse tls_ca_cert %q: no valid PEM certificates found", t.TLSCACert)
			}
			tlsCfg.RootCAs = pool
		}
		opts.TLSConfig = tlsCfg
	}
	switch t.Mode {
	case config.ModeCluster:
		return redis.NewClusterClient(opts.Cluster()), nil
	case config.ModeSentinel:
		return redis.NewFailoverClient(opts.Failover()), nil
	default:
		return redis.NewClient(opts.Simple()), nil
	}
}

// Preflight pings every node (every primary shard in cluster mode).
func Preflight(ctx context.Context, client redis.UniversalClient) error {
	if cc, ok := client.(*redis.ClusterClient); ok {
		return cc.ForEachShard(ctx, func(ctx context.Context, c *redis.Client) error {
			if err := c.Ping(ctx).Err(); err != nil {
				return fmt.Errorf("ping %s: %w", c.Options().Addr, err)
			}
			return nil
		})
	}
	if err := client.Ping(ctx).Err(); err != nil {
		return fmt.Errorf("ping: %w", err)
	}
	return nil
}
