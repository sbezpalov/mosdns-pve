package store

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const hostsFixture = `# Локальные имена.
dns.home.arpa        10.10.10.53
wb.home.arpa         10.10.10.2
ha.home.arpa         10.10.10.3

# --- то же для зоны .lan ---
#lan: wb.lan          10.10.10.2
`

func TestMutateHostsPreservesComments(t *testing.T) {
	next, err := MutateHosts(hostsFixture, "add", "mqtt.home.arpa", "10.10.10.2", false)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(next, "# Локальные имена.") || !strings.Contains(next, "#lan: wb.lan") {
		t.Fatalf("комментарии потеряны:\n%s", next)
	}
	if !strings.Contains(next, "mqtt.home.arpa  10.10.10.2") {
		t.Fatalf("запись не добавлена:\n%s", next)
	}
	updated, err := MutateHosts(next, "update", "WB.home.arpa", "10.10.10.9", false)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(updated, "wb.home.arpa  10.10.10.9") {
		t.Fatalf("адрес не обновлён:\n%s", updated)
	}
	deleted, err := MutateHosts(updated, "delete", "mqtt.home.arpa", "", false)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(deleted, "mqtt.home.arpa") {
		t.Fatalf("имя не удалено:\n%s", deleted)
	}
	if _, err := MutateHosts(deleted, "add", "mqtt.home.arpa", "not-an-ip", false); err == nil {
		t.Fatal("некорректный IP принят")
	}
	if _, err := MutateHosts(deleted, "add", "mqtt.home.arpa", "10.10.10.2", false); err != nil {
		t.Fatal(err)
	}
	if _, err := MutateHosts(hostsFixture, "add", "mqtt.home.arpa", "10.10.10.2", false); err != nil {
		t.Fatal(err)
	}
	again, err := MutateHosts(hostsFixture, "add", "dns.home.arpa", "10.10.10.54", false)
	if err == nil || again != "" {
		t.Fatal("повторное имя должно отклоняться")
	}
	lanAdded, err := MutateHosts(hostsFixture, "add", "tv.lan", "10.10.10.20", false)
	if err != nil || !strings.Contains(lanAdded, "tv.lan  10.10.10.20 #lan") {
		t.Fatalf("активная запись .lan должна помечаться #lan:\n%s (%v)", lanAdded, err)
	}
	parsed := ParseHosts("full:cam.home.arpa\t10.10.10.30 fd00::30\t# camera\r\n")
	if len(parsed) != 1 || parsed[0].Name != "cam.home.arpa" || len(parsed[0].IPs) != 1 || parsed[0].IPs[0] != "10.10.10.30" {
		t.Fatalf("разбор full/IPv6/таб-комментария: %+v", parsed)
	}
}

func TestGeneratePTR(t *testing.T) {
	got := GeneratePTR(hostsFixture)
	if !strings.Contains(got, "53.10.10.10.in-addr.arpa. 300 IN PTR dns.home.arpa.") {
		t.Fatalf("PTR dns:\n%s", got)
	}
	if !strings.Contains(got, "2.10.10.10.in-addr.arpa. 300 IN PTR wb.home.arpa.") {
		t.Fatalf("первое имя для IP должно побеждать:\n%s", got)
	}
	if strings.Contains(got, "wb.lan") {
		t.Fatalf("выключенная строка #lan попала в PTR:\n%s", got)
	}
	if GeneratePTR("# only\n") != "invalid.in-addr.arpa. 300 IN PTR invalid.\n" {
		t.Fatal("пустой PTR")
	}
}

