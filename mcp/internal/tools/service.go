// Package tools — инструменты MCP поверх файлов /etc/mosdns и loopback API.
package tools

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/sbezpalov/mosdns-pve/mcp/internal/metrics"
	"github.com/sbezpalov/mosdns-pve/mcp/internal/mosdnsapi"
	"github.com/sbezpalov/mosdns-pve/mcp/internal/runtime"
	"github.com/sbezpalov/mosdns-pve/mcp/internal/store"
	"github.com/sbezpalov/mosdns-pve/mcp/internal/validate"
)

const (
	maxBackupVersionsPerFile = 20
	generatedPTR             = "generated/ptr-home.txt"
	generatedHostsNode       = "generated/hosts-node.txt"
	generatedLocalNames      = "generated/local-names.txt"
)

// Service выполняет работу инструментов. Транспорт MCP его не знает.
type Service struct {
	Dir             string
	MaintenanceLock string
	PendingSnapshot string
	API             *mosdnsapi.Client
	Check           runtime.Checker
	Reloader        runtime.Reloader
	Recoverer       func(context.Context) (string, error)
	ListsUpdater    func(ctx context.Context, force, noRestart bool) (string, error)
	ServiceStatus   func(context.Context) (string, error)
}

// ChangeResult — итог инструмента, который умеет dry_run.
type ChangeResult struct {
	DryRun   bool              `json:"dry_run"`
	Applied  bool              `json:"applied"`
	Reloaded bool              `json:"reloaded"`
	Files    []string          `json:"files,omitempty"`
	Preview  map[string]string `json:"preview,omitempty"`
	Backups  map[string]string `json:"backups,omitempty"`
	Message  string            `json:"message"`
}

// HostView — локальная зона и PTR, который из неё собирается.
type HostView struct {
	Hosts      []store.HostRecord `json:"hosts"`
	Zones      []store.Zone       `json:"zones"`
	PTRNets    []string           `json:"ptr_nets"`
	PTRPreview string             `json:"ptr_preview"`
	Note       string             `json:"note"`
}

// RoutesView — резолверы и списки. Файлы lists/ только считаются: их подменяет обновлятор.
type RoutesView struct {
	Upstreams []store.Upstream `json:"upstreams"`
	Rules     []RuleSummary    `json:"rules"`
	Zones     []store.Zone     `json:"zones"`
	Note      string           `json:"note"`
}

// RuleSummary — размер и статус одного списка.
type RuleSummary struct {
	List     string `json:"list"`
	File     string `json:"file"`
	Count    int    `json:"count"`
	Editable bool   `json:"editable"`
	Enabled  *bool  `json:"enabled,omitempty"`
}

// RuleView — содержимое редактируемого списка.
type RuleView struct {
	List    string   `json:"list"`
	File    string   `json:"file"`
	Domains []string `json:"domains"`
}

// ForwardZonesView — суффиксы ad-zones.txt и upstream группы ad.
type ForwardZonesView struct {
	Zones     []string         `json:"zones"`
	Upstreams []store.Upstream `json:"upstreams"`
	File      string           `json:"file"`
	Note      string           `json:"note"`
}

// FileInfo — размер и возраст файла конфигурации.
type FileInfo struct {
	Name     string `json:"name"`
	Bytes    int64  `json:"bytes"`
	Lines    int    `json:"lines"`
	Rules    int    `json:"rules,omitempty"`
	Modified string `json:"modified"`
}

// StatusView — то, что администратор смотрит перед правкой.
type StatusView struct {
	ConfigDir    string                 `json:"config_dir"`
	Service      string                 `json:"service,omitempty"`
	ServiceError string                 `json:"service_error,omitempty"`
	Listen       *store.ListenAddresses `json:"listen,omitempty"`
	Files        []FileInfo             `json:"files"`
}

// HealthView — проверка GET /metrics. Отдельного health-метода у mosdns v5.3.4 нет.
type HealthView struct {
	OK      bool             `json:"ok"`
	API     string           `json:"api"`
	Detail  string           `json:"detail"`
	Summary *metrics.Summary `json:"summary,omitempty"`
}

// ShowHosts читает hosts-home.txt, зоны и сети PTR.
func (s *Service) ShowHosts(context.Context) (HostView, error) {
	hosts, err := s.read("hosts-home.txt")
	if err != nil {
		return HostView{}, err
	}
	zonesText, err := s.read("local-zones.txt")
	if err != nil {
		return HostView{}, err
	}
	nets, err := s.read("ptr-nets.txt")
	if err != nil {
		return HostView{}, err
	}
	node, _, err := s.optionalHostSource(generatedHostsNode)
	if err != nil {
		return HostView{}, err
	}
	return HostView{
		Hosts:      store.ParseHosts(string(hosts)),
		Zones:      store.ParseZones(string(zonesText)),
		PTRNets:    store.ListPTRNets(string(nets)),
		PTRPreview: store.GeneratePTR(node + "\n" + string(hosts)),
		Note:       "PTR учитывает сначала generated/hosts-node.txt, затем hosts-home.txt. Строки #lan в PTR не входят, пока зона выключена. Запись применяется после reload.",
	}, nil
}

func (s *Service) adsDisabled() bool {
	const marker = "# ADS_FILTER=off\n"
	const rel = "lists/ads-domains.txt"
	info, err := os.Lstat(filepath.Join(s.Dir, rel))
	if err != nil || !info.Mode().IsRegular() || info.Size() != int64(len(marker)) {
		return false
	}
	data, err := s.read(rel)
	return err == nil && string(data) == marker
}

