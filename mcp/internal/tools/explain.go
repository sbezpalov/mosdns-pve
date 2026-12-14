package tools

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/fileutil"
)

// ExplainMatch описывает конкретное правило и файл, повлиявшие на решение.
type ExplainMatch struct {
	File    string   `json:"file"`
	Line    int      `json:"line,omitempty"`
	Rule    string   `json:"rule,omitempty"`
	RData   string   `json:"rdata,omitempty"`
	Answers []string `json:"answers,omitempty"`
}

// ExplainView — детерминированная трассировка маршрута запроса без включения querylog.
type ExplainView struct {
	QName   string        `json:"qname"`
	QType   string        `json:"qtype"`
	Verdict string        `json:"verdict"`
	Route   string        `json:"route"`
	RCode   string        `json:"rcode"`
	Matched *ExplainMatch `json:"matched,omitempty"`
	Notes   []string      `json:"notes,omitempty"`
}

// Ошибка чтения относится к одному запросу и исключает выдачу частичного результата.
type explainReader struct {
	*Service
	ctx context.Context
	err error
}

// Explain трассирует домен или IP/PTR по рабочим файлам конфигурации без перезапуска и чтения querylog.
func (s *Service) Explain(ctx context.Context, target, qtype, respIP string) (ExplainView, error) {
	reader := explainReader{Service: s, ctx: ctx}
	view, err := reader.explain(target, qtype, respIP)
	if reader.err != nil {
		return ExplainView{}, reader.err
	}
	return view, err
}

