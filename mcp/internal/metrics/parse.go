// Package metrics разбирает текст Prometheus с GET /metrics mosdns v5.3.4.
// Имена рядов сверены с исходниками тега v5.3.4: префикс mosdns_, затем тип плагина.
package metrics

import (
	"bufio"
	"fmt"
	"io"
	"math"
	"regexp"
	"strconv"
	"strings"
)

// Sample — один ряд Prometheus.
type Sample struct {
	Name   string
	Labels map[string]string
	Value  float64
}

// Upstream — счётчики одного тега forward.
type Upstream struct {
	Tag       string  `json:"tag"`
	Plugin    string  `json:"plugin"`
	Queries   float64 `json:"queries"`
	Errors    float64 `json:"errors"`
	LatencyMs float64 `json:"latency_ms"`
	LatencyN  float64 `json:"latency_samples"`
}

// Summary — сжатый снимок, который отдаёт инструмент статистики.
type Summary struct {
	Queries              float64    `json:"queries"`
	QueryErrors          float64    `json:"query_errors"`
	CacheQueries         float64    `json:"cache_queries"`
	CacheHits            float64    `json:"cache_hits"`
	CacheLazyHits        float64    `json:"cache_lazy_hits"`
	CacheSize            float64    `json:"cache_size"`
	CacheHitRatio        float64    `json:"cache_hit_ratio"`
	ServfailCacheQueries float64    `json:"servfail_cache_queries,omitempty"`
	ServfailCacheHits    float64    `json:"servfail_cache_hits,omitempty"`
	ServfailCacheSize    float64    `json:"servfail_cache_size,omitempty"`
	Upstreams            []Upstream `json:"upstreams"`
	MainLatencyMs        float64    `json:"main_latency_ms"`
	MainLatencyN         float64    `json:"main_latency_samples"`
	PresentMetrics       int        `json:"present_metrics"`
}

// Parse читает формат Prometheus text exposition (ряды и комментарии #).
func Parse(r io.Reader) ([]Sample, error) {
	scanner := bufio.NewScanner(r)
	scanner.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	var out []Sample
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		sample, err := parseLine(line)
		if err != nil {
			return nil, err
		}
		out = append(out, sample)
	}
	if err := scanner.Err(); err != nil {
		return nil, err
	}
	return out, nil
}

func parseLine(line string) (Sample, error) {
	name, rest, err := splitName(line)
	if err != nil {
		return Sample{}, err
	}
	labels := map[string]string{}
	if strings.HasPrefix(rest, "{") {
		end := findLabelsEnd(rest)
		if end < 0 {
			return Sample{}, fmt.Errorf("у ряда %s нет закрывающей скобки меток", name)
		}
		labels, err = parseLabels(rest[1:end])
		if err != nil {
			return Sample{}, fmt.Errorf("метки %s: %w", name, err)
		}
		rest = rest[end+1:]
		if len(rest) == 0 || (rest[0] != ' ' && rest[0] != '\t') {
			return Sample{}, fmt.Errorf("нет разделителя перед значением %s", name)
		}
	}
	fields := strings.Fields(rest)
	if len(fields) == 0 {
		return Sample{}, fmt.Errorf("у ряда %s нет значения", name)
	}
	if len(fields) > 2 {
		return Sample{}, fmt.Errorf("лишние поля ряда %s", name)
	}
	if len(fields) == 2 {
		if _, err := strconv.ParseInt(fields[1], 10, 64); err != nil {
			return Sample{}, fmt.Errorf("неверная метка времени ряда %s", name)
		}
	}
	value, err := strconv.ParseFloat(fields[0], 64)
	if err != nil {
		return Sample{}, fmt.Errorf("значение %s: %w", name, err)
	}
	return Sample{Name: name, Labels: labels, Value: value}, nil
}

func findLabelsEnd(s string) int {
	inQuotes := false
	escaped := false
	for i := 1; i < len(s); i++ {
		ch := s[i]
		if inQuotes {
			if escaped {
				escaped = false
				continue
			}
			if ch == '\\' {
				escaped = true
				continue
			}
			if ch == '"' {
				inQuotes = false
			}
			continue
		}
		if ch == '"' {
			inQuotes = true
		} else if ch == '}' {
			return i
		}
	}
	return -1
}

func splitName(line string) (string, string, error) {
	for i, r := range line {
		if r == '{' || r == ' ' || r == '\t' {
			if i == 0 {
				return "", "", fmt.Errorf("пустое имя метрики в %q", line)
			}
			return line[:i], strings.TrimSpace(line[i:]), nil
		}
	}
	return "", "", fmt.Errorf("некорректный ряд %q", line)
}

var labelName = regexp.MustCompile(`^[a-zA-Z_][a-zA-Z0-9_]*$`)

func parseLabels(raw string) (map[string]string, error) {
	out := map[string]string{}
	rest := strings.TrimSpace(raw)
	for rest != "" {
		eq := strings.IndexByte(rest, '=')
		if eq <= 0 {
			return nil, fmt.Errorf("ожидалась метка в %q", raw)
		}
		key := strings.TrimSpace(rest[:eq])
		if !labelName.MatchString(key) {
			return nil, fmt.Errorf("некорректное имя метки")
		}
		if _, exists := out[key]; exists {
			return nil, fmt.Errorf("повторная метка %s", key)
		}
		rest = strings.TrimLeft(rest[eq+1:], " \t")
		if !strings.HasPrefix(rest, `"`) {
			return nil, fmt.Errorf("значение метки %s не в кавычках", key)
		}
		var b strings.Builder
		escaped := false
		end := -1
		for i := 1; i < len(rest); i++ {
			ch := rest[i]
			if escaped {
				switch ch {
				case 'n':
					b.WriteByte('\n')
				case '\\', '"':
					b.WriteByte(ch)
				default:
					b.WriteByte(ch)
				}
				escaped = false
				continue
			}
			if ch == '\\' {
				escaped = true
				continue
			}
			if ch == '"' {
				end = i
				break
			}
			b.WriteByte(ch)
		}
		if end < 0 {
			return nil, fmt.Errorf("незакрытое значение метки %s", key)
		}
		out[key] = b.String()
		rest = strings.TrimLeft(rest[end+1:], " \t")
		if rest != "" {
			if rest[0] != ',' {
				return nil, fmt.Errorf("после метки %s нужна запятая", key)
			}
			rest = strings.TrimLeft(rest[1:], " \t")
		}
	}
	return out, nil
}