func (s *Service) optionalHostSource(rel string) (string, bool, error) {
	path := filepath.Join(s.Dir, rel)
	info, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return "", false, nil
	}
	if err == nil && info.Mode()&os.ModeSymlink != 0 {
		info, err = os.Stat(path)
	}
	if err != nil {
		return "", false, fmt.Errorf("%s: %w", rel, err)
	}
	if !info.Mode().IsRegular() {
		return "", false, fmt.Errorf("%s: ожидался обычный файл", rel)
	}
	data, err := s.read(rel)
	return string(data), err == nil, err
}

// appendHostDerived добавляет PTR и локальные имена только после чтения всех источников.
func (s *Service) appendHostDerived(changes []runtime.Change, switchLAN *bool, hostsHome string) ([]runtime.Change, error) {
	nodeText, exists, err := s.optionalHostSource(generatedHostsNode)
	if err != nil {
		return nil, err
	}
	if exists && switchLAN != nil {
		nodeText = store.SwitchLANMarkers(nodeText, *switchLAN)
		changes = append(changes, runtime.Change{Rel: generatedHostsNode, Data: []byte(nodeText)})
	}
	arbText, _, err := s.optionalHostSource("local-records.txt")
	if err != nil {
		return nil, err
	}
	return append(changes,
		runtime.Change{Rel: generatedPTR, Data: []byte(store.GeneratePTR(nodeText + "\n" + hostsHome))},
		runtime.Change{Rel: generatedLocalNames, Data: []byte(store.GenerateLocalNames(nodeText, hostsHome, arbText))},
	), nil
}

// SetHost меняет соответствие имя→IPv4/IPv6 и пересобирает текст PTR и список имён.
func (s *Service) SetHost(ctx context.Context, action, name, ip string, dryRun, confirm, reload bool) (ChangeResult, error) {
	if err := validate.OneOf("действие", action, "add", "update", "delete"); err != nil {
		return ChangeResult{}, err
	}
	checked, err := validate.HostName(name)
	if err != nil {
		return ChangeResult{}, err
	}
	return s.runMutation(ctx, dryRun, confirm, reload, func() ([]runtime.Change, error) {
		hosts, err := s.read("hosts-home.txt")
		if err != nil {
			return nil, err
		}
		disabled := false
		if action != "delete" {
			zones, err := s.read("local-zones.txt")
			if err != nil {
				return nil, err
			}
			zone, ok := store.ZoneFor(checked, store.ParseZones(string(zones)))
			if !ok {
				return nil, fmt.Errorf("имя %s не входит в зоны из local-zones.txt", checked)
			}
			disabled = !zone.Active
		}
		next, err := store.MutateHosts(string(hosts), action, checked, ip, disabled)
		if err != nil {
			return nil, err
		}
		changes := []runtime.Change{{Rel: "hosts-home.txt", Data: []byte(next)}}
		return s.appendHostDerived(changes, nil, next)
	})
}

// SetPTRNet меняет сети, на PTR которых mosdns отвечает сам.
func (s *Service) SetPTRNet(ctx context.Context, action, cidr string, dryRun, confirm, reload bool) (ChangeResult, error) {
	return s.runMutation(ctx, dryRun, confirm, reload, func() ([]runtime.Change, error) {
		current, err := s.read("ptr-nets.txt")
		if err != nil {
			return nil, err
		}
		next, err := store.MutatePTRNet(string(current), action, cidr)
		if err != nil {
			return nil, err
		}
		return []runtime.Change{{Rel: "ptr-nets.txt", Data: []byte(next)}}, nil
	})
}

// ShowListen читает адреса DNS и API. API этим сервером не переносится с loopback.
func (s *Service) ShowListen(context.Context) (store.ListenAddresses, error) {
	data, err := s.read("config.yaml")
	if err != nil {
		return store.ListenAddresses{}, err
	}
	return store.ReadListen(data)
}

// SetListen меняет listen UDP и TCP. api.http не трогает.
func (s *Service) SetListen(ctx context.Context, addr string, dryRun, confirm, reload bool) (ChangeResult, error) {
	return s.runMutation(ctx, dryRun, confirm, reload, func() ([]runtime.Change, error) {
		data, err := s.read("config.yaml")
		if err != nil {
			return nil, err
		}
		next, err := store.SetDNSListen(data, addr)
		if err != nil {
			return nil, err
		}
		return []runtime.Change{{Rel: "config.yaml", Data: next}}, nil
	})
}