func TestRulesAndPTRNets(t *testing.T) {
	content := "# comment\nexample.com\n"
	added, err := MutateRule(content, "add", "Aqara.com")
	if err != nil {
		t.Fatal(err)
	}
	if strings.Count(added, "Aqara.com") != 1 || !strings.Contains(added, "# comment") {
		t.Fatalf("добавление:\n%s", added)
	}
	dup, err := MutateRule(added, "add", "aqara.com")
	if err != nil || strings.Count(strings.ToLower(dup), "aqara.com") != 1 {
		t.Fatalf("дубль: %v\n%s", err, dup)
	}
	removed, err := MutateRule(added, "remove", "example.com")
	if err != nil || strings.Contains(removed, "example.com") {
		t.Fatalf("удаление: %v\n%s", err, removed)
	}
	if _, err := MutateRule(content, "add", "regexp:.*"); err == nil {
		t.Fatal("regexp принят")
	}
	if _, err := RulePath("lists"); err == nil {
		t.Fatal("служебный список принят")
	}

	nets := "# сети\n10.10.10.0/24\n"
	withSecond, err := MutatePTRNet(nets, "add", "10.0.0.0/8")
	if err != nil || !strings.Contains(withSecond, "10.0.0.0/8") || !strings.Contains(withSecond, "# сети") {
		t.Fatalf("сеть: %v\n%s", err, withSecond)
	}
	if _, err := MutatePTRNet(nets, "delete", "10.10.10.0/24"); err == nil {
		t.Fatal("последняя сеть удалена")
	}
	if _, err := MutatePTRNet(nets, "add", "0.0.0.0/0"); err == nil {
		t.Fatal("нулевая сеть принята")
	}
}

func TestAddressUpdatePreservesConcurrency(t *testing.T) {
	for _, group := range []string{"ad", "router"} {
		cfg := "plugins: [{tag: forward_" + group + ", args: {concurrent: 1, upstreams: " +
			"[{tag: one, addr: 192.0.2.1}, {tag: two, addr: 192.0.2.2}]}}]"
		out, err := MutateUpstream([]byte(cfg), group, "update", "one", "192.0.2.3", "")
		if err != nil || !strings.Contains(string(out), "concurrent: 1") || !strings.Contains(string(out), "192.0.2.3") {
			t.Errorf("%s: unrelated options changed: %s, %v", group, out, err)
		}
	}
}

func TestUpstreamEditsRequireUniqueTags(t *testing.T) {
	const one = "plugins: [{tag: forward_local, args: {upstreams: [{tag: primary, addr: 192.0.2.1}]}}]"
	const two = "plugins: [{tag: forward_local, args: {upstreams: [{tag: primary, addr: 192.0.2.1}, {tag: PRIMARY, addr: 192.0.2.2}]}}]"
	const repeated = "plugins: [{tag: forward_local, args: {upstreams: [{tag: primary, addr: 192.0.2.1}]}}, {tag: forward_local, args: {upstreams: [{tag: other, addr: 192.0.2.2}]}}]"
	for _, tc := range []struct{ data, action, tag string }{
		{one, "add", "PRIMARY"},
		{two, "update", "primary"},
		{two, "delete", "PRIMARY"},
		{repeated, "update", "primary"},
	} {
		out, err := MutateUpstream([]byte(tc.data), "local", tc.action, tc.tag, "192.0.2.3", "")
		if err == nil || len(out) != 0 {
			t.Errorf("ambiguous %s %s accepted", tc.action, tc.tag)
		}
	}
}

