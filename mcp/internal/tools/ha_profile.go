package tools

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"slices"
	"strconv"
	"strings"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/runtime"
	"github.com/sbezpalov/mosdns-pve/mcp/internal/store"
	"github.com/sbezpalov/mosdns-pve/mcp/internal/validate"
)

// HAProfile — переносимый профиль общих настроек между Primary и Secondary узлами DNS.
// Не содержит секретов, listen/api.http и локальных self-записей узла (dns.home.arpa / dns.lan).
type HAProfile struct {
	SchemaVersion int                `json:"schema_version"`
	Fingerprint   string             `json:"fingerprint"`
	Hosts         []store.HostRecord `json:"hosts"`
	PTRNets       []string           `json:"ptr_nets"`
	LocalZones    []store.Zone       `json:"local_zones"`
	ForwardZones  []string           `json:"forward_zones"`
	Allow         []string           `json:"allow"`
	ExtraAllow    []string           `json:"extra_allow"`
	ForceBlock    []string           `json:"force_block"`
	ExtraBlock    []string           `json:"extra_block"`
	AdsFilter     string             `json:"ads_filter,omitempty"`
	AdsExceptions []string           `json:"ads_exceptions,omitempty"`
	ExtraRU       []string           `json:"extra_ru"`
	Upstreams     []store.Upstream   `json:"upstreams"`
	AAAABlocked   bool               `json:"aaaa_blocked"`
	Note          string             `json:"note,omitempty"`
}

// Сверяем опубликованный режим и точные правила без переноса update-lists.conf.
func (s *Service) adsPolicy() (string, []string, error) {
	mode := "on"
	if s.adsDisabled() {
		mode = "off"
	}
	const file = "ads-exceptions.txt"
	body, _, err := s.optionalHostSource(file)
	if err != nil {
		return "", nil, err
	}
	var rules []string
	for i, line := range strings.Split(body, "\n") {
		line, _, _ = strings.Cut(line, "#")
		rule := strings.TrimSpace(line)
		if rule == "" {
			continue
		}
		name, ok := strings.CutPrefix(rule, "full:")
		checked, err := validate.HostName(name)
		if !ok || err != nil || name != checked {
			return "", nil, fmt.Errorf("%s:%d: ожидается full:имя.домен", file, i+1)
		}
		rules = append(rules, strings.ToLower(rule))
	}
	slices.Sort(rules)
	return mode, slices.Compact(rules), nil
}

func isNodeSelfHost(name string) bool {
	n := strings.ToLower(strings.TrimSuffix(strings.TrimSpace(name), "."))
	return n == "dns.home.arpa" || n == "dns.lan"
}

func sharedProfileHosts(hosts []store.HostRecord) ([]store.HostRecord, error) {
	shared := make([]store.HostRecord, 0, len(hosts))
	seen := make(map[string]bool)
	for _, rec := range hosts {
		name, err := validate.HostName(rec.Name)
		if err != nil {
			return nil, fmt.Errorf("hosts: %w", err)
		}
		if isNodeSelfHost(name) {
			continue
		}
		key := strings.ToLower(name)
		if seen[key] {
			return nil, fmt.Errorf("hosts: повторное имя %s, укажите все адреса в одной записи", name)
		}
		seen[key] = true
		rec.Name = name
		shared = append(shared, rec)
	}
	return shared, nil
}

// profileRules сохраняет порядок и написание первого вхождения, как MutateRule.
func profileRules(file string, lines []string, fromFile bool) ([]string, error) {
	rules := make([]string, 0, len(lines))
	seen := make(map[string]bool)
	for i, line := range lines {
		if fromFile {
			line, _, _ = strings.Cut(line, "#")
			if strings.TrimSpace(line) == "" {
				continue
			}
		}
		rule, err := validate.Domain(line)
		if err != nil {
			return nil, fmt.Errorf("%s:%d: %w", file, i+1, err)
		}
		key := strings.ToLower(rule)
		if !seen[key] {
			seen[key] = true
			rules = append(rules, rule)
		}
	}
	return rules, nil
}

