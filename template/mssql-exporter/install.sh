#!/usr/bin/env bash
# Install, update or roll back mssql_exporter (burningalchemist/sql_exporter)
# on this host using files in this package directory.
#
# Usage: sudo ./install.sh [--update | --rollback] [--dry-run]
#   (none)      install or reconfigure; prompts, saved values offered as defaults
#   --update    no prompts: reuse saved settings, refresh binary/queries/unit
#   --rollback  undo the last run that changed something
#   --dry-run   show what would happen, change nothing
#
# Settings are saved in /etc/mssql_exporter/install.env (root, 0600).
# Pre-set TARGET_IP_MAIN, TARGET_IP_BACKUP, MSSQL_SA_USER, MSSQL_ENCRYPT or
# MSSQL_TRUST_CERT to skip those prompts.
# See README.md ("Update, change config, roll back") for how changes are applied.

set -euo pipefail

VERSION="0.24.0"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIST_DIR="${DIST_DIR:-$SCRIPT_DIR/dist}"
ROOT="${INSTALL_ROOT:-}"
BINARY="$ROOT/usr/local/bin/mssql_exporter"
CONFIG_DIR="$ROOT/etc/mssql_exporter"
SERVICE_USER=mssql_exporter
SERVICE=mssql_exporter.service
RENDERED_CONFIG="$CONFIG_DIR/config.yml"
CONFIG_TEMPLATE="$CONFIG_DIR/config.yml.tmpl"
UNIT="$ROOT/etc/systemd/system/$SERVICE"
SETTINGS="$CONFIG_DIR/install.env"
CREATED_LIST="$CONFIG_DIR/rollback-created.list"
SETTING_KEYS=(TARGET_IP_MAIN TARGET_IP_BACKUP MSSQL_SA_USER MSSQL_SA_PASSWORD MSSQL_ENCRYPT MSSQL_TRUST_CERT)
MANAGED=("$BINARY" "$RENDERED_CONFIG" "$CONFIG_TEMPLATE" "$UNIT" "$SETTINGS")
CHANGED=()

MODE=install
DRY_RUN=false
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true ;;
    --update | --rollback)
      [[ "$MODE" == install || "$MODE" == "${arg#--}" ]] || { echo "Use only one of --update / --rollback." >&2; exit 2; }
      MODE="${arg#--}" ;;
    -h | --help) sed -n '2,/^$/{s/^# \{0,1\}//;p;}' "$0"; exit 0 ;;
    *) echo "Unknown option: $arg (see --help)" >&2; exit 2 ;;
  esac
done

run() {
  if $DRY_RUN; then
    printf '[dry-run] %s\n' "$*"
  else
    "$@"
  fi
}

# --- offline binary ------------------------------------------------------------
require_local_archive() {
  local archive="$1"
  if [[ ! -r "$archive" ]]; then
    echo "Required offline archive is missing: $archive" >&2
    echo "On a connected workstation, run template/prepare-offline.sh mssql-exporter and copy the mssql-exporter folder." >&2
    return 1
  fi
  # SHA256SUMS ships in the package and holds the pinned upstream hash.
  if [[ ! -r "$SCRIPT_DIR/SHA256SUMS" ]]; then
    echo "Pinned checksum file is missing: $SCRIPT_DIR/SHA256SUMS" >&2
    return 1
  fi
  (cd "$DIST_DIR" && sha256sum -c "$SCRIPT_DIR/SHA256SUMS")
}

install_local_binary() {
  local archive="$1"
  local extracted_dir="$2"
  local binary_name="$3"
  local destination="$4"

  if $DRY_RUN; then
    printf '[dry-run] extract %s and install %s/%s -> %s\n' \
      "$archive" "$extracted_dir" "$binary_name" "$destination"
    return 0
  fi

  (
    local tmp
    tmp="$(mktemp -d)"
    trap 'rm -rf -- "$tmp"' EXIT
    tar -xzf "$archive" -C "$tmp"
    install -m 0755 "$tmp/$extracted_dir/$binary_name" "$destination"
  )
}

