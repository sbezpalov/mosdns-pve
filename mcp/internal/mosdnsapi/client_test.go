package mosdnsapi

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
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

func TestInvalidBaseNeverFlushesRoot(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		w.WriteHeader(http.StatusOK)
	}))
	t.Cleanup(srv.Close)
	for _, suffix := range []string{"?", "/?"} {
		client := &Client{BaseURL: srv.URL + suffix}
		if err := client.FlushCache(context.Background()); err == nil {
			t.Errorf("ложный успех очистки кеша для суффикса %q", suffix)
		}
	}
	if n := calls.Load(); n != 0 {
		t.Errorf("неожиданных запросов к корню API: %d", n)
	}
	for _, port := range []string{"", "0", "65536"} {
		if _, err := ParseBase("http://127.0.0.1:" + port); err == nil {
			t.Errorf("принят недопустимый порт %q", port)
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
	samples, err := client.Metrics(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if len(samples) != 1 || samples[0].Name != "mosdns_cache_hit_total" || samples[0].Value != 1 {
		t.Fatalf("неожиданные метрики: %+v", samples)
	}
	if err := client.Ready(context.Background()); err != nil {
		t.Fatal(err)
	}
}

func TestMetricsRejectsResponsesWithoutMosdnsSeries(t *testing.T) {
	for name, body := range map[string]string{
		"comments":        "# HELP mosdns_cache_hit_total cache hits\n",
		"unrelated":       "# HELP process_open_fds open files\nprocess_open_fds 10\n",
		"label":           "app_state{name=\"mosdns_up\"} 1\n",
		"malformed":       "mosdns_cache_hit_total invalid\n",
		"bad name":        "mosdns_cache-hits 1\n",
		"trailing text":   "mosdns_cache_hit_total 1 not-a-timestamp\n",
		"extra fields":    "mosdns_cache_hit_total 1 1234 5678\n",
		"duplicate label": "mosdns_cache_hit_total{tag=\"cache_main\",tag=\"cache_servfail\"} 1\n",
		"missing comma":   "mosdns_cache_hit_total{tag=\"cache_main\"name=\"extra\"} 1\n",
		"missing space":   "mosdns_cache_hit_total{tag=\"cache_main\"}1\n",
		"empty label":     "mosdns_cache_hit_total{,} 1\n",
	} {
		t.Run(name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				_, _ = w.Write([]byte(body))
			}))
			t.Cleanup(srv.Close)
			client := &Client{BaseURL: srv.URL, HTTP: srv.Client()}
			if _, err := client.Metrics(context.Background()); err == nil {
				t.Fatal("ответ без ряда mosdns принят")
			}
		})
	}
}

func TestReadyWaitsForMosdnsSeries(t *testing.T) {
	var requests atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		if requests.Add(1) == 1 {
			_, _ = w.Write([]byte("# HELP process_open_fds open files\nprocess_open_fds 10\n"))
			return
		}
		_, _ = w.Write([]byte("mosdns_cache_hit_total{tag=\"cache_main\"} 0\n"))
	}))
	t.Cleanup(srv.Close)
	client := &Client{BaseURL: srv.URL, HTTP: srv.Client(), ReadyFor: 2 * time.Second}
	if err := client.Ready(context.Background()); err != nil {
		t.Fatal(err)
	}
	if got := requests.Load(); got != 2 {
		t.Fatalf("готовность подтверждена после %d запросов, ожидалось два", got)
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

func TestFlushCacheRejectsTruncatedSuccess(t *testing.T) {
	for _, target := range []string{"cache_main", "cache_servfail"} {
		t.Run(target, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path == "/plugins/"+target+"/flush" {
					w.Header().Set("Content-Length", "100")
					_, _ = w.Write([]byte("partial"))
				}
			}))
			t.Cleanup(srv.Close)
			client := &Client{BaseURL: srv.URL}
			if err := client.FlushCache(context.Background()); err == nil {
				t.Fatal("оборванный HTTP 200 засчитан как успешная очистка")
			}
		})
	}
}

func TestFlushCacheResponseLimit(t *testing.T) {
	for _, size := range []int{4096, 4097} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = w.Write(make([]byte, size))
		}))
		t.Cleanup(srv.Close)
		client := &Client{BaseURL: srv.URL}
		if err := client.FlushCache(context.Background()); (err == nil) != (size == 4096) {
			t.Errorf("размер %d, ошибка %v", size, err)
		}
	}
}

func TestFlushCacheRequiresCompleteSecondaryNotFound(t *testing.T) {
	for _, tc := range []struct {
		name     string
		size     int
		declared string
		ok       bool
	}{
		{"at limit", 4096, "", true},
		{"oversized", 4097, "", false},
		{"truncated", 1, "100", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path == "/plugins/cache_servfail/flush" {
					if tc.declared != "" {
						w.Header().Set("Content-Length", tc.declared)
					}
					w.WriteHeader(http.StatusNotFound)
					_, _ = w.Write(make([]byte, tc.size))
				}
			}))
			t.Cleanup(srv.Close)
			client := &Client{BaseURL: srv.URL}
			if err := client.FlushCache(t.Context()); (err == nil) != tc.ok {
				t.Fatalf("cache_servfail HTTP 404: %v", err)
			}
		})
	}
}

func TestFlushCacheAllowsOnlyMissingSecondaryCache(t *testing.T) {
	for _, status := range []int{http.StatusNotFound, http.StatusFound, http.StatusInternalServerError} {
		t.Run(http.StatusText(status), func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path == "/plugins/cache_servfail/flush" {
					w.WriteHeader(status)
				}
			}))
			t.Cleanup(srv.Close)
			client := &Client{BaseURL: srv.URL}
			err := client.FlushCache(context.Background())
			if (err == nil) != (status == http.StatusNotFound) {
				t.Fatalf("cache_servfail HTTP %d: %v", status, err)
			}
		})
	}
}

func TestFlushCacheCallsLoopbackPluginsAndRejectsRemote(t *testing.T) {
	var paths []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		paths = append(paths, r.Method+" "+r.URL.Path)
		w.WriteHeader(http.StatusOK)
	}))
	t.Cleanup(srv.Close)

	client := &Client{BaseURL: srv.URL, HTTP: srv.Client()}
	if err := client.FlushCache(context.Background()); err != nil {
		t.Fatalf("FlushCache: %v", err)
	}
	want := []string{"GET /plugins/cache_main/flush", "GET /plugins/cache_servfail/flush"}
	if len(paths) != len(want) || paths[0] != want[0] || paths[1] != want[1] {
		t.Fatalf("ожидались вызовы %v, получены %v", want, paths)
	}

	failSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusInternalServerError)
	}))
	t.Cleanup(failSrv.Close)
	failClient := &Client{BaseURL: failSrv.URL, HTTP: failSrv.Client()}
	if err := failClient.FlushCache(context.Background()); err == nil {
		t.Fatal("FlushCache принял ответ 500")
	}

	remoteClient := &Client{BaseURL: "http://192.0.2.10:9099"}
	if err := remoteClient.FlushCache(context.Background()); err == nil {
		t.Fatal("FlushCache принял не-loopback BaseURL")
	}
}
