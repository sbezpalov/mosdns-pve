package tools

import (
	"context"
	"fmt"

	"github.com/google/jsonschema-go/jsonschema"
	"github.com/modelcontextprotocol/go-sdk/mcp"
	"github.com/sbezpalov/mosdns-pve/mcp/internal/metrics"
	"github.com/sbezpalov/mosdns-pve/mcp/internal/store"
)

var Version = "0.2.0"

// NewServer регистрирует инструменты. Проверка JSON Schema выполняется SDK до обработчика.
func NewServer(service *Service) *mcp.Server {
	server := mcp.NewServer(&mcp.Implementation{Name: "mosdns-mcp", Version: Version}, &mcp.ServerOptions{
		Instructions: "Сервер правит файлы mosdns на этой машине и читает API 127.0.0.1:9099. " +
			"API mosdns без авторизации и не меняет конфигурацию. " +
			"Инструменты записи требуют confirm=true; dry_run=true показывает план и ничего не пишет. " +
			"При записи файлы пишутся атомарно и проверяются через mosdns-ctl check с откатом из копии при ошибке.",
	})
	add(server, mcp.Tool{Name: "mosdns_status", Title: "Состояние mosdns", Description: "Версия и состояние службы, если доступен mosdns-ctl, плюс размеры файлов конфигурации и адрес прослушивания.", Annotations: readOnly()}, service.status)
	add(server, mcp.Tool{Name: "mosdns_health", Title: "Проверка живости", Description: "Проверяет, что GET /metrics на loopback API mosdns отвечает. Отдельного health-метода в v5.3.4 нет.", Annotations: readOnly()}, service.health)
	add(server, mcp.Tool{Name: "mosdns_metrics", Title: "Сводка метрик", Description: "Читает Prometheus GET /metrics и сжимает запросы, попадания в кеш, ошибки и задержку upstream.", Annotations: readOnly()}, service.metrics)
	add(server, mcp.Tool{Name: "mosdns_show_hosts", Title: "Локальная зона и PTR", Description: "Показывает записи hosts-home.txt, зоны, сети PTR и текст PTR, который соберётся из этих записей.", Annotations: readOnly()}, service.showHosts)
	add(server, mcp.Tool{Name: "mosdns_set_host", Title: "Изменить имя локальной зоны", Description: "Добавляет, заменяет или удаляет соответствие имя→IPv4 в hosts-home.txt и пересобирает PTR. Имя должно входить в local-zones.txt.", Annotations: destructive()}, service.setHost, "action", []any{"add", "update", "delete"})
	add(server, mcp.Tool{Name: "mosdns_set_ptr_net", Title: "Изменить сеть PTR", Description: "Добавляет или удаляет IPv4 CIDR в ptr-nets.txt: это сети, на обратные запросы которых mosdns отвечает сам.", Annotations: destructive()}, service.setPTRNet, "action", []any{"add", "delete"})
	add(server, mcp.Tool{Name: "mosdns_show_listen", Title: "Адреса прослушивания", Description: "Показывает listen DNS (UDP и TCP) и api.http. Адрес API только для чтения и должен оставаться на loopback.", Annotations: readOnly()}, service.showListen)
	add(server, mcp.Tool{Name: "mosdns_set_listen", Title: "Изменить адрес DNS", Description: "Меняет listen udp_server и tcp_server в config.yaml. api.http не меняется и не может быть вынесен с loopback.", Annotations: destructive()}, service.setListen)
	add(server, mcp.Tool{Name: "mosdns_show_routes", Title: "Маршруты и списки", Description: "Показывает локальные резолверы, DoH/DoT и размеры списков. Файлы lists/ не редактируются: их заменяет обновлятор.", Annotations: readOnly()}, service.showRoutes)
	add(server, mcp.Tool{Name: "mosdns_show_forward_zones", Title: "Зоны условной пересылки", Description: "Показывает суффиксы ad-zones.txt и upstream группы ad, на которые пересылаются эти зоны (например, домен Active Directory).", Annotations: readOnly()}, service.showForwardZones)
	add(server, mcp.Tool{Name: "mosdns_set_forward_zone", Title: "Изменить зону пересылки", Description: "Добавляет или удаляет суффикс в ad-zones.txt: прямые зоны (corp.example) и обратные (50.16.172.in-addr.arpa). Upstream группы ad правится mosdns_set_upstream.", Annotations: destructive()}, service.setForwardZone, "action", []any{"add", "delete"})
	add(server, mcp.Tool{Name: "mosdns_set_upstream", Title: "Изменить upstream", Description: "Добавляет, заменяет или удаляет адрес в группе local (резолверы РФ), doh, dot, ad (условная пересылка зон) или router (частные PTR).", Annotations: destructive()}, service.setUpstream, "group", []any{"local", "doh", "dot", "ad", "router"}, "action", []any{"add", "update", "delete"})
	add(server, mcp.Tool{Name: "mosdns_list_rules", Title: "Список доменов", Description: "Возвращает домены одного редактируемого списка: allow, extra_allow, force_block, extra_block или extra_ru.", Annotations: readOnly()}, service.listRules, "list", []any{"allow", "extra_allow", "force_block", "extra_block", "extra_ru"})
	add(server, mcp.Tool{Name: "mosdns_set_rule", Title: "Изменить домен в списке", Description: "Добавляет или удаляет домен в allow, extra_allow, force_block, extra_block или extra_ru. Списки lists/ этот инструмент не трогает.", Annotations: destructive()}, service.setRule, "list", []any{"allow", "extra_allow", "force_block", "extra_block", "extra_ru"}, "action", []any{"add", "remove"})
	add(server, mcp.Tool{Name: "mosdns_explain", Title: "Диагностика маршрута домена/IP", Description: "Офлайн-трассировка запроса через цепочку main (локальная зона, PTR, AD, белый и чёрные списки, RU/foreign) без включения querylog и чтения истории клиентов.", Annotations: readOnly()}, service.explain)
	add(server, mcp.Tool{Name: "mosdns_flush_cache", Title: "Сбросить кеш DNS", Description: "Сбрасывает cache_main и cache_servfail через loopback API 127.0.0.1:9099 без перезапуска службы.", Annotations: destructive()}, service.flushCache)
	add(server, mcp.Tool{Name: "mosdns_rollback", Title: "Откат к рабочему снимку", Description: "Сверяет или восстанавливает конфигурацию из снимка last-good.v1 (или previous) через check и опциональный reload.", Annotations: destructive()}, service.rollback)
	add(server, mcp.Tool{Name: "mosdns_recover", Title: "Завершить прерванный откат", Description: "Запускает mosdns-ctl recover для восстановления конфигурации после прерванной транзакции.", Annotations: destructive()}, service.recover)
	add(server, mcp.Tool{Name: "mosdns_update_lists", Title: "Обновить списки DNS", Description: "Запускает mosdns-update-lists с пробным запуском и откатом (ru-domains, ads-domains, geoip-ru и настроенные TI-фиды).", Annotations: destructive()}, service.updateLists)
	add(server, mcp.Tool{Name: "mosdns_apply_batch", Title: "Пакетное изменение конфигурации", Description: "Атомарно применяет пакет правок hosts, rules, ptr_nets и forward_zones за один check и один reload.", Annotations: destructive()}, service.applyBatch)
	add(server, mcp.Tool{Name: "mosdns_set_policy", Title: "Политика AAAA и зоны .lan", Description: "Переключает политику AAAA (block/pass) и/или зону .lan (on/off) с проверкой и пересборкой PTR.", Annotations: destructive()}, service.setPolicy, "aaaa", []any{"", "block", "pass"}, "lan", []any{"", "on", "off"})
	add(server, mcp.Tool{Name: "mosdns_export_profile", Title: "Экспорт профиля HA", Description: "Выгружает общий переносимый профиль правил, хостов и маршрутов (без dns.home.arpa и listen/api.http) с SHA-256 отпечатком для сверки и синхронизации пары узлов.", Annotations: readOnly()}, service.exportProfile)
	add(server, mcp.Tool{Name: "mosdns_import_profile", Title: "Импорт профиля HA", Description: "Применяет экспортированный профиль на узел, сохраняя его собственные dns.home.arpa, dns.lan и listen/api.http, за одну атомарную транзакцию.", Annotations: destructive()}, service.importProfile)
	add(server, mcp.Tool{Name: "mosdns_reload", Title: "Перезагрузить mosdns", Description: "Запускает mosdns-ctl check, затем mosdns-ctl reload (OpenRC restart) и проверяет GET /metrics. При ошибке возвращает файлы из копии и повторяет reload.", Annotations: destructive()}, service.reload)
	return server
}