// ShowRoutes читает upstream и сводку списков.
func (s *Service) ShowRoutes(context.Context) (RoutesView, error) {
	local, err := s.read("conf.d/forward-local.yaml")
	if err != nil {
		return RoutesView{}, err
	}
	foreign, err := s.read("conf.d/forward-foreign.yaml")
	if err != nil {
		return RoutesView{}, err
	}
	zones, err := s.read("local-zones.txt")
	if err != nil {
		return RoutesView{}, err
	}
	localUp, err := store.ReadUpstreams(local, map[string]string{"forward_local": "local"})
	if err != nil {
		return RoutesView{}, err
	}
	foreignUp, err := store.ReadUpstreams(foreign, map[string]string{"forward_doh": "doh", "forward_dot": "dot"})
	if err != nil {
		return RoutesView{}, err
	}
	upstreams := append(localUp, foreignUp...)
	ad, err := s.read("conf.d/forward-ad.yaml")
	switch {
	case err == nil:
		adUp, err := store.ReadUpstreams(ad, map[string]string{"forward_ad": "ad"})
		if err != nil {
			return RoutesView{}, err
		}
		upstreams = append(upstreams, adUp...)
	case errors.Is(err, os.ErrNotExist):
		// Файл появится после обновления конфигурации комплекта.
	default:
		return RoutesView{}, err
	}
	routerCfg, err := s.read("conf.d/forward-router.yaml")
	switch {
	case err == nil:
		routerUp, err := store.ReadUpstreams(routerCfg, map[string]string{"forward_router": "router"})
		if err != nil {
			return RoutesView{}, err
		}
		upstreams = append(upstreams, routerUp...)
	case errors.Is(err, os.ErrNotExist):
	default:
		return RoutesView{}, err
	}
	view := RoutesView{
		Upstreams: upstreams,
		Zones:     store.ParseZones(string(zones)),
		Note:      "Редактируются allow-domains.txt, extra-allow.txt, force-block.txt, extra-block.txt и extra-ru.txt. Файлы lists/ обновлятор заменяет целиком, этот сервер их не переписывает. Смена адреса VM делается на хосте Proxmox через deploy-clone.sh, не через API 9099.",
	}
	for _, kind := range []string{store.RuleAllow, store.RuleExtraAllow, store.RuleForceBlock, store.RuleExtraBlock, store.RuleExtraRU} {
		rel, err := store.RulePath(kind)
		if err != nil {
			return RoutesView{}, err
		}
		body, err := s.read(rel)
		if err != nil {
			if kind == store.RuleExtraAllow && errors.Is(err, os.ErrNotExist) {
				continue
			}
			return RoutesView{}, err
		}
		view.Rules = append(view.Rules, RuleSummary{List: kind, File: rel, Count: len(store.ListRules(string(body))), Editable: true})
	}
	tdEnabled, tiEnabled := s.threatFeedFlags()
	adsEnabled := !s.adsDisabled()
	for _, item := range []RuleSummary{
		{List: "ads", File: "lists/ads-domains.txt", Editable: false, Enabled: &adsEnabled},
		{List: "ru", File: "lists/ru-domains.txt", Editable: false},
		{List: "geoip_ru", File: "lists/geoip-ru.txt", Editable: false},
		{List: "threat_domains", File: "lists/threat-domains.txt", Editable: false, Enabled: &tdEnabled},
		{List: "threat_ips", File: "lists/threat-ips.txt", Editable: false, Enabled: &tiEnabled},
	} {
		count, err := store.CountRulesFile(filepath.Join(s.Dir, item.File))
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				continue
			}
			return RoutesView{}, fmt.Errorf("%s: %w", item.File, err)
		}
		item.Count = count
		view.Rules = append(view.Rules, item)
	}
	return view, nil
}

// ShowForwardZones читает ad-zones.txt и upstream группы ad.
// Отсутствие файлов не ошибка: они появятся после обновления конфигурации комплекта.
func (s *Service) ShowForwardZones(context.Context) (ForwardZonesView, error) {
	note := "Зоны из ad-zones.txt пересылаются на upstream группы ad (conf.d/forward-ad.yaml) до развилки RU/foreign; обратные зоны in-addr.arpa пересылаются после локальных PTR. Изменения применяются после reload."
	view := ForwardZonesView{Zones: []string{}, Upstreams: []store.Upstream{}, File: store.ForwardZonesFile, Note: note}
	zones, err := s.read(store.ForwardZonesFile)
	switch {
	case err == nil:
		view.Zones = store.ListForwardZones(string(zones))
	case errors.Is(err, os.ErrNotExist):
		view.Note = note + " Файл появится после обновления конфигурации комплекта."
	default:
		return ForwardZonesView{}, err
	}
	ad, err := s.read("conf.d/forward-ad.yaml")
	switch {
	case err == nil:
		upstreams, err := store.ReadUpstreams(ad, map[string]string{"forward_ad": "ad"})
		if err != nil {
			return ForwardZonesView{}, err
		}
		view.Upstreams = upstreams
	case errors.Is(err, os.ErrNotExist):
		view.Note = note + " Файл появится после обновления конфигурации комплекта."
	default:
		return ForwardZonesView{}, err
	}
	return view, nil
}

// SetForwardZone добавляет или удаляет суффикс в ad-zones.txt.
func (s *Service) SetForwardZone(ctx context.Context, action, zone string, dryRun, confirm, reload bool) (ChangeResult, error) {
	return s.runMutation(ctx, dryRun, confirm, reload, func() ([]runtime.Change, error) {
		current, err := s.read(store.ForwardZonesFile)
		if err != nil {
			return nil, err
		}
		next, err := store.MutateForwardZone(string(current), action, zone)
		if err != nil {
			return nil, err
		}
		return []runtime.Change{{Rel: store.ForwardZonesFile, Data: []byte(next)}}, nil
	})
}

// SetUpstream меняет один адрес в forward-local.yaml или forward-foreign.yaml.
func (s *Service) SetUpstream(ctx context.Context, group, action, tag, addr, dial string, dryRun, confirm, reload bool, clearDial ...bool) (ChangeResult, error) {
	rel, _, err := store.UpstreamFile(group)
	if err != nil {
		return ChangeResult{}, err
	}
	return s.runMutation(ctx, dryRun, confirm, reload, func() ([]runtime.Change, error) {
		current, err := s.read(rel)
		if err != nil {
			return nil, err
		}
		next, err := store.MutateUpstream(current, group, action, tag, addr, dial, clearDial...)
		if err != nil {
			return nil, err
		}
		return []runtime.Change{{Rel: rel, Data: next}}, nil
	})
}

// ListRules возвращает домены одного редактируемого списка.
func (s *Service) ListRules(_ context.Context, kind string) (RuleView, error) {
	rel, err := store.RulePath(kind)
	if err != nil {
		return RuleView{}, err
	}
	body, err := s.read(rel)
	if err != nil {
		return RuleView{}, err
	}
	return RuleView{List: kind, File: rel, Domains: store.ListRules(string(body))}, nil
}