# --- rendering -----------------------------------------------------------------
# Substitute ${VAR} placeholders from the environment (no envsubst needed).
render() {
  local content="$1" var pattern
  content="$(cat "$content"; printf x)"
  content="${content%x}"
  for var in TARGET_IP_MAIN TARGET_IP_BACKUP MSSQL_SA_USER MSSQL_SA_PASSWORD MSSQL_ENCRYPT MSSQL_TRUST_CERT; do
    [[ -n "${!var+x}" ]] || continue
    pattern='${'"$var"'}'
    content=${content//"$pattern"/"${!var}"}
  done
  printf '%s' "$content"
}

uri_encode() {
  local value="$1"
  local encoded="" char byte hex i
  local LC_ALL=C

  for ((i = 0; i < ${#value}; i++)); do
    char="${value:i:1}"
    case "$char" in
      [a-zA-Z0-9._~-]) encoded+="$char" ;;
      *)
        # printf yields a signed value for bytes >= 0x80; mask to one byte
        # before formatting so non-ASCII characters encode as %C3, not %FFFF...C3.
        printf -v byte '%d' "'$char"
        printf -v hex '%02X' "$((byte & 0xFF))"
        encoded+="%$hex"
        ;;
    esac
  done
  printf '%s' "$encoded"
}

# --- saved settings ------------------------------------------------------------
load_settings() {
  local key value
  if [[ ! -r "$SETTINGS" ]]; then
    import_old_install
    return 0
  fi
  while IFS='=' read -r key value; do
    case " ${SETTING_KEYS[*]} " in
      *" $key "*) [[ -n "$key" ]] && printf -v "SAVED_$key" '%s' "$value" ;;
    esac
  done < "$SETTINGS"
  # Install.env files written before the TLS settings were saved: keep whatever
  # the running config uses instead of silently switching to the defaults.
  if [[ -z "${SAVED_MSSQL_ENCRYPT:-}" || -z "${SAVED_MSSQL_TRUST_CERT:-}" ]]; then
    import_tls_from_config
  fi
  return 0
}

# --- import from an older install ----------------------------------------------
# Hosts installed before install.env existed: read the values back from what the
# old install left behind. Anything that cannot be read cleanly stays unset, so
# --update stops and asks for a plain run instead of guessing.
uri_decode() {
  local value="$1" pattern='^([A-Za-z0-9._~-]|%[0-9A-Fa-f]{2})*$'
  [[ "$value" =~ $pattern ]] || return 1
  printf '%b' "${value//%/\\x}"
}

valid_address() {
  [[ "$1" =~ ^[A-Za-z0-9._-]+(:[0-9]+)?$ ]]
}

# read_dsn FILE KEY: split the sqlserver:// URL of target KEY into DSN_* parts.
read_dsn() {
  local line dsn userinfo rest query
  line="$(grep -m1 -E "^[[:space:]]*$2:[[:space:]]*\"sqlserver://" "$1" 2>/dev/null)" || return 1
  dsn="${line#*sqlserver://}"
  dsn="${dsn%%\"*}"
  userinfo="${dsn%@*}"
  rest="${dsn##*@}"
  DSN_USER="${userinfo%%:*}"
  DSN_PASSWORD="${userinfo#*:}"
  DSN_ADDRESS="${rest%%\?*}"
  query="${rest#*\?}"
  DSN_DATABASE=""
  if [[ "&$query" == *"&database="* ]]; then
    DSN_DATABASE="${query#*database=}"
    DSN_DATABASE="${DSN_DATABASE%%&*}"
  fi
}

# Take the TLS settings from the running config so an upgrade does not change
# them behind the operator's back (older installs used encrypt=disable).
import_tls_from_config() {
  local value
  [[ -r "$RENDERED_CONFIG" ]] || return 0
  value="$(grep -m1 -oE 'encrypt=[a-zA-Z]+' "$RENDERED_CONFIG" 2>/dev/null)" || value=""
  value="${value#encrypt=}"
  [[ -z "$value" || -n "${SAVED_MSSQL_ENCRYPT:-}" ]] || SAVED_MSSQL_ENCRYPT="$value"
  value="$(grep -m1 -oE 'TrustServerCertificate=[a-zA-Z]+' "$RENDERED_CONFIG" 2>/dev/null)" || value=""
  value="${value#TrustServerCertificate=}"
  [[ -z "$value" || -n "${SAVED_MSSQL_TRUST_CERT:-}" ]] || SAVED_MSSQL_TRUST_CERT="$value"
  return 0
}

