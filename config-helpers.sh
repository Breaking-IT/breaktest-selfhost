#!/usr/bin/env bash

# Shared public URL and TLS configuration for the self-host lifecycle scripts.

# shellcheck source=breaktest-db.sh
source "$(dirname "${BASH_SOURCE[0]}")/breaktest-db.sh"

bt_validate_postgres_wal_settings() {
  local wal_level="${POSTGRES_WAL_LEVEL:-minimal}"
  local senders="${POSTGRES_MAX_WAL_SENDERS:-0}"
  if [[ ! "$senders" =~ ^[0-9]+$ ]]; then
    echo "Error: POSTGRES_MAX_WAL_SENDERS must be a non-negative integer; got $senders. Fix config.env before starting or upgrading. Services have not been recreated." >&2
    return 1
  fi
  if [ "$(printf '%s' "$wal_level" | tr '[:upper:]' '[:lower:]')" = minimal ] &&
     [[ ! "$senders" =~ ^0+$ ]]; then
    echo "Error: POSTGRES_WAL_LEVEL=minimal requires POSTGRES_MAX_WAL_SENDERS=0; got $senders. PostgreSQL will not start with this combination." >&2
    echo "Set POSTGRES_MAX_WAL_SENDERS=0 in config.env, or use POSTGRES_WAL_LEVEL=replica or logical if replication is required. Services have not been recreated." >&2
    return 1
  fi
}

bt_env_bool() {
  local name="$1"
  local value="${2:-}"
  case "$(printf '%s' "$value" | tr '[:upper:]' '[:lower:]')" in
    1|true|yes|y|on) printf '%s' "true" ;;
    0|false|no|n|off) printf '%s' "false" ;;
    *)
      echo "Error: $name must be a boolean value, got: $value" >&2
      return 1
      ;;
  esac
}

bt_env_truthy() {
  local name="$1"
  local normalized
  normalized=$(bt_env_bool "$name" "${2:-}") || return 1
  [ "$normalized" = "true" ]
}

bt_set_env_value() {
  local config_file="$1"
  local key="$2"
  local value="$3"
  local escaped
  escaped=$(printf '%s' "$value" | sed 's/[&|]/\\&/g')
  if grep -q "^${key}=" "$config_file"; then
    sed -i.bak "s|^${key}=.*|${key}=${escaped}|" "$config_file"
    rm -f "${config_file}.bak"
  else
    if [ -s "$config_file" ] && [ -n "$(tail -c 1 "$config_file")" ]; then
      printf '\n' >> "$config_file"
    fi
    printf '%s=%s\n' "$key" "$value" >> "$config_file"
  fi
}

bt_remove_env_value() {
  local config_file="$1"
  local key="$2"
  if grep -q "^${key}=" "$config_file"; then
    sed -i.bak "/^${key}=/d" "$config_file"
    rm -f "${config_file}.bak"
  fi
}

bt_parse_public_url() {
  local public_url="${1%/}"
  local scheme rest authority remainder

  case "$public_url" in
    http://*) scheme="http"; rest="${public_url#http://}" ;;
    https://*) scheme="https"; rest="${public_url#https://}" ;;
    *)
      echo "Error: BREAKTEST_PUBLIC_URL must start with http:// or https://" >&2
      return 1
      ;;
  esac

  case "$rest" in
    *'?'*|*'#'*|*'@'*|*' '*)
      echo "Error: BREAKTEST_PUBLIC_URL must not contain credentials, spaces, a query, or a fragment" >&2
      return 1
      ;;
  esac
  authority="${rest%%/*}"
  remainder="${rest#"$authority"}"
  if [ -n "$remainder" ] && [ "$remainder" != "/" ]; then
    echo "Error: BREAKTEST_PUBLIC_URL must not contain a path" >&2
    return 1
  fi
  if [ -z "$authority" ]; then
    echo "Error: BREAKTEST_PUBLIC_URL must contain a hostname" >&2
    return 1
  fi

  case "$authority" in
    \[*\]*)
      BT_PUBLIC_HOST="${authority#\[}"
      BT_PUBLIC_HOST="${BT_PUBLIC_HOST%%\]*}"
      remainder="${authority#*\]}"
      case "$remainder" in
        "") BT_PUBLIC_PORT="" ;;
        :*) BT_PUBLIC_PORT="${remainder#:}" ;;
        *) echo "Error: BREAKTEST_PUBLIC_URL contains an invalid IPv6 authority" >&2; return 1 ;;
      esac
      ;;
    *)
      BT_PUBLIC_HOST="${authority%%:*}"
      if [ "$authority" = "$BT_PUBLIC_HOST" ]; then
        BT_PUBLIC_PORT=""
      else
        BT_PUBLIC_PORT="${authority#*:}"
      fi
      ;;
  esac

  if [ -z "$BT_PUBLIC_HOST" ]; then
    echo "Error: BREAKTEST_PUBLIC_URL must contain a hostname" >&2
    return 1
  fi
  if [ -n "$BT_PUBLIC_PORT" ]; then
    case "$BT_PUBLIC_PORT" in
      *[!0-9]*) echo "Error: BREAKTEST_PUBLIC_URL contains an invalid port" >&2; return 1 ;;
    esac
    if [ "$BT_PUBLIC_PORT" -lt 1 ] || [ "$BT_PUBLIC_PORT" -gt 65535 ]; then
      echo "Error: BREAKTEST_PUBLIC_URL port must be between 1 and 65535" >&2
      return 1
    fi
  fi

  BT_PUBLIC_SCHEME="$scheme"
  BT_PUBLIC_URL="${scheme}://${authority}"
}

bt_is_ipv4() {
  local ip="$1"
  local a b c d extra
  case "$ip" in
    *[!0-9.]*|'') return 1 ;;
  esac
  IFS=. read -r a b c d extra <<EOF
$ip
EOF
  [ -z "${extra:-}" ] || return 1
  [ -n "${a:-}" ] && [ -n "${b:-}" ] && [ -n "${c:-}" ] && [ -n "${d:-}" ] || return 1
  [ "$a" -le 255 ] && [ "$b" -le 255 ] && [ "$c" -le 255 ] && [ "$d" -le 255 ]
}

bt_skip_netif() {
  case "$1" in
    lo|lo[0-9]|docker*|br-*|veth*|cni*|flannel*|virbr*|lxc*|awdl*|llw*|utun*|vmnet*|vmenet*|bridge*|tun*|tap*|gif*|stf*|anpi*|cbl*|ap[0-9]*)
      return 0
      ;;
  esac
  return 1
}

bt_host_is_letsencrypt_unsuitable() {
  local host="$1"
  case "$host" in
    localhost|localhost.*|*.local)
      return 0
      ;;
  esac
  bt_is_ipv4 "$host"
}