type upstreamAcc struct {
	tag, plugin   string
	queries, errs float64
	latSum, latN  float64
}

// Summarize собирает запросы, кеш и ошибки upstream из рядов v5.3.4.
// Размер кеша — mosdns_cache_size_current. Старое имя mosdns_cache_cache_size
// учитывается, если оно всё же есть в тексте.
func Summarize(samples []Sample) Summary {
	var sum Summary
	sum.PresentMetrics = len(samples)
	upstreams := map[string]*upstreamAcc{}
	var mainSum, mainCount float64
	var cacheSizeFound bool
	for _, sample := range samples {
		if math.IsNaN(sample.Value) || math.IsInf(sample.Value, 0) {
			continue
		}
		switch sample.Name {
		case "mosdns_metrics_collector_query_total":
			if sample.Labels["name"] == "main" || sample.Labels["name"] == "" {
				sum.Queries += sample.Value
			}
		case "mosdns_metrics_collector_err_total":
			if sample.Labels["name"] == "main" || sample.Labels["name"] == "" {
				sum.QueryErrors += sample.Value
			}
		case "mosdns_metrics_collector_response_latency_millisecond_sum":
			if sample.Labels["name"] == "main" || sample.Labels["name"] == "" {
				mainSum += sample.Value
			}
		case "mosdns_metrics_collector_response_latency_millisecond_count":
			if sample.Labels["name"] == "main" || sample.Labels["name"] == "" {
				mainCount += sample.Value
			}
		case "mosdns_cache_query_total":
			if cacheTag(sample) {
				sum.CacheQueries += sample.Value
			} else if sample.Labels["tag"] == "cache_servfail" {
				sum.ServfailCacheQueries += sample.Value
			}
		case "mosdns_cache_hit_total":
			if cacheTag(sample) {
				sum.CacheHits += sample.Value
			} else if sample.Labels["tag"] == "cache_servfail" {
				sum.ServfailCacheHits += sample.Value
			}
		case "mosdns_cache_lazy_hit_total":
			if cacheTag(sample) {
				sum.CacheLazyHits += sample.Value
			}
		case "mosdns_cache_size_current", "mosdns_cache_cache_size":
			if cacheTag(sample) {
				sum.CacheSize = sample.Value
				cacheSizeFound = true
			} else if sample.Labels["tag"] == "cache_servfail" {
				sum.ServfailCacheSize = sample.Value
			}
		case "mosdns_forward_query_total":
			key := upstreamKey(sample)
			slot := ensureUpstream(upstreams, key, sample)
			slot.queries += sample.Value
		case "mosdns_forward_err_total":
			key := upstreamKey(sample)
			slot := ensureUpstream(upstreams, key, sample)
			slot.errs += sample.Value
		case "mosdns_forward_response_latency_millisecond_sum":
			key := upstreamKey(sample)
			slot := ensureUpstream(upstreams, key, sample)
			slot.latSum += sample.Value
		case "mosdns_forward_response_latency_millisecond_count":
			key := upstreamKey(sample)
			slot := ensureUpstream(upstreams, key, sample)
			slot.latN += sample.Value
		}
	}
	if sum.CacheQueries > 0 {
		// mosdns уже включает lazy_hit_total в hit_total.
		sum.CacheHitRatio = sum.CacheHits / sum.CacheQueries
	}
	if !cacheSizeFound {
		sum.CacheSize = 0
	}
	if mainCount > 0 {
		sum.MainLatencyMs = mainSum / mainCount
		sum.MainLatencyN = mainCount
	}
	for _, slot := range upstreams {
		item := Upstream{Tag: slot.tag, Plugin: slot.plugin, Queries: slot.queries, Errors: slot.errs, LatencyN: slot.latN}
		if slot.latN > 0 {
			item.LatencyMs = slot.latSum / slot.latN
		}
		sum.Upstreams = append(sum.Upstreams, item)
	}
	sortUpstreams(sum.Upstreams)
	return sum
}

func cacheTag(sample Sample) bool {
	tag := sample.Labels["tag"]
	return tag == "" || tag == "cache_main"
}

func upstreamKey(sample Sample) string {
	return sample.Labels["tag"] + "\x00" + sample.Labels["upstream"]
}

func ensureUpstream(dst map[string]*upstreamAcc, key string, sample Sample) *upstreamAcc {
	slot, ok := dst[key]
	if ok {
		return slot
	}
	slot = &upstreamAcc{tag: sample.Labels["upstream"], plugin: sample.Labels["tag"]}
	if slot.tag == "" {
		slot.tag = sample.Labels["tag"]
	}
	dst[key] = slot
	return slot
}

func sortUpstreams(items []Upstream) {
	for i := 1; i < len(items); i++ {
		item := items[i]
		j := i
		for j > 0 && (items[j-1].Plugin > item.Plugin || (items[j-1].Plugin == item.Plugin && items[j-1].Tag > item.Tag)) {
			items[j] = items[j-1]
			j--
		}
		items[j] = item
	}
}
