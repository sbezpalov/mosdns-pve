package tools

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
	"github.com/sbezpalov/mosdns-pve/mcp/internal/mosdnsapi"
	"github.com/sbezpalov/mosdns-pve/mcp/internal/runtime"
	"github.com/sbezpalov/mosdns-pve/mcp/internal/store"
)

const configFixture = `# API только локально.
api:
  http: "127.0.0.1:9099"
plugins:
  - tag: udp_server
    type: udp_server
    args:
      listen: "0.0.0.0:53"
  - tag: tcp_server
    type: tcp_server
    args:
      listen: "0.0.0.0:53"
`

const localFixture = `plugins:
  - tag: forward_local
    type: forward
    args:
      concurrent: 2
      upstreams:
        - tag: local_1
          addr: 10.10.10.1
`

const adFixture = `plugins:
  - tag: forward_ad
    type: forward
    args:
      concurrent: 2
      upstreams:
        - tag: ad_1
          addr: 172.16.50.1
`

func TestToolsAgainstMockAPI(t *testing.T) {
	dir := t.TempDir()
	write := func(rel, body string) {
		t.Helper()
		path := filepath.Join(dir, rel)
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write("config.yaml", configFixture)
	write("hosts-home.txt", "dns.home.arpa  10.10.10.53\nwb.home.arpa  10.10.10.2\n")
	write("local-zones.txt", "home.arpa\n#lan: lan\n")
	write("ptr-nets.txt", "# сети\n10.10.10.0/24\n")
	write("allow-domains.txt", "# белый\naqara.com\n")
	write("force-block.txt", "metrics.apple.com\n")
	write("extra-block.txt", "# свои\n")
	write("extra-ru.txt", "# ru\n")
	write("ad-zones.txt", "# AD-зоны\ncorp.example\n")
	write("conf.d/forward-local.yaml", localFixture)
	write("conf.d/forward-ad.yaml", adFixture)
	write("conf.d/forward-foreign.yaml", `plugins:
  - tag: forward_doh
    type: forward
    args:
      upstreams:
        - tag: cloudflare_doh
          addr: https://cloudflare-dns.com/dns-query
          dial_addr: 1.1.1.1
  - tag: forward_dot
    type: forward
    args:
      upstreams:
        - tag: cloudflare_dot
          addr: tls://one.one.one.one
          dial_addr: 1.1.1.1
`)
	metricsSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/metrics" {
			http.NotFound(w, r)
			return
		}
		_, _ = ioWrite(w, "mosdns_cache_query_total{tag=\"cache_main\"} 10\nmosdns_cache_hit_total{tag=\"cache_main\"} 4\nmosdns_metrics_collector_query_total{name=\"main\"} 10\n")
	}))
	t.Cleanup(metricsSrv.Close)

	checks := 0
	reloads := 0
	service := &Service{
		Dir: dir,
		API: &mosdnsapi.Client{BaseURL: metricsSrv.URL, HTTP: metricsSrv.Client()},
		Check: checkFunc(func(context.Context, string) error {
			checks++
			return nil
		}),
		Reloader: reloadFunc(func(context.Context) error {
			reloads++
			return nil
		}),
		ServiceStatus: func(context.Context) (string, error) {
			return "mosdns started", nil
		},
	}
	session := startSession(t, service)
	ctx := context.Background()

	health := call[HealthView](t, ctx, session, "mosdns_health", nil)
	if !health.OK || health.Summary == nil || health.Summary.Queries != 10 || health.Summary.CacheHits != 4 {
		t.Fatalf("health %+v", health)
	}
	gotMetrics := call[metricsSummary](t, ctx, session, "mosdns_metrics", nil)
	if gotMetrics.Summary.CacheHitRatio != 0.4 {
		t.Fatalf("metrics %+v", gotMetrics.Summary)
	}
	routes := call[RoutesView](t, ctx, session, "mosdns_show_routes", nil)
	if len(routes.Upstreams) != 4 {
		t.Fatalf("routes %+v", routes.Upstreams)
	}
	forwardZones := call[ForwardZonesView](t, ctx, session, "mosdns_show_forward_zones", nil)
	if len(forwardZones.Zones) != 1 || forwardZones.Zones[0] != "corp.example" {
		t.Fatalf("forward zones %+v", forwardZones)
	}
	if len(forwardZones.Upstreams) != 1 || forwardZones.Upstreams[0].Addr != "172.16.50.1" {
		t.Fatalf("forward upstreams %+v", forwardZones.Upstreams)
	}
	status := call[StatusView](t, ctx, session, "mosdns_status", nil)
	if status.Service != "mosdns started" || status.Listen == nil || status.Listen.API != "127.0.0.1:9099" {
		t.Fatalf("status %+v", status)
	}
	hosts := call[HostView](t, ctx, session, "mosdns_show_hosts", nil)
	if len(hosts.Hosts) != 2 || !strings.Contains(hosts.PTRPreview, "53.10.10.10.in-addr.arpa") {
		t.Fatalf("hosts %+v", hosts)
	}

	dry := call[ChangeResult](t, ctx, session, "mosdns_set_host", map[string]any{
		"action": "add", "name": "ha.home.arpa", "ip": "10.10.10.3", "dry_run": true,
	})
	if !dry.DryRun || dry.Applied {
		t.Fatalf("dry_run %+v", dry)
	}
	if strings.Contains(readFile(t, dir, "hosts-home.txt"), "ha.home.arpa") {
		t.Fatal("dry_run записал файл")
	}
	if _, failed := callErr(t, ctx, session, "mosdns_set_host", map[string]any{
		"action": "add", "name": "ha.home.arpa", "ip": "10.10.10.3",
	}); !failed {
		t.Fatal("запись без confirm прошла")
	}
	if _, failed := callErr(t, ctx, session, "mosdns_set_host", map[string]any{
		"action": "add", "name": "ha.home.arpa", "ip": "999.1.1.1", "confirm": true,
	}); !failed {
		t.Fatal("плохой IP принят")
	}
	if strings.Contains(readFile(t, dir, "hosts-home.txt"), "ha.home.arpa") {
		t.Fatal("отклонённый вызов записал файл")
	}

	added := call[ChangeResult](t, ctx, session, "mosdns_set_host", map[string]any{
		"action": "add", "name": "ha.home.arpa", "ip": "10.10.10.3", "confirm": true,
	})
	if !added.Applied || added.Reloaded {
		t.Fatalf("add %+v", added)
	}
	body := readFile(t, dir, "hosts-home.txt")
	if !strings.Contains(body, "ha.home.arpa") || !strings.Contains(body, "wb.home.arpa") {
		t.Fatalf("hosts после записи:\n%s", body)
	}
	ptr := readFile(t, dir, "generated/ptr-home.txt")
	if !strings.Contains(ptr, "3.10.10.10.in-addr.arpa. 300 IN PTR ha.home.arpa.") {
		t.Fatalf("PTR:\n%s", ptr)
	}
	if checks == 0 {
		t.Fatal("проверка конфигурации не вызывалась")
	}

	service.Check = checkFunc(func(context.Context, string) error {
		return errors.New("проба не взлетела")
	})
	if _, failed := callErr(t, ctx, session, "mosdns_set_host", map[string]any{
		"action": "update", "name": "ha.home.arpa", "ip": "10.10.10.8", "confirm": true,
	}); !failed {
		t.Fatal("сбой проверки не вернулся клиенту")
	}
	if strings.Contains(readFile(t, dir, "hosts-home.txt"), "10.10.10.8") {
		t.Fatal("после сбоя проверки новый адрес остался на диске")
	}

	rules := call[RuleView](t, ctx, session, "mosdns_list_rules", map[string]any{"list": "allow"})
	if len(rules.Domains) != 1 || rules.Domains[0] != "aqara.com" {
		t.Fatalf("rules %+v", rules)
	}
	service.Check = checkFunc(func(context.Context, string) error { return nil })
	blocked := call[ChangeResult](t, ctx, session, "mosdns_set_rule", map[string]any{
		"list": "extra_block", "action": "add", "domain": "tracker.example", "confirm": true,
	})
	if !blocked.Applied || !strings.Contains(readFile(t, dir, "extra-block.txt"), "tracker.example") {
		t.Fatalf("block %+v", blocked)
	}

	upstream := call[ChangeResult](t, ctx, session, "mosdns_set_upstream", map[string]any{
		"group": "local", "action": "add", "tag": "local_2", "addr": "77.88.8.8", "confirm": true,
	})
	if !upstream.Applied || !strings.Contains(readFile(t, dir, "conf.d/forward-local.yaml"), "77.88.8.8") {
		t.Fatalf("upstream %+v\n%s", upstream, readFile(t, dir, "conf.d/forward-local.yaml"))
	}

	zoneRes := call[ChangeResult](t, ctx, session, "mosdns_set_forward_zone", map[string]any{
		"action": "add", "zone": "50.16.172.in-addr.arpa", "confirm": true,
	})
	if !zoneRes.Applied || !strings.Contains(readFile(t, dir, "ad-zones.txt"), "50.16.172.in-addr.arpa") {
		t.Fatalf("forward_zone %+v\n%s", zoneRes, readFile(t, dir, "ad-zones.txt"))
	}
	if _, failed := callErr(t, ctx, session, "mosdns_set_forward_zone", map[string]any{
		"action": "delete", "zone": "nope.example", "confirm": true,
	}); !failed {
		t.Fatal("удаление отсутствующей зоны прошло")
	}
	adUpstream := call[ChangeResult](t, ctx, session, "mosdns_set_upstream", map[string]any{
		"group": "ad", "action": "add", "tag": "ad_2", "addr": "172.16.50.2", "confirm": true,
	})
	if !adUpstream.Applied || !strings.Contains(readFile(t, dir, "conf.d/forward-ad.yaml"), "172.16.50.2") {
		t.Fatalf("ad upstream %+v\n%s", adUpstream, readFile(t, dir, "conf.d/forward-ad.yaml"))
	}

	listen := call[ChangeResult](t, ctx, session, "mosdns_set_listen", map[string]any{
		"listen": "10.10.10.53:53", "confirm": true,
	})
	if !listen.Applied {
		t.Fatalf("listen %+v", listen)
	}
	cfg := readFile(t, dir, "config.yaml")
	if !strings.Contains(cfg, "10.10.10.53:53") || !strings.Contains(cfg, "127.0.0.1:9099") || !strings.Contains(cfg, "# API только локально.") {
		t.Fatalf("config.yaml:\n%s", cfg)
	}

	reloaded := call[ChangeResult](t, ctx, session, "mosdns_reload", map[string]any{"confirm": true})
	if !reloaded.Reloaded || reloads == 0 {
		t.Fatalf("reload %+v calls=%d", reloaded, reloads)
	}

	ptrRes := call[ChangeResult](t, ctx, session, "mosdns_set_ptr_net", map[string]any{
		"action": "add", "cidr": "192.168.50.0/24", "confirm": true,
	})
	if !ptrRes.Applied || !strings.Contains(readFile(t, dir, "ptr-nets.txt"), "192.168.50.0/24") {
		t.Fatalf("ptr_net %+v", ptrRes)
	}
	listenView := call[storeListenView](t, ctx, session, "mosdns_show_listen", nil)
	if listenView.UDP != "10.10.10.53:53" || listenView.API != "127.0.0.1:9099" {
		t.Fatalf("show_listen %+v", listenView)
	}
	clearUpstream := call[ChangeResult](t, ctx, session, "mosdns_set_upstream", map[string]any{
		"group": "doh", "action": "update", "tag": "cloudflare_doh",
		"addr": "https://cloudflare-dns.com/dns-query", "clear_dial_addr": true, "confirm": true,
	})
	foreignText := readFile(t, dir, "conf.d/forward-foreign.yaml")
	if !clearUpstream.Applied || strings.Count(foreignText, "dial_addr") != 1 {
		t.Fatalf("clear_dial_addr %+v\n%s", clearUpstream, foreignText)
	}
}