# Two layouts: this installer (URI-encoded login in config.yml) and the
# legacy kit (raw login in mssql_exporter.env, envsubst at start).
import_old_install() {
  local env_file="$CONFIG_DIR/mssql_exporter.env" file key value user="" password="" found=""
  if [[ -r "$env_file" ]]; then
    while IFS='=' read -r key value; do
      value="${value%\"}"
      value="${value#\"}"
      case "$key" in
        MSSQL_SA_USER) user="$value" ;;
        MSSQL_SA_PASSWORD) password="$value" ;;
      esac
    done < "$env_file"
  fi
  for file in "$RENDERED_CONFIG" "$CONFIG_TEMPLATE"; do
    read_dsn "$file" db1 || continue
    if valid_address "$DSN_ADDRESS"; then SAVED_TARGET_IP_MAIN="$DSN_ADDRESS"; found+=" TARGET_IP_MAIN"; fi
    [[ -n "$user" ]] || user="$(uri_decode "$DSN_USER")" || user=""
    [[ -n "$password" ]] || password="$(uri_decode "$DSN_PASSWORD")" || password=""
    if read_dsn "$file" db2 && valid_address "$DSN_ADDRESS"; then SAVED_TARGET_IP_BACKUP="$DSN_ADDRESS"; found+=" TARGET_IP_BACKUP"; fi
    break
  done
  if [[ -n "$user" ]]; then SAVED_MSSQL_SA_USER="$user"; found+=" MSSQL_SA_USER"; fi
  if [[ -n "$password" ]]; then SAVED_MSSQL_SA_PASSWORD="$password"; found+=" MSSQL_SA_PASSWORD"; fi
  import_tls_from_config
  [[ -z "$found" ]] || echo "No $SETTINGS yet; read from the existing install:$found"
  return 0
}

# ask VAR "prompt" fallback [secret]
# Non-secret env value wins; --update takes the saved value; otherwise prompt
# with the saved value (or fallback) as the default.
ask() {
  local var="$1" prompt="$2" fallback="$3" secret="${4:-}" saved_var="SAVED_$1" saved reply default
  saved="${!saved_var:-}"
  [[ -z "$secret" && -n "${!var:-}" ]] && return 0
  if [[ "$MODE" == update ]]; then
    [[ -n "$saved" ]] || { echo "No saved $var in $SETTINGS; run sudo ./install.sh once without --update." >&2; exit 1; }
    printf -v "$var" '%s' "$saved"
    return 0
  fi
  default="${saved:-$fallback}"
  if [[ -n "$secret" ]]; then
    read -r -s -p "$prompt${saved:+ (Enter keeps the saved one)}: " reply
    printf '\n'
  else
    read -r -p "$prompt${default:+ [$default]}: " reply
  fi
  printf -v "$var" '%s' "${reply:-$default}"
}

# --- staged swap and rollback --------------------------------------------------
discard_staged() {
  local f
  for f in "${MANAGED[@]}"; do rm -f -- "$f.new" "$f.tmp"; done
}

# Copy next to the target, then rename: atomic, and works on a running binary.
replace_file() {
  cp -p -- "$1" "$2.tmp"
  mv -f -- "$2.tmp" "$2"
}