// SetRule добавляет или удаляет домен в редактируемом списке.
func (s *Service) SetRule(ctx context.Context, kind, action, domain string, dryRun, confirm, reload bool) (ChangeResult, error) {
	rel, err := store.RulePath(kind)
	if err != nil {
		return ChangeResult{}, err
	}
	return s.runMutation(ctx, dryRun, confirm, reload, func() ([]runtime.Change, error) {
		current, err := s.read(rel)
		if err != nil {
			return nil, err
		}
		next, err := store.MutateRule(string(current), action, domain)
		if err != nil {
			return nil, err
		}
		return []runtime.Change{{Rel: rel, Data: []byte(next)}}, nil
	})
}

// Reload проверяет конфигурацию, перезапускает службу и сохраняет подтверждённый снимок.
// При неудаче возвращает последнюю подтверждённую конфигурацию (или снимок) и повторяет reload.
func (s *Service) Reload(ctx context.Context, dryRun, confirm bool) (ChangeResult, error) {
	if dryRun {
		return ChangeResult{
			DryRun:  true,
			Message: "Будет выполнено: mosdns-ctl check на 127.0.0.1:15353, затем mosdns-ctl reload (сборка PTR и перезапуск OpenRC), затем GET http://127.0.0.1:9099/metrics. У mosdns v5.3.4 нет HTTP-метода перезагрузки.",
		}, nil
	}
	if !confirm {
		return ChangeResult{}, fmt.Errorf("reload не выполнен: передайте confirm=true или dry_run=true")
	}
	if err := s.requireReload(); err != nil {
		return ChangeResult{}, err
	}
	ctx, unlock, err := s.lockMaintenance(ctx)
	if err != nil {
		return ChangeResult{}, err
	}
	defer unlock()
	backups, err := runtime.BackupFiles(s.Dir, runtime.Editable())
	if err != nil {
		return ChangeResult{}, err
	}
	if err := s.Check.Check(ctx, s.Dir); err != nil {
		return ChangeResult{}, err
	}
	restoreFrom, snapshotErr := runtime.LastGoodBackups(s.Dir)
	if restoreFrom == nil {
		restoreFrom = backups
	}
	ctx, pending, err := runtime.PublishPending(ctx, s.Dir, s.PendingSnapshot, restoreFrom)
	if err != nil {
		return ChangeResult{}, err
	}
	defer pending.Close()
	pending.AllowStartup()
	if err := s.reloadAndSave(ctx, pending); err != nil {
		if snapshotErr != nil {
			err = fmt.Errorf("%w; не удалось восстановить рабочий снимок: %w", err, snapshotErr)
		}
		_, err = s.rollbackPending(ctx, pending, true, err)
		return ChangeResult{}, err
	}
	_ = runtime.PruneBackups(s.Dir, maxBackupVersionsPerFile)
	return ChangeResult{Applied: true, Reloaded: true, Backups: backups, Message: "конфигурация проверена, служба перезагружена, рабочий снимок сохранён"}, pending.Finish()
}

// Status собирает сведения о файлах и, если настроено, текст mosdns-ctl status.
func (s *Service) Status(ctx context.Context) (StatusView, error) {
	view := StatusView{ConfigDir: s.Dir}
	if listen, err := s.ShowListen(ctx); err == nil {
		view.Listen = &listen
	}
	for _, rel := range append(
		runtime.Editable(),
		"lists/ads-domains.txt",
		"lists/ru-domains.txt",
		"lists/geoip-ru.txt",
		"lists/threat-domains.txt",
		"lists/threat-ips.txt",
	) {
		full := filepath.Join(s.Dir, rel)
		info, err := os.Stat(full)
		if err != nil {
			continue
		}
		lines, err := countLinesFile(full)
		if err != nil {
			return StatusView{}, err
		}
		rulesCount, _ := store.CountRulesFile(full)
		modTime := info.ModTime()
		if stampTime, ok := s.listUpdatedAt(rel); ok {
			modTime = stampTime
		}
		view.Files = append(view.Files, FileInfo{
			Name:     rel,
			Bytes:    info.Size(),
			Lines:    lines,
			Rules:    rulesCount,
			Modified: modTime.UTC().Format(time.RFC3339),
		})
	}
	if s.ServiceStatus != nil {
		text, err := s.ServiceStatus(ctx)
		if err != nil {
			view.ServiceError = err.Error()
		} else {
			view.Service = strings.TrimSpace(text)
		}
	}
	return view, nil
}

// Health читает /metrics. Это единственная проверка живости, которую отдаёт API v5.3.4.
func (s *Service) Health(ctx context.Context) (HealthView, error) {
	view := HealthView{API: "http://127.0.0.1:9099/metrics"}
	if s.API != nil && s.API.BaseURL != "" {
		view.API = strings.TrimRight(s.API.BaseURL, "/") + "/metrics"
	}
	summary, err := s.Metrics(ctx)
	if err != nil {
		view.OK = false
		view.Detail = err.Error()
		return view, nil
	}
	view.OK = true
	view.Detail = "GET /metrics ответил"
	view.Summary = &summary
	return view, nil
}

// Metrics скачивает и сжимает Prometheus-текст.
func (s *Service) Metrics(ctx context.Context) (metrics.Summary, error) {
	if s.API == nil {
		return metrics.Summary{}, fmt.Errorf("адрес API mosdns не задан")
	}
	samples, err := s.API.Metrics(ctx)
	if err != nil {
		return metrics.Summary{}, err
	}
	return metrics.Summarize(samples), nil
}

