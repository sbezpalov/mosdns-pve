package metrics

import (
	"strings"
	"testing"
)

const sample = `
# HELP mosdns_cache_hit_total The total number of queries that hit the cache
# TYPE mosdns_cache_hit_total counter
mosdns_cache_query_total{tag="cache_main"} 100
mosdns_cache_hit_total{tag="cache_main"} 40
mosdns_cache_lazy_hit_total{tag="cache_main"} 10
mosdns_cache_size_current{tag="cache_main"} 7
mosdns_cache_query_total{tag="cache_servfail"} 12
mosdns_cache_hit_total{tag="cache_servfail"} 3
mosdns_cache_size_current{tag="cache_servfail"} 2
mosdns_metrics_collector_query_total{name="main"} 120
mosdns_metrics_collector_err_total{name="main"} 2
mosdns_metrics_collector_response_latency_millisecond_sum{name="main"} 500
mosdns_metrics_collector_response_latency_millisecond_count{name="main"} 20
mosdns_forward_query_total{upstream="local_1",tag="forward_local"} 30
mosdns_forward_err_total{upstream="local_1",tag="forward_local"} 1
mosdns_forward_response_latency_millisecond_sum{upstream="local_1",tag="forward_local"} 90
mosdns_forward_response_latency_millisecond_count{upstream="local_1",tag="forward_local"} 3
mosdns_forward_query_total{upstream="cloudflare_doh",tag="forward_doh"} 15
mosdns_forward_err_total{upstream="cloudflare_doh",tag="forward_doh"} 4
mosdns_forward_response_latency_millisecond_sum{upstream="cloudflare_doh",tag="forward_doh"} 200
mosdns_forward_response_latency_millisecond_count{upstream="cloudflare_doh",tag="forward_doh"} 4
`

func TestSummarize(t *testing.T) {
	samples, err := Parse(strings.NewReader(sample))
	if err != nil {
		t.Fatal(err)
	}
	sum := Summarize(samples)
	if sum.Queries != 120 || sum.QueryErrors != 2 || sum.CacheHits != 40 || sum.CacheLazyHits != 10 || sum.CacheSize != 7 {
		t.Fatalf("сводка %+v", sum)
	}
	if sum.ServfailCacheQueries != 12 || sum.ServfailCacheHits != 3 || sum.ServfailCacheSize != 2 {
		t.Fatalf("cache_servfail %+v", sum)
	}
	if sum.CacheHitRatio != 0.4 {
		t.Fatalf("доля попаданий %v", sum.CacheHitRatio)
	}
	if sum.MainLatencyMs != 25 {
		t.Fatalf("задержка цепочки %v", sum.MainLatencyMs)
	}
	if len(sum.Upstreams) != 2 {
		t.Fatalf("upstream %+v", sum.Upstreams)
	}
	if sum.Upstreams[0].Tag != "cloudflare_doh" || sum.Upstreams[0].Errors != 4 || sum.Upstreams[0].LatencyMs != 50 {
		t.Fatalf("doh %+v", sum.Upstreams[0])
	}
	if sum.Upstreams[1].Tag != "local_1" || sum.Upstreams[1].LatencyMs != 30 {
		t.Fatalf("local %+v", sum.Upstreams[1])
	}
}

func TestLazyHitsAlreadyCounted(t *testing.T) {
	// Снимок mosdns v5.3.4 после заполнения кеша и двух устаревших ответов.
	samples, err := Parse(strings.NewReader(`
mosdns_cache_query_total{tag="cache_main"} 3
mosdns_cache_hit_total{tag="cache_main"} 2
mosdns_cache_lazy_hit_total{tag="cache_main"} 2
`))
	if err != nil {
		t.Fatal(err)
	}
	if sum := Summarize(samples); sum.CacheHitRatio != 2.0/3 || sum.CacheLazyHits != 2 {
		t.Fatalf("двойной учёт устаревших ответов: %+v", sum)
	}
}

func TestParseRejectsBrokenLine(t *testing.T) {
	if _, err := Parse(strings.NewReader("mosdns_cache_hit_total{tag=\"cache_main\"} nope\n")); err == nil {
		t.Fatal("плохое значение принято")
	}
}

func TestParseTimestampAndTrailingComma(t *testing.T) {
	raw := "mosdns_cache_hit_total{tag=\"cache_main\",} 1e+06 1700000000000\n"
	samples, err := Parse(strings.NewReader(raw))
	if err != nil || len(samples) != 1 || samples[0].Value != 1e6 || samples[0].Labels["tag"] != "cache_main" {
		t.Fatalf("метрика с меткой времени: %+v, %v", samples, err)
	}
}

func TestParseQuotedBraceAndNaN(t *testing.T) {
	raw := `
mosdns_forward_query_total{tag="forward_local",upstream="a}b\"c\nd"} 5
mosdns_forward_err_total{tag="forward_local",upstream="a}b\"c\nd"} NaN
mosdns_cache_size_current{tag="cache_main"} +Inf
`
	samples, err := Parse(strings.NewReader(raw))
	if err != nil {
		t.Fatal(err)
	}
	if len(samples) != 3 || samples[0].Labels["upstream"] != "a}b\"c\nd" {
		t.Fatalf("разбор метки: %+v", samples)
	}
	sum := Summarize(samples)
	if len(sum.Upstreams) != 1 || sum.Upstreams[0].Queries != 5 || sum.Upstreams[0].Errors != 0 || sum.CacheSize != 0 {
		t.Fatalf("NaN/Inf не отфильтрованы: %+v", sum)
	}
}