bt_list_ipv4_iface_addrs() {
  local output=""

  if command -v ip >/dev/null 2>&1; then
    output=$(ip -4 -o addr show scope global 2>/dev/null | awk '{
      gsub(/\/.*/, "", $4)
      if ($2 != "" && $4 != "") print $2, $4
    }')
  fi
  if [ -z "$output" ] && command -v ifconfig >/dev/null 2>&1; then
    current_iface=""
    output=$(
      ifconfig 2>/dev/null | while IFS= read -r line; do
        # Parenthesize patterns inside $() for the Bash 3.2 parser (macOS).
        case "$line" in
          ([A-Za-z]*:*)
            current_iface="${line%%:*}"
            current_iface="${current_iface%% *}"
            ;;
        esac
        case "$line" in
          (*[[:space:]]inet[[:space:]]*|*[[:space:]]inet[[:space:]])
            prev=""
            ipaddr=""
            for tok in $line; do
              if [ "$prev" = "inet" ]; then
                ipaddr="${tok#addr:}"
                break
              fi
              prev="$tok"
            done
            if [ -n "$current_iface" ] && [ -n "$ipaddr" ]; then
              printf '%s %s\n' "$current_iface" "$ipaddr"
            fi
            ;;
        esac
      done
    )
  fi
  if [ -n "$output" ]; then
    printf '%s\n' "$output"
  fi
}

bt_detect_emit_host() {
  local value
  value=$(printf '%s' "$1" | tr -d '\r\n ')
  [ -n "$value" ] || return 0
  case "$value" in
    localhost) ;;
    127.*|::1|localhost.*|169.254.*|*.local) return 0 ;;
  esac
  case "$BT_DETECT_SEEN" in
    *"|$value|"*) return 0 ;;
  esac
  BT_DETECT_SEEN="${BT_DETECT_SEEN}${value}|"
  printf '%s\n' "$value"
}

bt_detect_local_hosts() {
  local host iface ipaddr
  BT_DETECT_SEEN="|"

  bt_detect_emit_host "localhost"

  host=$(hostname -f 2>/dev/null || hostname 2>/dev/null || true)
  host=$(printf '%s' "$host" | tr -d '\r\n ')
  case "$host" in
    ''|localhost|localhost.*|'(none)'|*.local) ;;
    *) bt_detect_emit_host "$host" ;;
  esac

  while read -r iface ipaddr; do
    [ -n "${iface:-}" ] && [ -n "${ipaddr:-}" ] || continue
    bt_skip_netif "$iface" && continue
    bt_is_ipv4 "$ipaddr" || continue
    bt_detect_emit_host "$ipaddr"
  done <<EOF
$(bt_list_ipv4_iface_addrs </dev/null || true)
EOF
}

bt_legacy_tls_mode() {
  local ssl_set=false https_set=false ssl_value=false https_value=false
  if [ "${ENABLE_SSL+x}" = "x" ] && [ -n "${ENABLE_SSL:-}" ]; then
    ssl_set=true
    ssl_value=$(bt_env_bool ENABLE_SSL "$ENABLE_SSL") || return 1
  fi
  if [ "${ENABLE_HTTPS+x}" = "x" ] && [ -n "${ENABLE_HTTPS:-}" ]; then
    https_set=true
    https_value=$(bt_env_bool ENABLE_HTTPS "$ENABLE_HTTPS") || return 1
  fi
  if [ "$ssl_set" = true ] && [ "$https_set" = true ] && [ "$ssl_value" != "$https_value" ]; then
    echo "Error: ENABLE_SSL and ENABLE_HTTPS conflict. Set BREAKTEST_PUBLIC_URL and BREAKTEST_TLS_MODE, then remove both legacy flags." >&2
    return 1
  fi
  if { [ "$ssl_set" = true ] && [ "$ssl_value" = true ]; } || { [ "$https_set" = true ] && [ "$https_value" = true ]; }; then
    printf '%s' "letsencrypt"
  else
    printf '%s' "disabled"
  fi
}

bt_default_public_url() {
  local tls_mode="$1"
  local host="${CONTROLLER_HOST:-localhost}"
  local scheme port default_port suffix=""

  case "$host" in
    http://*|https://*) printf '%s' "${host%/}"; return ;;
  esac
  case "$tls_mode" in
    letsencrypt)
      scheme="https"; port="${HTTPS_PORT:-443}"; default_port=443 ;;
    external)
      scheme="https"; port=""; default_port=443 ;;
    *)
      scheme="http"; port="${HTTP_PORT:-80}"; default_port=80 ;;
  esac
  if [ -n "$port" ] && [ "$port" != "$default_port" ]; then
    suffix=":$port"
  fi
  printf '%s://%s%s' "$scheme" "$host" "$suffix"
}