func (s *Service) runMutation(ctx context.Context, dryRun, confirm, reload bool, build func() ([]runtime.Change, error)) (ChangeResult, error) {
	if dryRun {
		changes, err := build()
		if err != nil {
			return ChangeResult{}, err
		}
		return ChangeResult{
			DryRun:  true,
			Files:   relsOf(changes),
			Preview: previewOf(changes),
			Message: "план без записи на диск",
		}, nil
	}
	if !confirm {
		return ChangeResult{}, fmt.Errorf("изменение не применено: передайте confirm=true или dry_run=true")
	}
	if reload {
		if err := s.requireReload(); err != nil {
			return ChangeResult{}, err
		}
	}
	if s.Check == nil {
		return ChangeResult{}, fmt.Errorf("проверка конфигурации не настроена")
	}
	ctx, unlock, err := s.lockMaintenance(ctx)
	if err != nil {
		return ChangeResult{}, err
	}
	defer unlock()
	changes, err := build()
	if err != nil {
		return ChangeResult{}, err
	}
	return s.commitLocked(ctx, reload, changes)
}

func (s *Service) lockMaintenance(ctx context.Context) (context.Context, func(), error) {
	ctx, unlock, err := runtime.Lock(ctx, s.Dir, s.MaintenanceLock)
	if err != nil || s.PendingSnapshot == "" {
		return ctx, unlock, err
	}
	_, err = os.Lstat(s.PendingSnapshot)
	if errors.Is(err, os.ErrNotExist) {
		command, ok := s.Check.(interface{ CheckRecovery(context.Context) error })
		if !ok {
			unlock()
			return ctx, nil, fmt.Errorf("проверка протокола восстановления mosdns-ctl не настроена")
		}
		if err := command.CheckRecovery(ctx); err != nil {
			unlock()
			return ctx, nil, err
		}
		return ctx, unlock, nil
	}
	unlock()
	if err != nil {
		return ctx, nil, fmt.Errorf("не удалось проверить состояние обновления комплекта: %w", err)
	}
	if _, err := os.Lstat(filepath.Join(s.PendingSnapshot, ".switch")); err == nil {
		return ctx, nil, fmt.Errorf("прервано изменение конфигурации; запустите mosdns-ctl recover для восстановления")
	}
	return ctx, nil, fmt.Errorf("прервано обновление комплекта; запустите mosdns-ctl recover или mosdns-upgrade для восстановления")
}

func (s *Service) commitLocked(ctx context.Context, reload bool, changes []runtime.Change) (ChangeResult, error) {
	result := ChangeResult{Files: relsOf(changes), Preview: previewOf(changes)}
	prepared, err := runtime.PrepareChanges(ctx, s.Dir, changes)
	if err != nil {
		return ChangeResult{}, err
	}
	backups := maps.Clone(prepared.Backups)
	var reloadRels []string
	if reload {
		for _, genRel := range []string{generatedPTR, generatedLocalNames} {
			if !slices.Contains(result.Files, genRel) {
				reloadRels = append(reloadRels, genRel)
			}
		}
	}
	if len(reloadRels) > 0 {
		// mosdns-ctl reload пересоздаёт PTR и local-names даже при правке другого файла.
		reloadBackups, err := runtime.BackupFiles(s.Dir, reloadRels)
		if err != nil {
			return ChangeResult{}, err
		}
		maps.Copy(backups, reloadBackups)
	}
	ctx, pending, err := runtime.PublishPending(ctx, s.Dir, s.PendingSnapshot, backups)
	if err != nil {
		return ChangeResult{}, err
	}
	defer pending.Close()
	if applied, err := prepared.Apply(ctx, s.Check); err != nil {
		if len(applied) != 0 {
			_, err = s.rollbackPending(ctx, pending, false, err)
		} else {
			err = errors.Join(err, pending.Finish())
		}
		return ChangeResult{}, err
	}
	result.Applied = true
	result.Backups = backups
	if !reload {
		if err := pending.Finish(); err != nil {
			restored, rollbackErr := s.rollbackPending(ctx, pending, false, err)
			result.Applied = !restored
			return result, rollbackErr
		}
		_ = runtime.PruneBackups(s.Dir, maxBackupVersionsPerFile)
		result.Message = "файлы записаны, mosdns-ctl check прошёл; служба не перезагружалась"
		return result, nil
	}
	pending.AllowStartup()
	if err := s.reloadAndSave(ctx, pending); err != nil {
		restored, rollbackErr := s.rollbackPending(ctx, pending, true, err)
		result.Applied = !restored
		return result, rollbackErr
	}
	result.Reloaded = true
	_ = runtime.PruneBackups(s.Dir, maxBackupVersionsPerFile)
	result.Message = "файлы записаны, служба перезагружена, рабочий снимок сохранён"
	return result, pending.Finish()
}

func (s *Service) rollbackPending(ctx context.Context, pending *runtime.Pending, reload bool, cause error) (bool, error) {
	if err := pending.Restore(ctx); err != nil {
		return false, fmt.Errorf("%w; откат не удался: %w", cause, err)
	}
	if reload {
		pending.AllowStartup()
		baseCtx := context.WithoutCancel(ctx)
		reloadCtx, reloadCancel := context.WithTimeout(baseCtx, 60*time.Second)
		err := s.Reloader.Reload(reloadCtx)
		reloadCancel()
		if err != nil {
			return true, fmt.Errorf("%w; файлы возвращены, повторный reload не подтвердил службу: %w", cause, err)
		}
		readyCtx, readyCancel := context.WithTimeout(baseCtx, 30*time.Second)
		err = s.API.Ready(readyCtx)
		readyCancel()
		if err != nil {
			return true, fmt.Errorf("%w; файлы возвращены, повторный reload не подтвердил службу: %w", cause, err)
		}
		return true, errors.Join(fmt.Errorf("%w; файлы возвращены из копии и служба перезагружена с прежней конфигурацией", cause), pending.Finish())
	}
	return true, errors.Join(fmt.Errorf("%w; файлы возвращены из копии", cause), pending.Finish())
}