func (s *Service) status(ctx context.Context, _ *mcp.CallToolRequest, _ struct{}) (*mcp.CallToolResult, StatusView, error) {
	out, err := s.Status(ctx)
	return nil, out, err
}

func (s *Service) health(ctx context.Context, _ *mcp.CallToolRequest, _ struct{}) (*mcp.CallToolResult, HealthView, error) {
	out, err := s.Health(ctx)
	return nil, out, err
}

func (s *Service) metrics(ctx context.Context, _ *mcp.CallToolRequest, _ struct{}) (*mcp.CallToolResult, metricsSummary, error) {
	out, err := s.Metrics(ctx)
	return nil, metricsSummary{Summary: out}, err
}

func (s *Service) showHosts(ctx context.Context, _ *mcp.CallToolRequest, _ struct{}) (*mcp.CallToolResult, HostView, error) {
	out, err := s.ShowHosts(ctx)
	return nil, out, err
}

type setHostIn struct {
	Action  string `json:"action" jsonschema:"add, update или delete"`
	Name    string `json:"name" jsonschema:"полное имя, например wb.home.arpa"`
	IP      string `json:"ip,omitempty" jsonschema:"IPv4 или IPv6; обязателен для add и update"`
	DryRun  bool   `json:"dry_run,omitempty" jsonschema:"показать план и не записывать файлы"`
	Confirm bool   `json:"confirm,omitempty" jsonschema:"явное подтверждение записи"`
	Reload  bool   `json:"reload,omitempty" jsonschema:"после успешной проверки перезагрузить службу"`
}

