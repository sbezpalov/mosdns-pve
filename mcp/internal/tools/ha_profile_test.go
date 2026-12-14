package tools

import (
	"strings"
	"testing"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/store"
	"gopkg.in/yaml.v3"
)

const passPolicy = "plugins: [{tag: aaaa_policy, type: sequence, args: [{exec: return}]}]"
const blockPolicy = "plugins: [{tag: aaaa_policy, type: sequence, args: [{matches: qtype 28, exec: 'reject   0'}]}]"

func TestProfileComparesAdsPolicy(t *testing.T) {
	files := profileFiles()
	const file = "ads-exceptions.txt"
	files[file] = "full:REPORT.example#ui\nfull:report.example\n"
	p, err := explainFixture(t, files).ExportProfile(t.Context())
	if err != nil || p.AdsFilter != "on" || strings.Join(p.AdsExceptions, ",") != "full:report.example" {
		t.Fatalf("export: %+v, %v", p, err)
	}
	files[file] = "full:report.example\n"
	if _, err := explainFixture(t, files).ImportProfile(t.Context(), p, true, false, false); err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{file, "lists/ads-domains.txt"} {
		files[key] = "# ADS_FILTER=off\n"
		change, err := explainFixture(t, files).ImportProfile(t.Context(), p, true, false, false)
		if err == nil || !strings.Contains(err.Error(), "ADS_FILTER") || len(change.Preview) != 0 {
			t.Fatalf("accepted mismatch %s: %+v, %v", key, change, err)
		}
		files[file] = "full:report.example\n"
	}
	off, err := explainFixture(t, files).ExportProfile(t.Context())
	if err != nil || off.AdsFilter != "off" || off.Fingerprint == p.Fingerprint {
		t.Fatalf("disabled: %+v, %v", off, err)
	}
	files[file] = "domain:example.org\n"
	if _, err := explainFixture(t, files).ExportProfile(t.Context()); err == nil {
		t.Fatal("accepted broad exception")
	}
}

func TestProfileReadsEffectiveAAAAPolicy(t *testing.T) {
	const file = "conf.d/aaaa-policy.yaml"
	for _, invalid := range []string{"", "plugins: [", "plugins: []"} {
		files := profileFiles()
		files[file] = invalid
		if _, err := explainFixture(t, files).ExportProfile(t.Context()); err == nil || !strings.Contains(err.Error(), file) {
			t.Errorf("export accepted invalid AAAA policy %q: %v", invalid, err)
		}
	}
	files := profileFiles()
	files[file] = blockPolicy
	if p, err := explainFixture(t, files).ExportProfile(t.Context()); err != nil || !p.AAAABlocked {
		t.Errorf("blocked=%v err=%v", p.AAAABlocked, err)
	}
}

func testProfile() HAProfile {
	return HAProfile{
		SchemaVersion: 1,
		LocalZones:    []store.Zone{{Name: "home.arpa", Active: true}},
		PTRNets:       []string{"10.10.10.0/24"},
	}
}

func TestProfileRejectsAmbiguousHosts(t *testing.T) {
	files := profileFiles()
	files["hosts-home.txt"] = "cam.home.arpa 10.10.10.18\nCAM.home.arpa. 10.10.10.19\n"
	source := explainFixture(t, files)
	if _, err := source.ExportProfile(t.Context()); err == nil {
		t.Error("exported two records for one name")
	}
	p := testProfile()
	p.Hosts = []store.HostRecord{
		{Name: "cam.home.arpa", IPs: []string{"10.10.10.18"}},
		{Name: "CAM.home.arpa.", IPs: []string{"10.10.10.19"}},
	}
	target := explainFixture(t, profileFiles())
	result, err := target.ImportProfile(t.Context(), p, true, false, false)
	if err == nil {
		t.Fatalf("silently selected a record: %q", result.Preview["hosts-home.txt"])
	}
}

func TestProfileRejectsUnrepresentableHosts(t *testing.T) {
	for _, line := range []string{"domain:home.arpa 10.10.10.20", "#lan: keyword:cam 10.10.10.21"} {
		files := profileFiles()
		files["hosts-home.txt"] = "# comment\n" + line + "\n"
		s := explainFixture(t, files)
		if _, err := s.ExportProfile(t.Context()); err == nil || !strings.Contains(err.Error(), "hosts-home.txt:2") {
			t.Errorf("export did not identify unsupported line: %v", err)
		}
		change, err := s.ImportProfile(t.Context(), testProfile(), true, false, false)
		if err == nil || !strings.Contains(err.Error(), "hosts-home.txt:2") || len(change.Preview) != 0 {
			t.Errorf("import would replace %q with %q, err=%v", line, change.Preview["hosts-home.txt"], err)
		}
	}
}