# Move each staged <file>.new that differs into place. Old versions become
# <file>.bak, files that did not exist yet are listed in $CREATED_LIST, so
# --rollback undoes exactly this run. A run with no differences keeps the
# previous backups.
apply_staged() {
  local f
  CHANGED=()
  for f in "${MANAGED[@]}"; do
    [[ -e "$f.new" ]] || continue
    if [[ -e "$f" ]] && cmp -s -- "$f.new" "$f"; then
      rm -f -- "$f.new"
    else
      CHANGED+=("$f")
    fi
  done
  ((${#CHANGED[@]})) || return 0
  for f in "${MANAGED[@]}"; do rm -f -- "$f.bak"; done
  : > "$CREATED_LIST"
  for f in "${CHANGED[@]}"; do
    if [[ -e "$f" ]]; then
      cp -p -- "$f" "$f.bak"
    else
      printf '%s\n' "$f" >> "$CREATED_LIST"
    fi
    mv -f -- "$f.new" "$f"
    echo "updated $f"
  done
}

was_created() {
  [[ -r "$CREATED_LIST" ]] && grep -Fxq -- "$1" "$CREATED_LIST"
}

restore_backups() {
  local f restored=false
  for f in "${MANAGED[@]}"; do
    if [[ -e "$f.bak" ]]; then
      if $DRY_RUN; then echo "[dry-run] would restore $f from $f.bak"; else replace_file "$f.bak" "$f"; echo "restored $f"; fi
      restored=true
    elif was_created "$f" && [[ -e "$f" ]]; then
      if $DRY_RUN; then
        echo "[dry-run] would remove $f (created by the last change)"
      else
        [[ "$f" == "$UNIT" ]] && {
          systemctl disable --now "$SERVICE" 2>/dev/null || true
          # The unit is going away, so its scrape restriction goes with it.
          rm -f -- "$ROOT/etc/systemd/system/$SERVICE.d/10-ip-allow.conf"
          rmdir -- "$ROOT/etc/systemd/system/$SERVICE.d" 2>/dev/null || true
        }
        rm -f -- "$f"
        echo "removed $f (created by the last change)"
      fi
      restored=true
    fi
  done
  $restored
}

wait_healthy() {
  local i
  for i in 1 2 3 4 5 6; do
    sleep 2
    systemctl is-active --quiet "$SERVICE" || return 1
  done
}

do_rollback() {
  restore_backups || { echo "Nothing to roll back (no .bak files in place)." >&2; return 1; }
  $DRY_RUN && return 0
  systemctl daemon-reload
  if [[ -e "$UNIT" ]]; then
    systemctl restart "$SERVICE"
    wait_healthy || { echo "$SERVICE is not running after the rollback; see journalctl -u $SERVICE -n 50" >&2; return 1; }
    echo "Rolled back; $SERVICE is running."
  else
    echo "Rolled back a first install; $SERVICE is removed."
  fi
}

# --- network exposure ----------------------------------------------------------
# Restrict who can reach this exporter (it has no authentication of its own).
# PROMETHEUS_ALLOW: comma-separated IPs/CIDRs of the Prometheus server(s); asked
# for when unset and running in a terminal. Applied as a systemd drop-in with
# IPAddressDeny=any + IPAddressAllow, which filters ALL of the unit's traffic, so
# any address the exporter itself must reach is passed as extra arguments.
# Empty PROMETHEUS_ALLOW keeps an existing drop-in, or leaves the port open.
apply_ip_allow() {
  local unit="$1"; shift
  local dropin="$ROOT/etc/systemd/system/$unit.d/10-ip-allow.conf"
  local allow="${PROMETHEUS_ALLOW:-}" addr list=""

  if [[ -z "$allow" && -t 0 && "$MODE" == install ]]; then
    read -r -p "Prometheus server IP(s)/CIDR(s) allowed to scrape, comma-separated (empty = anyone): " allow
  fi
  allow="${allow//,/ }"
  if [[ -z "${allow// /}" ]]; then
    if [[ -f "$dropin" ]]; then
      echo "Keeping the existing scrape restriction in $dropin"
    else
      echo "WARNING: PROMETHEUS_ALLOW not set: $unit is reachable by anyone who can reach this host." >&2
    fi
    return 0
  fi

  local -a addrs
  read -r -a addrs <<< "$allow"
  for addr in "${addrs[@]}" "$@"; do
    if [[ ! "$addr" =~ ^[0-9A-Fa-f:.]+(/[0-9]{1,3})?$ ]]; then
      echo "Not an IP address or CIDR: $addr" >&2
      exit 1
    fi
    list+=" $addr"
  done

  if $DRY_RUN; then
    printf '[dry-run] write %s: IPAddressDeny=any, IPAddressAllow=localhost%s\n' "$dropin" "$list"
  else
    mkdir -p "$(dirname "$dropin")"
    printf '[Service]\nIPAddressDeny=any\nIPAddressAllow=localhost%s\n' "$list" > "$dropin"
    chmod 0644 "$dropin"
    echo "Restricted $unit to localhost$list"
  fi

  # systemd only enforces this with eBPF on a cgroup v2 (unified or hybrid)
  # hierarchy, from v235. Elsewhere it is silently ignored: say so.
  local sd_version
  sd_version="$(systemctl --version 2>/dev/null | awk 'NR==1 {print $2}')"
  if [[ ! "$sd_version" =~ ^[0-9]+$ ]] || ((sd_version < 235)) ||
     { [[ "$(stat -fc %T /sys/fs/cgroup 2>/dev/null)" != cgroup2fs ]] && [[ ! -d /sys/fs/cgroup/unified ]]; }; then
    echo "WARNING: this host's systemd cannot enforce IPAddressAllow (needs systemd >= 235 and cgroup v2)." >&2
    echo "         Restrict the port with the host firewall instead (firewalld/iptables)." >&2
  fi
}

# --- main ----------------------------------------------------------------------
for command_name in tar install systemctl sha256sum cmp; do
  command -v "$command_name" >/dev/null 2>&1 || { echo "Required host command not found: $command_name" >&2; exit 1; }
done

if [[ "$MODE" == rollback ]]; then
  do_rollback
  exit $?
fi

ARCHIVE="$DIST_DIR/sql_exporter-${VERSION}.linux-amd64.tar.gz"
CURRENT_VERSION="$("$BINARY" --version 2>&1 | head -1 || true)"
if [[ "$CURRENT_VERSION" != *"$VERSION"* ]]; then
  require_local_archive "$ARCHIVE"
fi

if [[ "$MODE" == install && ! -t 0 ]]; then
  echo "Run ./install.sh from a terminal (it prompts for the SQL login), or use --update to reuse saved settings." >&2
  exit 1
fi

load_settings

# TLS for the SQL connection. encrypt=true keeps the login and query results off
# the wire in clear text. The certificate is not validated by default because
# most SQL Servers use a self-signed one; set MSSQL_TRUST_CERT=false once the
# server has a certificate this host trusts. MSSQL_ENCRYPT=disable is only for
# servers that cannot do TLS 1.2 (SQL Server 2008 without updates).
MSSQL_ENCRYPT="${MSSQL_ENCRYPT:-${SAVED_MSSQL_ENCRYPT:-true}}"
MSSQL_TRUST_CERT="${MSSQL_TRUST_CERT:-${SAVED_MSSQL_TRUST_CERT:-true}}"
case "$MSSQL_ENCRYPT" in true|disable) ;; *)
  echo "MSSQL_ENCRYPT must be true or disable." >&2; exit 1 ;; esac
case "$MSSQL_TRUST_CERT" in true|false) ;; *)
  echo "MSSQL_TRUST_CERT must be true or false." >&2; exit 1 ;; esac
