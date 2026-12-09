# Образ mosdns v5.3.4 (amd64 и arm64). Сборка и запуск — docker/README.md.
# Alpine зафиксирован тегом и дайджестом индекса манифестов (library/alpine:3.25.0).
FROM alpine:3.25.0@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc

SHELL ["/bin/ash", "-o", "pipefail", "-c"]

ARG MOSDNS_VERSION=5.3.4

# Пакеты берутся из репозитория зафиксированного Alpine 3.25.0.
# Версии apk не пинуются: они разные у amd64 и arm64, а базовый образ уже закреплён дайджестом.
# hadolint ignore=DL3018
RUN apk add --no-cache \
        bind-tools \
        ca-certificates \
        curl \
        flock \
        libcap \
        python3 \
        su-exec \
        tini \
    && addgroup -S -g 10053 mosdns \
    && adduser -S -D -H -u 10053 -h /var/lib/mosdns -s /sbin/nologin -G mosdns mosdns \
    && mkdir -p /var/lib/mosdns /var/log/mosdns /run/mosdns /etc/mosdns

COPY mosdns/mosdns-release.sha256 /tmp/mosdns.sha256

# Архитектуру берём из uname внутри стадии: buildx выполняет RUN уже под целевой платформой.
RUN arch=$(uname -m) \
    && case "$arch" in \
         x86_64) asset=mosdns-linux-amd64.zip ;; \
         aarch64) asset=mosdns-linux-arm64.zip ;; \
         *) printf 'неподдерживаемая архитектура: %s\n' "$arch" >&2; exit 1 ;; \
       esac \
    && grep -Fx "# MOSDNS_VERSION=v${MOSDNS_VERSION}" /tmp/mosdns.sha256 >/dev/null \
    && curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 --max-time 180 \
         -o "/tmp/${asset}" \
         "https://github.com/IrineSistiana/mosdns/releases/download/v${MOSDNS_VERSION}/${asset}" \
    && grep -F " ${asset}" /tmp/mosdns.sha256 \
         | awk -v file="/tmp/${asset}" '{print $1 "  " file}' \
         | sha256sum -c - \
    && python3 -c 'import os, pathlib, sys, zipfile; z=zipfile.ZipFile(sys.argv[1]); pathlib.Path("/usr/local/bin/mosdns").write_bytes(z.read("mosdns")); os.makedirs("/usr/local/share/licenses/mosdns", exist_ok=True) if "LICENSE" in z.namelist() else None; (pathlib.Path("/usr/local/share/licenses/mosdns/LICENSE").write_bytes(z.read("LICENSE")), os.chmod("/usr/local/share/licenses/mosdns/LICENSE", 0o644)) if "LICENSE" in z.namelist() else None; z.close()' "/tmp/${asset}" \
    && chmod 0755 /usr/local/bin/mosdns \
    && setcap 'cap_net_bind_service=+ep' /usr/local/bin/mosdns \
    && getcap /usr/local/bin/mosdns | grep -q 'cap_net_bind_service=ep' \
    && got=$(/usr/local/bin/mosdns version 2>&1) \
    && printf '%s\n' "$got" | grep -q "v${MOSDNS_VERSION}" \
    && rm -f "/tmp/${asset}" /tmp/mosdns.sha256 \
    && printf '%s\n' "$got"

COPY config.yaml /usr/local/share/mosdns-seed/config.yaml
COPY mosdns/conf.d/ /usr/local/share/mosdns-seed/conf.d/
COPY mosdns/*.txt /usr/local/share/mosdns-seed/
COPY mosdns/update-lists.conf /usr/local/share/mosdns-seed/update-lists.conf
COPY mosdns/lists/ /usr/local/share/mosdns-seed/lists/
COPY vm/common.sh /usr/local/lib/mosdns/common.sh
COPY vm/mosdns_kit.py /usr/local/lib/mosdns/mosdns_kit.py
COPY installer/remote/api-check.sh /usr/local/lib/mosdns/api-check.sh
COPY docker/stock-config.sh /usr/local/lib/mosdns/stock-config.sh
COPY vm/prepare-cache.py /usr/local/lib/mosdns/prepare-cache.py
COPY vm/start-mosdns.py /usr/local/lib/mosdns/start-mosdns.py
COPY vm/explain-domain.py /usr/local/lib/mosdns/explain-domain.py
COPY vm/flatten-dlc.py /usr/local/lib/mosdns/flatten-dlc.py
COPY vm/threat-feeds.py /usr/local/lib/mosdns/threat-feeds.py
COPY vm/inco-enterprise-ca.pem /usr/local/lib/mosdns/inco-enterprise-ca.pem
COPY vm/mosdns-ctl.sh /usr/local/lib/mosdns/bin/mosdns-ctl
COPY update-lists.sh /usr/local/lib/mosdns/bin/mosdns-update-lists
COPY docker/apply-params.sh /usr/local/sbin/mosdns-apply-params
COPY docker/entrypoint.sh /usr/local/sbin/docker-entrypoint.sh
COPY docker/mosdns-healthcheck.sh /usr/local/sbin/mosdns-healthcheck
COPY docker/mosdns-restart.sh /usr/local/lib/mosdns/bin/mosdns-restart

RUN chmod 0755 \
        /usr/local/lib/mosdns/bin/mosdns-ctl \
        /usr/local/lib/mosdns/bin/mosdns-update-lists \
        /usr/local/lib/mosdns/bin/mosdns-restart \
        /usr/local/sbin/mosdns-apply-params \
        /usr/local/sbin/docker-entrypoint.sh \
        /usr/local/sbin/mosdns-healthcheck \
    && for cmd in mosdns-ctl mosdns-update-lists mosdns-restart; do \
         printf '#!/bin/sh\nif [ "$(id -u)" -eq 0 ]; then\n  exec su-exec mosdns:mosdns /usr/local/lib/mosdns/bin/%s "$@"\nfi\nexec /usr/local/lib/mosdns/bin/%s "$@"\n' "$cmd" "$cmd" > "/usr/local/sbin/$cmd" \
         && chmod 0755 "/usr/local/sbin/$cmd"; \
       done \
    && chown -R mosdns:mosdns /var/lib/mosdns /var/log/mosdns

ENV MOSDNS_DIR=/etc/mosdns \
    MOSDNS_BIN=/usr/local/bin/mosdns \
    MOSDNS_STATE_DIR=/var/lib/mosdns \
    MOSDNS_LOG_DIR=/var/log/mosdns \
    MOSDNS_LIB=/usr/local/lib/mosdns/common.sh \
    MOSDNS_PENDING_ROOT=/etc/mosdns \
    MOSDNS_SEED=/usr/local/share/mosdns-seed \
    RESTART_CMD=/usr/local/sbin/mosdns-restart \
    MAINTENANCE_LOCK=/run/mosdns/maintenance.flock \
    MOSDNS_PIDFILE=/run/mosdns/mosdns.pid \
    CHECK_PORT=53 \
    MOSDNS_APPLY_PARAMS=once \
    UPDATE_LISTS_INTERVAL=86400

# 53/udp и 53/tcp — DNS. Порт 9099 намеренно не объявлен: API только на 127.0.0.1.
EXPOSE 53/udp 53/tcp

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
    CMD ["/usr/local/sbin/mosdns-healthcheck"]

# Entrypoint готовит тома и запускает tini как PID 1 после перехода на пользователя mosdns.
# Последний USER остаётся root для подготовки владельцев томов.
# hadolint ignore=DL3002
USER root

ENTRYPOINT ["/usr/local/sbin/docker-entrypoint.sh"]