type storeListenView struct {
	API string `json:"api"`
	UDP string `json:"udp"`
	TCP string `json:"tcp"`
}

type checkFunc func(context.Context, string) error

func (f checkFunc) Check(ctx context.Context, dir string) error { return f(ctx, dir) }

type reloadFunc func(context.Context) error

func (f reloadFunc) Reload(ctx context.Context) error { return f(ctx) }

func TestPendingKitUpgradeBlocksMutationsAndReload(t *testing.T) {
	dir := t.TempDir()
	pending := filepath.Join(dir, ".mosdns-upgrade.pending")
	if err := os.Mkdir(pending, 0o700); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(dir, "extra-block.txt")
	const original = "domain:existing.example\n"
	if err := os.WriteFile(file, []byte(original), 0o644); err != nil {
		t.Fatal(err)
	}
	checks := 0
	s := &Service{
		Dir:             dir,
		PendingSnapshot: pending,
		Check: checkFunc(func(context.Context, string) error {
			checks++
			return nil
		}),
		Reloader: reloadFunc(func(context.Context) error { return errors.New("перезапуск не ожидался") }),
		API:      &mosdnsapi.Client{},
	}
	ctx := context.Background()
	apply := func() error {
		_, err := s.SetRule(ctx, "extra_block", "add", "blocked.example", false, true, false)
		return err
	}
	if err := apply(); err == nil || !strings.Contains(err.Error(), "прервано обновление комплекта") {
		t.Fatalf("правка при прерванном обновлении: %v", err)
	}
	if _, err := s.Reload(ctx, false, true); err == nil || !strings.Contains(err.Error(), "прервано обновление комплекта") {
		t.Fatalf("перезапуск при прерванном обновлении: %v", err)
	}
	if body, err := os.ReadFile(file); err != nil || string(body) != original || checks != 0 {
		t.Fatalf("до восстановления изменились файлы или вызвана проверка: %q, %d, %v", body, checks, err)
	}
	if err := os.WriteFile(filepath.Join(pending, ".switch"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := apply(); err == nil || !strings.Contains(err.Error(), "mosdns-ctl recover") || checks != 0 {
		t.Fatalf("запись при прерванном изменении конфигурации: проверок %d, %v", checks, err)
	}
}

func startSession(t *testing.T, service *Service) *mcp.ClientSession {
	t.Helper()
	ctx := context.Background()
	server := NewServer(service)
	left, right := mcp.NewInMemoryTransports()
	if _, err := server.Connect(ctx, left, nil); err != nil {
		t.Fatal(err)
	}
	client := mcp.NewClient(&mcp.Implementation{Name: "test", Version: "0"}, nil)
	session, err := client.Connect(ctx, right, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = session.Close() })
	return session
}

func call[T any](t *testing.T, ctx context.Context, session *mcp.ClientSession, name string, args map[string]any) T {
	t.Helper()
	res, err := session.CallTool(ctx, &mcp.CallToolParams{Name: name, Arguments: args})
	if err != nil {
		t.Fatalf("%s: %v", name, err)
	}
	if res.IsError {
		t.Fatalf("%s: %+v", name, res.Content)
	}
	raw, err := json.Marshal(res.StructuredContent)
	if err != nil {
		t.Fatal(err)
	}
	var out T
	if err := json.Unmarshal(raw, &out); err != nil {
		t.Fatalf("%s decode %s: %v", name, raw, err)
	}
	return out
}

func callErr(t *testing.T, ctx context.Context, session *mcp.ClientSession, name string, args map[string]any) (*mcp.CallToolResult, bool) {
	t.Helper()
	res, err := session.CallTool(ctx, &mcp.CallToolParams{Name: name, Arguments: args})
	if err != nil {
		return res, true
	}
	return res, res.IsError
}

func readFile(t *testing.T, dir, rel string) string {
	t.Helper()
	body, err := os.ReadFile(filepath.Join(dir, rel))
	if err != nil {
		t.Fatal(err)
	}
	return string(body)
}

func ioWrite(w http.ResponseWriter, body string) (int, error) {
	return w.Write([]byte(body))
}

func TestReloadRestoresFiles(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "hosts-home.txt")
	const original = "dns.home.arpa  10.10.10.53\n"
	if err := os.WriteFile(path, []byte(original), 0o644); err != nil {
		t.Fatal(err)
	}
	metricsSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = ioWrite(w, "mosdns_cache_hit_total{tag=\"cache_main\"} 0\n")
	}))
	t.Cleanup(metricsSrv.Close)
	attempts := 0
	service := &Service{
		Dir: dir,
		API: &mosdnsapi.Client{BaseURL: metricsSrv.URL, HTTP: metricsSrv.Client()},
		Check: checkFunc(func(context.Context, string) error {
			return nil
		}),
		Reloader: reloadFunc(func(context.Context) error {
			attempts++
			if attempts == 1 {
				if err := os.WriteFile(path, []byte("broken.home.arpa  10.10.10.99\n"), 0o644); err != nil {
					t.Fatal(err)
				}
				return errors.New("служба не подтвердила готовность")
			}
			return nil
		}),
	}
	_, err := service.Reload(context.Background(), false, true)
	if err == nil {
		t.Fatal("сбой reload не вернулся")
	}
	body, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if string(body) != original {
		t.Fatalf("после отката файл %q, попыток reload %d", body, attempts)
	}
	if attempts != 2 {
		t.Fatalf("повторный reload после отката не выполнен: %d", attempts)
	}
}

