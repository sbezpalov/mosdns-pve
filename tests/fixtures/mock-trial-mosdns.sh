# shellcheck shell=sh
# Подставной бинарник уже имитирует загруженную конфигурацию.
exec_trial_mosdns() {
  if [ "${TRIAL_SCENARIO:-}" = loading ]; then
    exec "$MOSDNS_BIN" start -c "$2" -d "$1"
  fi
  exec "$MOSDNS_BIN" start -c "$2" -d "$1" 5>&-
}
