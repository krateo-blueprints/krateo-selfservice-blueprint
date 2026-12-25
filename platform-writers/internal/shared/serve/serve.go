// Package serve is the small process shell of a command: a JSON log line, a health endpoint, and a context that ends on SIGTERM.
package serve

import (
	"context"
	"encoding/json"
	"net/http"
	"os"
	"os/signal"
	"sync"
	"syscall"
	"time"
)

// Log writes one JSON line to standard output. Never pass a credential or a person's name.
func Log(level, msg string, kv ...any) {
	m := map[string]any{"ts": time.Now().UTC().Format(time.RFC3339), "level": level, "msg": msg}
	for i := 0; i+1 < len(kv); i += 2 {
		if k, ok := kv[i].(string); ok {
			m[k] = kv[i+1]
		}
	}
	b, _ := json.Marshal(m)
	_, _ = os.Stdout.Write(append(b, '\n'))
}

// Context ends on SIGINT or SIGTERM.
func Context() (context.Context, context.CancelFunc) {
	return signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
}

// Health serves /healthz (always ok while the process runs) and /readyz (ok after Ready(true)) on addr until ctx ends.
type Health struct {
	ready chan struct{}
	once  sync.Once
}

func NewHealth() *Health { return &Health{ready: make(chan struct{})} }

func (h *Health) Ready() { h.once.Do(func() { close(h.ready) }) }

func (h *Health) Serve(ctx context.Context, addr string) {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusOK) })
	mux.HandleFunc("/readyz", func(w http.ResponseWriter, _ *http.Request) {
		select {
		case <-h.ready:
			w.WriteHeader(http.StatusOK)
		default:
			w.WriteHeader(http.StatusServiceUnavailable)
		}
	})
	srv := &http.Server{Addr: addr, Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	go func() {
		<-ctx.Done()
		sh, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_ = srv.Shutdown(sh)
	}()
	_ = srv.ListenAndServe()
}