func TestListenAndUpstreams(t *testing.T) {
	const cfg = `# API только локально.
api:
  http: "127.0.0.1:9099"
plugins:
  - tag: udp_server
    type: udp_server
    args:
      entry: main
      listen: "0.0.0.0:53"
  - tag: tcp_server
    type: tcp_server
    args:
      entry: main
      listen: "0.0.0.0:53"
`
	updated, err := SetDNSListen([]byte(cfg), "10.10.10.53:53")
	if err != nil {
		t.Fatal(err)
	}
	text := string(updated)
	if !strings.Contains(text, "# API только локально.") {
		t.Fatalf("комментарий потерян:\n%s", text)
	}
	if !strings.Contains(text, `http: "127.0.0.1:9099"`) {
		t.Fatalf("api.http изменён:\n%s", text)
	}
	got, err := ReadListen(updated)
	if err != nil {
		t.Fatal(err)
	}
	if got.UDP != "10.10.10.53:53" || got.TCP != "10.10.10.53:53" || got.API != "127.0.0.1:9099" {
		t.Fatalf("listen %+v", got)
	}
	exposed := strings.Replace(cfg, `http: "127.0.0.1:9099"`, `http: "0.0.0.0:9099"`, 1)
	if _, err := SetDNSListen([]byte(exposed), "10.10.10.53:53"); err == nil {
		t.Fatal("правка при открытом API принята")
	}
	if _, err := SetDNSListen([]byte(cfg), "0.0.0.0:9099"); err == nil {
		t.Fatal("порт API принят как DNS listen")
	}
	customAPI := strings.Replace(cfg, `http: "127.0.0.1:9099"`, `http: "127.0.0.1:19099"`, 1)
	for _, port := range []string{"019099", "", "0", "+19099", "65536", "19099 "} {
		badAPI := strings.Replace(customAPI, ":19099", ":"+port, 1)
		if out, err := SetDNSListen([]byte(badAPI), "0.0.0.0:19099"); err == nil || len(out) != 0 {
			t.Errorf("конфликт или некорректный порт API %q не отклонён", port)
		}
	}
	if _, err := SetDNSListen([]byte(customAPI), "0.0.0.0:53"); err != nil {
		t.Fatalf("нестандартный порт API не конфликтует с DNS: %v", err)
	}
	if _, err := SetDNSListen([]byte(customAPI), "0.0.0.0:19099"); err == nil {
		t.Fatal("порт нестандартного api.http принят как DNS listen")
	}

	const foreign = `plugins:
  - tag: forward_doh
    type: forward
    args:
      concurrent: 2
      upstreams:
        - tag: cloudflare_doh
          addr: https://cloudflare-dns.com/dns-query
          dial_addr: 1.1.1.1
        - tag: quad9_doh
          addr: https://dns.quad9.net/dns-query
          dial_addr: 9.9.9.9
`
	changed, err := MutateUpstream([]byte(foreign), "doh", "update", "quad9_doh", "https://dns.quad9.net/dns-query", "149.112.112.112")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(changed), "149.112.112.112") || !strings.Contains(string(changed), "concurrent: 2") {
		t.Fatalf("upstream:\n%s", changed)
	}
	added, err := MutateUpstream(changed, "doh", "add", "example_doh", "https://dns.example/dns-query", "192.0.2.1")
	if err != nil {
		t.Fatal(err)
	}
	removed, err := MutateUpstream(added, "doh", "delete", "example_doh", "", "")
	if err != nil {
		t.Fatal(err)
	}
	list, err := ReadUpstreams(removed, map[string]string{"forward_doh": "doh"})
	if err != nil {
		t.Fatal(err)
	}
	if len(list) != 2 || list[1].DialAddr != "149.112.112.112" {
		t.Fatalf("список %+v", list)
	}
	if _, err := MutateUpstream([]byte(foreign), "doh", "add", "cloudflare_doh", "https://dns.example/dns-query", ""); err == nil {
		t.Fatal("дубль тега принят")
	}
	if _, err := MutateUpstream([]byte(foreign), "doh", "add", "bad", "http://insecure/dns-query", ""); err == nil {
		t.Fatal("не-https DoH принят")
	}
	cleared, err := MutateUpstream(changed, "doh", "update", "quad9_doh", "https://dns.quad9.net/dns-query", "", true)
	if err != nil {
		t.Fatal(err)
	}
	afterClear, err := ReadUpstreams(cleared, map[string]string{"forward_doh": "doh"})
	if err != nil || afterClear[1].DialAddr != "" {
		t.Fatalf("dial_addr не удалён: %+v %v", afterClear, err)
	}
}