if [[ "$MSSQL_ENCRYPT" != true ]]; then
  echo "WARNING: MSSQL_ENCRYPT=disable sends the SQL login without TLS." >&2
elif [[ "$MSSQL_TRUST_CERT" == true ]]; then
  echo "NOTE: the SQL connection is encrypted, but the server certificate is NOT validated" >&2
  echo "      (TrustServerCertificate=true), so an active man-in-the-middle is not detected." >&2
  echo "      Once the server certificate (or its CA) is trusted on this host, re-run with" >&2
  echo "      MSSQL_TRUST_CERT=false." >&2
fi
export MSSQL_ENCRYPT MSSQL_TRUST_CERT

echo "Use a dedicated read-only monitoring login (VIEW SERVER STATE), not sa."
ask TARGET_IP_MAIN "MSSQL main address (IP[:port])" ""
ask TARGET_IP_BACKUP "MSSQL backup address (IP[:port])" ""
# The address goes into the DSN verbatim; default port 1433.
for var in TARGET_IP_MAIN TARGET_IP_BACKUP; do
  [[ -n "${!var}" ]] || { echo "$var cannot be empty" >&2; exit 1; }
  [[ "${!var}" == *:* ]] || printf -v "$var" '%s:1433' "${!var}"
  [[ "${!var}" =~ ^[A-Za-z0-9._-]+:[0-9]+$ ]] || { echo "$var must be IP or IP:port." >&2; exit 1; }