func (s *Service) setHost(ctx context.Context, _ *mcp.CallToolRequest, in setHostIn) (*mcp.CallToolResult, ChangeResult, error) {
	out, err := s.SetHost(ctx, in.Action, in.Name, in.IP, in.DryRun, in.Confirm, in.Reload)
	return nil, out, err
}

type setPTRNetIn struct {
	Action  string `json:"action" jsonschema:"add или delete"`
	CIDR    string `json:"cidr" jsonschema:"сеть IPv4, например 10.10.10.0/24"`
	DryRun  bool   `json:"dry_run,omitempty" jsonschema:"показать план и не записывать файлы"`
	Confirm bool   `json:"confirm,omitempty" jsonschema:"явное подтверждение записи"`
	Reload  bool   `json:"reload,omitempty" jsonschema:"после успешной проверки перезагрузить службу"`
}

func (s *Service) setPTRNet(ctx context.Context, _ *mcp.CallToolRequest, in setPTRNetIn) (*mcp.CallToolResult, ChangeResult, error) {
	out, err := s.SetPTRNet(ctx, in.Action, in.CIDR, in.DryRun, in.Confirm, in.Reload)
	return nil, out, err
}

func (s *Service) showListen(ctx context.Context, _ *mcp.CallToolRequest, _ struct{}) (*mcp.CallToolResult, store.ListenAddresses, error) {
	out, err := s.ShowListen(ctx)
	return nil, out, err
}

type setListenIn struct {
	Listen  string `json:"listen" jsonschema:"адрес DNS host:port, например 10.10.10.53:53"`
	DryRun  bool   `json:"dry_run,omitempty" jsonschema:"показать план и не записывать файлы"`
	Confirm bool   `json:"confirm,omitempty" jsonschema:"явное подтверждение записи"`
	Reload  bool   `json:"reload,omitempty" jsonschema:"после успешной проверки перезагрузить службу"`
}

func (s *Service) setListen(ctx context.Context, _ *mcp.CallToolRequest, in setListenIn) (*mcp.CallToolResult, ChangeResult, error) {
	out, err := s.SetListen(ctx, in.Listen, in.DryRun, in.Confirm, in.Reload)
	return nil, out, err
}