func TestForwardZones(t *testing.T) {
	content := "# Зоны условной пересылки.\ncorp.example\n50.16.172.in-addr.arpa\n"
	zones := ListForwardZones(content)
	if len(zones) != 2 || zones[0] != "corp.example" || zones[1] != "50.16.172.in-addr.arpa" {
		t.Fatalf("список зон %+v", zones)
	}
	added, err := MutateForwardZone(content, "add", "ad.example")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(added, "# Зоны условной пересылки.") || !strings.Contains(added, "ad.example") {
		t.Fatalf("добавление:\n%s", added)
	}
	dup, err := MutateForwardZone(added, "add", "Ad.example")
	if err != nil || strings.Count(strings.ToLower(dup), "ad.example") != 1 {
		t.Fatalf("дубль: %v\n%s", err, dup)
	}
	removed, err := MutateForwardZone(added, "delete", "corp.example")
	if err != nil || strings.Contains(removed, "corp.example") {
		t.Fatalf("удаление: %v\n%s", err, removed)
	}
	if _, err := MutateForwardZone(content, "delete", "nope.example"); err == nil {
		t.Fatal("удаление отсутствующей зоны принято")
	}
	if _, err := MutateForwardZone(content, "add", "bad domain"); err == nil {
		t.Fatal("невалидная зона принята")
	}

	rel, tag, err := UpstreamFile("ad")
	if err != nil || rel != "conf.d/forward-ad.yaml" || tag != "forward_ad" {
		t.Fatalf("UpstreamFile(ad): %q %q %v", rel, tag, err)
	}

	const forwardAD = `plugins:
  - tag: forward_ad
    type: forward
    args:
      concurrent: 2
      upstreams:
        - tag: ad_1
          addr: 172.16.50.1
`
	changed, err := MutateUpstream([]byte(forwardAD), "ad", "add", "ad_2", "tcp://172.16.50.2", "")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(changed), "172.16.50.2") || !strings.Contains(string(changed), "concurrent: 2") {
		t.Fatalf("upstream ad:\n%s", changed)
	}
	updated, err := MutateUpstream(changed, "ad", "update", "ad_2", "172.16.50.3", "")
	if err != nil || !strings.Contains(string(updated), "172.16.50.3") {
		t.Fatalf("обновление: %v\n%s", err, updated)
	}
	removedUp, err := MutateUpstream(updated, "ad", "delete", "ad_2", "", "")
	if err != nil {
		t.Fatal(err)
	}
	list, err := ReadUpstreams(removedUp, map[string]string{"forward_ad": "ad"})
	if err != nil || len(list) != 1 || list[0].Group != "ad" || list[0].Addr != "172.16.50.1" {
		t.Fatalf("список %+v %v", list, err)
	}
	if _, err := MutateUpstream([]byte(forwardAD), "ad", "add", "ad_1", "172.16.50.1", ""); err == nil {
		t.Fatal("дубль тега принят")
	}
	if _, err := MutateUpstream([]byte(forwardAD), "ad", "add", "bad", "https://example/dns-query", ""); err == nil {
		t.Fatal("не-локальный адрес для группы ad принят")
	}
}

func TestZones(t *testing.T) {
	zones := ParseZones("home.arpa\n#lan: lan\n# comment\n")
	zone, ok := ZoneFor("wb.home.arpa", zones)
	if !ok || zone.Name != "home.arpa" || !zone.Active {
		t.Fatalf("зона %+v %v", zone, ok)
	}
	zone, ok = ZoneFor("wb.lan", zones)
	if !ok || zone.Active {
		t.Fatalf("lan %+v %v", zone, ok)
	}
	if _, ok := ZoneFor("example.com", zones); ok {
		t.Fatal("чужая зона принята")
	}
}

