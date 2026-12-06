package mosdnsapi

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestParseBaseLoopbackOnly(t *testing.T) {
	if _, err := ParseBase("http://127.0.0.1:9099"); err != nil {
		t.Fatal(err)
	}
	if _, err := ParseBase("http://[::1]:9099"); err != nil {
		t.Fatal(err)
	}
	for _, raw := range []string{"http://10.10.10.53:9099", "https://127.0.0.1:9099", "http://127.0.0.1:9099/metrics", "http://user:pass@127.0.0.1:9099"} {
		if _, err := ParseBase(raw); err == nil {
			t.Fatalf("адрес %s принят", raw)
		}
	}
}

func TestMetricsAndReady(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/metrics" {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write([]byte("mosdns_cache_hit_total{tag=\"cache_main\"} 1\n"))
	}))
	t.Cleanup(srv.Close)
	client := &Client{BaseURL: srv.URL, HTTP: srv.Client()}
	body, err := client.Metrics(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(body), "mosdns_cache_hit_total") {
		t.Fatalf("тело %s", body)
	}
	if err := client.Ready(context.Background()); err != nil {
		t.Fatal(err)
	}
}

func TestMetricsReusesDefaultConnection(t *testing.T) {
	var connections atomic.Int32
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte("mosdns_cache_hit_total 1\n"))
	}))
	srv.Config.ConnState = func(_ net.Conn, state http.ConnState) {
		if state == http.StateNew {
			connections.Add(1)
		}
	}
	srv.Start()
	t.Cleanup(srv.Close)
	client := &Client{BaseURL: srv.URL}
	for i := 0; i < 3; i++ {
		if _, err := client.Metrics(context.Background()); err != nil {
			t.Fatal(err)
		}
	}
	if got := connections.Load(); got != 1 {
		t.Fatalf("три запроса открыли %d соединений, ожидалось одно", got)
	}
}

func TestReadyStopsSlowProbeAtReadinessDeadline(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) {
		<-r.Context().Done()
	}))
	t.Cleanup(srv.Close)
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	client := &Client{BaseURL: srv.URL, HTTP: srv.Client(), ReadyFor: 50 * time.Millisecond}
	if err := client.Ready(ctx); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("ожидалось истечение срока проверки, получено %v", err)
	}
	if err := ctx.Err(); err != nil {
		t.Fatalf("проверка заняла весь срок вызывающего запроса: %v", err)
	}
}