func countLinesFile(path string) (int, error) {
	f, err := os.Open(path)
	if err != nil {
		return 0, err
	}
	defer f.Close()
	buf := make([]byte, 32*1024)
	lines := 0
	var lastByte byte
	hasData := false
	for {
		n, err := f.Read(buf)
		if n > 0 {
			hasData = true
			chunk := buf[:n]
			lines += bytes.Count(chunk, []byte{'\n'})
			lastByte = chunk[n-1]
		}
		if err != nil {
			if errors.Is(err, io.EOF) {
				break
			}
			return 0, err
		}
	}
	if hasData && lastByte != '\n' {
		lines++
	}
	return lines, nil
}

func (s *Service) requireReload() error {
	if s.Reloader == nil {
		return fmt.Errorf("перезагрузка не настроена: нет mosdns-ctl")
	}
	if s.Check == nil {
		return fmt.Errorf("проверка конфигурации не настроена")
	}
	if s.API == nil {
		return fmt.Errorf("после reload нечем проверить /metrics")
	}
	return nil
}

func (s *Service) reloadVerified(ctx context.Context) error {
	if err := s.Reloader.Reload(ctx); err != nil {
		return err
	}
	if err := s.API.Ready(ctx); err != nil {
		return err
	}
	return nil
}

func (s *Service) reloadAndSave(ctx context.Context, pending *runtime.Pending) error {
	if err := s.reloadVerified(ctx); err != nil {
		return err
	}
	if err := pending.SaveLastGood(ctx); err != nil {
		return fmt.Errorf("не удалось сохранить подтверждённый снимок: %w", err)
	}
	return nil
}

func (s *Service) read(rel string) ([]byte, error) {
	if s.Dir == "" {
		return nil, fmt.Errorf("каталог конфигурации не задан")
	}
	data, err := os.ReadFile(filepath.Join(s.Dir, rel))
	if err != nil {
		return nil, fmt.Errorf("%s: %w", rel, err)
	}
	return data, nil
}

func relsOf(changes []runtime.Change) []string {
	out := make([]string, 0, len(changes))
	for _, change := range changes {
		out = append(out, change.Rel)
	}
	return out
}

func previewOf(changes []runtime.Change) map[string]string {
	out := make(map[string]string, len(changes))
	for _, change := range changes {
		if change.Delete {
			out[change.Rel] = "(будет удалён)"
			continue
		}
		out[change.Rel] = string(change.Data)
	}
	return out
}

// FlushCache сбрасывает кеш DNS через loopback API mosdns без перезапуска службы.
func (s *Service) FlushCache(ctx context.Context, confirm bool) (ChangeResult, error) {
	if !confirm {
		return ChangeResult{}, fmt.Errorf("сброс кеша не выполнен: передайте confirm=true")
	}
	if s.API == nil {
		return ChangeResult{}, fmt.Errorf("адрес API mosdns не задан")
	}
	if err := s.API.FlushCache(ctx); err != nil {
		return ChangeResult{}, err
	}
	return ChangeResult{
		Applied: true,
		Message: "DNS-кеш сброшен (cache_main и cache_servfail)",
	}, nil
}

// Recover запускает `mosdns-ctl recover` для завершения прерванного отката.
func (s *Service) Recover(ctx context.Context, confirm bool) (ChangeResult, error) {
	if !confirm {
		return ChangeResult{}, fmt.Errorf("восстановление не выполнено: передайте confirm=true")
	}
	recoverFn := s.Recoverer
	if recoverFn == nil {
		if r, ok := s.Reloader.(interface {
			Recover(context.Context) (string, error)
		}); ok {
			recoverFn = r.Recover
		}
	}
	if recoverFn == nil {
		return ChangeResult{}, fmt.Errorf("команда recover недоступна")
	}
	if s.Dir != "" {
		unlock, err := runtime.AcquireInProcessLock(ctx, s.Dir)
		if err != nil {
			return ChangeResult{}, err
		}
		defer unlock()
	}
	out, err := recoverFn(ctx)
	if err != nil {
		return ChangeResult{}, err
	}
	msg := strings.TrimSpace(out)
	if msg == "" {
		msg = "восстановление завершено (mosdns-ctl recover)"
	}
	return ChangeResult{Applied: true, Reloaded: true, Message: msg}, nil
}

// UpdateLists запускает обновление списков (ru-domains, ads-domains, geoip-ru, TI-фиды).
// Обновлятор сам берёт MAINTENANCE_LOCK; MCP удерживает внутрипроцессную блокировку каталога.
func (s *Service) UpdateLists(ctx context.Context, force, noRestart, confirm bool) (ChangeResult, error) {
	if !confirm {
		return ChangeResult{}, fmt.Errorf("обновление списков не выполнено: передайте confirm=true")
	}
	if s.ListsUpdater == nil {
		return ChangeResult{}, fmt.Errorf("обновление списков не настроено")
	}
	if s.Dir != "" {
		unlock, err := runtime.AcquireInProcessLock(ctx, s.Dir)
		if err != nil {
			return ChangeResult{}, err
		}
		defer unlock()
	}
	if s.PendingSnapshot != "" {
		if _, err := os.Lstat(s.PendingSnapshot); err == nil {
			return ChangeResult{}, fmt.Errorf("обнаружен прерванный откат (%s); сначала выполните mosdns_recover", s.PendingSnapshot)
		} else if !errors.Is(err, os.ErrNotExist) {
			return ChangeResult{}, fmt.Errorf("проверка %s: %w", s.PendingSnapshot, err)
		}
	}
	out, err := s.ListsUpdater(ctx, force, noRestart)
	if err != nil {
		return ChangeResult{}, err
	}
	msg := strings.TrimSpace(out)
	if msg == "" {
		msg = "списки обновлены"
	}
	return ChangeResult{Applied: true, Reloaded: !noRestart, Message: msg}, nil
}