func (s *explainReader) explain(target, qtype, respIP string) (ExplainView, error) {
	if s.Dir == "" {
		return ExplainView{}, fmt.Errorf("каталог конфигурации не задан")
	}
	qt := strings.ToUpper(strings.TrimSpace(qtype))
	if qt == "" {
		qt = "A"
	}
	raw := strings.TrimSpace(target)
	if raw == "" {
		return ExplainView{}, fmt.Errorf("домен или IP-адрес пустой")
	}

	var qname string
	var ptrIP netip.Addr
	var hasPTR bool
	if addr, err := netip.ParseAddr(raw); err == nil {
		if addr.Zone() != "" {
			return ExplainView{}, fmt.Errorf("IP с зоной интерфейса не поддерживается")
		}
		ptrIP = addr.Unmap()
		hasPTR = true
		qname = reversePointer(ptrIP)
		qt = "PTR"
	} else {
		qname = normalizeExplainName(raw)
		if qname == "" {
			return ExplainView{}, fmt.Errorf("пустое имя домена")
		}
		if parsed, ok := parsePTRName(qname); ok {
			ptrIP = parsed
			hasPTR = true
			if qt == "A" {
				qt = "PTR"
			}
		}
	}

	view := ExplainView{QName: qname, QType: qt}

	// 1. Маршрутизация PTR.
	if hasPTR {
		if m, ok := s.findIPMatch([]string{"ptr-nets.txt"}, ptrIP); ok {
			if ptrMatch, ok := s.findArbitraryMatch([]string{generatedPTR}, qname, qt); ok {
				view.Verdict = "LOCAL_PTR"
				view.Route = "ptr_local"
				view.RCode = "NOERROR"
				view.Matched = &ptrMatch
				view.Notes = append(view.Notes, fmt.Sprintf("Сеть PTR совпала с %s:%d (%s)", m.File, m.Line, m.Rule))
				return view, nil
			}
			if adMatch, ok := s.findDomainMatch([]string{"ad-zones.txt"}, qname); ok {
				view.Verdict = "AD_PTR"
				view.Route = "forward_ad"
				view.RCode = "UPSTREAM"
				view.Matched = &adMatch
				return view, nil
			}
			view.Verdict = "LOCAL_PTR_NXDOMAIN"
			view.Route = "ptr_local"
			view.RCode = "NXDOMAIN"
			view.Matched = &m
			view.Notes = append(view.Notes, "Локальной PTR-записи нет в generated/ptr-home.txt")
			return view, nil
		}
		if qt == "PTR" {
			if adMatch, ok := s.findDomainMatch([]string{"ad-zones.txt"}, qname); ok {
				view.Verdict = "AD_PTR"
				view.Route = "forward_ad"
				view.RCode = "UPSTREAM"
				view.Matched = &adMatch
				return view, nil
			}
		}
		if privMatch, ok := s.findIPMatch([]string{"private-nets.txt"}, ptrIP); ok {
			view.Verdict = "PRIVATE_PTR"
			view.Route = "forward_local"
			if info, err := os.Stat(filepath.Join(s.Dir, "conf.d", "forward-router.yaml")); err == nil && !info.IsDir() {
				view.Route = "forward_router"
			}
			view.RCode = "UPSTREAM"
			view.Matched = &privMatch
			return view, nil
		}
	}

	// 2. Локальные зоны.
	if localZone, ok := s.findDomainMatch([]string{"local-zones.txt"}, qname); ok {
		if arbMatch, ok := s.findArbitraryMatch([]string{"local-records.txt"}, qname, qt); ok {
			view.Verdict = "LOCAL_RECORD"
			view.Route = "local_records"
			view.RCode = "NOERROR"
			view.Matched = &arbMatch
			return view, nil
		}
		hostMatch, err := s.findHostMatch([]string{"hosts-home.txt", "generated/hosts-node.txt"}, qname, qt)
		if err != nil {
			return ExplainView{}, err
		}
		if hostMatch != nil {
			view.Matched = hostMatch
			if len(hostMatch.Answers) > 0 {
				view.Verdict = "LOCAL_HOST"
				view.Route = "hosts_local"
				view.RCode = "NOERROR"
				return view, nil
			}
			view.Verdict = "LOCAL_NODATA"
			view.Route = "hosts_local"
			view.RCode = "NOERROR"
			view.Notes = append(view.Notes, fmt.Sprintf("Имя есть в %s:%d, но без записи типа %s", hostMatch.File, hostMatch.Line, qt))
			return view, nil
		}
		if knownMatch, ok := s.findDomainMatch([]string{"generated/local-names.txt"}, qname); ok {
			view.Verdict = "LOCAL_NODATA"
			view.Route = "seq_local_zone"
			view.RCode = "NOERROR"
			view.Matched = &knownMatch
			return view, nil
		}
		_, localNamesErr := os.Stat(filepath.Join(s.Dir, "generated", "local-names.txt"))
		if qt == "A" || localNamesErr == nil {
			view.Verdict = "LOCAL_NXDOMAIN"
			view.Route = "seq_local_zone"
			view.RCode = "NXDOMAIN"
			view.Matched = &localZone
			view.Notes = append(view.Notes, "Имя входит в локальную зону, но отсутствует в hosts-home.txt")
		} else {
			view.Verdict = "LOCAL_NODATA"
			view.Route = "seq_local_zone"
			view.RCode = "NOERROR"
			view.Matched = &localZone
			view.Notes = append(view.Notes, fmt.Sprintf("Запрос %s для неизвестного имени в локальной зоне даёт пустой NOERROR", qt))
		}
		return view, nil
	}

	// 3. Split-Horizon (если подключён hosts-override.txt).
	if qt == "A" || qt == "AAAA" {
		ovrMatch, err := s.findHostMatch([]string{"hosts-override.txt"}, qname, qt)
		if err != nil {
			return ExplainView{}, err
		}
		if ovrMatch != nil {
			view.Verdict = "SPLIT_HORIZON"
			view.Route = "hosts_override"
			view.RCode = "NOERROR"
			view.Matched = ovrMatch
			if len(ovrMatch.Answers) == 0 {
				view.Notes = append(view.Notes, fmt.Sprintf("В hosts-override.txt нет адреса типа %s. Ответ пустой (NODATA).", qt))
			}
			return view, nil
		}
	}

	// 4. Зоны Active Directory (до политики AAAA и списков блокировки).
	if adMatch, ok := s.findDomainMatch([]string{"ad-zones.txt"}, qname); ok {
		view.Verdict = "AD_FORWARD"
		view.Route = "forward_ad"
		view.RCode = "UPSTREAM"
		view.Matched = &adMatch
		return view, nil
	}

	// 5. Политика AAAA.
	if qt == "AAAA" && s.isAAAABlocked() {
		view.Verdict = "AAAA_BLOCKED"
		view.Route = "aaaa_policy"
		view.RCode = "NOERROR"
		view.Matched = &ExplainMatch{File: "conf.d/aaaa-policy.yaml", Rule: "reject 0"}
		return view, nil
	}

	// 6. Белый и чёрные списки.
	allowMatch, allowOK := s.findDomainMatch([]string{"allow-domains.txt", "extra-allow.txt"}, qname)
	if forceMatch, ok := s.findDomainMatch([]string{"force-block.txt"}, qname); ok {
		view.Verdict = "BLOCKED_FORCE"
		view.Route = "force_block"
		view.RCode = "NXDOMAIN"
		view.Matched = &forceMatch
		if allowOK {
			view.Notes = append(view.Notes, fmt.Sprintf("Совпадает и с белым списком %s:%d (%s), но force-block.txt всегда побеждает", allowMatch.File, allowMatch.Line, allowMatch.Rule))
		}
		return view, nil
	}
	if threatMatch, ok := s.findDomainMatch([]string{"lists/threat-domains.txt"}, qname); ok {
		if !allowOK {
			view.Verdict = "BLOCKED_THREAT"
			view.Route = "threat_domains"
			view.RCode = "NXDOMAIN"
			view.Matched = &threatMatch
			return view, nil
		}
		view.Notes = append(view.Notes, fmt.Sprintf("Разблокировано белым списком %s:%d (%s) поверх %s:%d (%s)", allowMatch.File, allowMatch.Line, allowMatch.Rule, threatMatch.File, threatMatch.Line, threatMatch.Rule))
	}
	if s.adsDisabled() {
		view.Notes = append(view.Notes, "ADS_FILTER=off")
	}
	if adsMatch, ok := s.findDomainMatch([]string{"extra-block.txt", "lists/ads-domains.txt"}, qname); ok {
		manual := adsMatch.File == "extra-block.txt"
		var ex ExplainMatch
		var found bool
		if !manual && !allowOK {
			ex, found = s.findDomainMatch([]string{"ads-exceptions.txt"}, qname)
		}
		if allowOK {
			view.Notes = append(view.Notes, fmt.Sprintf("Разблокировано белым списком %s:%d (%s) поверх %s:%d (%s)", allowMatch.File, allowMatch.Line, allowMatch.Rule, adsMatch.File, adsMatch.Line, adsMatch.Rule))
		} else if found && strings.EqualFold(ex.Rule, "full:"+qname) {
			view.Notes = append(view.Notes, fmt.Sprintf("Исключение для рекламы ads-exceptions.txt:%d (%s)", ex.Line, ex.Rule))
		} else {
			view.Verdict = "BLOCKED_ADS"
			view.Route = "ads_domains"
			if manual {
				view.Route = "block_domains"
				view.Notes = append(view.Notes, "Ручной запрет extra-block.txt")
			}
			view.RCode = "NXDOMAIN"
			view.Matched = &adsMatch
			return view, nil
		}
	}

	// 7. Маршрут upstream (RU vs Foreign).
	ruMatch, ruOK := s.findDomainMatch([]string{"lists/ru-domains.txt", "extra-ru.txt"}, qname)
	if ruOK {
		view.Verdict = "ROUTE_RU"
		view.Route = "ru_resolve (forward_local -> forward_foreign)"
		view.RCode = "UPSTREAM"
		view.Matched = &ruMatch
	} else {
		view.Verdict = "ROUTE_FOREIGN"
		view.Route = "forward_foreign (DoH -> DoT)"
		view.RCode = "UPSTREAM"
	}

	// 8. Необязательная проверка ответного IP.
	if trimmedIP := strings.TrimSpace(respIP); trimmedIP != "" {
		parsedResp, err := netip.ParseAddr(trimmedIP)
		if err != nil || parsedResp.Zone() != "" {
			return ExplainView{}, fmt.Errorf("недопустимый resp_ip %q", respIP)
		}
		parsedResp = parsedResp.Unmap()
		if ruOK {
			if m, ok := s.findIPMatch([]string{"bogus-ips.txt"}, parsedResp); ok {
				view.Notes = append(view.Notes, fmt.Sprintf("Ответ %s попал в %s:%d (%s) -> переход на forward_foreign", parsedResp, m.File, m.Line, m.Rule))
			}
		} else if m, ok := s.findIPMatch([]string{"lists/geoip-ru.txt"}, parsedResp); ok {
			view.Notes = append(view.Notes, fmt.Sprintf("Ответ %s попал в %s:%d (%s) -> перепроверка через recheck_ru (forward_local)", parsedResp, m.File, m.Line, m.Rule))
		}
		if m, ok := s.findIPMatch([]string{"lists/threat-ips.txt"}, parsedResp); ok {
			if allowOK {
				view.Notes = append(view.Notes, fmt.Sprintf("IP %s есть в %s:%d (%s), но домен защищён %s:%d", parsedResp, m.File, m.Line, m.Rule, allowMatch.File, allowMatch.Line))
			} else {
				view.Verdict = "BLOCKED_THREAT_IP"
				view.RCode = "NXDOMAIN"
				view.Matched = &m
				view.Notes = append(view.Notes, fmt.Sprintf("Ответ %s заблокирован IP-фидом %s:%d", parsedResp, m.File, m.Line))
			}
		}
	}

	return view, nil
}