bt_configure_public_runtime() {
  local config_file="${1:-config.env}"
  local persist="${2:-true}"
  local tls_mode="${BREAKTEST_TLS_MODE:-}"
  local public_url="${BREAKTEST_PUBLIC_URL:-}"
  local legacy_present=false legacy_mode="" backup_file=""
  local configured_entrypoints="${TRAEFIK_ENTRYPOINTS:-}"
  local configured_tls="${TRAEFIK_TLS:-}"
  local configured_cert_resolver="${TRAEFIK_CERT_RESOLVER:-}"
  local configured_frontend_rule="${TRAEFIK_FRONTEND_RULE:-}"
  local configured_backend_rule="${TRAEFIK_BACKEND_RULE:-}"
  local configured_websocket_rule="${TRAEFIK_WEBSOCKET_RULE:-}"
  local configured_pg_proxy_rule="${TRAEFIK_PG_PROXY_RULE:-}"
  local configured_grafana_rule="${TRAEFIK_GRAFANA_RULE:-}"
  local generated_entrypoints generated_tls generated_cert_resolver
  local generated_frontend_rule generated_backend_rule
  local generated_websocket_rule generated_pg_proxy_rule
  local generated_grafana_rule
  local preserve_entrypoints=false preserve_tls=false preserve_cert_resolver=false
  local preserve_frontend_rule=false preserve_backend_rule=false
  local preserve_websocket_rule=false preserve_pg_proxy_rule=false
  local preserve_grafana_rule=false
  local custom_traefik_keys=""

  if [ "${ENABLE_SSL+x}" = "x" ] || [ "${ENABLE_HTTPS+x}" = "x" ]; then
    legacy_present=true
    legacy_mode=$(bt_legacy_tls_mode) || return 1
  fi

  if [ -z "$tls_mode" ]; then
    if [ -n "$legacy_mode" ]; then
      tls_mode="$legacy_mode"
    elif [ -n "$public_url" ]; then
      case "$public_url" in
        https://*) tls_mode="external" ;;
        *) tls_mode="disabled" ;;
      esac
    else
      tls_mode="disabled"
    fi
  fi
  tls_mode=$(printf '%s' "$tls_mode" | tr '[:upper:]' '[:lower:]')
  case "$tls_mode" in
    disabled|letsencrypt|external) ;;
    *)
      echo "Error: BREAKTEST_TLS_MODE must be disabled, letsencrypt, or external; got: $tls_mode" >&2
      return 1
      ;;
  esac

  if [ -z "$public_url" ]; then
    public_url=$(bt_default_public_url "$tls_mode")
  fi
  bt_parse_public_url "$public_url" || return 1

  case "$tls_mode:$BT_PUBLIC_SCHEME" in
    disabled:http|letsencrypt:https|external:https) ;;
    disabled:*)
      echo "Error: BREAKTEST_TLS_MODE=disabled requires an http:// BREAKTEST_PUBLIC_URL; use external when an upstream proxy terminates HTTPS" >&2
      return 1
      ;;
    letsencrypt:*)
      echo "Error: BREAKTEST_TLS_MODE=letsencrypt requires an https:// BREAKTEST_PUBLIC_URL" >&2
      return 1
      ;;
    external:*)
      echo "Error: BREAKTEST_TLS_MODE=external requires an https:// BREAKTEST_PUBLIC_URL" >&2
      return 1
      ;;
  esac

  case "$tls_mode" in
    letsencrypt)
      generated_entrypoints="websecure"
      generated_tls="true"
      generated_cert_resolver="letsencrypt"
      ;;
    disabled|external)
      generated_entrypoints="web"
      generated_tls="false"
      generated_cert_resolver="letsencrypt"
      ;;
  esac

  if [ "$BT_PUBLIC_HOST" = "localhost" ]; then
    generated_frontend_rule='PathPrefix(`/`)'
    generated_backend_rule='PathPrefix(`/api`)'
    generated_websocket_rule='PathPrefix(`/ws`)'
    generated_pg_proxy_rule='PathPrefix(`/ingest`) || PathPrefix(`/upsert`)'
    generated_grafana_rule='PathPrefix(`/grafana`)'
  else
    generated_frontend_rule="Host(\`$BT_PUBLIC_HOST\`) && (PathPrefix(\`/\`))"
    generated_backend_rule="Host(\`$BT_PUBLIC_HOST\`) && (PathPrefix(\`/api\`))"
    generated_websocket_rule="Host(\`$BT_PUBLIC_HOST\`) && (PathPrefix(\`/ws\`))"
    generated_pg_proxy_rule="Host(\`$BT_PUBLIC_HOST\`) && (PathPrefix(\`/ingest\`) || PathPrefix(\`/upsert\`))"
    generated_grafana_rule="Host(\`$BT_PUBLIC_HOST\`) && PathPrefix(\`/grafana\`)"
  fi

  if [ -n "$configured_entrypoints" ] && [ "$configured_entrypoints" != "$generated_entrypoints" ]; then
    preserve_entrypoints=true
    custom_traefik_keys="TRAEFIK_ENTRYPOINTS"
  fi
  if [ -n "$configured_tls" ] && [ "$configured_tls" != "$generated_tls" ]; then
    preserve_tls=true
    custom_traefik_keys="${custom_traefik_keys:+$custom_traefik_keys, }TRAEFIK_TLS"
  fi
  if [ -n "$configured_cert_resolver" ] && [ "$configured_cert_resolver" != "$generated_cert_resolver" ]; then
    preserve_cert_resolver=true
    custom_traefik_keys="${custom_traefik_keys:+$custom_traefik_keys, }TRAEFIK_CERT_RESOLVER"
  fi
  if [ -n "$configured_frontend_rule" ] && [ "$configured_frontend_rule" != "$generated_frontend_rule" ]; then
    preserve_frontend_rule=true
    custom_traefik_keys="${custom_traefik_keys:+$custom_traefik_keys, }TRAEFIK_FRONTEND_RULE"
  fi
  if [ -n "$configured_backend_rule" ] && [ "$configured_backend_rule" != "$generated_backend_rule" ]; then
    preserve_backend_rule=true
    custom_traefik_keys="${custom_traefik_keys:+$custom_traefik_keys, }TRAEFIK_BACKEND_RULE"
  fi
  if [ -n "$configured_websocket_rule" ] && [ "$configured_websocket_rule" != "$generated_websocket_rule" ]; then
    preserve_websocket_rule=true
    custom_traefik_keys="${custom_traefik_keys:+$custom_traefik_keys, }TRAEFIK_WEBSOCKET_RULE"
  fi
  if [ -n "$configured_pg_proxy_rule" ] && [ "$configured_pg_proxy_rule" != "$generated_pg_proxy_rule" ]; then
    preserve_pg_proxy_rule=true
    custom_traefik_keys="${custom_traefik_keys:+$custom_traefik_keys, }TRAEFIK_PG_PROXY_RULE"
  fi
  if [ -n "$configured_grafana_rule" ] && [ "$configured_grafana_rule" != "$generated_grafana_rule" ]; then
    preserve_grafana_rule=true
    custom_traefik_keys="${custom_traefik_keys:+$custom_traefik_keys, }TRAEFIK_GRAFANA_RULE"
  fi

  if [ "$persist" = true ] && [ -f "$config_file" ] && { [ "$legacy_present" = true ] || [ "${BREAKTEST_PUBLIC_URL:-}" != "$BT_PUBLIC_URL" ] || [ "${BREAKTEST_TLS_MODE:-}" != "$tls_mode" ]; }; then
    backup_file="${config_file}.before-public-url.$(date +%Y%m%d%H%M%S)"
    cp "$config_file" "$backup_file"
    bt_set_env_value "$config_file" BREAKTEST_PUBLIC_URL "$BT_PUBLIC_URL"
    bt_set_env_value "$config_file" BREAKTEST_TLS_MODE "$tls_mode"
    bt_remove_env_value "$config_file" ENABLE_SSL
    bt_remove_env_value "$config_file" ENABLE_HTTPS
    bt_remove_env_value "$config_file" CONTROLLER_HOST
    [ "$preserve_entrypoints" = true ] || bt_remove_env_value "$config_file" TRAEFIK_ENTRYPOINTS
    [ "$preserve_tls" = true ] || bt_remove_env_value "$config_file" TRAEFIK_TLS
    [ "$preserve_cert_resolver" = true ] || bt_remove_env_value "$config_file" TRAEFIK_CERT_RESOLVER
    [ "$preserve_frontend_rule" = true ] || bt_remove_env_value "$config_file" TRAEFIK_FRONTEND_RULE
    [ "$preserve_backend_rule" = true ] || bt_remove_env_value "$config_file" TRAEFIK_BACKEND_RULE
    [ "$preserve_websocket_rule" = true ] || bt_remove_env_value "$config_file" TRAEFIK_WEBSOCKET_RULE
    [ "$preserve_pg_proxy_rule" = true ] || bt_remove_env_value "$config_file" TRAEFIK_PG_PROXY_RULE
    [ "$preserve_grafana_rule" = true ] || bt_remove_env_value "$config_file" TRAEFIK_GRAFANA_RULE
    echo "Migrated public endpoint settings in $config_file (backup: $backup_file)"
  fi

  BREAKTEST_PUBLIC_URL="$BT_PUBLIC_URL"
  BREAKTEST_TLS_MODE="$tls_mode"
  export BREAKTEST_PUBLIC_URL BREAKTEST_TLS_MODE

  TRAEFIK_ENTRYPOINTS="$generated_entrypoints"
  TRAEFIK_TLS="$generated_tls"
  TRAEFIK_CERT_RESOLVER="$generated_cert_resolver"
  TRAEFIK_FRONTEND_RULE="$generated_frontend_rule"
  TRAEFIK_BACKEND_RULE="$generated_backend_rule"
  TRAEFIK_WEBSOCKET_RULE="$generated_websocket_rule"
  TRAEFIK_PG_PROXY_RULE="$generated_pg_proxy_rule"
  TRAEFIK_GRAFANA_RULE="$generated_grafana_rule"
  [ "$preserve_entrypoints" = true ] && TRAEFIK_ENTRYPOINTS="$configured_entrypoints"
  [ "$preserve_tls" = true ] && TRAEFIK_TLS="$configured_tls"
  [ "$preserve_cert_resolver" = true ] && TRAEFIK_CERT_RESOLVER="$configured_cert_resolver"
  [ "$preserve_frontend_rule" = true ] && TRAEFIK_FRONTEND_RULE="$configured_frontend_rule"
  [ "$preserve_backend_rule" = true ] && TRAEFIK_BACKEND_RULE="$configured_backend_rule"
  [ "$preserve_websocket_rule" = true ] && TRAEFIK_WEBSOCKET_RULE="$configured_websocket_rule"
  [ "$preserve_pg_proxy_rule" = true ] && TRAEFIK_PG_PROXY_RULE="$configured_pg_proxy_rule"
  [ "$preserve_grafana_rule" = true ] && TRAEFIK_GRAFANA_RULE="$configured_grafana_rule"
  if [ -n "$custom_traefik_keys" ]; then
    echo "Preserving customized Traefik settings: $custom_traefik_keys"
  fi
  export TRAEFIK_ENTRYPOINTS TRAEFIK_TLS TRAEFIK_CERT_RESOLVER
  export TRAEFIK_FRONTEND_RULE TRAEFIK_BACKEND_RULE TRAEFIK_WEBSOCKET_RULE TRAEFIK_PG_PROXY_RULE
  export TRAEFIK_GRAFANA_RULE
}