func profileFiles() map[string]string {
	return map[string]string{
		"hosts-home.txt":               "wb.home.arpa 10.10.10.2#node\n",
		"local-zones.txt":              "home.arpa#local\n#lan: lan#optional\n",
		"ptr-nets.txt":                 "10.10.10.0/24#home\n",
		"ad-zones.txt":                 "corp.example#ad\n",
		"allow-domains.txt":            "time.example#clock\n",
		"force-block.txt":              "",
		"extra-block.txt":              "",
		"extra-ru.txt":                 "",
		"conf.d/forward-local.yaml":    localFixture,
		"conf.d/forward-foreign.yaml":  "plugins: []",
		"conf.d/aaaa-policy.pass.yaml": passPolicy,
		"conf.d/aaaa-policy.yaml":      passPolicy,
	}
}

func TestProfileRejectsUnrepresentableRules(t *testing.T) {
	for _, rule := range []string{"one.example two.example", "regexp:.*"} {
		files := profileFiles()
		files["extra-block.txt"] = "# managed\n" + rule + "\n"
		if _, err := explainFixture(t, files).ExportProfile(t.Context()); err == nil || !strings.Contains(err.Error(), "extra-block.txt:2") {
			t.Errorf("export %q: %v", rule, err)
		}
	}
	for _, rule := range []string{"", "one.example#comment", "regexp:.*"} {
		p := testProfile()
		p.ExtraBlock = []string{rule}
		if _, err := explainFixture(t, profileFiles()).ImportProfile(t.Context(), p, true, false, false); err == nil || !strings.Contains(err.Error(), "extra-block.txt:1") {
			t.Errorf("import %q: %v", rule, err)
		}
	}
}

func TestProfilePTRNetworks(t *testing.T) {
	files := profileFiles()
	for _, raw := range []string{"# empty\n", "192.0.2.1/24\n192.0.2.0/24\n", "192.0.2.0/24 other\n", "bad\n"} {
		files["ptr-nets.txt"] = raw
		if _, err := explainFixture(t, files).ExportProfile(t.Context()); err == nil || !strings.Contains(err.Error(), "ptr-nets.txt") {
			t.Errorf("unexpected export result for %q: %v", raw, err)
		}
	}
	files["ptr-nets.txt"] = "192.0.2.7/24 # home\n"
	source := explainFixture(t, files)
	p, err := source.ExportProfile(t.Context())
	if err != nil || strings.Join(p.PTRNets, ",") != "192.0.2.0/24" {
		t.Fatalf("PTR networks: %v, %v", p.PTRNets, err)
	}
	p.PTRNets = append(p.PTRNets, "192.0.2.8/24")
	if _, err := source.ImportProfile(t.Context(), p, true, false, false); err == nil {
		t.Fatal("duplicate PTR network accepted")
	}
}