func normalizeExplainName(raw string) string {
	return strings.ToLower(strings.TrimSuffix(strings.TrimSpace(raw), "."))
}

func stripLineComment(line string) string {
	if idx := strings.IndexByte(line, '#'); idx >= 0 {
		line = line[:idx]
	}
	return strings.TrimSpace(line)
}

func (s *explainReader) scanRegularLines(path string, visit func(lineno int, cleaned string) bool) {
	s.scanCleanLines(path, stripLineComment, visit)
}

func (s *explainReader) scanCleanLines(path string, clean func(string) string, visit func(lineno int, cleaned string) bool) {
	if s.err != nil {
		return
	}
	if s.err = s.ctx.Err(); s.err != nil {
		return
	}
	info, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return
	}
	if err != nil {
		s.err = err
		return
	}
	if !info.Mode().IsRegular() {
		s.err = fmt.Errorf("%s должен быть обычным файлом без ссылки", path)
		return
	}
	f, _, err := fileutil.OpenRegular(path)
	if err != nil {
		s.err = err
		return
	}
	defer f.Close()
	scanner := bufio.NewScanner(f)
	scanner.Buffer(make([]byte, 0, 16*1024), 1024*1024)
	lineno := 0
	for scanner.Scan() {
		lineno++
		if s.err = s.ctx.Err(); s.err != nil {
			return
		}
		if !utf8.Valid(scanner.Bytes()) {
			s.err = fmt.Errorf("%s:%d: некорректный UTF-8", path, lineno)
			return
		}
		cleaned := clean(scanner.Text())
		if cleaned == "" {
			continue
		}
		if !visit(lineno, cleaned) {
			return
		}
	}
	if err := scanner.Err(); err != nil {
		s.err = fmt.Errorf("%s: %w", path, err)
	}
}