bt_uses_https_compose() {
  [ "${BREAKTEST_TLS_MODE:-disabled}" = "letsencrypt" ]
}

bt_profile_contains() {
  local profiles=",${1:-},"
  local profile="$2"
  case "$profiles" in
    *,"$profile",*) return 0 ;;
    *) return 1 ;;
  esac
}

bt_append_profile() {
  local profiles="${1:-}"
  local profile="$2"
  if [ -z "$profiles" ]; then
    printf '%s' "$profile"
  else
    printf '%s,%s' "$profiles" "$profile"
  fi
}

bt_remove_profile() {
  local profiles="${1:-}"
  local remove="$2"
  local result=""
  local old_ifs="$IFS"
  local profile=""
  IFS=','
  for profile in $profiles; do
    IFS="$old_ifs"
    profile="$(printf '%s' "$profile" | xargs)"
    if [ -n "$profile" ] && [ "$profile" != "$remove" ]; then
      if [ -z "$result" ]; then
        result="$profile"
      else
        result="$result,$profile"
      fi
    fi
    IFS=','
  done
  IFS="$old_ifs"
  printf '%s' "$result"
}

bt_normalize_ip_ranges() {
  local allowlist_raw="$1"
  local setting_name="$2"
  local range=""
  local result=""

  case "$allowlist_raw" in
    \"*\") allowlist_raw="${allowlist_raw#\"}"; allowlist_raw="${allowlist_raw%\"}" ;;
    \'*\') allowlist_raw="${allowlist_raw#\'}"; allowlist_raw="${allowlist_raw%\'}" ;;
  esac

  while IFS= read -r range; do
    range=$(printf '%s' "$range" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    [ -n "$range" ] || continue
    if [[ ! "$range" =~ ^[0-9A-Fa-f:.]+(/[0-9]{1,3})?$ ]]; then
      echo "Error: invalid ${setting_name} entry '$range'. Use comma-separated IPs or CIDR ranges only." >&2
      return 1
    fi
    if [[ "$range" != */* ]]; then
      if [[ "$range" == *.* ]]; then
        range="$range/32"
      else
        range="$range/128"
      fi
    fi
    if [ -z "$result" ]; then
      result="$range"
    else
      result="$result,$range"
    fi
  done <<EOF
$(printf '%s' "$allowlist_raw" | tr ',' '\n')
EOF

  if [ -z "$result" ]; then
    echo "Error: ${setting_name} must contain at least one IP/CIDR range" >&2
    return 1
  fi

  printf '%s' "$result"
}

bt_configure_grafana_ip_allowlist() {
  local allowlist_raw="${GRAFANA_IP_ALLOWLIST:-127.0.0.1/32,::1/128}"
  local normalized=""

  normalized=$(bt_normalize_ip_ranges "$allowlist_raw" GRAFANA_IP_ALLOWLIST) || return 1

  TRAEFIK_GRAFANA_IP_ALLOWLIST="$normalized"
  export TRAEFIK_GRAFANA_IP_ALLOWLIST
  echo "Grafana IP allowlist configured: $TRAEFIK_GRAFANA_IP_ALLOWLIST" >&2
}

bt_generate_grafana_db_password() {
  openssl rand -hex 24 2>/dev/null || {
    echo "Error: openssl is required to generate the Grafana read-only database password" >&2
    return 1
  }
}

# TimescaleDB, pg-proxy and the local Grafana are only used by installations
# that already ran them. New installations write TIMESCALEDB_ENABLED=false; an
# older config.env without the setting keeps TimescaleDB when it has a
# PostgreSQL password, and the value is written so it is explicit from now on.
bt_timescaledb_enabled() {
  [ "${TIMESCALEDB_ENABLED:-true}" = true ]
}

# State of the automatic copy to BreakTest DB, as the results-migration service
# records it: done, attention, waiting, waiting_for_disk, running, retrying, or
# none before it has run. Argument: the MongoDB container.
bt_results_copy_state() {
  docker exec -e BT_DB="${MONGO_DATABASE:-breakingit}" "$1" mongosh --quiet --eval '
    const a = db.getSiblingDB("admin");
    if (!a.auth(process.env.MONGO_INITDB_ROOT_USERNAME, process.env.MONGO_INITDB_ROOT_PASSWORD)) throw new Error("MongoDB authentication failed");
    const p = db.getSiblingDB(process.env.BT_DB).config.findOne({_id: "results_migration"}, {state: 1});
    print(p && p.state ? p.state : "none");
  ' 2>/dev/null
}

# This release keeps metadata and files in the backend's embedded store. An
# installation whose data is still in MongoDB moves once, with
# migrate-to-sqlite.sh, which then writes BREAKTEST_STORE=sqlite; new
# installations start with it. Arguments: the config file, and the command
# that moves the installation.
bt_require_embedded_store() {
  grep -q '^BREAKTEST_STORE=sqlite$' "${1:-config.env}" && return 0
  cat >&2 <<TEXT
Error: this installation's metadata and files are still in MongoDB, and this
release no longer runs on MongoDB. Move them once, which also starts the new
release:

  ${2:-./migrate-to-sqlite.sh}

Nothing was changed.
TEXT
  return 1
}

bt_configure_timescaledb() {
  local config_file="${1:-config.env}"
  local persist="${2:-true}"
  local enabled=""

  if [ -n "${TIMESCALEDB_ENABLED:-}" ]; then
    enabled=$(bt_env_bool TIMESCALEDB_ENABLED "$TIMESCALEDB_ENABLED") || return 1
  else
    case "${POSTGRES_PASSWORD:-}" in
      ''|CHANGE_ME) enabled=false ;;
      *) enabled=true ;;
    esac
  fi
  if [ "$persist" = true ] && [ -f "$config_file" ] &&
     ! grep -q "^TIMESCALEDB_ENABLED=${enabled}\$" "$config_file"; then
    bt_set_env_value "$config_file" TIMESCALEDB_ENABLED "$enabled"
  fi
  TIMESCALEDB_ENABLED="$enabled"
  export TIMESCALEDB_ENABLED

  if [ "$enabled" = true ]; then
    case "${POSTGRES_PASSWORD:-}" in
      ''|CHANGE_ME)
        POSTGRES_PASSWORD=$(openssl rand -hex 24 2>/dev/null) || {
          echo "Error: openssl is required to generate the PostgreSQL password" >&2
          return 1
        }
        if [ "$persist" = true ] && [ -f "$config_file" ]; then
          bt_set_env_value "$config_file" POSTGRES_PASSWORD "$POSTGRES_PASSWORD"
        fi
        export POSTGRES_PASSWORD
        ;;
    esac
    if ! bt_profile_contains "${COMPOSE_PROFILES:-}" timescaledb; then
      COMPOSE_PROFILES="$(bt_append_profile "${COMPOSE_PROFILES:-}" timescaledb)"
      if [ "$persist" = true ] && [ -f "$config_file" ]; then
        bt_set_env_value "$config_file" COMPOSE_PROFILES "$COMPOSE_PROFILES"
      fi
    fi
  elif bt_profile_contains "${COMPOSE_PROFILES:-}" timescaledb; then
    COMPOSE_PROFILES="$(bt_remove_profile "${COMPOSE_PROFILES:-}" timescaledb)"
    if [ "$persist" = true ] && [ -f "$config_file" ]; then
      bt_set_env_value "$config_file" COMPOSE_PROFILES "$COMPOSE_PROFILES"
    fi
  fi
  export COMPOSE_PROFILES
}

bt_configure_grafana_profile() {
  local config_file="${1:-config.env}"
  local persist="${2:-true}"
  local grafana_enabled=false

  if bt_env_truthy GRAFANA_ENABLED "${GRAFANA_ENABLED:-false}"; then
    grafana_enabled=true
    # The bundled Grafana only reads TimescaleDB.
    if ! bt_timescaledb_enabled; then
      echo "Warning: GRAFANA_ENABLED=true is ignored because TIMESCALEDB_ENABLED=false; the local Grafana only reads TimescaleDB." >&2
      grafana_enabled=false
    fi
  fi

  if [ "$grafana_enabled" = true ]; then
    case "${GRAFANA_ADMIN_PASSWORD:-}" in
      ''|CHANGE_ME)
        echo "Error: GRAFANA_ENABLED=true requires GRAFANA_ADMIN_PASSWORD" >&2
        return 1
        ;;
    esac
    bt_configure_grafana_ip_allowlist || return 1

    GRAFANA_MONITORING_DB_USER="${GRAFANA_MONITORING_DB_USER:-graf_breaktest_monitoring_ro}"
    case "${GRAFANA_MONITORING_DB_PASSWORD:-}" in
      ''|CHANGE_ME)
        GRAFANA_MONITORING_DB_PASSWORD=$(bt_generate_grafana_db_password) || return 1
        if [ "$persist" = true ] && [ -f "$config_file" ]; then
          bt_set_env_value "$config_file" GRAFANA_MONITORING_DB_USER "$GRAFANA_MONITORING_DB_USER"
          bt_set_env_value "$config_file" GRAFANA_MONITORING_DB_PASSWORD "$GRAFANA_MONITORING_DB_PASSWORD"
        fi
        echo "Generated Grafana read-only database credentials in $config_file" >&2
        ;;
    esac
    export GRAFANA_MONITORING_DB_USER GRAFANA_MONITORING_DB_PASSWORD

    if [ "${BREAKTEST_TLS_MODE:-disabled}" = "external" ]; then
      if [ -z "${TRAEFIK_TRUSTED_PROXY_IPS:-}" ]; then
        echo "Error: external TLS with Grafana requires TRAEFIK_TRUSTED_PROXY_IPS for trusted X-Forwarded-For handling" >&2
        return 1
      fi
      TRAEFIK_TRUSTED_PROXY_IPS=$(bt_normalize_ip_ranges "$TRAEFIK_TRUSTED_PROXY_IPS" TRAEFIK_TRUSTED_PROXY_IPS) || return 1
      TRAEFIK_GRAFANA_IP_STRATEGY_DEPTH=1
    else
      TRAEFIK_GRAFANA_IP_STRATEGY_DEPTH=0
    fi
    export TRAEFIK_TRUSTED_PROXY_IPS TRAEFIK_GRAFANA_IP_STRATEGY_DEPTH

    if ! bt_profile_contains "${COMPOSE_PROFILES:-}" "grafana"; then
      COMPOSE_PROFILES="$(bt_append_profile "${COMPOSE_PROFILES:-}" "grafana")"
      if [ "$persist" = true ] && [ -f "$config_file" ]; then
        bt_set_env_value "$config_file" COMPOSE_PROFILES "$COMPOSE_PROFILES"
      fi
    fi
  else
    TRAEFIK_GRAFANA_IP_ALLOWLIST="${TRAEFIK_GRAFANA_IP_ALLOWLIST:-127.0.0.1/32,::1/128}"
    TRAEFIK_GRAFANA_IP_STRATEGY_DEPTH=0
    export TRAEFIK_GRAFANA_IP_ALLOWLIST TRAEFIK_GRAFANA_IP_STRATEGY_DEPTH
    if bt_profile_contains "${COMPOSE_PROFILES:-}" "grafana"; then
      COMPOSE_PROFILES="$(bt_remove_profile "${COMPOSE_PROFILES:-}" "grafana")"
      if [ "$persist" = true ] && [ -f "$config_file" ]; then
        bt_set_env_value "$config_file" COMPOSE_PROFILES "$COMPOSE_PROFILES"
      fi
    fi
  fi
  export COMPOSE_PROFILES
}

bt_docker_socket_candidates() {
  local seen="|"
  local context_host=""

  _bt_emit_socket_candidate() {
    local path="$1"
    [ -n "$path" ] || return 0
    case "$seen" in
      *"|$path|"*) return 0 ;;
    esac
    seen="${seen}${path}|"
    printf '%s\n' "$path"
  }

  # Prefer the daemon-visible socket. Docker Desktop and Colima expose a Unix
  # socket on the macOS client, but bind-mounts are evaluated inside the VM,
  # where the engine socket is /var/run/docker.sock.
  _bt_emit_socket_candidate "${LOAD_GENERATOR_DOCKER_SOCKET:-}"
  _bt_emit_socket_candidate "/var/run/docker.sock"
  case "${DOCKER_HOST:-}" in
    unix://*) _bt_emit_socket_candidate "${DOCKER_HOST#unix://}" ;;
  esac
  context_host=$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null || true)
  case "$context_host" in
    unix://*) _bt_emit_socket_candidate "${context_host#unix://}" ;;
  esac
}

# Resolve the per-service image versions. Older bundles only contain
# BREAKTEST_VERSION, so fall back to it. A BREAKTEST_VERSION in config.env is
# still a global rollback override and intentionally wins over bundle values.
bt_apply_image_version_overrides() {
  local config_file="${1:-config.env}"
  local version="${BREAKTEST_VERSION:-}"

  export BREAKTEST_BACKEND_VERSION="${BREAKTEST_BACKEND_VERSION:-$version}"
  export BREAKTEST_FRONTEND_VERSION="${BREAKTEST_FRONTEND_VERSION:-$version}"
  export BREAKTEST_PG_PROXY_VERSION="${BREAKTEST_PG_PROXY_VERSION:-$version}"
  export BREAKTEST_AI_ASSISTANT_VERSION="${BREAKTEST_AI_ASSISTANT_VERSION:-$version}"
  export BREAKTEST_LOADGENERATOR_VERSION="${BREAKTEST_LOADGENERATOR_VERSION:-$version}"
  export BREAKTEST_DB_VERSION="${BREAKTEST_DB_VERSION:-$version}"

  if grep -q '^BREAKTEST_VERSION=..*' "$config_file"; then
    export BREAKTEST_BACKEND_VERSION="$version"
    export BREAKTEST_FRONTEND_VERSION="$version"
    export BREAKTEST_PG_PROXY_VERSION="$version"
    export BREAKTEST_AI_ASSISTANT_VERSION="$version"
    export BREAKTEST_LOADGENERATOR_VERSION="$version"
    export BREAKTEST_DB_VERSION="$version"
  fi
  export BREAKTEST_DB_MIGRATION_REPOSITORY
  BREAKTEST_DB_MIGRATION_REPOSITORY=$(bt_db_migration_repository "$BREAKTEST_DB_VERSION")
}

# Releases up to 26.12.1 shipped the results copier's runtime in the
# breaktest-db image itself; later releases publish breaktest-db-migration.
# A rollback to such a release must keep using the image it published. Only
# release versions are matched: candidates (26.12.0-rc.N) and other tags are
# built from the current source and publish the migration image.
bt_db_migration_repository() {
  local version="${1:-}" year month patch
  if [[ "$version" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
    year=$((10#${BASH_REMATCH[1]})) month=$((10#${BASH_REMATCH[2]})) patch=$((10#${BASH_REMATCH[3]}))
    if (( year < 26 || (year == 26 && (month < 12 || (month == 12 && patch <= 1))) )); then
      printf 'breaktest-db'
      return 0
    fi
  fi
  printf 'breaktest-db-migration'
}

# Only the load generator image is used to probe. The probe runs a shell
# inside the image, and an arbitrary local image may have no shell at all.
bt_loadgenerator_probe_image() {
  local registry="${BREAKTEST_IMAGE_REGISTRY:-breakingit}"
  local version="${BREAKTEST_LOADGENERATOR_VERSION:-${BREAKTEST_VERSION:-}}"
  local lg_image="${registry}/breaktest-loadgenerator:${version}"
  local image=""

  if [ -n "$version" ] && docker image inspect "$lg_image" >/dev/null 2>&1; then
    printf '%s' "$lg_image"
    return 0
  fi
  image=$(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null \
    | awk '!/<none>/ && /breaktest-loadgenerator:/ { print; exit }')
  if [ -n "$image" ]; then
    printf '%s' "$image"
    return 0
  fi
  return 1
}

bt_docker_socket_mount_works() {
  local socket="$1"
  local image="$2"

  [ -n "$socket" ] && [ -n "$image" ] || return 1
  docker image inspect "$image" >/dev/null 2>&1 || return 1
  # The bind source is resolved by the daemon, not by this shell, so the only
  # honest check runs inside a container. `docker create` is not enough: it
  # accepts any source path, and the daemon materialises a directory for a
  # missing one at start time. That makes create succeed for a macOS client
  # path that is invisible inside a Docker Desktop or Colima VM, which is
  # precisely the case this probe exists to catch.
  docker run --rm --network none --entrypoint /bin/sh \
    -v "${socket}:/breaktest-socket-probe:ro" "$image" \
    -c 'test -S /breaktest-socket-probe' >/dev/null 2>&1
}

bt_select_mountable_docker_socket() {
  local image="${1:-}"
  local socket=""

  BT_DOCKER_SOCKET_TRIES=""
  BT_SELECTED_DOCKER_SOCKET=""
  while IFS= read -r socket; do
    [ -n "$socket" ] || continue
    if [ -n "$BT_DOCKER_SOCKET_TRIES" ]; then
      BT_DOCKER_SOCKET_TRIES="${BT_DOCKER_SOCKET_TRIES}, ${socket}"
    else
      BT_DOCKER_SOCKET_TRIES="$socket"
    fi
    if [ -n "$image" ]; then
      if bt_docker_socket_mount_works "$socket" "$image"; then
        BT_SELECTED_DOCKER_SOCKET="$socket"
        return 0
      fi
      continue
    fi
    # No probe image yet, which is the normal case during install.sh before
    # the first pull. Accept an explicitly configured socket, or the
    # daemon-side default that is correct inside Docker Desktop and Colima
    # VMs. start.sh and upgrade.sh re-run the real probe after pulling.
    if [ -n "${LOAD_GENERATOR_DOCKER_SOCKET:-}" ] && [ "$socket" = "$LOAD_GENERATOR_DOCKER_SOCKET" ]; then
      BT_SELECTED_DOCKER_SOCKET="$socket"
      return 0
    fi
    case "$socket" in
      /var/run/docker.sock|/run/docker.sock)
        BT_SELECTED_DOCKER_SOCKET="$socket"
        return 0
        ;;
    esac
  done <<EOF
$(bt_docker_socket_candidates)
EOF
  return 1
}

bt_container_mode_unavailable_reason() {
  echo "Container mode is preferred because each JMeter or K6 test runs in its own workload container."
  echo "It is not usable here because the Docker socket cannot be bind-mounted into a container."
  if [ -n "${BT_DOCKER_SOCKET_TRIES:-}" ]; then
    echo "Tried: $BT_DOCKER_SOCKET_TRIES"
  fi
  echo "On Docker Desktop or Colima, the mountable socket is usually /var/run/docker.sock inside the VM, not the macOS client path from docker context inspect."
}

bt_choose_loadgenerator_run_mode() {
  local probe_image=""
  local docker_socket=""

  probe_image=$(bt_loadgenerator_probe_image || true)
  if [ -z "$probe_image" ]; then
    echo "No local BreakTest load-generator image is available yet; preferring container mode for the initial configuration." >&2
    echo "start.sh will pull the image, verify the Docker socket mount, and fall back to process mode if needed." >&2
    printf '%s' "container"
    return 0
  fi
  if bt_select_mountable_docker_socket "$probe_image"; then
    docker_socket="$BT_SELECTED_DOCKER_SOCKET"
    echo "Local load generator will use container mode (isolated JMeter/K6 workloads)." >&2
    echo "Docker socket: $docker_socket" >&2
    printf '%s' "container"
    return 0
  fi
  bt_container_mode_unavailable_reason >&2
  echo "Using process mode instead. Tests will run inside the load generator process." >&2
  printf '%s' "process"
}

bt_configure_loadgenerator_identity() {
  local config_file="${1:-}"
  local host_uid=""
  local host_gid=""
  local default_uid="1000"
  local default_gid="1000"
  local target_uid="${LOAD_GENERATOR_UID:-}"
  local target_gid="${LOAD_GENERATOR_GID:-}"

  host_uid=$(id -u)
  host_gid=$(id -g)

  # Docker Desktop mediates bind-mount permissions, so keep the image's
  # native identity on macOS. Native Linux bind mounts use numeric ownership;
  # an unprivileged installation must therefore run as the invoking user.
  if [ "$(uname -s)" != "Darwin" ] && [ "$host_uid" -ne 0 ]; then
    default_uid="$host_uid"
    default_gid="$host_gid"
  fi

  target_uid="${target_uid:-$default_uid}"
  target_gid="${target_gid:-$default_gid}"
  case "$target_uid" in
    ''|*[!0-9]*)
      echo "Error: LOAD_GENERATOR_UID must be numeric (got '$target_uid')." >&2
      return 1
      ;;
  esac
  case "$target_gid" in
    ''|*[!0-9]*)
      echo "Error: LOAD_GENERATOR_GID must be numeric (got '$target_gid')." >&2
      return 1
      ;;
  esac

  LOAD_GENERATOR_UID="$target_uid"
  LOAD_GENERATOR_GID="$target_gid"
  export LOAD_GENERATOR_UID LOAD_GENERATOR_GID

  if [ -n "$config_file" ] && [ -f "$config_file" ]; then
    bt_set_env_value "$config_file" LOAD_GENERATOR_UID "$LOAD_GENERATOR_UID"
    bt_set_env_value "$config_file" LOAD_GENERATOR_GID "$LOAD_GENERATOR_GID"
  fi
}

bt_prepare_loadgenerator_files_directory() {
  local files_dir="${1:-loadgenerator/files}"
  local target_uid=""
  local target_gid=""
  local metadata=""
  local owner_uid=""
  local owner_gid=""
  local mode=""
  local owner_permissions=0
  local group_permissions=0
  local other_permissions=0

  bt_configure_loadgenerator_identity || return 1
  target_uid="$LOAD_GENERATOR_UID"
  target_gid="$LOAD_GENERATOR_GID"

  if ! mkdir -p "$files_dir"; then
    echo "Error: Could not create load generator files directory: $files_dir" >&2
    return 1
  fi

  # A root-run installer would otherwise leave this bind mount owned by root
  # while the loadgenerator runs as its configured non-root UID/GID.
  if [ "$(id -u)" -eq 0 ]; then
    if ! chown -R "${target_uid}:${target_gid}" "$files_dir"; then
      echo "Error: Could not set load generator files ownership to ${target_uid}:${target_gid}: $files_dir" >&2
      return 1
    fi
    if ! chmod u+rwx "$files_dir"; then
      echo "Error: Could not make load generator files directory writable: $files_dir" >&2
      return 1
    fi
  fi

  metadata=$(stat -c '%u %g %a' "$files_dir" 2>/dev/null || stat -f '%u %g %Lp' "$files_dir" 2>/dev/null || true)
  read -r owner_uid owner_gid mode <<EOF
$metadata
EOF
  case "$mode" in
    ''|*[!0-7]*)
      echo "Error: Could not inspect load generator files permissions: $files_dir" >&2
      return 1
      ;;
  esac

  owner_permissions=$(( (8#$mode / 64) % 8 ))
  group_permissions=$(( (8#$mode / 8) % 8 ))
  other_permissions=$(( 8#$mode % 8 ))

  if { [ "$owner_uid" = "$target_uid" ] && [ $((owner_permissions & 3)) -eq 3 ]; } ||
     { [ "$owner_gid" = "$target_gid" ] && [ $((group_permissions & 3)) -eq 3 ]; } ||
     [ $((other_permissions & 3)) -eq 3 ]; then
    return 0
  fi

  # Docker Desktop mediates bind mounts instead of applying the host numeric
  # UID directly, so the invoking user's writability is the useful check there.
  if [ "$(uname -s)" = "Darwin" ] && [ -w "$files_dir" ]; then
    return 0
  fi

  echo "Error: Load generator files directory is not writable by UID/GID ${target_uid}:${target_gid}: $files_dir" >&2
  echo "Fix it with: sudo chown -R ${target_uid}:${target_gid} '$files_dir' && sudo chmod u+rwx '$files_dir'" >&2
  return 1
}

bt_wait_for_loadgenerator_socket() {
  local attempt
  for attempt in 1 2 3 4; do
    if bt_select_mountable_docker_socket "$1"; then
      return 0
    fi
    if [ "$attempt" -lt 4 ]; then
      echo "Docker socket probe failed (attempt $attempt of 4). Retrying in 2 seconds." >&2
      sleep 2
    fi
  done
  return 1
}

bt_prepare_loadgenerator() {
  local run_mode="${LOAD_GENERATOR_RUN_MODE:-container}"
  local docker_gid="${LOAD_GENERATOR_DOCKER_GID:-}"
  local docker_socket=""
  local probe_image=""

  if ! bt_profile_contains "${COMPOSE_PROFILES:-}" "loadgenerator"; then
    return 0
  fi

  bt_configure_loadgenerator_identity config.env || return 1
  bt_prepare_loadgenerator_files_directory loadgenerator/files || return 1

  export LOAD_GENERATOR_DOCKER_FALLBACK=false
  case "$run_mode" in
    container)
      probe_image=$(bt_loadgenerator_probe_image || true)
      if bt_wait_for_loadgenerator_socket "$probe_image"; then
        docker_socket="$BT_SELECTED_DOCKER_SOCKET"
        if [ -z "${HOST_TESTPLAN_PATH:-}" ]; then
          HOST_TESTPLAN_PATH="$(pwd -P)/loadgenerator/files"
        fi
        case "$HOST_TESTPLAN_PATH" in
          /*) ;;
          *)
            echo "Error: HOST_TESTPLAN_PATH must be an absolute host path in container mode: $HOST_TESTPLAN_PATH" >&2
            return 1
            ;;
        esac
        if [ -z "$docker_gid" ]; then
          docker_gid=$(stat -c '%g' "$docker_socket" 2>/dev/null || stat -f '%g' "$docker_socket" 2>/dev/null || true)
        fi
        LOAD_GENERATOR_RUN_MODE="container"
        LOAD_GENERATOR_DOCKER_SOCKET="$docker_socket"
        LOAD_GENERATOR_DOCKER_GID="${docker_gid:-0}"
        export HOST_TESTPLAN_PATH LOAD_GENERATOR_RUN_MODE LOAD_GENERATOR_DOCKER_SOCKET LOAD_GENERATOR_DOCKER_GID
        echo "Load generator mode: container (test files: $HOST_TESTPLAN_PATH, docker socket: $docker_socket)"
        return 0
      fi
      bt_container_mode_unavailable_reason >&2
      echo "Falling back to process mode so the stack can start." >&2
      LOAD_GENERATOR_DOCKER_FALLBACK=true
      LOAD_GENERATOR_RUN_MODE="process"
      export LOAD_GENERATOR_RUN_MODE
      echo "Load generator mode: process"
      ;;
    process)
      LOAD_GENERATOR_RUN_MODE="process"
      export LOAD_GENERATOR_RUN_MODE
      echo "Load generator mode: process"
      ;;
    *)
      echo "Error: LOAD_GENERATOR_RUN_MODE must be 'container' or 'process', got: $run_mode" >&2
      return 1
      ;;
  esac
}

# BreakTest DB is required on every self-host installation. A config.env that
# disabled it (or predates the setting) is switched on before
# bt_prepare_breaktest_db runs. The source dev stack does not call this.
bt_require_breaktest_db() {
  local config_file="${1:-config.env}"
  local current="${BREAKTEST_DB_ENABLED:-}"
  if [ -n "$current" ] && [ "$(bt_breaktest_db_enabled_value 2>/dev/null || true)" != true ]; then
    echo "Note: BREAKTEST_DB_ENABLED=$current is no longer supported; BreakTest DB is always enabled. Setting BREAKTEST_DB_ENABLED=true in $config_file." >&2
  fi
  if [ -f "$config_file" ] && ! grep -q '^BREAKTEST_DB_ENABLED=true$' "$config_file"; then
    bt_set_env_value "$config_file" BREAKTEST_DB_ENABLED true
  fi
  if [ -f "$config_file" ]; then
    bt_remove_env_value "$config_file" BREAKTEST_DB_APPLICATION_PREVIEW
  fi
  BREAKTEST_DB_ENABLED=true
  export BREAKTEST_DB_ENABLED
}

# Producer routes are public, administrative routes stay internal.
bt_prepare_breaktest_db() {
  local enabled
  enabled=$(bt_breaktest_db_enabled_value) || return 1
  # Persist the normalised flag in place of the former preview flag, so Compose and
  # the source-built backend (which reads config.env directly) see the same value.
  if [ -f config.env ] && { grep -q '^BREAKTEST_DB_APPLICATION_PREVIEW=' config.env ||
      { grep -q '^BREAKTEST_DB_ENABLED=' config.env && [ "${BREAKTEST_DB_ENABLED:-}" != "$enabled" ]; }; }; then
    bt_set_env_value config.env BREAKTEST_DB_ENABLED "$enabled"
    bt_remove_env_value config.env BREAKTEST_DB_APPLICATION_PREVIEW
  fi
  BREAKTEST_DB_ENABLED=$enabled
  export BREAKTEST_DB_ENABLED
  if [ -n "${BREAKTEST_DB_DATA_PATH:-}" ]; then
    case "$BREAKTEST_DB_DATA_PATH" in
      /*) ;;
      *) echo 'Error: BREAKTEST_DB_DATA_PATH must be an absolute existing directory.' >&2; return 1 ;;
    esac
    if [ "$BREAKTEST_DB_DATA_PATH" = / ] || [ ! -d "$BREAKTEST_DB_DATA_PATH" ] || [[ "$BREAKTEST_DB_DATA_PATH" == *:* ]]; then
      echo 'Error: BREAKTEST_DB_DATA_PATH must be an existing dedicated directory, not /, and contain no colon. Prepare it for UID/GID 1000 before starting.' >&2
      return 1
    fi
    export BREAKTEST_DB_DATA_PATH
  fi
  if [ "$enabled" != true ]; then return 0; fi
  if [ -z "${BREAKTEST_DB_ADMIN_TOKEN:-}" ]; then
    BREAKTEST_DB_ADMIN_TOKEN=$(openssl rand -hex 32) || return 1
    bt_set_env_value config.env BREAKTEST_DB_ADMIN_TOKEN "$BREAKTEST_DB_ADMIN_TOKEN"
  fi
  if [ "${#BREAKTEST_DB_ADMIN_TOKEN}" -lt 32 ]; then
    echo 'Error: BREAKTEST_DB_ADMIN_TOKEN must contain at least 32 characters.' >&2
    return 1
  fi
  if ! bt_profile_contains "${COMPOSE_PROFILES:-}" breaktest-db; then
    COMPOSE_PROFILES="$(bt_append_profile "${COMPOSE_PROFILES:-}" breaktest-db)"
  fi
  # Saved like the TimescaleDB profile, so Compose run from a new shell (backups,
  # docker compose ps/logs) sees the same services; results-migration needs it.
  if [ -f config.env ] && ! grep -q "^COMPOSE_PROFILES=${COMPOSE_PROFILES}\$" config.env; then
    bt_set_env_value config.env COMPOSE_PROFILES "$COMPOSE_PROFILES"
  fi
  export BREAKTEST_DB_ADMIN_TOKEN COMPOSE_PROFILES
}