func TestProfileRoundTripWithAttachedComments(t *testing.T) {
	files := profileFiles()
	files["ad-zones.txt"] = "corp.example#ad\nCORP.example\nlab.example\n"
	files["extra-allow.txt"] = "Full.example\nfull.example # duplicate\nfull:full.example\n"
	source := explainFixture(t, files)
	p, err := source.ExportProfile(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(p.ForwardZones, ","); got != "corp.example,lab.example" {
		t.Fatalf("duplicate forward zone in profile: %q", got)
	}
	change, err := source.ImportProfile(t.Context(), p, true, false, false)
	if err != nil {
		t.Fatal(err)
	}
	for name, data := range change.Preview {
		files[name] = data
	}
	target := explainFixture(t, files)
	if got := files["extra-allow.txt"]; got != "Full.example\nfull:full.example\n" {
		t.Fatalf("unexpected rule order or duplicates: %q", got)
	}
	after, err := target.ExportProfile(t.Context())
	if err != nil || after.Fingerprint != p.Fingerprint {
		t.Fatalf("profile changed: before=%+v after=%+v err=%v", p, after, err)
	}
}

func TestProfileRejectsReversedTemplates(t *testing.T) {
	files := profileFiles()
	files["conf.d/aaaa-policy.pass.yaml"] = blockPolicy
	files["conf.d/aaaa-policy.block.yaml"] = passPolicy
	s := explainFixture(t, files)
	for _, mode := range []string{"block", "pass"} {
		p := testProfile()
		p.AAAABlocked = mode == "block"
		if _, err := s.ImportProfile(t.Context(), p, true, false, false); err == nil {
			t.Errorf("import accepted reversed %s template", mode)
		}
		if _, err := s.SetPolicy(t.Context(), mode, "", true, false, false); err == nil {
			t.Errorf("set_policy accepted reversed %s template", mode)
		}
	}
}

func TestProfileRequiresRequestedAAAATemplate(t *testing.T) {
	p := testProfile()
	p.AAAABlocked = true
	const template = "conf.d/aaaa-policy.block.yaml"
	for _, file := range []string{"unrelated", template + "/child", template} {
		s := explainFixture(t, map[string]string{
			"hosts-home.txt":          "",
			"conf.d/aaaa-policy.yaml": "pass",
			file:                      "",
		})
		result, err := s.ImportProfile(t.Context(), p, true, false, false)
		if err == nil || !strings.Contains(err.Error(), template) || len(result.Preview) != 0 {
			t.Errorf("fixture %s: preview=%v err=%v", file, result.Preview, err)
		}
		if _, err := s.SetPolicy(t.Context(), "block", "", true, false, false); err == nil {
			t.Errorf("set_policy accepted invalid template %s", file)
		}
	}
}

func TestProfileUpstreamYAMLStrings(t *testing.T) {
	p := testProfile()
	p.Upstreams = []store.Upstream{
		{Group: "local", Tag: "001", Addr: "192.0.2.1"},
		{Group: "doh", Tag: "null", Addr: "https://dns.example/query:"},
		{Group: "dot", Tag: "true", Addr: "tls://dns.example", DialAddr: "2001:db8::"},
	}
	result, err := explainFixture(t, profileFiles()).ImportProfile(t.Context(), p, true, false, false)
	if err != nil {
		t.Fatal(err)
	}
	for _, up := range p.Upstreams {
		filename, plugin, err := store.UpstreamFile(up.Group)
		if err != nil {
			t.Fatal(err)
		}
		var doc struct {
			Plugins []struct {
				Tag  string
				Args any
			}
		}
		if err := yaml.Unmarshal([]byte(result.Preview[filename]), &doc); err != nil {
			t.Errorf("%s: %v", filename, err)
			continue
		}
		found := false
		for _, item := range doc.Plugins {
			if item.Tag == plugin {
				args, _ := item.Args.(map[string]any)
				upstreams, _ := args["upstreams"].([]any)
				if len(upstreams) != 1 {
					t.Fatalf("%s: expected one upstream", plugin)
				}
				server, _ := upstreams[0].(map[string]any)
				if server["tag"] != up.Tag || server["addr"] != up.Addr || (up.DialAddr != "" && server["dial_addr"] != up.DialAddr) {
					t.Errorf("changed YAML fields: %v", server)
				}
				found = true
			}
		}
		if !found {
			t.Errorf("missing plugin %s", plugin)
		}
	}
}

func TestProfileRejectsUnusableUpstreamsOnExport(t *testing.T) {
	const file = "conf.d/forward-foreign.yaml"
	for _, entries := range []string{
		"{tag: dns, addr: 'https://user:private-marker@dns.example/query'}",
		"{tag: dns, addr: 'https://dns.example/query', dial_addr: private-marker}",
		"{tag: dns, addr: 'https://a.example/query'}, {tag: DNS, addr: 'https://b.example/query'}",
	} {
		files := profileFiles()
		files[file] = "plugins: [{tag: forward_doh, args: {upstreams: [" + entries + "]}}]"
		p, err := explainFixture(t, files).ExportProfile(t.Context())
		if err == nil || strings.Contains(err.Error(), "private-marker") || len(p.Upstreams) != 0 {
			t.Error("export should reject invalid upstreams without disclosing their addresses")
		}
	}
}

func TestProfileUsesValidatedUpstreams(t *testing.T) {
	s := explainFixture(t, map[string]string{
		"hosts-home.txt":               "",
		"conf.d/aaaa-policy.pass.yaml": passPolicy,
	})
	p := testProfile()
	p.Upstreams = []store.Upstream{{Group: "local", Tag: " local_1 ", Addr: " 192.0.2.1 ", DialAddr: "  "}}
	result, err := s.ImportProfile(t.Context(), p, true, false, false)
	if err != nil {
		t.Fatal(err)
	}
	doc := result.Preview["conf.d/forward-local.yaml"]
	if strings.Contains(doc, "dial_addr:") || !strings.Contains(doc, "tag: \"local_1\"\n") || !strings.Contains(doc, "addr: \"192.0.2.1\"\n") {
		t.Errorf("noncanonical upstream: %q", doc)
	}
	p.Upstreams = append(p.Upstreams, store.Upstream{Group: "local", Tag: "LOCAL_1", Addr: "192.0.2.2"})
	if _, err := s.ImportProfile(t.Context(), p, true, false, false); err == nil {
		t.Fatal("duplicate tag accepted after trimming")
	}
}

func TestProfilePartialKeepsOtherForwardOptions(t *testing.T) {
	const file = "conf.d/forward-foreign.yaml"
	for _, group := range []string{"doh", "dot"} {
		files := profileFiles()
		files[file] = `plugins:
  - tag: forward_dot
    type: forward
    args:
      upstreams:
        - {tag: old_dot, addr: 'tls://dns.example', enable_pipeline: false, idle_timeout: 42}
  - tag: forward_doh
    type: forward
    args:
      upstreams:
        - {tag: old_doh, addr: 'https://dns.example/query', enable_http3: true}
  - tag: forward_foreign
    type: fallback
    args: {primary: forward_doh, secondary: forward_dot, threshold: 850}
`
		p := testProfile()
		addr := map[string]string{"doh": "https://new.example/query", "dot": "tls://new.example"}
		p.Upstreams = []store.Upstream{{Group: group, Tag: "new_server", Addr: addr[group]}}
		result, err := explainFixture(t, files).ImportProfile(t.Context(), p, true, false, false)
		if err != nil {
			t.Fatal(err)
		}
		got := result.Preview[file]
		keep := []string{"threshold: 850", "new_server"}
		if group == "doh" {
			keep = append(keep, "old_dot", "enable_pipeline: false", "idle_timeout: 42")
		} else {
			keep = append(keep, "old_doh", "enable_http3: true")
		}
		for _, setting := range keep {
			if !strings.Contains(got, setting) {
				t.Errorf("%s: missing %q", group, setting)
			}
		}
		if strings.Contains(got, "old_"+group) {
			t.Errorf("%s: old upstream retained", group)
		}
	}
}

func TestProfilePartialRejectsAmbiguousGroups(t *testing.T) {
	const file = "conf.d/forward-foreign.yaml"
	const dot = "{tag: forward_dot, type: forward, args: {upstreams: [{tag: dot, addr: 'tls://dns.example'}]}}"
	p := testProfile()
	p.Upstreams = []store.Upstream{{Group: "doh", Tag: "new_doh", Addr: "https://new.example/query"}}
	for _, plugins := range []string{
		dot + ", " + dot,
		dot + ", " + strings.Replace(dot, "tag: dot,", "tag: backup,", 1),
		"{tag: forward_dot, args: {upstreams: [{tag: dot, addr: 'tls://dns.example', dial_addr: [192.0.2.1]}]}}",
		"{tag: forward_dot, args: {upstreams: []}}",
		"{tag: forward_dot, args: {upstreams: wrong}}",
		"{tag: forward_dot, args: {}}",
	} {
		files := profileFiles()
		files[file] = "plugins: [" + plugins + "]"
		s := explainFixture(t, files)
		if exported, err := s.ExportProfile(t.Context()); err == nil || exported.Fingerprint != "" {
			t.Errorf("export accepted malformed group %q", plugins)
		}
		result, err := s.ImportProfile(t.Context(), p, true, false, false)
		if err == nil || !strings.Contains(err.Error(), file) || len(result.Preview) != 0 {
			t.Errorf("invalid partial merge for %q: %v", plugins, err)
		}
	}
}

func TestProfilePartialForeignUpstreams(t *testing.T) {
	const file = "conf.d/forward-foreign.yaml"
	p := testProfile()
	p.Upstreams = []store.Upstream{{Group: "doh", Tag: "new_doh", Addr: "https://dns.example/dns-query"}}
	for _, invalid := range []bool{true, false} {
		current := "plugins: [{tag: forward_dot, args: {upstreams: [{tag: keep_dot, addr: 'tls://dns.example', enable_pipeline: false}]}}]"
		if invalid {
			current = "plugins: ["
		}
		s := explainFixture(t, map[string]string{
			"hosts-home.txt":               "",
			"conf.d/aaaa-policy.pass.yaml": passPolicy,
			file:                           current,
		})
		result, err := s.ImportProfile(t.Context(), p, true, false, false)
		if invalid {
			if err == nil || !strings.Contains(err.Error(), file) {
				t.Fatalf("invalid foreign config: err = %v, preview = %q", err, result.Preview[file])
			}
		} else if err != nil || !strings.Contains(result.Preview[file], "keep_dot") || !strings.Contains(result.Preview[file], "new_doh") ||
			!strings.Contains(result.Preview[file], "enable_pipeline: false") || !strings.Contains(result.Preview[file], "type: fallback") {
			t.Fatalf("merged foreign config = %q, err = %v", result.Preview[file], err)
		}
	}
}

func TestProfileRejectsNonSuffixZones(t *testing.T) {
	files := profileFiles()
	files["local-zones.txt"] = "home.arpa\nfull:printer.example\n"
	s := explainFixture(t, files)
	if _, err := s.ExportProfile(t.Context()); err == nil || !strings.Contains(err.Error(), "local-zones.txt:2") {
		t.Errorf("export skipped exact name: %v", err)
	}
	if result, err := s.ImportProfile(t.Context(), testProfile(), true, false, false); err == nil || !strings.Contains(err.Error(), "local-zones.txt:2") {
		t.Fatalf("import would replace zones with %q, err=%v", result.Preview["local-zones.txt"], err)
	}
}

func TestProfileExplicitSuffixZone(t *testing.T) {
	files := profileFiles()
	files["local-zones.txt"] = "domain:home.arpa\n#lan: domain:lan\n"
	s := explainFixture(t, files)
	p, err := s.ExportProfile(t.Context())
	if err != nil || len(p.LocalZones) != 2 || p.LocalZones[0].Name != "home.arpa" ||
		!p.LocalZones[0].Active || p.LocalZones[1].Name != "lan" || p.LocalZones[1].Active {
		t.Errorf("zones=%v err=%v", p.LocalZones, err)
	}
	if _, err := s.SetHost(t.Context(), "add", "cam.home.arpa", "10.10.10.18", true, false, false); err != nil {
		t.Fatal(err)
	}
}

func TestProfileExportZoneStates(t *testing.T) {
	files := profileFiles()
	for _, raw := range []string{"", "#lan: lan\n", "home.arpa\nLAN\n#lan: lan\n", "bad..zone\n", "home.arpa other\n"} {
		files["local-zones.txt"] = raw
		if _, err := explainFixture(t, files).ExportProfile(t.Context()); err == nil {
			t.Errorf("export accepted zones %q", raw)
		}
	}
	files["local-zones.txt"] = "home.arpa\ndomain:HOME.ARPA.\n#lan: lan\n"
	p, err := explainFixture(t, files).ExportProfile(t.Context())
	if err != nil || len(p.LocalZones) != 2 || p.LocalZones[0].Name != "home.arpa" || p.LocalZones[1].Active {
		t.Fatalf("exported zones=%v err=%v", p.LocalZones, err)
	}
}

func TestProfileConflictingZoneStates(t *testing.T) {
	s := explainFixture(t, map[string]string{
		"hosts-home.txt":               "",
		"conf.d/aaaa-policy.pass.yaml": passPolicy,
	})
	p := testProfile()
	p.LocalZones = []store.Zone{{Name: "lan", Active: false}, {Name: "LAN", Active: true}}
	result, err := s.ImportProfile(t.Context(), p, true, false, false)
	if err == nil || !strings.Contains(err.Error(), "lan") {
		t.Fatalf("zones = %q, err = %v", result.Preview["local-zones.txt"], err)
	}
	p.LocalZones[0].Active = true
	result, err = s.ImportProfile(t.Context(), p, true, false, false)
	if err != nil || strings.Count(result.Preview["local-zones.txt"], " #lan") != 1 {
		t.Fatalf("equivalent zones = %q, err = %v", result.Preview["local-zones.txt"], err)
	}
}