func TestReloadUsesPreRestartBackupsWhenLastGoodIsDamaged(t *testing.T) {
	dir := t.TempDir()
	hosts := filepath.Join(dir, "hosts-home.txt")
	const confirmed = "dns.home.arpa 10.10.10.53\n"
	const beforeRestart = "dns.home.arpa 10.10.10.54\n"
	if err := os.WriteFile(hosts, []byte(confirmed), 0o644); err != nil {
		t.Fatal(err)
	}
	api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = ioWrite(w, "mosdns_cache_hit_total{tag=\"cache_main\"} 0\n")
	}))
	t.Cleanup(api.Close)
	service := &Service{
		Dir:      dir,
		API:      &mosdnsapi.Client{BaseURL: api.URL, HTTP: api.Client()},
		Check:    checkFunc(func(context.Context, string) error { return nil }),
		Reloader: reloadFunc(func(context.Context) error { return nil }),
	}
	ctx := context.Background()
	if _, err := service.Reload(ctx, false, true); err != nil {
		t.Fatal(err)
	}
	damagedCopy := filepath.Join(dir, ".mcp-backup", "last-good.v1", "hosts-home.txt")
	if err := os.Remove(damagedCopy); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(hosts, []byte(beforeRestart), 0o644); err != nil {
		t.Fatal(err)
	}
	restartError := errors.New("первый перезапуск не удался")
	calls := 0
	service.Reloader = reloadFunc(func(context.Context) error {
		calls++
		if calls == 1 {
			if err := os.WriteFile(hosts, []byte("interrupted reload\n"), 0o644); err != nil {
				t.Fatal(err)
			}
			return restartError
		}
		if got := readFile(t, dir, "hosts-home.txt"); got != beforeRestart {
			t.Errorf("hosts перед повторным reload: %q", got)
		}
		return nil
	})
	result, err := service.Reload(ctx, false, true)
	if !errors.Is(err, restartError) || !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("ожидались причины сбоя перезапуска и снимка: %v", err)
	}
	if calls != 2 || result.Applied || result.Reloaded {
		t.Fatalf("ожидался восстановительный reload: calls=%d result=%+v", calls, result)
	}
	if got := readFile(t, dir, "hosts-home.txt"); got != beforeRestart {
		t.Fatalf("hosts после отката: %q", got)
	}
}

func TestFailedReloadRestoresDerivedPTR(t *testing.T) {
	const originalPTR = "53.10.10.10.in-addr.arpa. 300 IN PTR dns.home.arpa.\n"
	const originalRules = "# baseline\n"
	for _, tc := range []struct {
		name      string
		mutation  bool
		beforePTR string
	}{
		{name: "reload without PTR"},
		{name: "reload with PTR", beforePTR: originalPTR},
		{name: "rule change without PTR", mutation: true},
		{name: "rule change with PTR", mutation: true, beforePTR: originalPTR},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			ptr := filepath.Join(dir, "generated", "ptr-home.txt")
			if err := os.Mkdir(filepath.Dir(ptr), 0o755); err != nil {
				t.Fatal(err)
			}
			if tc.beforePTR != "" {
				if err := os.WriteFile(ptr, []byte(tc.beforePTR), 0o644); err != nil {
					t.Fatal(err)
				}
			}
			if err := os.WriteFile(filepath.Join(dir, "extra-block.txt"), []byte(originalRules), 0o644); err != nil {
				t.Fatal(err)
			}
			api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				_, _ = ioWrite(w, "mosdns_cache_hit_total{tag=\"cache_main\"} 0\n")
			}))
			t.Cleanup(api.Close)
			restartError := errors.New("первый перезапуск не удался")
			calls := 0
			service := &Service{
				Dir:   dir,
				API:   &mosdnsapi.Client{BaseURL: api.URL, HTTP: api.Client()},
				Check: checkFunc(func(context.Context, string) error { return nil }),
				Reloader: reloadFunc(func(context.Context) error {
					calls++
					if calls == 1 {
						if err := os.WriteFile(ptr, []byte("PTR from first reload\n"), 0o644); err != nil {
							t.Fatal(err)
						}
						return restartError
					}
					body, err := os.ReadFile(ptr)
					if tc.beforePTR == "" {
						if !os.IsNotExist(err) {
							t.Errorf("созданный PTR остался перед повторным reload: %q, %v", body, err)
						}
					} else if err != nil || string(body) != tc.beforePTR {
						t.Errorf("PTR перед повторным reload: %q, %v", body, err)
					}
					return nil
				}),
			}
			var err error
			if tc.mutation {
				_, err = service.SetRule(context.Background(), "extra_block", "add", "fixture.example", false, true, true)
			} else {
				_, err = service.Reload(context.Background(), false, true)
			}
			if calls != 2 || !errors.Is(err, restartError) {
				t.Fatalf("сбой и повторный reload: attempts=%d err=%v", calls, err)
			}
			if rules := readFile(t, dir, "extra-block.txt"); rules != originalRules {
				t.Fatalf("правила после отката: %q", rules)
			}
		})
	}
}