func (s *Service) showRoutes(ctx context.Context, _ *mcp.CallToolRequest, _ struct{}) (*mcp.CallToolResult, RoutesView, error) {
	out, err := s.ShowRoutes(ctx)
	return nil, out, err
}

func (s *Service) showForwardZones(ctx context.Context, _ *mcp.CallToolRequest, _ struct{}) (*mcp.CallToolResult, ForwardZonesView, error) {
	out, err := s.ShowForwardZones(ctx)
	return nil, out, err
}

type setForwardZoneIn struct {
	Action  string `json:"action" jsonschema:"add или delete"`
	Zone    string `json:"zone" jsonschema:"суффикс зоны, например corp.example или 50.16.172.in-addr.arpa"`
	DryRun  bool   `json:"dry_run,omitempty" jsonschema:"показать план и не записывать файлы"`
	Confirm bool   `json:"confirm,omitempty" jsonschema:"явное подтверждение записи"`
	Reload  bool   `json:"reload,omitempty" jsonschema:"после успешной проверки перезагрузить службу"`
}

func (s *Service) setForwardZone(ctx context.Context, _ *mcp.CallToolRequest, in setForwardZoneIn) (*mcp.CallToolResult, ChangeResult, error) {
	out, err := s.SetForwardZone(ctx, in.Action, in.Zone, in.DryRun, in.Confirm, in.Reload)
	return nil, out, err
}

type setUpstreamIn struct {
	Group         string `json:"group" jsonschema:"local, doh, dot, ad или router"`
	Action        string `json:"action" jsonschema:"add, update или delete"`
	Tag           string `json:"tag" jsonschema:"тег upstream"`
	Addr          string `json:"addr,omitempty" jsonschema:"адрес; обязателен для add и update"`
	DialAddr      string `json:"dial_addr,omitempty" jsonschema:"необязательный IP соединения"`
	ClearDialAddr bool   `json:"clear_dial_addr,omitempty" jsonschema:"удалить dial_addr при update"`
	DryRun        bool   `json:"dry_run,omitempty" jsonschema:"показать план и не записывать файлы"`
	Confirm       bool   `json:"confirm,omitempty" jsonschema:"явное подтверждение записи"`
	Reload        bool   `json:"reload,omitempty" jsonschema:"после успешной проверки перезагрузить службу"`
}

func (s *Service) setUpstream(ctx context.Context, _ *mcp.CallToolRequest, in setUpstreamIn) (*mcp.CallToolResult, ChangeResult, error) {
	out, err := s.SetUpstream(ctx, in.Group, in.Action, in.Tag, in.Addr, in.DialAddr, in.DryRun, in.Confirm, in.Reload, in.ClearDialAddr)
	return nil, out, err
}

type listRulesIn struct {
	List string `json:"list" jsonschema:"allow, force_block, extra_block или extra_ru"`
}

func (s *Service) listRules(ctx context.Context, _ *mcp.CallToolRequest, in listRulesIn) (*mcp.CallToolResult, RuleView, error) {
	out, err := s.ListRules(ctx, in.List)
	return nil, out, err
}

type setRuleIn struct {
	List    string `json:"list" jsonschema:"allow, force_block, extra_block или extra_ru"`
	Action  string `json:"action" jsonschema:"add или remove"`
	Domain  string `json:"domain" jsonschema:"домен или префикс full:/domain:/keyword:"`
	DryRun  bool   `json:"dry_run,omitempty" jsonschema:"показать план и не записывать файлы"`
	Confirm bool   `json:"confirm,omitempty" jsonschema:"явное подтверждение записи"`
	Reload  bool   `json:"reload,omitempty" jsonschema:"после успешной проверки перезагрузить службу"`
}

func (s *Service) setRule(ctx context.Context, _ *mcp.CallToolRequest, in setRuleIn) (*mcp.CallToolResult, ChangeResult, error) {
	out, err := s.SetRule(ctx, in.List, in.Action, in.Domain, in.DryRun, in.Confirm, in.Reload)
	return nil, out, err
}

type reloadIn struct {
	DryRun  bool `json:"dry_run,omitempty" jsonschema:"показать план и не перезагружать службу"`
	Confirm bool `json:"confirm,omitempty" jsonschema:"явное подтверждение перезагрузки"`
}

