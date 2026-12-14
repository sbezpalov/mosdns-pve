#!/usr/bin/env python3
"""Проверка шаблона Zabbix 7.0: YAML, имена метрик v5.3.4, обязательные элементы и триггеры."""
import re
import shutil
import subprocess
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
TEMPLATE = ROOT / "zabbix" / "templates" / "mosdns-pve.yaml"
YAMLLINT_CFG = ROOT / ".yamllint.yaml"
DNS_PROBE_KEYS = {
    "UDP": "net.dns[{$MOSDNS.DNS.UDP.IP},{$MOSDNS.DNS.PROBE.NAME},A,1,1,udp]",
    "TCP": "net.dns[{$MOSDNS.DNS.TCP.IP},{$MOSDNS.DNS.PROBE.NAME},A,1,1,tcp]",
}

ALLOWED_METRICS = {
    "mosdns_cache_query_total",
    "mosdns_cache_hit_total",
    "mosdns_cache_lazy_hit_total",
    "mosdns_cache_size_current",
    "mosdns_forward_query_total",
    "mosdns_forward_err_total",
    "mosdns_forward_thread",
    "mosdns_forward_response_latency_millisecond_sum",
    "mosdns_forward_response_latency_millisecond_count",
    "mosdns_forward_response_latency_millisecond_bucket",
    "mosdns_forward_conn_opened_total",
    "mosdns_forward_conn_closed_total",
    "mosdns_metrics_collector_query_total",
    "mosdns_metrics_collector_err_total",
    "mosdns_metrics_collector_thread",
    "mosdns_metrics_collector_response_latency_millisecond_sum",
    "mosdns_metrics_collector_response_latency_millisecond_count",
    "mosdns_metrics_collector_response_latency_millisecond_bucket",
}

REQUIRED_KEYS = {
    "mosdns.metrics",
    "mosdns.api.up",
    "mosdns.socks5.status",
    "mosdns.cache.query",
    "mosdns.cache.hit",
    "mosdns.cache.lazy_hit",
    "mosdns.cache.size",
    "mosdns.cache.query.rate",
    "mosdns.cache.hit.rate",
    "mosdns.cache.lazy_hit.rate",
    "mosdns.cache.hit.ratio",
    "mosdns.cache.lazy_hit.ratio",
    "mosdns.servfail_cache.size",
    "mosdns.servfail_cache.hit.rate",
    "mosdns.query.total",
    "mosdns.query.err",
    "mosdns.query.rate",
    "mosdns.query.err.rate",
    "mosdns.latency.sum",
    "mosdns.latency.count",
    "mosdns.latency.sum.rate",
    "mosdns.latency.count.rate",
    "mosdns.latency.ms",
    "mosdns.forward.query",
    "mosdns.forward.err",
    "mosdns.forward.query.rate",
    "mosdns.forward.err.rate",
    "mosdns.forward.err.ratio",
    "mosdns.forward.latency.sum",
    "mosdns.forward.latency.count",
    "mosdns.forward.latency.sum.rate",
    "mosdns.forward.latency.count.rate",
    "mosdns.forward.latency.ms",
    "mosdns.lists",
    "mosdns.lists.ru_domains.rules",
    "mosdns.lists.ru_domains.age",
    "mosdns.lists.ads_domains.enabled",
    "mosdns.lists.ads_domains.rules",
    "mosdns.lists.ads_domains.age",
    "mosdns.lists.geoip_ru.rules",
    "mosdns.lists.geoip_ru.age",
    "mosdns.lists.threat_domains.enabled",
    "mosdns.lists.threat_domains.rules",
    "mosdns.lists.threat_domains.age",
    "mosdns.lists.threat_ips.enabled",
    "mosdns.lists.threat_ips.rules",
    "mosdns.lists.threat_ips.age",
    "mosdns.mcp",
    "mosdns.mcp.installed",
    "mosdns.mcp.enabled",
    "mosdns.mcp.cert.days_left",
    "proc.num[mosdns-mcp]",
    "system.cpu.util[,user]",
    "system.cpu.util[,system]",
    "system.cpu.util[,idle]",
    "mosdns.cpu.util",
    "vm.memory.size[total]",
    "vm.memory.size[available]",
    "vm.memory.size[pused]",
    "vfs.fs.size[/,pused]",
    "vfs.fs.size[/var/lib/mosdns,pused]",
    "proc.num[mosdns]",
    "net.udp.listen[53]",
    "net.tcp.listen[53]",
    *DNS_PROBE_KEYS.values(),
    "agent.ping",
    "docker.ping",
}