func matchExplainDomainRule(qname, rule string) bool {
	if rule == "" {
		return false
	}
	prefix := "domain"
	expr := rule
	if idx := strings.IndexByte(rule, ':'); idx >= 0 {
		prefix = strings.ToLower(rule[:idx])
		expr = rule[idx+1:]
	}
	switch prefix {
	case "domain":
		target := normalizeExplainName(expr)
		return target != "" && (qname == target || strings.HasSuffix(qname, "."+target))
	case "full":
		target := normalizeExplainName(expr)
		return target != "" && qname == target
	case "keyword":
		needle := strings.ToLower(strings.TrimSpace(expr))
		return needle != "" && strings.Contains(qname, needle)
	case "regexp":
		re, err := regexp.Compile(expr)
		if err != nil {
			return false
		}
		return re.MatchString(qname)
	default:
		return false
	}
}

func (s *explainReader) findDomainMatch(rels []string, qname string) (ExplainMatch, bool) {
	var found ExplainMatch
	var matched bool
	for _, rel := range rels {
		s.scanRegularLines(filepath.Join(s.Dir, filepath.FromSlash(rel)), func(lineno int, cleaned string) bool {
			fields := strings.Fields(cleaned)
			if len(fields) == 0 {
				return true
			}
			if matchExplainDomainRule(qname, fields[0]) {
				found = ExplainMatch{File: rel, Line: lineno, Rule: fields[0]}
				matched = true
				return false
			}
			return true
		})
		if matched {
			return found, true
		}
	}
	return ExplainMatch{}, false
}