func (s *Service) reload(ctx context.Context, _ *mcp.CallToolRequest, in reloadIn) (*mcp.CallToolResult, ChangeResult, error) {
	out, err := s.Reload(ctx, in.DryRun, in.Confirm)
	return nil, out, err
}

type explainIn struct {
	Target string `json:"target" jsonschema:"доменное имя или IP-адрес (для PTR)"`
	QType  string `json:"qtype,omitempty" jsonschema:"необязательный тип запроса: A, AAAA, PTR, SRV, TXT, HTTPS"`
	RespIP string `json:"resp_ip,omitempty" jsonschema:"необязательный IP ответа для проверки geoip-ru/bogus-ips/threat-ips"`
}

func (s *Service) explain(ctx context.Context, _ *mcp.CallToolRequest, in explainIn) (*mcp.CallToolResult, ExplainView, error) {
	out, err := s.Explain(ctx, in.Target, in.QType, in.RespIP)
	return nil, out, err
}

type flushCacheIn struct {
	Confirm bool `json:"confirm,omitempty" jsonschema:"явное подтверждение сброса кеша"`
}

func (s *Service) flushCache(ctx context.Context, _ *mcp.CallToolRequest, in flushCacheIn) (*mcp.CallToolResult, ChangeResult, error) {
	out, err := s.FlushCache(ctx, in.Confirm)
	return nil, out, err
}

type rollbackIn struct {
	Previous bool `json:"previous,omitempty" jsonschema:"откатить к last-good.v1.previous вместо текущего last-good.v1"`
	DryRun   bool `json:"dry_run,omitempty" jsonschema:"показать план и не записывать файлы"`
	Confirm  bool `json:"confirm,omitempty" jsonschema:"явное подтверждение отката"`
	Reload   bool `json:"reload,omitempty" jsonschema:"после успешной проверки перезагрузить службу"`
}

func (s *Service) rollback(ctx context.Context, _ *mcp.CallToolRequest, in rollbackIn) (*mcp.CallToolResult, ChangeResult, error) {
	out, err := s.Rollback(ctx, in.Previous, in.DryRun, in.Confirm, in.Reload)
	return nil, out, err
}

type recoverIn struct {
	Confirm bool `json:"confirm,omitempty" jsonschema:"явное подтверждение восстановления"`
}

func (s *Service) recover(ctx context.Context, _ *mcp.CallToolRequest, in recoverIn) (*mcp.CallToolResult, ChangeResult, error) {
	out, err := s.Recover(ctx, in.Confirm)
	return nil, out, err
}

type updateListsIn struct {
	Force     bool `json:"force,omitempty" jsonschema:"перезаписать списки даже без изменений (--force)"`
	NoRestart bool `json:"no_restart,omitempty" jsonschema:"не перезапускать службу после проверки (--no-restart)"`
	Confirm   bool `json:"confirm,omitempty" jsonschema:"явное подтверждение запуска обновления"`
}

func (s *Service) updateLists(ctx context.Context, _ *mcp.CallToolRequest, in updateListsIn) (*mcp.CallToolResult, ChangeResult, error) {
	out, err := s.UpdateLists(ctx, in.Force, in.NoRestart, in.Confirm)
	return nil, out, err
}

type applyBatchIn struct {
	Hosts        []BatchHostItem        `json:"hosts,omitempty" jsonschema:"список изменений локальных имён"`
	Rules        []BatchRuleItem        `json:"rules,omitempty" jsonschema:"список изменений доменов в allow/extra_allow/force_block/extra_block/extra_ru"`
	PTRNets      []BatchPTRNetItem      `json:"ptr_nets,omitempty" jsonschema:"список изменений ptr-nets.txt"`
	ForwardZones []BatchForwardZoneItem `json:"forward_zones,omitempty" jsonschema:"список изменений ad-zones.txt"`
	DryRun       bool                   `json:"dry_run,omitempty" jsonschema:"показать план и не записывать файлы"`
	Confirm      bool                   `json:"confirm,omitempty" jsonschema:"явное подтверждение записи"`
	Reload       bool                   `json:"reload,omitempty" jsonschema:"после успешной проверки перезагрузить службу"`
}