func profilePTRNets(lines []string, fromFile bool) ([]string, error) {
	var networks []string
	seen := make(map[string]bool)
	for i, line := range lines {
		if fromFile {
			line, _, _ = strings.Cut(line, "#")
			if strings.TrimSpace(line) == "" {
				continue
			}
		}
		network, err := validate.CIDRv4(line)
		if err != nil {
			return nil, fmt.Errorf("ptr-nets.txt:%d: %w", i+1, err)
		}
		if seen[network] {
			return nil, fmt.Errorf("ptr-nets.txt:%d: повторная сеть %s", i+1, network)
		}
		seen[network] = true
		networks = append(networks, network)
	}
	if len(networks) == 0 {
		return nil, fmt.Errorf("ptr-nets.txt: профиль должен содержать хотя бы одну сеть PTR")
	}
	return networks, nil
}

func profileZones(zones []store.Zone) ([]store.Zone, error) {
	var unique []store.Zone
	hasActive := false
	seenZone := map[string]bool{}
	for _, z := range zones {
		if strings.Contains(z.Name, ":") {
			return nil, fmt.Errorf("local_zones: модификаторы с ':' не допускаются (%q)", z.Name)
		}
		checked, err := validate.Domain(z.Name)
		if err != nil {
			return nil, fmt.Errorf("local_zones: %w", err)
		}
		key := strings.ToLower(checked)
		if active, seen := seenZone[key]; seen {
			if active != z.Active {
				return nil, fmt.Errorf("local_zones: зона %s одновременно включена и выключена", key)
			}
			continue
		}
		seenZone[key] = z.Active
		hasActive = hasActive || z.Active
		unique = append(unique, store.Zone{Name: checked, Active: z.Active})
	}
	if !hasActive {
		return nil, fmt.Errorf("профиль должен содержать хотя бы одну активную локальную зону")
	}
	return unique, nil
}

func profileUpstreams(upstreams []store.Upstream) ([]store.Upstream, error) {
	checked := make([]store.Upstream, 0, len(upstreams))
	seen := make(map[[2]string]bool)
	for i, up := range upstreams {
		var err error
		up.Tag, err = validate.Tag(up.Tag)
		if err != nil {
			return nil, fmt.Errorf("upstreams[%d]: недопустимый тег", i)
		}
		up.Addr, err = validate.UpstreamAddr(up.Group, up.Addr)
		if err != nil {
			return nil, fmt.Errorf("upstreams[%d]: %w", i, err)
		}
		up.DialAddr, err = validate.DialAddr(up.DialAddr)
		if err != nil {
			return nil, fmt.Errorf("upstreams[%d]: %w", i, err)
		}
		key := [2]string{up.Group, strings.ToLower(up.Tag)}
		if seen[key] {
			return nil, fmt.Errorf("дубль upstream tag %q в группе %s", up.Tag, up.Group)
		}
		seen[key] = true
		checked = append(checked, up)
	}
	return checked, nil
}