REQUIRED_TRIGGER_NAMES = {
    "mosdns: API /metrics недоступен",
    "mosdns: процесс не запущен",
    "mosdns: ошибки upstream выше порога",
    "mosdns: размер кеша равен нулю",
    "mosdns: отказ внешних резолверов (рост cache_servfail)",
    "mosdns: высокая задержка ответов",
    "mosdns-mcp: истекает TLS-сертификат",
    "mosdns-mcp: процесс не запущен",
    "mosdns: список ru-domains пуст или отсутствует",
    "mosdns: список ru-domains устарел",
    "mosdns: список ads-domains пуст или отсутствует",
    "mosdns: список ads-domains устарел",
    "mosdns: список geoip-ru пуст или отсутствует",
    "mosdns: список geoip-ru устарел",
    "mosdns: TI-фид threat-domains включён, но пуст",
    "mosdns: TI-фид threat-domains устарел",
    "mosdns: TI-фид threat-ips включён, но пуст",
    "mosdns: TI-фид threat-ips устарел",
}

REQUIRED_MACROS = {
    "{$MOSDNS.UPSTREAM.ERR.RATE}",
    "{$MOSDNS.UPSTREAM.ERR.TIME}",
    "{$MOSDNS.CACHE.ZERO.TIME}",
    "{$MOSDNS.LATENCY.MS}",
    "{$MOSDNS.LATENCY.TIME}",
    "{$MOSDNS.DOCKER.MONITOR}",
    "{$MOSDNS.MEMORY.PUSED.MAX}",
    "{$MOSDNS.FS.PUSED.MAX}",
    "{$MOSDNS.LISTS.INTERVAL}",
    "{$MOSDNS.LISTS.STALE.SEC}",
    "{$MOSDNS.THREAT.STALE.SEC}",
    "{$MOSDNS.DNS.UDP.IP}",
    "{$MOSDNS.DNS.TCP.IP}",
    "{$MOSDNS.DNS.PROBE.NAME}",
    "{$MOSDNS.SERVFAIL.SIZE.MAX}",
    "{$MOSDNS.SERVFAIL.TIME}",
    "{$MOSDNS.MCP.MONITOR}",
    "{$MOSDNS.MCP.CERT.WARN.DAYS}",
}


def fail(message):
    raise SystemExit(message)


def lint():
    module = subprocess.run(
        [sys.executable, "-m", "yamllint", "-c", str(YAMLLINT_CFG), str(TEMPLATE)],
        check=False,
        capture_output=True,
        text=True,
    )
    if module.returncode != 0 and "No module named yamllint" in (module.stderr or ""):
        binary = shutil.which("yamllint")
        if binary is None:
            fail("yamllint не найден")
        module = subprocess.run(
            [binary, "-c", str(YAMLLINT_CFG), str(TEMPLATE)],
            check=False,
            capture_output=True,
            text=True,
        )
    result = module
    if result.returncode != 0:
        fail(result.stdout + result.stderr)


def walk_items(node, found):
    if isinstance(node, dict):
        if "key" in node and "uuid" in node and "name" in node:
            found.append(node)
        for value in node.values():
            walk_items(value, found)
    elif isinstance(node, list):
        for value in node:
            walk_items(value, found)


def metric_name(pattern):
    name = pattern.split("{", 1)[0].strip()
    if not name or not name.replace("_", "").isalnum():
        fail(f"пустой шаблон Prometheus: {pattern!r}")
    return name