func TestSnapshotFailureRollsBackReload(t *testing.T) {
	for _, tc := range []struct {
		name     string
		mutation bool
	}{
		{name: "reload"},
		{name: "rule change", mutation: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			const original = "# last good\n"
			rules := filepath.Join(dir, "extra-block.txt")
			if err := os.WriteFile(rules, []byte(original), 0o644); err != nil {
				t.Fatal(err)
			}
			api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				_, _ = ioWrite(w, "mosdns_cache_hit_total{tag=\"cache_main\"} 0\n")
			}))
			t.Cleanup(api.Close)
			service := &Service{
				Dir:      dir,
				API:      &mosdnsapi.Client{BaseURL: api.URL, HTTP: api.Client()},
				Check:    checkFunc(func(context.Context, string) error { return nil }),
				Reloader: reloadFunc(func(context.Context) error { return nil }),
			}
			ctx := context.Background()
			if _, err := service.Reload(ctx, false, true); err != nil {
				t.Fatalf("сохранение исходного снимка: %v", err)
			}
			calls := 0
			badSnapshotInput := filepath.Join(dir, "ad-zones.txt")
			service.Reloader = reloadFunc(func(context.Context) error {
				calls++
				if calls == 1 {
					if !strings.Contains(readFile(t, dir, "extra-block.txt"), "new.fixture") {
						t.Fatal("правка не дошла до первого reload")
					}
					// После подтверждения службы чтение одного из файлов снимка даст ошибку.
					return os.Mkdir(badSnapshotInput, 0o755)
				}
				if got := readFile(t, dir, "extra-block.txt"); got != original {
					t.Errorf("правила перед повторным reload: %q", got)
				}
				return nil
			})
			var result ChangeResult
			var err error
			if tc.mutation {
				result, err = service.SetRule(ctx, "extra_block", "add", "new.fixture", false, true, true)
			} else {
				if err := os.WriteFile(rules, []byte(original+"new.fixture\n"), 0o644); err != nil {
					t.Fatal(err)
				}
				result, err = service.Reload(ctx, false, true)
			}
			if err == nil || !strings.Contains(err.Error(), "сохранить подтверждённый снимок") {
				t.Fatalf("ошибка снимка не сообщена: result=%+v err=%v", result, err)
			}
			if result.Applied || result.Reloaded {
				t.Fatalf("изменение ошибочно подтверждено: %+v", result)
			}
			if info, statErr := os.Lstat(badSnapshotInput); statErr != nil || !info.IsDir() {
				t.Fatalf("повреждён каталог на месте ad-zones.txt: %v", statErr)
			}
			if tc.mutation {
				// Точечный откат правил не затрагивает ad-zones.txt.
				if calls != 2 || !strings.Contains(err.Error(), "служба перезагружена") {
					t.Fatalf("ожидался откат и повторный reload: calls=%d err=%v", calls, err)
				}
			} else if calls != 1 || !strings.Contains(err.Error(), "откат не удался") {
				// Полный снимок требует отсутствия ad-zones.txt.
				t.Fatalf("после неполного отката повторный reload недопустим: calls=%d err=%v", calls, err)
			}
			if got := readFile(t, dir, "extra-block.txt"); got != original {
				t.Fatalf("правила после отката: %q", got)
			}
			if got := readFile(t, dir, ".mcp-backup/last-good.v1/extra-block.txt"); got != original {
				t.Fatalf("снимок после отката: %q", got)
			}
		})
	}
}

func TestReloadRestoresLastGoodAndConcurrentSetRule(t *testing.T) {
	dir := t.TempDir()
	for rel, content := range map[string]string{
		"config.yaml":                 configFixture,
		"hosts-home.txt":              "dns.home.arpa  10.10.10.53\n",
		"local-zones.txt":             "home.arpa\n",
		"ptr-nets.txt":                "10.10.10.0/24\n",
		"allow-domains.txt":           "aqara.com\n",
		"force-block.txt":             "metrics.apple.com\n",
		"extra-block.txt":             "# block\n",
		"extra-ru.txt":                "# ru\n",
		"conf.d/forward-local.yaml":   localFixture,
		"conf.d/forward-foreign.yaml": "plugins:\n  - tag: forward_doh\n    type: forward\n    args:\n      upstreams:\n        - tag: cf\n          addr: https://cloudflare-dns.com/dns-query\n",
		"conf.d/aaaa-policy.yaml":     "plugins:\n  - tag: aaaa_policy\n    type: sequence\n    args:\n      - exec: noop\n",
		"generated/ptr-home.txt":      "53.10.10.10.in-addr.arpa. 300 IN PTR dns.home.arpa.\n",
	} {
		p := filepath.Join(dir, rel)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	metricsSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = ioWrite(w, "mosdns_cache_hit_total{tag=\"cache_main\"} 0\n")
	}))
	t.Cleanup(metricsSrv.Close)

	failFirstReload := false
	service := &Service{
		Dir:   dir,
		API:   &mosdnsapi.Client{BaseURL: metricsSrv.URL, HTTP: metricsSrv.Client()},
		Check: checkFunc(func(context.Context, string) error { return nil }),
		Reloader: reloadFunc(func(context.Context) error {
			if failFirstReload {
				failFirstReload = false
				return errors.New("reload broken")
			}
			return nil
		}),
	}
	if _, err := service.Reload(context.Background(), false, true); err != nil {
		t.Fatal(err)
	}
	if _, err := service.SetHost(context.Background(), "add", "temp.home.arpa", "10.10.10.44", false, true, false); err != nil {
		t.Fatal(err)
	}
	failFirstReload = true
	if _, err := service.Reload(context.Background(), false, true); err == nil {
		t.Fatal("ожидалась ошибка reload")
	}
	if strings.Contains(readFile(t, dir, "hosts-home.txt"), "temp.home.arpa") {
		t.Fatal("mosdns_reload не откатил staged-изменение до last-good")
	}

	var wg sync.WaitGroup
	for _, dom := range []string{"one.example", "two.example", "three.example", "four.example"} {
		dom := dom
		wg.Add(1)
		go func() {
			defer wg.Done()
			if _, err := service.SetRule(context.Background(), "extra_block", "add", dom, false, true, false); err != nil {
				t.Errorf("concurrent SetRule(%s): %v", dom, err)
			}
		}()
	}
	wg.Wait()
	finalBlock := readFile(t, dir, "extra-block.txt")
	for _, dom := range []string{"one.example", "two.example", "three.example", "four.example"} {
		if !strings.Contains(finalBlock, dom) {
			t.Fatalf("потеряно обновление %s при конкурентной записи:\n%s", dom, finalBlock)
		}
	}

	// Проверка отката при отменённом контексте (rollback использует WithoutCancel).
	cctx, cancel := context.WithCancel(context.Background())
	rollbackReloaded := false
	service.Reloader = reloadFunc(func(ctx context.Context) error {
		if !rollbackReloaded {
			cancel()
			rollbackReloaded = true
			return errors.New("упало с отменой контекста")
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return nil
	})
	res, err := service.SetRule(cctx, "extra_block", "add", "cancel.example", false, true, true)
	if err == nil || res.Applied {
		t.Fatalf("ожидался откат с Applied=false: res=%+v err=%v", res, err)
	}
	if strings.Contains(readFile(t, dir, "extra-block.txt"), "cancel.example") {
		t.Fatal("отменённый запрос не откатил файл")
	}
}