// ExportProfile выгружает канонический профиль для сверки drift и синхронизации пары DNS-узлов.
func (s *Service) ExportProfile(ctx context.Context) (HAProfile, error) {
	hostsData, err := s.read("hosts-home.txt")
	if err != nil {
		return HAProfile{}, err
	}
	hosts, err := store.ParseProfileHosts(string(hostsData))
	if err != nil {
		return HAProfile{}, err
	}
	sharedHosts, err := sharedProfileHosts(hosts)
	if err != nil {
		return HAProfile{}, err
	}
	ptrData, err := s.read("ptr-nets.txt")
	if err != nil {
		return HAProfile{}, err
	}
	networks, err := profilePTRNets(strings.Split(string(ptrData), "\n"), true)
	if err != nil {
		return HAProfile{}, err
	}
	zonesData, err := s.read("local-zones.txt")
	if err != nil {
		return HAProfile{}, err
	}
	zones, err := store.ParseProfileZones(string(zonesData))
	if err != nil {
		return HAProfile{}, err
	}
	zones, err = profileZones(zones)
	if err != nil {
		return HAProfile{}, fmt.Errorf("local-zones.txt: %w", err)
	}
	var adZones []string
	if adData, err := s.read(store.ForwardZonesFile); err == nil {
		adZones, err = profileRules(store.ForwardZonesFile, strings.Split(string(adData), "\n"), true)
		if err != nil {
			return HAProfile{}, err
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return HAProfile{}, err
	}

	readRuleList := func(kind string, optional bool) ([]string, error) {
		rel, err := store.RulePath(kind)
		if err != nil {
			return nil, err
		}
		raw, err := s.read(rel)
		if err != nil {
			if optional && errors.Is(err, os.ErrNotExist) {
				return []string{}, nil
			}
			return nil, err
		}
		return profileRules(rel, strings.Split(string(raw), "\n"), true)
	}

	allow, err := readRuleList(store.RuleAllow, false)
	if err != nil {
		return HAProfile{}, err
	}
	extraAllow, err := readRuleList(store.RuleExtraAllow, true)
	if err != nil {
		return HAProfile{}, err
	}
	forceBlock, err := readRuleList(store.RuleForceBlock, false)
	if err != nil {
		return HAProfile{}, err
	}
	extraBlock, err := readRuleList(store.RuleExtraBlock, false)
	if err != nil {
		return HAProfile{}, err
	}
	extraRU, err := readRuleList(store.RuleExtraRU, false)
	if err != nil {
		return HAProfile{}, err
	}
	routes, err := s.ShowRoutes(ctx)
	if err != nil {
		return HAProfile{}, err
	}
	upstreams, err := profileUpstreams(routes.Upstreams)
	if err != nil {
		return HAProfile{}, err
	}

	const policyFile = "conf.d/aaaa-policy.yaml"
	policy, err := s.read(policyFile)
	if err != nil {
		return HAProfile{}, err
	}
	blocked, err := store.ReadAAAAPolicy(policy)
	if err != nil {
		return HAProfile{}, fmt.Errorf("%s: %w", policyFile, err)
	}
	mode, exceptions, err := s.adsPolicy()
	if err != nil {
		return HAProfile{}, err
	}
	profile := HAProfile{
		AdsFilter:     mode,
		AdsExceptions: exceptions,
		SchemaVersion: 1,
		Hosts:         sharedHosts,
		PTRNets:       networks,
		LocalZones:    zones,
		ForwardZones:  ensureEmptySlice(adZones),
		Allow:         allow,
		ExtraAllow:    extraAllow,
		ForceBlock:    forceBlock,
		ExtraBlock:    extraBlock,
		ExtraRU:       extraRU,
		Upstreams:     upstreams,
		AAAABlocked:   blocked,
	}
	fp, err := profileFingerprint(profile)
	if err != nil {
		return HAProfile{}, err
	}
	profile.Fingerprint = fp
	profile.Note = "Профиль не включает dns.home.arpa / dns.lan и listen/api.http конкретного узла."
	return profile, nil
}

func profileFingerprint(p HAProfile) (string, error) {
	copyP := p
	copyP.Fingerprint = ""
	copyP.Note = ""
	raw, err := json.Marshal(copyP)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(raw)
	return hex.EncodeToString(sum[:]), nil
}

func writeProfileUpstream(b *strings.Builder, u store.Upstream) {
	b.WriteString("        - tag: " + strconv.Quote(u.Tag) + "\n")
	b.WriteString("          addr: " + strconv.Quote(u.Addr) + "\n")
	if u.DialAddr != "" {
		b.WriteString("          dial_addr: " + strconv.Quote(u.DialAddr) + "\n")
	}
}

// ImportProfile синхронизирует общий профиль на текущий (ведомый) узел за одну атомарную транзакцию,
// сохраняя собственные записи dns.home.arpa / dns.lan и config.yaml узла-получателя.
func (s *Service) ImportProfile(ctx context.Context, prof HAProfile, dryRun, confirm, reload bool) (ChangeResult, error) {
	if prof.SchemaVersion != 1 {
		return ChangeResult{}, fmt.Errorf("неподдерживаемая schema_version профиля: %d (ожидается 1)", prof.SchemaVersion)
	}
	localZones, err := profileZones(prof.LocalZones)
	if err != nil {
		return ChangeResult{}, err
	}
	networks, err := profilePTRNets(prof.PTRNets, false)
	if err != nil {
		return ChangeResult{}, err
	}

	return s.runMutation(ctx, dryRun, confirm, reload, func() ([]runtime.Change, error) {
		if prof.AdsFilter != "" || len(prof.AdsExceptions) != 0 {
			mode, rules, err := s.adsPolicy()
			if err != nil {
				return nil, err
			}
			if mode != prof.AdsFilter || !slices.Equal(rules, prof.AdsExceptions) {
				return nil, fmt.Errorf("согласуйте ADS_FILTER и ads-exceptions.txt на обоих узлах перед импортом")
			}
		}
		var changes []runtime.Change

		// 1. Локальные зоны + маркер .lan
		if current, err := s.read("local-zones.txt"); err == nil {
			if _, err := store.ParseProfileZones(string(current)); err != nil {
				return nil, err
			}
		} else if !errors.Is(err, os.ErrNotExist) {
			return nil, err
		}
		lanActive := false
		var zLines []string
		zLines = append(zLines, "# Локальные зоны mosdns.")
		for _, z := range localZones {
			checked := z.Name
			key := strings.ToLower(checked)
			if key == "lan" {
				lanActive = z.Active
			}
			if z.Active {
				if key == "lan" {
					zLines = append(zLines, checked+" #lan")
				} else {
					zLines = append(zLines, checked)
				}
			} else {
				zLines = append(zLines, "#lan: "+checked)
			}
		}
		changes = append(changes, runtime.Change{Rel: "local-zones.txt", Data: []byte(strings.Join(zLines, "\n") + "\n")})

		// 2. Hosts: сохраняем собственные dns.home.arpa / dns.lan целевого узла.
		curHostsData, err := s.read("hosts-home.txt")
		if err != nil {
			return nil, err
		}
		currentHosts, err := store.ParseProfileHosts(string(curHostsData))
		if err != nil {
			return nil, err
		}
		var selfHosts []store.HostRecord
		for _, rec := range currentHosts {
			if isNodeSelfHost(rec.Name) {
				selfHosts = append(selfHosts, rec)
			}
		}
		var hLines []string
		hLines = append(hLines, "# Локальные имена. Управляется через MCP (синхронизировано профилем HA).")
		for _, selfRec := range selfHosts {
			allIPs := append(append([]string(nil), selfRec.IPs...), selfRec.IPv6s...)
			if len(allIPs) == 0 {
				continue
			}
			comment := ""
			disabled := false
			if strings.EqualFold(selfRec.Name, "dns.lan") {
				if lanActive {
					comment = " #lan"
				} else {
					disabled = true
				}
			}
			if disabled {
				hLines = append(hLines, fmt.Sprintf("#lan: %s  %s", selfRec.Name, strings.Join(allIPs, " ")))
			} else {
				hLines = append(hLines, fmt.Sprintf("%s  %s%s", selfRec.Name, strings.Join(allIPs, " "), comment))
			}
		}
		sharedHosts, err := sharedProfileHosts(prof.Hosts)
		if err != nil {
			return nil, err
		}
		for _, rec := range sharedHosts {
			checkedName := rec.Name
			var validIPs []string
			for _, rawIP := range append(append([]string(nil), rec.IPs...), rec.IPv6s...) {
				normIP, _, err := validate.IPAddr(rawIP)
				if err != nil {
					return nil, fmt.Errorf("hosts %s: %w", checkedName, err)
				}
				validIPs = append(validIPs, normIP)
			}
			if len(validIPs) == 0 {
				return nil, fmt.Errorf("hosts %s: нет ни одного IP", checkedName)
			}
			if rec.Disabled {
				hLines = append(hLines, fmt.Sprintf("#lan: %s  %s", checkedName, strings.Join(validIPs, " ")))
			} else if strings.HasSuffix(strings.ToLower(checkedName), ".lan") {
				hLines = append(hLines, fmt.Sprintf("%s  %s #lan", checkedName, strings.Join(validIPs, " ")))
			} else {
				hLines = append(hLines, fmt.Sprintf("%s  %s", checkedName, strings.Join(validIPs, " ")))
			}
		}
		nextHosts := strings.Join(hLines, "\n") + "\n"
		changes = append(changes, runtime.Change{Rel: "hosts-home.txt", Data: []byte(nextHosts)})
		changes, err = s.appendHostDerived(changes, &lanActive, nextHosts)
		if err != nil {
			return nil, err
		}

		// 3. PTR-сети.
		ptrText := "# Сети для локальных PTR.\n" + strings.Join(networks, "\n") + "\n"
		changes = append(changes, runtime.Change{Rel: "ptr-nets.txt", Data: []byte(ptrText)})

		// 4. AD-зоны.
		writeADZones := len(prof.ForwardZones) > 0
		if !writeADZones {
			if _, adErr := s.read(store.ForwardZonesFile); adErr == nil {
				writeADZones = true
			} else if !errors.Is(adErr, os.ErrNotExist) {
				return nil, adErr
			}
		}
		if writeADZones {
			zones, err := profileRules(store.ForwardZonesFile, prof.ForwardZones, false)
			if err != nil {
				return nil, err
			}
			adText := strings.Join(zones, "\n")
			if adText != "" {
				adText += "\n"
			}
			changes = append(changes, runtime.Change{Rel: store.ForwardZonesFile, Data: []byte(adText)})
		}

		// 5. Пользовательские списки доменов.
		for _, item := range []struct {
			kind     string
			domains  []string
			optional bool
		}{
			{store.RuleAllow, prof.Allow, false},
			{store.RuleExtraAllow, prof.ExtraAllow, true},
			{store.RuleForceBlock, prof.ForceBlock, false},
			{store.RuleExtraBlock, prof.ExtraBlock, false},
			{store.RuleExtraRU, prof.ExtraRU, false},
		} {
			rel, err := store.RulePath(item.kind)
			if err != nil {
				return nil, err
			}
			if item.optional && len(item.domains) == 0 {
				if _, readErr := s.read(rel); errors.Is(readErr, os.ErrNotExist) {
					continue
				}
			}
			rules, err := profileRules(rel, item.domains, false)
			if err != nil {
				return nil, err
			}
			text := strings.Join(rules, "\n")
			if text != "" {
				text += "\n"
			}
			changes = append(changes, runtime.Change{Rel: rel, Data: []byte(text)})
		}

		// 6. Политика AAAA.
		policy, err := s.aaaaPolicyChange(prof.AAAABlocked)
		if err != nil {
			return nil, err
		}
		changes = append(changes, policy)

		// 7. Upstreams (если заданы в профиле).
		if len(prof.Upstreams) > 0 {
			byGroup := map[string][]store.Upstream{}
			upstreams, err := profileUpstreams(prof.Upstreams)
			if err != nil {
				return nil, err
			}
			for _, up := range upstreams {
				byGroup[up.Group] = append(byGroup[up.Group], up)
			}
			buildForwardDoc := func(pluginTag string, ups []store.Upstream, withConcurrent bool) string {
				var b strings.Builder
				b.WriteString("plugins:\n")
				b.WriteString("  - tag: " + pluginTag + "\n")
				b.WriteString("    type: forward\n")
				b.WriteString("    args:\n")
				if withConcurrent && len(ups) >= 2 {
					b.WriteString("      concurrent: 2\n")
				}
				b.WriteString("      upstreams:\n")
				for _, u := range ups {
					writeProfileUpstream(&b, u)
				}
				return b.String()
			}
			if ups := byGroup["local"]; len(ups) > 0 {
				changes = append(changes, runtime.Change{
					Rel:  "conf.d/forward-local.yaml",
					Data: []byte(buildForwardDoc("forward_local", ups, true)),
				})
			}
			if ups := byGroup["ad"]; len(ups) > 0 {
				changes = append(changes, runtime.Change{
					Rel:  "conf.d/forward-ad.yaml",
					Data: []byte(buildForwardDoc("forward_ad", ups, true)),
				})
			}
			if ups := byGroup["router"]; len(ups) > 0 {
				changes = append(changes, runtime.Change{
					Rel:  "conf.d/forward-router.yaml",
					Data: []byte(buildForwardDoc("forward_router", ups, true)),
				})
			}
			dohUps := byGroup["doh"]
			dotUps := byGroup["dot"]
			if len(dohUps) > 0 || len(dotUps) > 0 {
				const foreignFile = "conf.d/forward-foreign.yaml"
				var current []byte
				if len(dohUps) == 0 || len(dotUps) == 0 {
					if curForeign, err := s.read(foreignFile); err == nil {
						current = curForeign
						curUps, err := store.ReadUpstreams(curForeign, map[string]string{"forward_doh": "doh", "forward_dot": "dot"})
						if err != nil {
							return nil, fmt.Errorf("%s: %w", foreignFile, err)
						}
						for _, u := range curUps {
							if u.Group == "doh" && len(byGroup["doh"]) == 0 {
								dohUps = append(dohUps, u)
							} else if u.Group == "dot" && len(byGroup["dot"]) == 0 {
								dotUps = append(dotUps, u)
							}
						}
					} else if !errors.Is(err, os.ErrNotExist) {
						return nil, err
					}
				}
				var fb strings.Builder
				fb.WriteString("plugins:\n")
				writeGroup := func(pluginTag string, ups []store.Upstream, enablePipeline bool) {
					fb.WriteString("  - tag: " + pluginTag + "\n")
					fb.WriteString("    type: forward\n")
					fb.WriteString("    args:\n")
					if len(ups) >= 2 {
						fb.WriteString("      concurrent: 2\n")
					}
					fb.WriteString("      upstreams:\n")
					for _, u := range ups {
						writeProfileUpstream(&fb, u)
						if enablePipeline {
							fb.WriteString("          enable_pipeline: true\n")
						}
					}
					fb.WriteString("\n")
				}
				if len(dohUps) > 0 {
					writeGroup("forward_doh", dohUps, false)
				}
				if len(dotUps) > 0 {
					writeGroup("forward_dot", dotUps, true)
				}
				if len(dohUps) > 0 {
					fb.WriteString("  - tag: seq_forward_doh\n    type: sequence\n    args:\n      - exec: $forward_doh\n      - matches: \"!rcode 0 3\"\n        exec: drop_resp\n\n")
				}
				if len(dotUps) > 0 {
					fb.WriteString("  - tag: seq_forward_dot\n    type: sequence\n    args:\n      - exec: $forward_dot\n      - matches: \"!rcode 0 3\"\n        exec: drop_resp\n\n")
				}
				if len(dohUps) > 0 && len(dotUps) > 0 {
					fb.WriteString("  - tag: forward_foreign\n    type: fallback\n    args:\n      primary: seq_forward_doh\n      secondary: seq_forward_dot\n      threshold: 1200\n")
				} else if len(dohUps) > 0 {
					fb.WriteString("  - tag: forward_foreign\n    type: sequence\n    args:\n      - exec: $seq_forward_doh\n")
				} else {
					fb.WriteString("  - tag: forward_foreign\n    type: sequence\n    args:\n      - exec: $seq_forward_dot\n")
				}
				data := []byte(fb.String())
				if current != nil {
					group := "doh"
					if len(byGroup["doh"]) == 0 {
						group = "dot"
					}
					data, err = store.MergeForeignGroup(current, data, group)
					if err != nil {
						return nil, fmt.Errorf("%s: %w", foreignFile, err)
					}
				}
				changes = append(changes, runtime.Change{Rel: foreignFile, Data: data})
			}
		}

		return changes, nil
	})
}

func ensureEmptySlice(s []string) []string {
	if s == nil {
		return []string{}
	}
	return s
}