def main():
    lint()
    text = TEMPLATE.read_text(encoding="utf-8")
    for secret in ("BEGIN PRIVATE", "password:", "TLSPSKFile:"):
        if secret in text:
            fail(f"в шаблоне лишнее: {secret}")
    data = yaml.safe_load(text)
    export = data["zabbix_export"]
    if str(export["version"]) != "7.0":
        fail(f"версия экспорта {export['version']!r}")
    templates = export["templates"]
    if len(templates) != 1:
        fail("ожидается один шаблон")
    template = templates[0]
    if template["template"] != "Mosdns PVE by Zabbix agent 2":
        fail("техническое имя шаблона изменилось, выражения на него завязаны")
    uuids = []

    def collect_uuids(node):
        if isinstance(node, dict):
            if "uuid" in node:
                uuids.append(node["uuid"])
            for value in node.values():
                collect_uuids(value)
        elif isinstance(node, list):
            for value in node:
                collect_uuids(value)

    collect_uuids(export)
    if len(uuids) != len(set(uuids)):
        fail("uuid повторяются")
    for item_uuid in uuids:
        if len(item_uuid) != 32 or any(ch not in "0123456789abcdef" for ch in item_uuid):
            fail(f"плохой uuid {item_uuid}")

    items = []
    walk_items(template, items)
    keys = {item["key"] for item in items}
    missing = REQUIRED_KEYS - keys
    if missing:
        fail(f"нет элементов: {sorted(missing)}")

    triggers = []
    for item in template.get("items") or []:
        for trig in item.get("triggers") or []:
            triggers.append(trig)
    for rule in template.get("discovery_rules") or []:
        for proto in rule.get("item_prototypes") or []:
            if "triggers" in proto:
                fail(f"item_prototype {proto.get('key')} использует 'triggers' вместо 'trigger_prototypes'")
            for trig in proto.get("trigger_prototypes") or []:
                triggers.append(trig)
    names = {trig["name"] for trig in triggers}
    missing_names = REQUIRED_TRIGGER_NAMES - names
    if missing_names:
        fail(f"нет триггеров: {sorted(missing_names)}")
    for trig in triggers:
        expr = trig["expression"]
        if "Mosdns PVE by Zabbix agent 2" not in expr and "{$MOSDNS." not in expr:
            fail(f"триггер без шаблона: {trig['name']}")

    for name in ("ru_domains", "ads_domains", "geoip_ru", "threat_domains", "threat_ips"):
        key = f"mosdns.lists.{name}.age"
        item = next(item for item in items if item["key"] == key)
        steps = item["preprocessing"]
        if [step["type"] for step in steps] != ["JSONPATH", "REGEX"] or any(
            step.get("error_handler") != "DISCARD_VALUE" for step in steps
        ):
            fail(f"{key}: пропущенные поля и null должны отбрасываться")
        if steps[0]["parameters"] != [f"$.lists.{name}.age_sec"] or steps[1]["parameters"][1] != r"\0":
            fail(f"{key}: ожидается возраст соответствующего списка без преобразования")
        pattern = re.compile(steps[1]["parameters"][0])
        for sample in ("0", "86400", "", "null", "-1", "1.5", "1s"):
            if bool(pattern.search(sample)) != sample.isdigit():
                fail(f"{key}: неверная обработка возраста {sample!r}")

    for metric in ("age", "rules"):
        key = f"mosdns.lists.ads_domains.{metric}"
        item = next(item for item in items if item["key"] == key)
        guard = f"last(/{template['template']}/mosdns.lists.ads_domains.enabled)=1 and "
        if not item.get("triggers") or not all(t["expression"].startswith(guard) for t in item["triggers"]):
            fail(f"триггер {key} должен учитывать отключение рекламы")

    for protocol, key in DNS_PROBE_KEYS.items():
        item = next(item for item in items if item["key"] == key)
        if item.get("status") == "DISABLED" or item["value_type"] != "UNSIGNED":
            fail(f"проверка DNS по {protocol} должна отдавать число и быть включена")
        expression = f"last(/{template['template']}/{key})=0"
        if not any(trigger["expression"] == expression for trigger in item.get("triggers", [])):
            fail(f"нет триггера отказа DNS по {protocol}")

    macros = {macro["macro"] for macro in template["macros"]}
    if not REQUIRED_MACROS <= macros:
        fail(f"нет макросов: {sorted(REQUIRED_MACROS - macros)}")
    dns_defaults = {macro["macro"]: macro["value"] for macro in template["macros"] if macro["macro"].startswith("{$MOSDNS.DNS.")}
    if dns_defaults != {
        "{$MOSDNS.DNS.UDP.IP}": "127.0.0.1",
        "{$MOSDNS.DNS.TCP.IP}": "127.0.0.1",
        "{$MOSDNS.DNS.PROBE.NAME}": "dns.home.arpa",
    }:
        fail(f"проверки DNS должны использовать локальную запись по умолчанию: {dns_defaults}")
    docker_macro = next(m for m in template["macros"] if m["macro"] == "{$MOSDNS.DOCKER.MONITOR}")
    if str(docker_macro["value"]) != "0":
        fail("Docker по умолчанию должен быть выключен макросом")
    mcp_macro = next(m for m in template["macros"] if m["macro"] == "{$MOSDNS.MCP.MONITOR}")
    if str(mcp_macro["value"]) != "0":
        fail("MCP-триггеры по умолчанию должны быть выключены макросом")
    docker_name_macro = next(m for m in template["macros"] if m["macro"] == "{$MOSDNS.DOCKER.NAME.MATCHES}")
    docker_name_re = re.compile(str(docker_name_macro["value"]))
    if not docker_name_re.search("/mosdns-pve") or not docker_name_re.search("mosdns-pve"):
        fail(f"макрос {{$MOSDNS.DOCKER.NAME.MATCHES}}={docker_name_macro['value']!r} не совпадает с /mosdns-pve")

    maps = template["valuemaps"]
    if maps[0]["name"] != "Mosdns service state":
        fail("нет карты значений")
    mapping = {row["value"]: row["newvalue"] for row in maps[0]["mappings"]}
    if mapping.get("0") != "Down" or mapping.get("1") != "Up":
        fail(f"карта значений {mapping}")

    for item in items:
        key = item["key"]
        if item.get("type") == "CALCULATED":
            params = str(item.get("params") or "")
            if "/Mosdns PVE by Zabbix agent 2/" in params:
                fail(f"CALCULATED элемент {key} должен ссылаться на //key вместо имени шаблона: {params!r}")
            if "//" not in params:
                fail(f"CALCULATED элемент {key} не содержит ссылку //key: {params!r}")
        if key.startswith("docker.") and "prototype" not in item.get("name", "").lower():
            if item.get("status") != "DISABLED" and "{#" not in key:
                fail(f"элемент Docker должен быть выключен: {key}")
        if item.get("type") == "DEPENDENT" and key.startswith("mosdns.lists."):
            master = (item.get("master_item") or {}).get("key")
            if master != "mosdns.lists":
                fail(f"{key} зависит не от mosdns.lists")
            json_steps = [s for s in (item.get("preprocessing") or []) if s.get("type") == "JSONPATH"]
            if len(json_steps) != 1:
                fail(f"{key} должен иметь один шаг JSONPATH")
            jparams = json_steps[0].get("parameters") or []
            if len(jparams) != 1 or not str(jparams[0]).startswith("$.lists."):
                fail(f"{key}: неверный JSONPATH {jparams!r}")
        elif item.get("type") == "DEPENDENT" and key.startswith("mosdns.mcp."):
            master = (item.get("master_item") or {}).get("key")
            if master != "mosdns.mcp":
                fail(f"{key} зависит не от mosdns.mcp")
            json_steps = [s for s in (item.get("preprocessing") or []) if s.get("type") == "JSONPATH"]
            if len(json_steps) != 1:
                fail(f"{key} должен иметь один шаг JSONPATH")
            jparams = json_steps[0].get("parameters") or []
            if len(jparams) != 1 or not str(jparams[0]).startswith("$.mcp."):
                fail(f"{key}: неверный JSONPATH {jparams!r}")
        elif item.get("type") == "DEPENDENT" and key.startswith("mosdns.") and "{#" not in key:
            master = (item.get("master_item") or {}).get("key")
            if master != "mosdns.metrics":
                fail(f"{key} зависит не от mosdns.metrics")
        steps = item.get("preprocessing") or []
        prom_indices = [idx for idx, s in enumerate(steps) if s.get("type") == "PROMETHEUS_PATTERN"]
        if item.get("value_type") == "UNSIGNED" and prom_indices:
            last_prom = prom_indices[-1]
            has_unit_multiplier = any(
                s.get("type") == "MULTIPLIER" and [str(p) for p in (s.get("parameters") or [])] == ["1"]
                for s in steps[last_prom + 1:]
            )
            if not has_unit_multiplier:
                fail(f"{key}: UNSIGNED-метрика Prometheus должна иметь шаг MULTIPLIER '1' после PROMETHEUS_PATTERN")
        for step in steps:
            if step.get("type") != "PROMETHEUS_PATTERN":
                continue
            params = step.get("parameters") or []
            if len(params) < 2:
                fail(f"{key}: у PROMETHEUS_PATTERN должно быть минимум 2 параметра")
            mode = params[1]
            if mode == "value":
                if len(params) != 2:
                    fail(f"{key}: режим value — ровно 2 параметра, сейчас {len(params)}")
            elif mode == "function":
                if len(params) != 3:
                    fail(f"{key}: режим function — ровно 3 параметра, сейчас {len(params)}")
                elif params[2] not in {"sum", "avg", "min", "max", "count", "stddev", "stdvar", "topk", "bottomk", "quantile"}:
                    fail(f"{key}: неизвестная функция Prometheus {params[2]!r}")
            elif mode == "label":
                if len(params) != 3 or not params[2]:
                    fail(f"{key}: режим label требует непустое имя метки третьим параметром")
            else:
                fail(f"{key}: второй параметр PROMETHEUS_PATTERN должен быть value/label/function, не {mode!r}")
            name = metric_name(params[0])
            if name not in ALLOWED_METRICS:
                fail(f"{key}: неизвестная метрика {name}")
            if name in {"mosdns_forward_err_total", "mosdns_metrics_collector_err_total"}:
                if step.get("error_handler") != "CUSTOM_VALUE" or str(step.get("error_handler_params")) != "0":
                    fail(f"{key}: счётчик ошибок {name} должен иметь error_handler=CUSTOM_VALUE (0)")

    for rule in template.get("discovery_rules") or []:
        if str(rule.get("key", "")).startswith("docker.") and rule.get("status") != "DISABLED":
            fail("правило LLD Docker должно быть выключено")

    items_by_key = {item["key"]: item for item in items}
    # mosdns v5.3.4 counts stale hits in hit_total as well as lazy_hit_total.
    for counter in ("hit", "lazy_hit"):
        key = f"mosdns.cache.{counter}.ratio"
        expected = f"100*last(//mosdns.cache.{counter}.rate)/last(//mosdns.cache.query.rate)"
        if items_by_key[key].get("params") != expected:
            fail(f"{key}: ожидается доля одного счётчика без сложения hit и lazy_hit")
    probe = items_by_key["mosdns.socks5.status"]
    if probe["delay"] != "1m" or probe.get("type", "ZABBIX_PASSIVE") != "ZABBIX_PASSIVE":
        fail("проверка SOCKS5 должна запускаться агентом каждую минуту независимо от метрик DNS")
    switch = next(m for m in template["macros"] if m["macro"] == "{$MOSDNS.SOCKS5.MONITOR}")
    if switch["value"] != "2":
        fail("по умолчанию нужен автоматический мониторинг SOCKS5")
    path = "/Mosdns PVE by Zabbix agent 2/mosdns.socks5.status"
    guard = "({$MOSDNS.SOCKS5.MONITOR}=1 or ({$MOSDNS.SOCKS5.MONITOR}=2 and "
    # Отключение сбрасывает серию ошибок. До первого значения и после статуса 2
    # автоматический режим не должен оповещать даже при отсутствии данных.
    if {t["expression"] for t in probe["triggers"]} != {
        guard + f'count({path},#3,"eq",2)=0)) and count({path},#3,"ne",1)=3',
        guard + f'count({path},#1,"ne",2)=1)) and nodata({path},5m)=1',
    }:
        fail("неверные условия оповещений SOCKS5 в автоматическом или обязательном режиме")
    states = next(m for m in maps if m["name"] == probe["valuemap"]["name"])
    if {row["value"] for row in states["mappings"]} != {"0", "1", "2", "3"}:
        fail("неполная карта состояний SOCKS5")
    for dropin in ("zabbix/zabbix_agent2.d/mosdns.conf", "docker/zabbix-agent2-sidecar.conf"):
        lines = (ROOT / dropin).read_text(encoding="utf-8").splitlines()
        if lines.count("UserParameter=mosdns.socks5.status,/usr/local/libexec/mosdns-metrics.sh socks5") != 1:
            fail(f"{dropin}: отсутствует или повторяется ключ SOCKS5")
    for key in ("mosdns.metrics", "mosdns.api.up", "mosdns.lists", "mosdns.mcp", "mosdns.socks5.status"):
        if items_by_key[key].get("timeout") != "10s":
            fail(f"{key}: должен иметь timeout: 10s (выше Timeout=8 агента)")
    lld_rule = next(r for r in (template.get("discovery_rules") or []) if r.get("key") == "mosdns.metrics.lld")
    if lld_rule.get("timeout") != "10s":
        fail("mosdns.metrics.lld: правило LLD должно иметь timeout: 10s")
    cert_steps = items_by_key["mosdns.mcp.cert.days_left"].get("preprocessing") or []
    if not any(
        s.get("type") == "REGEX" and s.get("error_handler") == "DISCARD_VALUE"
        for s in cert_steps
    ):
        fail("mosdns.mcp.cert.days_left должен отбрасывать JSON null через REGEX DISCARD_VALUE")

    print("ok zabbix template")


if __name__ == "__main__":
    main()