// Rollback откатывает конфигурацию к подтверждённому снимку last-good.v1 (или previous).
func (s *Service) Rollback(ctx context.Context, previous, dryRun, confirm, reload bool) (ChangeResult, error) {
	return s.runMutation(ctx, dryRun, confirm, reload, func() ([]runtime.Change, error) {
		backups, err := runtime.LastGoodBackupsAt(s.Dir, previous)
		if err != nil {
			return nil, err
		}
		if backups == nil {
			if previous {
				return nil, fmt.Errorf("предыдущий снимок last-good.v1.previous не найден")
			}
			return nil, fmt.Errorf("подтверждённый снимок last-good.v1 не найден")
		}
		var changes []runtime.Change
		for _, rel := range runtime.Editable() {
			backupPath := backups[rel]
			curPath := filepath.Join(s.Dir, filepath.FromSlash(rel))
			if backupPath == "" {
				if _, statErr := os.Lstat(curPath); statErr == nil {
					changes = append(changes, runtime.Change{Rel: rel, Delete: true})
				} else if !errors.Is(statErr, os.ErrNotExist) {
					return nil, fmt.Errorf("проверка %s: %w", rel, statErr)
				}
				continue
			}
			snapData, err := os.ReadFile(backupPath)
			if err != nil {
				return nil, fmt.Errorf("чтение снимка %s: %w", rel, err)
			}
			curData, curErr := os.ReadFile(curPath)
			if curErr == nil && bytes.Equal(curData, snapData) {
				continue
			}
			changes = append(changes, runtime.Change{Rel: rel, Data: snapData})
		}
		if len(changes) == 0 {
			return nil, fmt.Errorf("текущая конфигурация уже совпадает со снимком")
		}
		return changes, nil
	})
}

// BatchHostItem — одно изменение хоста в пакетной операции.
type BatchHostItem struct {
	Action string `json:"action"`
	Name   string `json:"name"`
	IP     string `json:"ip,omitempty"`
}

// BatchRuleItem — одно изменение правила домена в пакетной операции.
type BatchRuleItem struct {
	List   string `json:"list"`
	Action string `json:"action"`
	Domain string `json:"domain"`
}

// BatchPTRNetItem — одно изменение сети PTR в пакетной операции.
type BatchPTRNetItem struct {
	Action string `json:"action"`
	CIDR   string `json:"cidr"`
}

// BatchForwardZoneItem — одно изменение зоны пересылки AD в пакетной операции.
type BatchForwardZoneItem struct {
	Action string `json:"action"`
	Zone   string `json:"zone"`
}

// BatchSpec — пакет правки хостов, правил, PTR-сетей и AD-зон в одной транзакции.
type BatchSpec struct {
	Hosts        []BatchHostItem        `json:"hosts,omitempty"`
	Rules        []BatchRuleItem        `json:"rules,omitempty"`
	PTRNets      []BatchPTRNetItem      `json:"ptr_nets,omitempty"`
	ForwardZones []BatchForwardZoneItem `json:"forward_zones,omitempty"`
}

// ApplyBatch применяет несколько изменений за один check и при reload=true за один reload.
func (s *Service) ApplyBatch(ctx context.Context, spec BatchSpec, dryRun, confirm, reload bool) (ChangeResult, error) {
	if len(spec.Hosts) == 0 && len(spec.Rules) == 0 && len(spec.PTRNets) == 0 && len(spec.ForwardZones) == 0 {
		return ChangeResult{}, fmt.Errorf("пакет пуст: укажите хотя бы одно изменение")
	}
	return s.runMutation(ctx, dryRun, confirm, reload, func() ([]runtime.Change, error) {
		var changes []runtime.Change

		if len(spec.Hosts) > 0 {
			hostsBytes, err := s.read("hosts-home.txt")
			if err != nil {
				return nil, err
			}
			zonesBytes, err := s.read("local-zones.txt")
			if err != nil {
				return nil, err
			}
			zones := store.ParseZones(string(zonesBytes))
			cur := string(hostsBytes)
			for _, item := range spec.Hosts {
				disabled := false
				if item.Action != "delete" {
					checked, err := validate.HostName(item.Name)
					if err != nil {
						return nil, err
					}
					zone, ok := store.ZoneFor(checked, zones)
					if !ok {
						return nil, fmt.Errorf("имя %s не входит в зоны из local-zones.txt", checked)
					}
					disabled = !zone.Active
				}
				cur, err = store.MutateHosts(cur, item.Action, item.Name, item.IP, disabled)
				if err != nil {
					return nil, err
				}
			}
			changes = append(changes, runtime.Change{Rel: "hosts-home.txt", Data: []byte(cur)})
			changes, err = s.appendHostDerived(changes, nil, cur)
			if err != nil {
				return nil, err
			}
		}

		if len(spec.Rules) > 0 {
			ruleBuffers := map[string]string{}
			var ruleOrder []string
			for _, item := range spec.Rules {
				rel, err := store.RulePath(item.List)
				if err != nil {
					return nil, err
				}
				buf, seen := ruleBuffers[rel]
				if !seen {
					raw, err := s.read(rel)
					if err != nil {
						return nil, err
					}
					buf = string(raw)
					ruleOrder = append(ruleOrder, rel)
				}
				buf, err = store.MutateRule(buf, item.Action, item.Domain)
				if err != nil {
					return nil, err
				}
				ruleBuffers[rel] = buf
			}
			for _, rel := range ruleOrder {
				changes = append(changes, runtime.Change{Rel: rel, Data: []byte(ruleBuffers[rel])})
			}
		}

		if len(spec.PTRNets) > 0 {
			raw, err := s.read("ptr-nets.txt")
			if err != nil {
				return nil, err
			}
			cur := string(raw)
			for _, item := range spec.PTRNets {
				cur, err = store.MutatePTRNet(cur, item.Action, item.CIDR)
				if err != nil {
					return nil, err
				}
			}
			changes = append(changes, runtime.Change{Rel: "ptr-nets.txt", Data: []byte(cur)})
		}

		if len(spec.ForwardZones) > 0 {
			raw, err := s.read(store.ForwardZonesFile)
			if err != nil {
				return nil, err
			}
			cur := string(raw)
			for _, item := range spec.ForwardZones {
				cur, err = store.MutateForwardZone(cur, item.Action, item.Zone)
				if err != nil {
					return nil, err
				}
			}
			changes = append(changes, runtime.Change{Rel: store.ForwardZonesFile, Data: []byte(cur)})
		}

		return changes, nil
	})
}

