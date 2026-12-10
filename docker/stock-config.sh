# shellcheck shell=sh
# Штатные config.yaml и forward-foreign.yaml совместимы только в пределах одной версии.

stock_config_hash() (
  [ -f "$1" ] && [ ! -L "$1" ] || exit 1
  digest=$(sha256sum < "$1") || exit 1
  printf '%s\n' "${digest%% *}"
)

stock_config_pair() (
  [ ! -L "$1/conf.d" ] || exit 1
  main_hash=$(stock_config_hash "$1/config.yaml") || exit 1
  foreign_hash=$(stock_config_hash "$1/conf.d/forward-foreign.yaml") || exit 1
  printf '%s %s\n' "$main_hash" "$foreign_hash"
)

legacy_stock_config() {
  # Точные пары файлов из Docker-образов до появления отметки, от новых к старым.
  case "$1" in
    '91e6683a6afd233f0aba781894ed580954a8826aeaa44242c6ace5ce8825c910 98a2ddf8e0ab724d114a5ea0b3d23ee9a52cd1eb7d3d939238b1818aeec7dcdc'|\
    'e09f5232310617a163e24b295d32b1b883131babe94bff29f92afaa08cfa156c 98a2ddf8e0ab724d114a5ea0b3d23ee9a52cd1eb7d3d939238b1818aeec7dcdc'|\
    '66b22d36097630807d8ff7cc8e6eb4ccae2728016a848878354c7988ba0ab071 98a2ddf8e0ab724d114a5ea0b3d23ee9a52cd1eb7d3d939238b1818aeec7dcdc'|\
    'c6b1f504ba174bccd0c8a3a67e69749844fae2c0926ab46871c23ba1c1345f53 98a2ddf8e0ab724d114a5ea0b3d23ee9a52cd1eb7d3d939238b1818aeec7dcdc'|\
    '857e64381045f58dcd2843d66e6bb782b1601378ab387c753148905070de516a 98a2ddf8e0ab724d114a5ea0b3d23ee9a52cd1eb7d3d939238b1818aeec7dcdc'|\
    '23aa07d93f157c4986f1b0fcf6b528d0364a705168cfbec6adf3452d3aa4657a 9c2bceb89f564bcd57aa04387658a1e4fdcc20890f76b30c75a723950a33535f'|\
    '23aa07d93f157c4986f1b0fcf6b528d0364a705168cfbec6adf3452d3aa4657a 43b201a1a914562e6efce6c35040bcb8515d61b3d50f53aff663f77082c5beef'|\
    '797acd24dfdf9fa231ae9c37b9fef63818424b5efbd7e134615ddc009542227d 43b201a1a914562e6efce6c35040bcb8515d61b3d50f53aff663f77082c5beef'|\
    '8eae0d390043b339ada991c787dc775eff7ac84eb008047955240f5daca13f1e 43b201a1a914562e6efce6c35040bcb8515d61b3d50f53aff663f77082c5beef') return 0 ;;
    *) return 1 ;;
  esac
}

stage_stock_file() (
  mode=$(stat -c '%a' "$2") || exit 1
  cp -- "$1" "$3" && chmod "$mode" "$3"
)

# publish_stock_config СНИМОК — под блокировками запуска и публикации.
# 0: ждём проверки; 1: файловая пара прежняя; 2: ошибка.
publish_stock_config() (
  seed=${MOSDNS_SEED:-/usr/local/share/mosdns-seed}
  marker=$MOSDNS_DIR/.mosdns-stock-config
  manifest=$MOSDNS_DIR/.stock-manifest.sha256
  config=$MOSDNS_DIR/config.yaml
  foreign=$MOSDNS_DIR/conf.d/forward-foreign.yaml
  current=$(stock_config_pair "$MOSDNS_DIR") || exit 1
  incoming=$(stock_config_pair "$seed") || exit 2
  helper=$(command -v mosdns_kit_helper >/dev/null 2>&1 && mosdns_kit_helper || printf '%s' /usr/local/lib/mosdns/mosdns_kit.py)
  recorded=
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] || exit 1
    recorded=$(cat "$marker") || exit 2
  fi
  manifest_matched=0
  if [ -f "$manifest" ] && [ ! -L "$manifest" ] && [ -r "$helper" ] &&
    python3 -B "$helper" stock-manifest match "$manifest" "$MOSDNS_DIR" config.yaml &&
    python3 -B "$helper" stock-manifest match "$manifest" "$MOSDNS_DIR" conf.d/forward-foreign.yaml; then
    manifest_matched=1
  fi
  if [ "$current" = "$incoming" ]; then
    [ "$current" != "$recorded" ] || { [ -r "$helper" ] && [ "$manifest_matched" -eq 0 ]; } || exit 1
  elif [ "$current" != "$recorded" ] && [ "$manifest_matched" -eq 0 ] && ! legacy_stock_config "$current"; then
    exit 1
  fi

  config_stage=$(mktemp -d "$MOSDNS_DIR/.mosdns-stock.XXXXXX") || exit 2
  foreign_stage='' journal_stage=''
  trap 'rm -rf -- "$config_stage" ${foreign_stage:+"$foreign_stage"} ${journal_stage:+"$journal_stage"}' EXIT
  printf '%s\n' "$incoming" > "$config_stage/marker" || exit 2
  if [ -r "$helper" ]; then
    python3 -B "$helper" stock-manifest write "$seed" "$config_stage/manifest" config.yaml conf.d/forward-foreign.yaml allow-domains.txt || exit 2
  fi
  if [ "$current" = "$incoming" ]; then
    mv -fT -- "$config_stage/marker" "$marker" || exit 2
    if [ -f "$config_stage/manifest" ]; then
      mv -fT -- "$config_stage/manifest" "$manifest" || exit 2
    fi
    exit 1
  fi

  foreign_stage=$(mktemp -d "$MOSDNS_DIR/conf.d/.mosdns-stock.XXXXXX") || exit 2
  journal_stage=$(mktemp -d "$(dirname -- "$1")/.mosdns-stock.XXXXXX") || exit 2
  stage_stock_file "$seed/config.yaml" "$config" "$config_stage/item" &&
    stage_stock_file "$seed/conf.d/forward-foreign.yaml" "$foreign" "$foreign_stage/item" &&
    save_snapshot_file "$journal_stage" 1 "$config" &&
    save_snapshot_file "$journal_stage" 2 "$foreign" &&
    save_snapshot_file "$journal_stage" 3 "$marker" || exit 2
  if [ -f "$config_stage/manifest" ]; then
    save_snapshot_file "$journal_stage" 4 "$manifest" &&
      printf '4\n' > "$journal_stage/count" || exit 2
  else
    printf '3\n' > "$journal_stage/count" || exit 2
  fi
  mv -fT -- "$journal_stage" "$1" || exit 2
  mv -fT -- "$config_stage/item" "$config" &&
    mv -fT -- "$foreign_stage/item" "$foreign" &&
    mv -fT -- "$config_stage/marker" "$marker" || exit 2
  if [ -f "$config_stage/manifest" ]; then
    mv -fT -- "$config_stage/manifest" "$manifest" || exit 2
  fi
)