func TestForwardZonesWithoutADFiles(t *testing.T) {
	dir := t.TempDir()
	write := func(rel, body string) {
		t.Helper()
		path := filepath.Join(dir, rel)
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write("local-zones.txt", "home.arpa\n")
	write("allow-domains.txt", "# белый\n")
	write("force-block.txt", "# block\n")
	write("extra-block.txt", "# block\n")
	write("extra-ru.txt", "# ru\n")
	write("conf.d/forward-local.yaml", localFixture)
	write("conf.d/forward-foreign.yaml", `plugins:
  - tag: forward_doh
    type: forward
    args:
      upstreams:
        - tag: cloudflare_doh
          addr: https://cloudflare-dns.com/dns-query
`)
	service := &Service{Dir: dir}

	routes, err := service.ShowRoutes(context.Background())
	if err != nil {
		t.Fatalf("show_routes без ad-файлов: %v", err)
	}
	for _, up := range routes.Upstreams {
		if up.Group == "ad" {
			t.Fatalf("upstream ad без файла: %+v", up)
		}
	}
	view, err := service.ShowForwardZones(context.Background())
	if err != nil {
		t.Fatalf("show_forward_zones без ad-файлов: %v", err)
	}
	if len(view.Zones) != 0 || len(view.Upstreams) != 0 {
		t.Fatalf("ожидались пустые списки: %+v", view)
	}
	if !strings.Contains(view.Note, "появится после обновления конфигурации комплекта") {
		t.Fatalf("note %+v", view)
	}

	write("conf.d/forward-ad.yaml", adFixture)
	view, err = service.ShowForwardZones(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if len(view.Upstreams) != 1 || view.Upstreams[0].Group != "ad" || view.Upstreams[0].Addr != "172.16.50.1" {
		t.Fatalf("upstreams ad: %+v", view.Upstreams)
	}
	routes, err = service.ShowRoutes(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	found := false
	for _, up := range routes.Upstreams {
		if up.Group == "ad" {
			found = true
		}
	}
	if !found {
		t.Fatalf("routes без upstream ad: %+v", routes.Upstreams)
	}
}

func TestThreatFeedSummariesReadOnly(t *testing.T) {
	dir := t.TempDir()
	write := func(rel, body string) {
		t.Helper()
		path := filepath.Join(dir, rel)
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write("config.yaml", configFixture)
	write("hosts-home.txt", "dns.home.arpa 10.10.10.53\n")
	write("local-zones.txt", "home.arpa\n")
	write("ptr-nets.txt", "10.10.10.0/24\n")
	write("allow-domains.txt", "# allow\n")
	write("force-block.txt", "# block\n")
	write("extra-block.txt", "# extra\n")
	write("extra-ru.txt", "# ru\n")
	write("conf.d/forward-local.yaml", localFixture)
	write("conf.d/forward-foreign.yaml", `plugins:
  - tag: forward_doh
    type: forward
    args:
      upstreams:
        - tag: cloudflare_doh
          addr: https://cloudflare-dns.com/dns-query
`)
	service := &Service{Dir: dir}

	routes, err := service.ShowRoutes(context.Background())
	if err != nil {
		t.Fatalf("show_routes без TI-файлов: %v", err)
	}
	for _, r := range routes.Rules {
		if r.List == "threat_domains" || r.List == "threat_ips" {
			t.Fatalf("не должно быть TI-файлов при их отсутствии: %+v", r)
		}
	}

	write("lists/threat-domains.txt", "# stub\ndomain:malware.test\ndomain:phish.test\n")
	write("lists/threat-ips.txt", "198.51.100.77/32\n")

	routes, err = service.ShowRoutes(context.Background())
	if err != nil {
		t.Fatalf("show_routes с TI-файлами: %v", err)
	}
	seen := map[string]RuleSummary{}
	for _, r := range routes.Rules {
		seen[r.List] = r
	}
	if td, ok := seen["threat_domains"]; !ok || td.Editable || td.Count != 2 {
		t.Fatalf("ожидались read-only threat_domains с 2 записями: %+v", td)
	}
	if ti, ok := seen["threat_ips"]; !ok || ti.Editable || ti.Count != 1 {
		t.Fatalf("ожидались read-only threat_ips с 1 записью: %+v", ti)
	}

	status, err := service.Status(context.Background())
	if err != nil {
		t.Fatalf("status с TI-файлами: %v", err)
	}
	statusFiles := map[string]FileInfo{}
	for _, f := range status.Files {
		statusFiles[f.Name] = f
	}
	if statusFiles["lists/threat-domains.txt"].Lines != 3 {
		t.Fatalf("status threat-domains: %+v", statusFiles["lists/threat-domains.txt"])
	}
	if statusFiles["lists/threat-ips.txt"].Lines != 1 {
		t.Fatalf("status threat-ips: %+v", statusFiles["lists/threat-ips.txt"])
	}
}

func TestWave1ToolsEndToEnd(t *testing.T) {
	dir := t.TempDir()
	write := func(rel, body string) {
		t.Helper()
		path := filepath.Join(dir, rel)
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	write("config.yaml", configFixture)
	write("local-zones.txt", "home.arpa\n#lan: lan\n")
	write("hosts-home.txt", "dns.home.arpa  10.10.10.53\n#lan: dns.lan  10.10.10.53\nwb.home.arpa  10.10.10.2\n")
	write("local-records.txt", "# PTR\n")
	write("private-nets.txt", "10.0.0.0/8\n")
	write("ptr-nets.txt", "10.10.10.0/24\n")
	write("allow-domains.txt", "aqara.com\n")
	write("extra-allow.txt", "unblocked.example\nforced-and-allowed.example\n")
	write("force-block.txt", "forced-and-allowed.example\n")
	write("extra-block.txt", "# custom block\n")
	write("extra-ru.txt", "custom-ru.example\n")
	write("ad-zones.txt", "corp.example\n")
	write("bogus-ips.txt", "198.51.100.0/24\n")
	write("lists/ads-domains.txt", "domain:ads.corp.example\ndomain:unblocked.example\n")
	write("lists/ru-domains.txt", "domain:ru.example\n")
	write("lists/geoip-ru.txt", "203.0.113.0/24\n")
	write("lists/threat-domains.txt", "domain:bad.test\n")
	write("lists/threat-ips.txt", "203.0.113.55/32\n")
	write("lists/.last-update", "ok\n")
	write("lists/.last-update.threat-domains", "ok\n")
	write("lists/.threat-enabled", "1 0\n")
	write("conf.d/aaaa-policy.block.yaml", "plugins:\n  - tag: aaaa_policy\n    type: sequence\n    args:\n      - matches:\n          - qtype 28\n        exec: reject 0\n")
	write("conf.d/aaaa-policy.pass.yaml", "plugins:\n  - tag: aaaa_policy\n    type: sequence\n    args:\n      - exec: return\n")
	write("conf.d/aaaa-policy.yaml", "plugins:\n  - tag: aaaa_policy\n    type: sequence\n    args:\n      - matches:\n          - qtype 28\n        exec: reject 0\n")
	write("conf.d/forward-local.yaml", localFixture)
	write("conf.d/forward-ad.yaml", adFixture)
	write("conf.d/forward-foreign.yaml", "plugins:\n  - tag: forward_doh\n    type: forward\n    args:\n      upstreams:\n        - tag: cloudflare_doh\n          addr: https://cloudflare-dns.com/dns-query\n")
	write("update-lists.conf", "THREAT_DOMAIN_URLS='https://example.test/d.txt'\n")

	var flushed []string
	apiSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/metrics":
			_, _ = ioWrite(w, "mosdns_cache_query_total{tag=\"cache_main\"} 10\nmosdns_cache_hit_total{tag=\"cache_main\"} 5\nmosdns_cache_query_total{tag=\"cache_servfail\"} 4\nmosdns_cache_hit_total{tag=\"cache_servfail\"} 1\nmosdns_cache_size_current{tag=\"cache_servfail\"} 2\nmosdns_metrics_collector_query_total{name=\"main\"} 20\n")
		case "/plugins/cache_main/flush", "/plugins/cache_servfail/flush":
			flushed = append(flushed, r.URL.Path)
			w.WriteHeader(http.StatusOK)
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(apiSrv.Close)

	checks := 0
	reloads := 0
	recovered := 0
	service := &Service{
		Dir: dir,
		API: &mosdnsapi.Client{BaseURL: apiSrv.URL, HTTP: apiSrv.Client()},
		Check: checkFunc(func(context.Context, string) error {
			checks++
			return nil
		}),
		Reloader: reloadFunc(func(context.Context) error {
			reloads++
			return nil
		}),
		Recoverer: func(context.Context) (string, error) {
			recovered++
			return "recovered ok", nil
		},
		ServiceStatus: func(context.Context) (string, error) {
			return "mosdns started", nil
		},
	}
	session := startSession(t, service)
	ctx := context.Background()

	// 1. Status & ShowRoutes читают .last-update* и .threat-enabled + extra_allow.
	routes := call[RoutesView](t, ctx, session, "mosdns_show_routes", nil)
	ruleMap := map[string]RuleSummary{}
	for _, r := range routes.Rules {
		ruleMap[r.List] = r
	}
	if !ruleMap["extra_allow"].Editable || ruleMap["extra_allow"].Count != 2 {
		t.Fatalf("extra_allow summary: %+v", ruleMap["extra_allow"])
	}
	if ruleMap["threat_domains"].Enabled == nil || !*ruleMap["threat_domains"].Enabled || ruleMap["threat_ips"].Enabled == nil || *ruleMap["threat_ips"].Enabled {
		t.Fatalf("threat enabled flags: td=%+v ti=%+v", ruleMap["threat_domains"], ruleMap["threat_ips"])
	}
	status := call[StatusView](t, ctx, session, "mosdns_status", nil)
	fileMap := map[string]FileInfo{}
	for _, f := range status.Files {
		fileMap[f.Name] = f
	}
	if fileMap["lists/ads-domains.txt"].Modified == "" || fileMap["lists/threat-domains.txt"].Modified == "" {
		t.Fatalf("ожидались Modified из .last-update*: %+v", fileMap)
	}

	// 2. mosdns_apply_batch: dry_run и реальная пакетная правка за 1 check + 1 reload.
	batchDry := call[ChangeResult](t, ctx, session, "mosdns_apply_batch", map[string]any{
		"hosts":    []map[string]any{{"action": "add", "name": "ha.home.arpa", "ip": "10.10.10.3"}},
		"rules":    []map[string]any{{"list": "extra_allow", "action": "add", "domain": "batch.example"}},
		"ptr_nets": []map[string]any{{"action": "add", "cidr": "192.168.50.0/24"}},
		"dry_run":  true,
	})
	if !batchDry.DryRun || batchDry.Applied {
		t.Fatalf("batch dry_run: %+v", batchDry)
	}
	if strings.Contains(readFile(t, dir, "hosts-home.txt"), "ha.home.arpa") {
		t.Fatal("dry_run изменил hosts-home.txt")
	}
	prevChecks, prevReloads := checks, reloads
	batchRes := call[ChangeResult](t, ctx, session, "mosdns_apply_batch", map[string]any{
		"hosts":    []map[string]any{{"action": "add", "name": "ha.home.arpa", "ip": "10.10.10.3"}},
		"rules":    []map[string]any{{"list": "extra_allow", "action": "add", "domain": "batch.example"}},
		"ptr_nets": []map[string]any{{"action": "add", "cidr": "192.168.50.0/24"}},
		"confirm":  true,
		"reload":   true,
	})
	if !batchRes.Applied || !batchRes.Reloaded || checks != prevChecks+1 || reloads != prevReloads+1 {
		t.Fatalf("apply_batch: res=%+v checks=%d reloads=%d", batchRes, checks-prevChecks, reloads-prevReloads)
	}

	// 3. mosdns_explain: ключевые ветви маршрутизации.
	exHost := call[ExplainView](t, ctx, session, "mosdns_explain", map[string]any{"target": "wb.home.arpa"})
	if exHost.Verdict != "LOCAL_HOST" || exHost.Route != "hosts_local" {
		t.Fatalf("explain host: %+v", exHost)
	}
	exPTR := call[ExplainView](t, ctx, session, "mosdns_explain", map[string]any{"target": "10.10.10.3"})
	if exPTR.Verdict != "LOCAL_PTR" || exPTR.Route != "ptr_local" {
		t.Fatalf("explain ptr: %+v", exPTR)
	}
	exAD := call[ExplainView](t, ctx, session, "mosdns_explain", map[string]any{"target": "ads.corp.example", "qtype": "AAAA"})
	if exAD.Verdict != "AD_FORWARD" || exAD.Route != "forward_ad" {
		t.Fatalf("explain AD priority over ads & AAAA: %+v", exAD)
	}
	exAAAA := call[ExplainView](t, ctx, session, "mosdns_explain", map[string]any{"target": "example.com", "qtype": "AAAA"})
	if exAAAA.Verdict != "AAAA_BLOCKED" {
		t.Fatalf("explain AAAA_BLOCKED: %+v", exAAAA)
	}
	exForce := call[ExplainView](t, ctx, session, "mosdns_explain", map[string]any{"target": "forced-and-allowed.example"})
	if exForce.Verdict != "BLOCKED_FORCE" {
		t.Fatalf("explain force overrides extra-allow: %+v", exForce)
	}
	exAllow := call[ExplainView](t, ctx, session, "mosdns_explain", map[string]any{"target": "unblocked.example"})
	if exAllow.Verdict != "ROUTE_FOREIGN" || len(exAllow.Notes) == 0 {
		t.Fatalf("explain extra-allow unblock: %+v", exAllow)
	}
	exRU := call[ExplainView](t, ctx, session, "mosdns_explain", map[string]any{"target": "sub.ru.example", "resp_ip": "198.51.100.10"})
	if exRU.Verdict != "ROUTE_RU" || len(exRU.Notes) == 0 {
		t.Fatalf("explain RU + bogus IP: %+v", exRU)
	}
	exThreatIP := call[ExplainView](t, ctx, session, "mosdns_explain", map[string]any{"target": "foreign.example", "resp_ip": "203.0.113.55"})
	if exThreatIP.Verdict != "BLOCKED_THREAT_IP" {
		t.Fatalf("explain threat IP: %+v", exThreatIP)
	}

	// 4. mosdns_flush_cache и mosdns_recover.
	if _, failed := callErr(t, ctx, session, "mosdns_flush_cache", map[string]any{}); !failed {
		t.Fatal("flush_cache без confirm прошёл")
	}
	flushRes := call[ChangeResult](t, ctx, session, "mosdns_flush_cache", map[string]any{"confirm": true})
	if !flushRes.Applied || len(flushed) != 2 {
		t.Fatalf("flush_cache: %+v paths=%v", flushRes, flushed)
	}
	if _, failed := callErr(t, ctx, session, "mosdns_recover", map[string]any{}); !failed {
		t.Fatal("recover без confirm прошёл")
	}
	recRes := call[ChangeResult](t, ctx, session, "mosdns_recover", map[string]any{"confirm": true})
	if !recRes.Applied || recovered != 1 {
		t.Fatalf("recover: %+v recovered=%d", recRes, recovered)
	}

	// 5. mosdns_set_policy: включает .lan и отключает AAAA block; reload=true ротирует last-good.v1 -> previous.
	polRes := call[ChangeResult](t, ctx, session, "mosdns_set_policy", map[string]any{
		"aaaa": "pass", "lan": "on", "confirm": true, "reload": true,
	})
	if !polRes.Applied || !polRes.Reloaded || strings.Contains(readFile(t, dir, "conf.d/aaaa-policy.yaml"), "reject 0") {
		t.Fatalf("set_policy aaaa=pass: %+v", polRes)
	}
	if strings.Contains(readFile(t, dir, "local-zones.txt"), "#lan:") || strings.Contains(readFile(t, dir, "hosts-home.txt"), "#lan: dns.lan") {
		t.Fatalf("set_policy lan=on не активировал .lan")
	}

	// 6. Неподтверждённая перезагрузкой правка -> mosdns_rollback к last-good.v1, затем previous=true к более раннему снимку.
	_ = call[ChangeResult](t, ctx, session, "mosdns_set_rule", map[string]any{
		"list": "extra_allow", "action": "add", "domain": "temp-before-rollback.example", "confirm": true,
	})
	rbDry := call[ChangeResult](t, ctx, session, "mosdns_rollback", map[string]any{"dry_run": true})
	if !rbDry.DryRun || rbDry.Applied {
		t.Fatalf("rollback dry_run: %+v", rbDry)
	}
	rbRes := call[ChangeResult](t, ctx, session, "mosdns_rollback", map[string]any{"confirm": true})
	if !rbRes.Applied || strings.Contains(readFile(t, dir, "extra-allow.txt"), "temp-before-rollback.example") {
		t.Fatalf("rollback last-good.v1 не убрал временную правку: %+v", rbRes)
	}
	rbPrev := call[ChangeResult](t, ctx, session, "mosdns_rollback", map[string]any{"previous": true, "confirm": true})
	if !rbPrev.Applied || !strings.Contains(readFile(t, dir, "conf.d/aaaa-policy.yaml"), "reject 0") {
		t.Fatalf("rollback previous не вернул aaaa=block: %+v", rbPrev)
	}

	// 7. mosdns_export_profile и mosdns_import_profile на ведомый узел.
	prof := call[HAProfile](t, ctx, session, "mosdns_export_profile", nil)
	if prof.SchemaVersion != 1 || prof.Fingerprint == "" {
		t.Fatalf("export_profile: %+v", prof)
	}
	for _, h := range prof.Hosts {
		if h.Name == "dns.home.arpa" || h.Name == "dns.lan" {
			t.Fatalf("профиль утёк self-хост узла: %+v", h)
		}
	}

	dir2 := t.TempDir()
	copyFile := func(rel, body string) {
		p := filepath.Join(dir2, rel)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	copyFile("config.yaml", strings.Replace(configFixture, "127.0.0.1:9099", "127.0.0.1:9099", 1))
	copyFile("local-zones.txt", "home.arpa\n#lan: lan\n")
	copyFile("hosts-home.txt", "dns.home.arpa  10.10.10.54\n#lan: dns.lan  10.10.10.54\n")
	copyFile("generated/hosts-node.txt", "dns.home.arpa 10.10.10.54\n#lan: dns.lan 10.10.10.54\n")
	copyFile("ptr-nets.txt", "10.10.10.0/24\n")
	copyFile("allow-domains.txt", "#\n")
	copyFile("force-block.txt", "#\n")
	copyFile("extra-block.txt", "#\n")
	copyFile("extra-ru.txt", "#\n")
	copyFile("conf.d/aaaa-policy.block.yaml", readFile(t, dir, "conf.d/aaaa-policy.block.yaml"))
	copyFile("conf.d/aaaa-policy.pass.yaml", readFile(t, dir, "conf.d/aaaa-policy.pass.yaml"))
	copyFile("conf.d/aaaa-policy.yaml", readFile(t, dir, "conf.d/aaaa-policy.pass.yaml"))
	copyFile("conf.d/forward-local.yaml", localFixture)
	copyFile("conf.d/forward-ad.yaml", adFixture)
	copyFile("conf.d/forward-router.yaml", "plugins:\n  - tag: forward_router\n    type: forward\n    args:\n      upstreams:\n        - tag: router_1\n          addr: 10.10.10.1\n")

	secService := &Service{
		Dir:      dir2,
		Check:    checkFunc(func(context.Context, string) error { return nil }),
		Reloader: reloadFunc(func(context.Context) error { return nil }),
	}
	secSession := startSession(t, secService)
	impRes := call[ChangeResult](t, ctx, secSession, "mosdns_import_profile", map[string]any{
		"profile": prof, "confirm": true,
	})
	if !impRes.Applied {
		t.Fatalf("import_profile: %+v", impRes)
	}
	secHosts := readFile(t, dir2, "hosts-home.txt")
	if !strings.Contains(secHosts, "dns.home.arpa  10.10.10.54") || strings.Contains(secHosts, "10.10.10.53") {
		t.Fatalf("ведомый узел потерял собственный dns.home.arpa:\n%s", secHosts)
	}
	if !strings.Contains(secHosts, "wb.home.arpa") {
		t.Fatalf("ведомый узел не получил wb.home.arpa:\n%s", secHosts)
	}
	secNode := readFile(t, dir2, "generated/hosts-node.txt")
	if !strings.Contains(secNode, "dns.home.arpa 10.10.10.54") {
		t.Fatalf("ведомый узел потерял generated/hosts-node.txt:\n%s", secNode)
	}
	if !strings.Contains(readFile(t, dir2, "generated/local-names.txt"), "full:wb.home.arpa") {
		t.Fatal("импорт не обновил generated/local-names.txt")
	}
	secForeign := readFile(t, dir2, "conf.d/forward-foreign.yaml")
	if !strings.Contains(secForeign, "forward_doh") {
		t.Fatalf("импорт не перенёс DoH в forward-foreign.yaml:\n%s", secForeign)
	}
	profDot := prof
	profDot.Upstreams = append(append([]store.Upstream(nil), prof.Upstreams...), store.Upstream{
		Group: "dot", Tag: "cf_dot", Addr: "tls://one.one.one.one", DialAddr: "1.1.1.1",
	})
	if resDot := call[ChangeResult](t, ctx, secSession, "mosdns_import_profile", map[string]any{
		"profile": profDot, "confirm": true,
	}); !resDot.Applied {
		t.Fatalf("import_profile с DoT: %+v", resDot)
	}
	secForeignDot := readFile(t, dir2, "conf.d/forward-foreign.yaml")
	if !strings.Contains(secForeignDot, "forward_dot") || !strings.Contains(secForeignDot, "enable_pipeline: true") {
		t.Fatalf("импорт не перенёс DoT с enable_pipeline в forward-foreign.yaml:\n%s", secForeignDot)
	}
	badProf := prof
	badProf.LocalZones = append(append([]store.Zone(nil), prof.LocalZones...), store.Zone{Name: "regexp:bad", Active: true})
	if _, failed := callErr(t, ctx, secSession, "mosdns_import_profile", map[string]any{"profile": badProf, "confirm": true}); !failed {
		t.Fatal("import_profile принял зону с ':'")
	}

	// Пост-аудит: Explain на TXT не подставляет IP из hosts-home и ad-zones для non-PTR; Rollback удаляет новый отсутствовавший файл.
	exHostTXT := call[ExplainView](t, ctx, session, "mosdns_explain", map[string]any{"target": "wb.home.arpa", "qtype": "TXT"})
	if exHostTXT.Verdict != "LOCAL_NODATA" || (exHostTXT.Matched != nil && len(exHostTXT.Matched.Answers) > 0) {
		t.Fatalf("explain host TXT: %+v", exHostTXT)
	}
	exNonPTR := call[ExplainView](t, ctx, session, "mosdns_explain", map[string]any{"target": "1.55.16.172.in-addr.arpa", "qtype": "TXT"})
	if exNonPTR.Verdict == "AD_PTR" {
		t.Fatalf("explain ad-zones вне ptr-nets не должен срабатывать для TXT: %+v", exNonPTR)
	}
	if err := os.WriteFile(filepath.Join(dir, "hosts-override.txt"), []byte("override.example 10.10.10.99\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	rbDel := call[ChangeResult](t, ctx, session, "mosdns_rollback", map[string]any{"confirm": true})
	if !rbDel.Applied {
		t.Fatalf("rollback удаления отсутствовавшего файла: %+v", rbDel)
	}
	if _, statErr := os.Lstat(filepath.Join(dir, "hosts-override.txt")); !os.IsNotExist(statErr) {
		t.Fatalf("rollback не удалил hosts-override.txt, отсутствовавший в снимке: %v", statErr)
	}

	// 8. Wave 2: forward_router + generated/local-names.txt (честный NXDOMAIN на AAAA) в Explain и SetUpstream(router).
	routerSet := call[ChangeResult](t, ctx, secSession, "mosdns_set_upstream", map[string]any{
		"group": "router", "action": "add", "tag": "router_2", "addr": "10.10.10.254", "confirm": true,
	})
	if !routerSet.Applied || !strings.Contains(readFile(t, dir2, "conf.d/forward-router.yaml"), "10.10.10.254") {
		t.Fatalf("set_upstream(router): %+v", routerSet)
	}
	copyFile("private-nets.txt", "172.16.0.0/12\n")
	exRouter := call[ExplainView](t, ctx, secSession, "mosdns_explain", map[string]any{"target": "5.20.16.172.in-addr.arpa"})
	if exRouter.Verdict != "PRIVATE_PTR" || exRouter.Route != "forward_router" {
		t.Fatalf("explain forward_router: %+v", exRouter)
	}
	exUnknownAAAA := call[ExplainView](t, ctx, secSession, "mosdns_explain", map[string]any{"target": "nonexistent.home.arpa", "qtype": "AAAA"})
	if exUnknownAAAA.Verdict != "LOCAL_NXDOMAIN" || exUnknownAAAA.RCode != "NXDOMAIN" {
		t.Fatalf("explain AAAA NXDOMAIN с local-names.txt: %+v", exUnknownAAAA)
	}

	// 9. mosdns_update_lists: требует confirm=true, проверяет PendingSnapshot и передаёт флаги.
	var updForce, updNoRestart bool
	secService.ListsUpdater = func(_ context.Context, force, noRestart bool) (string, error) {
		updForce, updNoRestart = force, noRestart
		return "списки обновлены test", nil
	}
	if _, failed := callErr(t, ctx, secSession, "mosdns_update_lists", map[string]any{"force": true}); !failed {
		t.Fatal("mosdns_update_lists без confirm прошёл")
	}
	pendingFile := filepath.Join(dir2, ".mcp-pending-test")
	if err := os.WriteFile(pendingFile, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	secService.PendingSnapshot = pendingFile
	if _, failed := callErr(t, ctx, secSession, "mosdns_update_lists", map[string]any{"confirm": true}); !failed {
		t.Fatal("mosdns_update_lists прошёл при активном PendingSnapshot")
	}
	_ = os.Remove(pendingFile)
	updRes := call[ChangeResult](t, ctx, secSession, "mosdns_update_lists", map[string]any{
		"force": true, "no_restart": true, "confirm": true,
	})
	if !updRes.Applied || updRes.Reloaded || !updForce || !updNoRestart {
		t.Fatalf("mosdns_update_lists: res=%+v force=%v noRestart=%v", updRes, updForce, updNoRestart)
	}

	// UpdateLists уважает внутрипроцессную блокировку runtime.AcquireInProcessLock.
	unlock, lockErr := runtime.AcquireInProcessLock(ctx, dir2)
	if lockErr != nil {
		t.Fatal(lockErr)
	}
	shortCtx, cancelShort := context.WithTimeout(ctx, 40*time.Millisecond)
	defer cancelShort()
	if _, err := secService.UpdateLists(shortCtx, false, false, true); !errors.Is(err, context.DeadlineExceeded) {
		unlock()
		t.Fatalf("UpdateLists должен ждать AcquireInProcessLock: %v", err)
	}
	unlock()
}