func (s *Service) aaaaPolicyChange(block bool) (runtime.Change, error) {
	name := "conf.d/aaaa-policy.pass.yaml"
	if block {
		name = "conf.d/aaaa-policy.block.yaml"
	}
	data, err := s.read(name)
	if err != nil {
		return runtime.Change{}, err
	}
	blocked, err := store.ReadAAAAPolicy(data)
	if err != nil {
		return runtime.Change{}, fmt.Errorf("%s: %w", name, err)
	}
	if blocked != block {
		return runtime.Change{}, fmt.Errorf("шаблон %s задаёт противоположную политику AAAA", name)
	}
	return runtime.Change{Rel: "conf.d/aaaa-policy.yaml", Data: data}, nil
}

// SetPolicy переключает политику AAAA (block|pass) и/или зону .lan (on|off).
func (s *Service) SetPolicy(ctx context.Context, aaaa, lan string, dryRun, confirm, reload bool) (ChangeResult, error) {
	if aaaa == "" && lan == "" {
		return ChangeResult{}, fmt.Errorf("укажите aaaa (block/pass) и/или lan (on/off)")
	}
	if aaaa != "" {
		if err := validate.OneOf("aaaa", aaaa, "block", "pass"); err != nil {
			return ChangeResult{}, err
		}
	}
	if lan != "" {
		if err := validate.OneOf("lan", lan, "on", "off"); err != nil {
			return ChangeResult{}, err
		}
	}
	return s.runMutation(ctx, dryRun, confirm, reload, func() ([]runtime.Change, error) {
		var changes []runtime.Change
		if aaaa != "" {
			policy, err := s.aaaaPolicyChange(aaaa == "block")
			if err != nil {
				return nil, err
			}
			changes = append(changes, policy)
		}
		if lan != "" {
			enable := lan == "on"
			zonesRaw, err := s.read("local-zones.txt")
			if err != nil {
				return nil, err
			}
			hostsRaw, err := s.read("hosts-home.txt")
			if err != nil {
				return nil, err
			}
			nextZones := store.SwitchLANMarkers(string(zonesRaw), enable)
			nextHosts := store.SwitchLANMarkers(string(hostsRaw), enable)
			changes = append(changes,
				runtime.Change{Rel: "local-zones.txt", Data: []byte(nextZones)},
				runtime.Change{Rel: "hosts-home.txt", Data: []byte(nextHosts)},
			)
			return s.appendHostDerived(changes, &enable, nextHosts)
		}
		return changes, nil
	})
}

func (s *Service) listUpdatedAt(rel string) (time.Time, bool) {
	var stamp string
	switch rel {
	case "lists/ru-domains.txt", "lists/ads-domains.txt", "lists/geoip-ru.txt":
		stamp = filepath.Join(s.Dir, "lists", ".last-update")
	case "lists/threat-domains.txt":
		stamp = filepath.Join(s.Dir, "lists", ".last-update.threat-domains")
	case "lists/threat-ips.txt":
		stamp = filepath.Join(s.Dir, "lists", ".last-update.threat-ips")
	default:
		return time.Time{}, false
	}
	info, err := os.Stat(stamp)
	if err != nil || info.IsDir() {
		return time.Time{}, false
	}
	return info.ModTime(), true
}

func (s *Service) threatFeedFlags() (bool, bool) {
	if raw, err := s.read("lists/.threat-enabled"); err == nil {
		fields := strings.Fields(string(raw))
		if len(fields) == 2 && (fields[0] == "0" || fields[0] == "1") && (fields[1] == "0" || fields[1] == "1") {
			return fields[0] == "1", fields[1] == "1"
		}
	}
	conf, err := s.read("update-lists.conf")
	if err != nil {
		return false, false
	}
	return confVarEnabled(string(conf), "THREAT_DOMAIN_URLS"), confVarEnabled(string(conf), "THREAT_IP_URLS")
}

func confVarEnabled(text, key string) bool {
	found := false
	for _, raw := range strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n") {
		line := strings.TrimSpace(raw)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if strings.HasPrefix(line, "export ") || strings.HasPrefix(line, "export\t") {
			line = strings.TrimSpace(strings.TrimPrefix(line, "export"))
		}
		eq := strings.IndexByte(line, '=')
		if eq < 1 || strings.TrimSpace(line[:eq]) != key {
			continue
		}
		val := strings.TrimSpace(line[eq+1:])
		if len(val) >= 2 && val[0] == val[len(val)-1] && (val[0] == '"' || val[0] == '\'') {
			val = val[1 : len(val)-1]
		} else if idx := strings.IndexByte(val, '#'); idx >= 0 {
			val = strings.TrimSpace(val[:idx])
		}
		found = strings.TrimSpace(val) != ""
	}
	return found
}