func (s *explainReader) findIPMatch(rels []string, ip netip.Addr) (ExplainMatch, bool) {
	var found ExplainMatch
	var matched bool
	for _, rel := range rels {
		s.scanRegularLines(filepath.Join(s.Dir, filepath.FromSlash(rel)), func(lineno int, cleaned string) bool {
			fields := strings.Fields(cleaned)
			if len(fields) == 0 {
				return true
			}
			p, err := netip.ParsePrefix(fields[0])
			if err != nil {
				if a, err2 := netip.ParseAddr(fields[0]); err2 == nil {
					a = a.Unmap()
					if a == ip {
						found = ExplainMatch{File: rel, Line: lineno, Rule: fields[0]}
						matched = true
						return false
					}
				}
				return true
			}
			if p.Contains(ip) {
				found = ExplainMatch{File: rel, Line: lineno, Rule: fields[0]}
				matched = true
				return false
			}
			return true
		})
		if matched {
			return found, true
		}
	}
	return ExplainMatch{}, false
}

func (s *explainReader) findHostMatch(rels []string, qname, qtype string) (*ExplainMatch, error) {
	var found *ExplainMatch
	var priority, specificity int
	var ambiguous bool
	for _, rel := range rels {
		s.scanRegularLines(filepath.Join(s.Dir, filepath.FromSlash(rel)), func(lineno int, cleaned string) bool {
			fields := strings.Fields(cleaned)
			if len(fields) < 2 {
				return true
			}
			rule := fields[0]
			if !strings.Contains(rule, ":") {
				rule = "full:" + rule
			}
			if !matchExplainDomainRule(qname, rule) {
				return true
			}
			prefix, expr, _ := strings.Cut(rule, ":")
			rank, length := 0, 0
			switch strings.ToLower(prefix) {
			case "full":
				rank = 4
			case "domain":
				rank, length = 3, len(normalizeExplainName(expr))
			case "regexp":
				rank = 2
			case "keyword":
				rank = 1
			}
			if rank < priority || (rank == priority && length < specificity) {
				return true
			}
			if rank > priority || length > specificity {
				ambiguous = false
			} else if rank <= 2 && found.Rule != fields[0] {
				ambiguous = true
			}
			priority, specificity = rank, length
			var answers []string
			for _, tok := range fields[1:] {
				addr, err := netip.ParseAddr(tok)
				if err != nil {
					continue
				}
				addr = addr.Unmap()
				switch qtype {
				case "A":
					if addr.Is4() {
						answers = append(answers, addr.String())
					}
				case "AAAA":
					if addr.Is6() {
						answers = append(answers, addr.String())
					}
				}
			}
			found = &ExplainMatch{File: rel, Line: lineno, Rule: fields[0], Answers: answers}
			return true
		})
	}
	if ambiguous {
		return nil, fmt.Errorf("неоднозначные правила hosts для %s: совпало несколько шаблонов одного приоритета", qname)
	}
	return found, nil
}