func TestMutateDeduplicatesShadowedLinesAndCanonicalizesPTR(t *testing.T) {
	hostsDup := "wb.home.arpa 10.10.10.2 # primary\nwb.home.arpa 10.10.10.99\nother.home.arpa 10.10.10.5\n"
	updated, err := MutateHosts(hostsDup, "update", "wb.home.arpa", "10.10.10.3", false)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Count(updated, "wb.home.arpa") != 1 || !strings.Contains(updated, "wb.home.arpa  10.10.10.3 # primary") {
		t.Fatalf("update не убрал дубль:\n%s", updated)
	}
	hostsLanDup := "#lan: wb.lan 10.10.10.2\nwb.lan 10.10.10.99 #lan\n"
	updatedLan, err := MutateHosts(hostsLanDup, "update", "wb.lan", "10.10.10.5", false)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Count(updatedLan, "wb.lan") != 1 || updatedLan != "wb.lan  10.10.10.5 #lan\n" {
		t.Fatalf("update отключил активную запись wb.lan:\n%s", updatedLan)
	}
	deleted, err := MutateHosts(hostsDup, "delete", "WB.home.arpa", "", false)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(deleted, "wb.home.arpa") {
		t.Fatalf("delete не удалил все дубли:\n%s", deleted)
	}

	rulesDup := "Example.COM\nkeep.com\nexample.com\n"
	removedRule, err := MutateRule(rulesDup, "remove", "example.com")
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(strings.ToLower(removedRule), "example.com") || !strings.Contains(removedRule, "keep.com") {
		t.Fatalf("MutateRule remove не удалил все дубли:\n%s", removedRule)
	}

	zonesDup := "corp.example\nlab.example\nCORP.example\n"
	removedZone, err := MutateForwardZone(zonesDup, "delete", "corp.example")
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(strings.ToLower(removedZone), "corp.example") || !strings.Contains(removedZone, "lab.example") {
		t.Fatalf("MutateForwardZone delete не удалил все дубли:\n%s", removedZone)
	}

	ptrNets := "10.10.10.5/24\n10.10.10.0/24\n192.168.1.0/24\n"
	if _, err := MutatePTRNet(ptrNets, "add", "10.10.10.0/24"); err == nil {
		t.Fatal("канонический дубль CIDR принят")
	}
	removedNet, err := MutatePTRNet(ptrNets, "delete", "10.10.10.0/24")
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(removedNet, "10.10.10.") || !strings.Contains(removedNet, "192.168.1.0/24") {
		t.Fatalf("MutatePTRNet delete не удалил все эквивалентные строки:\n%s", removedNet)
	}
	if _, err := MutatePTRNet("10.10.10.0/24\nnot-a-cidr\n", "delete", "10.10.10.0/24"); err == nil {
		t.Fatal("последняя корректная сеть PTR удалена из-за невалидной строки")
	}
}

func TestAtomicOperationsRejectDirectories(t *testing.T) {
	dir := t.TempDir()
	sub := filepath.Join(dir, "subdir")
	if err := os.Mkdir(sub, 0o755); err != nil {
		t.Fatal(err)
	}
	if _, err := Backup(dir, sub); err == nil {
		t.Fatal("Backup принял каталог")
	}
	if err := WriteAtomic(sub, []byte("x\n"), 0o644); err == nil {
		t.Fatal("WriteAtomic принял каталог")
	}
	if err := CopyAtomic(filepath.Join(dir, "out.txt"), sub); err == nil {
		t.Fatal("CopyAtomic принял каталог")
	}
}