func (s *Service) applyBatch(ctx context.Context, _ *mcp.CallToolRequest, in applyBatchIn) (*mcp.CallToolResult, ChangeResult, error) {
	out, err := s.ApplyBatch(ctx, BatchSpec{
		Hosts:        in.Hosts,
		Rules:        in.Rules,
		PTRNets:      in.PTRNets,
		ForwardZones: in.ForwardZones,
	}, in.DryRun, in.Confirm, in.Reload)
	return nil, out, err
}

type setPolicyIn struct {
	AAAA    string `json:"aaaa,omitempty" jsonschema:"политика AAAA: block или pass (пусто = не менять)"`
	LAN     string `json:"lan,omitempty" jsonschema:"зона .lan: on или off (пусто = не менять)"`
	DryRun  bool   `json:"dry_run,omitempty" jsonschema:"показать план и не записывать файлы"`
	Confirm bool   `json:"confirm,omitempty" jsonschema:"явное подтверждение записи"`
	Reload  bool   `json:"reload,omitempty" jsonschema:"после успешной проверки перезагрузить службу"`
}

func (s *Service) setPolicy(ctx context.Context, _ *mcp.CallToolRequest, in setPolicyIn) (*mcp.CallToolResult, ChangeResult, error) {
	out, err := s.SetPolicy(ctx, in.AAAA, in.LAN, in.DryRun, in.Confirm, in.Reload)
	return nil, out, err
}

func (s *Service) exportProfile(ctx context.Context, _ *mcp.CallToolRequest, _ struct{}) (*mcp.CallToolResult, HAProfile, error) {
	out, err := s.ExportProfile(ctx)
	return nil, out, err
}

type importProfileIn struct {
	Profile HAProfile `json:"profile" jsonschema:"профиль, полученный из mosdns_export_profile"`
	DryRun  bool      `json:"dry_run,omitempty" jsonschema:"показать план и не записывать файлы"`
	Confirm bool      `json:"confirm,omitempty" jsonschema:"явное подтверждение записи"`
	Reload  bool      `json:"reload,omitempty" jsonschema:"после успешной проверки перезагрузить службу"`
}

func (s *Service) importProfile(ctx context.Context, _ *mcp.CallToolRequest, in importProfileIn) (*mcp.CallToolResult, ChangeResult, error) {
	out, err := s.ImportProfile(ctx, in.Profile, in.DryRun, in.Confirm, in.Reload)
	return nil, out, err
}

// metricsSummary держит сводку в объекте: SDK ждёт у выхода JSON-объект, не голое число.
type metricsSummary struct {
	Summary metrics.Summary `json:"summary"`
}

func add[In, Out any](server *mcp.Server, tool mcp.Tool, handler mcp.ToolHandlerFor[In, Out], enums ...any) {
	if err := applyEnums[In](&tool, enums...); err != nil {
		panic(err)
	}
	mcp.AddTool(server, &tool, handler)
}

func applyEnums[In any](tool *mcp.Tool, enums ...any) error {
	if len(enums) == 0 {
		return nil
	}
	if len(enums)%2 != 0 {
		return fmt.Errorf("перечисление схемы %s задано не парами", tool.Name)
	}
	schema, err := jsonschema.For[In](nil)
	if err != nil {
		return fmt.Errorf("схема %s: %w", tool.Name, err)
	}
	for i := 0; i < len(enums); i += 2 {
		name, ok := enums[i].(string)
		if !ok {
			return fmt.Errorf("имя поля схемы %s не строка", tool.Name)
		}
		values, ok := enums[i+1].([]any)
		if !ok {
			return fmt.Errorf("значения поля %s в %s заданы не списком", name, tool.Name)
		}
		prop := schema.Properties[name]
		if prop == nil {
			return fmt.Errorf("в схеме %s нет поля %s", tool.Name, name)
		}
		prop.Enum = values
	}
	tool.InputSchema = schema
	return nil
}

func readOnly() *mcp.ToolAnnotations {
	off := false
	return &mcp.ToolAnnotations{ReadOnlyHint: true, DestructiveHint: &off, OpenWorldHint: &off}
}

func destructive() *mcp.ToolAnnotations {
	on := true
	off := false
	return &mcp.ToolAnnotations{DestructiveHint: &on, OpenWorldHint: &off}
}