func stripZoneComment(line string) string {
	quoted, escaped := false, false
	for i, ch := range line {
		switch {
		case escaped:
			escaped = false
		case ch == '\\':
			escaped = true
		case ch == '"':
			quoted = !quoted
		case ch == ';' && !quoted:
			return strings.TrimSpace(line[:i])
		}
	}
	return strings.TrimSpace(line)
}

func nextZoneField(line string) (string, string) {
	if i := strings.IndexAny(line, " \t"); i >= 0 {
		return line[:i], strings.TrimLeft(line[i:], " \t")
	}
	return line, ""
}

func (s *explainReader) findArbitraryMatch(rels []string, qname, qtype string) (ExplainMatch, bool) {
	var found ExplainMatch
	var matched bool
	for _, rel := range rels {
		s.scanCleanLines(filepath.Join(s.Dir, filepath.FromSlash(rel)), stripZoneComment, func(lineno int, cleaned string) bool {
			owner, rest := nextZoneField(cleaned)
			if strings.HasPrefix(owner, "$") || normalizeExplainName(owner) != qname {
				return true
			}
			// TTL and class can appear in either order. Keep quoted RDATA intact.
			rtype, data := nextZoneField(rest)
			for i := 0; i < 2 && (isDigits(rtype) || strings.EqualFold(rtype, "IN")); i++ {
				rtype, data = nextZoneField(data)
			}
			if data == "" || !strings.EqualFold(rtype, qtype) {
				return true
			}
			found = ExplainMatch{File: rel, Line: lineno, Rule: qtype, RData: data}
			matched = true
			return false
		})
		if matched {
			return found, true
		}
	}
	return ExplainMatch{}, false
}

func isDigits(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

var rejectNoData = regexp.MustCompile(`\breject\s+0\b`)

func (s *explainReader) isAAAABlocked() bool {
	blocked := false
	s.scanRegularLines(filepath.Join(s.Dir, "conf.d", "aaaa-policy.yaml"), func(_ int, cleaned string) bool {
		if rejectNoData.MatchString(cleaned) {
			blocked = true
			return false
		}
		return true
	})
	return blocked
}

func reversePointer(ip netip.Addr) string {
	if ip.Is4() {
		b := ip.As4()
		return fmt.Sprintf("%d.%d.%d.%d.in-addr.arpa", b[3], b[2], b[1], b[0])
	}
	b := ip.As16()
	parts := make([]string, 0, 32)
	for i := len(b) - 1; i >= 0; i-- {
		parts = append(parts, fmt.Sprintf("%x", b[i]&0x0f), fmt.Sprintf("%x", b[i]>>4))
	}
	return strings.Join(parts, ".") + ".ip6.arpa"
}

func parsePTRName(qname string) (netip.Addr, bool) {
	if strings.HasSuffix(qname, ".in-addr.arpa") {
		labels := strings.Split(strings.TrimSuffix(qname, ".in-addr.arpa"), ".")
		if len(labels) != 4 {
			return netip.Addr{}, false
		}
		var octets [4]byte
		for i, lbl := range labels {
			v, err := strconv.Atoi(lbl)
			if err != nil || v < 0 || v > 255 {
				return netip.Addr{}, false
			}
			octets[3-i] = byte(v)
		}
		return netip.AddrFrom4(octets), true
	}
	if strings.HasSuffix(qname, ".ip6.arpa") {
		labels := strings.Split(strings.TrimSuffix(qname, ".ip6.arpa"), ".")
		if len(labels) != 32 {
			return netip.Addr{}, false
		}
		var addr [16]byte
		for i := 0; i < 16; i++ {
			lo, err1 := strconv.ParseUint(labels[31-(2*i)], 16, 4)
			hi, err2 := strconv.ParseUint(labels[30-(2*i)], 16, 4)
			if err1 != nil || err2 != nil || len(labels[31-(2*i)]) != 1 || len(labels[30-(2*i)]) != 1 {
				return netip.Addr{}, false
			}
			addr[i] = byte((hi << 4) | lo)
		}
		return netip.AddrFrom16(addr), true
	}
	return netip.Addr{}, false
}