func TestWave1StoreIPv6ExtraAllowLANAndADConcurrent(t *testing.T) {
	// 1. Сохранение IPv6 при обновлении IPv4 и генерация .ip6.arpa PTR.
	hosts := "cam.home.arpa 10.10.10.30 fd00::30 # camera\n"
	parsed := ParseHosts(hosts)
	if len(parsed) != 1 || len(parsed[0].IPs) != 1 || len(parsed[0].IPv6s) != 1 || parsed[0].IPv6s[0] != "fd00::30" {
		t.Fatalf("ParseHosts ipv6: %+v", parsed)
	}
	updated, err := MutateHosts(hosts, "update", "cam.home.arpa", "10.10.10.31", false)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(updated, "10.10.10.31") || !strings.Contains(updated, "fd00::30") {
		t.Fatalf("IPv6 потерян при update IPv4:\n%s", updated)
	}
	ptrOut := GeneratePTR(updated)
	if !strings.Contains(ptrOut, "31.10.10.10.in-addr.arpa. 300 IN PTR cam.home.arpa.") {
		t.Fatalf("нет IPv4 PTR:\n%s", ptrOut)
	}
	if !strings.Contains(ptrOut, "0.3.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.d.f.ip6.arpa. 300 IN PTR cam.home.arpa.") {
		t.Fatalf("нет IPv6 PTR:\n%s", ptrOut)
	}

	// 2. extra_allow rule path.
	rel, err := RulePath(RuleExtraAllow)
	if err != nil || rel != "extra-allow.txt" {
		t.Fatalf("RulePath(extra_allow): %q %v", rel, err)
	}

	// 3. SwitchLANMarkers.
	lanOff := SwitchLANMarkers("home.arpa\nwb.lan 10.10.10.2 #lan\n#lan: ha.lan 10.10.10.3\n", false)
	if !strings.Contains(lanOff, "#lan: wb.lan 10.10.10.2") {
		t.Fatalf("SwitchLANMarkers(false):\n%s", lanOff)
	}
	lanOn := SwitchLANMarkers(lanOff, true)
	if strings.Contains(lanOn, "#lan:") || !strings.Contains(lanOn, "wb.lan 10.10.10.2 #lan") || !strings.Contains(lanOn, "ha.lan 10.10.10.3 #lan") {
		t.Fatalf("SwitchLANMarkers(true):\n%s", lanOn)
	}

	// 4. forward_ad concurrent: 2 при >= 2 upstream.
	const oneAD = `plugins:
  - tag: forward_ad
    type: forward
    args:
      upstreams:
        - tag: ad_1
          addr: 172.16.50.1
`
	twoAD, err := MutateUpstream([]byte(oneAD), "ad", "add", "ad_2", "172.16.50.2", "")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(twoAD), "concurrent: 2") {
		t.Fatalf("не выставлен concurrent: 2 для 2 ad upstream:\n%s", twoAD)
	}

	// 5. router upstream & GenerateLocalNames.
	routerPath, routerTag, err := UpstreamFile("router")
	if err != nil || routerPath != "conf.d/forward-router.yaml" || routerTag != "forward_router" {
		t.Fatalf("UpstreamFile(router): %q %q %v", routerPath, routerTag, err)
	}
	const oneRouter = "plugins:\n  - tag: forward_router\n    type: forward\n    args:\n      upstreams:\n        - tag: router_1\n          addr: 10.10.10.1\n"
	twoRouter, err := MutateUpstream([]byte(oneRouter), "router", "add", "router_2", "10.10.10.254", "")
	if err != nil || !strings.Contains(string(twoRouter), "concurrent: 2") {
		t.Fatalf("MutateUpstream(router): %v\n%s", err, twoRouter)
	}
	localNames := GenerateLocalNames("dns.home.arpa 10.10.10.54\n", "wb.home.arpa 10.10.10.2\n", "_mqtt._tcp.home.arpa. 300 IN TXT \"x\"\nlocal-records-stub.invalid. 300 IN TXT \"stub\"\n")
	if !strings.Contains(localNames, "full:dns.home.arpa") || !strings.Contains(localNames, "full:wb.home.arpa") || !strings.Contains(localNames, "full:_mqtt._tcp.home.arpa") || strings.Contains(localNames, ".invalid") {
		t.Fatalf("GenerateLocalNames:\n%s", localNames)
	}
}
