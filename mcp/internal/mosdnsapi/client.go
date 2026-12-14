// Package mosdnsapi читает HTTP API mosdns. В v5.3.4 для наблюдения есть GET /metrics.
// Смена конфигурации, маршрутов и адреса через этот API не выполняется.
package mosdnsapi

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/metrics"
)

// Client читает метрики и сбрасывает кеш через loopback API.
type Client struct {
	BaseURL  string
	HTTP     *http.Client
	ReadyFor time.Duration
}

var defaultMetricsClient = &http.Client{
	Timeout: 5 * time.Second,
	Transport: &http.Transport{
		MaxIdleConns:    8,
		IdleConnTimeout: 30 * time.Second,
	},
	CheckRedirect: func(*http.Request, []*http.Request) error {
		return http.ErrUseLastResponse
	},
}

var mosdnsMetricName = regexp.MustCompile(`^mosdns_[A-Za-z0-9_:]+$`)

// ParseBase принимает адрес вида http://127.0.0.1:9099.
// Другой хост отклоняется: у API нет авторизации.
func ParseBase(raw string) (string, error) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Scheme != "http" || u.Hostname() == "" || u.User != nil || u.ForceQuery || u.RawQuery != "" || u.Fragment != "" {
		return "", fmt.Errorf("API mosdns должен быть http://127.0.0.1:порт")
	}
	if u.Port() != "" || strings.HasSuffix(u.Host, ":") {
		if port, err := strconv.ParseUint(u.Port(), 10, 16); err != nil || port == 0 {
			return "", fmt.Errorf("порт API mosdns должен быть в диапазоне 1–65535")
		}
	}
	if u.Path != "" && u.Path != "/" {
		return "", fmt.Errorf("API mosdns указывается без пути")
	}
	host := u.Hostname()
	if !strings.EqualFold(host, "localhost") {
		ip := net.ParseIP(host)
		if ip == nil || !ip.IsLoopback() {
			return "", fmt.Errorf("API mosdns остаётся на loopback, получено %s", raw)
		}
	}
	return strings.TrimRight(u.String(), "/"), nil
}

// Metrics выполняет GET /metrics и проверяет, что ответ содержит ряд mosdns.
func (c *Client) Metrics(ctx context.Context) ([]metrics.Sample, error) {
	if c == nil || c.BaseURL == "" {
		return nil, fmt.Errorf("адрес API mosdns не задан")
	}
	base, err := ParseBase(c.BaseURL)
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, base+"/metrics", nil)
	if err != nil {
		return nil, err
	}
	client := c.HTTP
	if client == nil {
		client = defaultMetricsClient
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("GET /metrics: %w", err)
	}
	defer resp.Body.Close()
	const maxMetricsBytes = 2 << 20
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxMetricsBytes+1))
	if err != nil {
		return nil, err
	}
	if len(body) > maxMetricsBytes {
		return nil, fmt.Errorf("ответ /metrics превышает %d байт", maxMetricsBytes)
	}
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("GET /metrics вернул %s", resp.Status)
	}
	samples, err := metrics.Parse(bytes.NewReader(body))
	if err != nil {
		return nil, fmt.Errorf("разбор /metrics: %w", err)
	}
	for _, sample := range samples {
		if mosdnsMetricName.MatchString(sample.Name) {
			return samples, nil
		}
	}
	return nil, fmt.Errorf("ответ /metrics не содержит рядов mosdns")
}

// Ready повторяет GET /metrics, пока служба не ответит или не выйдет срок.
func (c *Client) Ready(ctx context.Context) error {
	readyCtx := ctx
	if c.ReadyFor > 0 {
		var cancel context.CancelFunc
		readyCtx, cancel = context.WithTimeout(ctx, c.ReadyFor)
		defer cancel()
	}
	var last error
	for {
		_, last = c.Metrics(readyCtx)
		if last == nil {
			return nil
		}
		if c.ReadyFor <= 0 || readyCtx.Err() != nil {
			break
		}
		timer := time.NewTimer(200 * time.Millisecond)
		select {
		case <-readyCtx.Done():
			timer.Stop()
		case <-timer.C:
		}
		if readyCtx.Err() != nil {
			break
		}
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	return fmt.Errorf("API mosdns не подтвердил /metrics: %w", last)
}

// FlushCache допускает отсутствие cache_servfail в старых конфигурациях.
func (c *Client) FlushCache(ctx context.Context) error {
	if c == nil || c.BaseURL == "" {
		return fmt.Errorf("адрес API mosdns не задан")
	}
	base, err := ParseBase(c.BaseURL)
	if err != nil {
		return err
	}
	if err := c.getOK(ctx, base+"/plugins/cache_main/flush", false); err != nil {
		return err
	}
	return c.getOK(ctx, base+"/plugins/cache_servfail/flush", true)
}

func (c *Client) getOK(ctx context.Context, target string, allowNotFound bool) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
	if err != nil {
		return err
	}
	client := c.HTTP
	if client == nil {
		client = defaultMetricsClient
	}
	resp, err := client.Do(req)
	if err != nil {
		return fmt.Errorf("GET %s: %w", target, err)
	}
	defer resp.Body.Close()
	const maxFlushBytes = 4096
	n, readErr := io.Copy(io.Discard, io.LimitReader(resp.Body, maxFlushBytes+1))
	if resp.StatusCode == http.StatusNotFound && allowNotFound {
		return nil
	}
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("GET %s вернул %s", target, resp.Status)
	}
	if readErr != nil {
		return fmt.Errorf("не удалось дочитать ответ GET %s: %w", target, readErr)
	}
	if n > maxFlushBytes {
		return fmt.Errorf("ответ GET %s превышает %d байт", target, maxFlushBytes)
	}
	return nil
}