done
ask MSSQL_SA_USER "MSSQL username" ""
ask MSSQL_SA_PASSWORD "MSSQL password" "" secret
: "${MSSQL_SA_USER:?MSSQL username cannot be empty}"
: "${MSSQL_SA_PASSWORD:?MSSQL password cannot be empty}"

echo "== mssql_exporter $MODE (main $TARGET_IP_MAIN, backup $TARGET_IP_BACKUP) =="

if $DRY_RUN; then
  [[ "$CURRENT_VERSION" == *"$VERSION"* ]] || echo "[dry-run] would stage binary $VERSION -> $BINARY.new"
  echo "[dry-run] would stage $RENDERED_CONFIG.new, $CONFIG_TEMPLATE.new, $UNIT.new, $SETTINGS.new and run -config.check on the new config"
  echo "[dry-run] would move changed files into place (old ones kept as .bak) and restart only if something changed"
  echo "[dry-run] would apply the PROMETHEUS_ALLOW IP restriction to $SERVICE"
  exit 0
fi

if ! id "$SERVICE_USER" &>/dev/null; then
  run useradd --system --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
fi

trap discard_staged EXIT
discard_staged
run mkdir -p "$CONFIG_DIR"

CHECK_BINARY="$BINARY"
if [[ "$CURRENT_VERSION" == *"$VERSION"* ]]; then
  echo "mssql_exporter $VERSION already installed, skipping binary install"
else
  install_local_binary "$ARCHIVE" "sql_exporter-${VERSION}.linux-amd64" sql_exporter "$BINARY.new"
  CHECK_BINARY="$BINARY.new"
fi

(
  umask 077
  for key in "${SETTING_KEYS[@]}"; do printf '%s=%s\n' "$key" "${!key}"; done > "$SETTINGS.new"
)

# These values are inserted into sqlserver:// URLs in config.yml.tmpl.
MSSQL_SA_USER="$(uri_encode "$MSSQL_SA_USER")"
MSSQL_SA_PASSWORD="$(uri_encode "$MSSQL_SA_PASSWORD")"
export TARGET_IP_MAIN TARGET_IP_BACKUP MSSQL_SA_USER MSSQL_SA_PASSWORD
(
  umask 077
  install -m 0600 -o "$SERVICE_USER" -g "$SERVICE_USER" /dev/null "$RENDERED_CONFIG.new"
  render "$SCRIPT_DIR/config.yml.tmpl" > "$RENDERED_CONFIG.new"
)
unset MSSQL_SA_USER MSSQL_SA_PASSWORD
# Keep an unrendered copy for reference; the legacy kit's import reads it too.
(
  umask 027
  install -m 0640 -o "$SERVICE_USER" -g "$SERVICE_USER" /dev/null "$CONFIG_TEMPLATE.new"
  cat "$SCRIPT_DIR/config.yml.tmpl" > "$CONFIG_TEMPLATE.new"
)
render "$SCRIPT_DIR/mssql_exporter.service.tmpl" > "$UNIT.new"

if ! "$CHECK_BINARY" -config.check -config.file "$RENDERED_CONFIG.new"; then
  echo "mssql_exporter rejected the new config; nothing was changed. Fix the addresses or credentials and re-run." >&2
  exit 1
fi

apply_staged
# The exporter must also reach both databases: allow them too (port stripped).
apply_ip_allow "$SERVICE" "${TARGET_IP_MAIN%%:*}" "${TARGET_IP_BACKUP%%:*}"
systemctl daemon-reload
systemctl enable --quiet "$SERVICE"

if ((${#CHANGED[@]} == 0)) && systemctl is-active --quiet "$SERVICE"; then
  echo "No changes; $SERVICE left running."
else
  systemctl restart "$SERVICE"
  if ! wait_healthy; then
    echo "$SERVICE did not stay up after the restart." >&2
    if ((${#CHANGED[@]})); then
      echo "Rolling back the files changed by this run..." >&2
      do_rollback || true
    fi
    echo "See: journalctl -u $SERVICE -n 50" >&2
    exit 1
  fi
fi

echo "Done. Check: curl -s localhost:9399/metrics | grep '^mssql_'"
