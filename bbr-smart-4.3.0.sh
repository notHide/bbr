#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'
export PATH="/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"
umask 022

APP_NAME="bbr-smart"
APP_VERSION="4.3.0"

CONF_DIR="/etc/sysctl.d"
CONF_FILE="${CONF_DIR}/90-${APP_NAME}.conf"
STATE_DIR="/var/lib/${APP_NAME}"
BACKUP_ROOT="/var/backups/${APP_NAME}"
LATEST_BACKUP_FILE="${STATE_DIR}/latest-backup"
REPORT_FILE="${STATE_DIR}/last-report.txt"
LOCK_FILE=""

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;36m'
BOLD='\033[1m'
PLAIN='\033[0m'

TTY_INTERACTIVE="false"
if [[ -t 0 && -t 1 ]]; then
  TTY_INTERACTIVE="true"
fi

if [[ "$TTY_INTERACTIVE" != "true" ]]; then
  RED=''; GREEN=''; YELLOW=''; BLUE=''; BOLD=''; PLAIN=''
fi

MODE="apply"
DRY_RUN="false"
QUIET="false"
LIVE_QDISC="true"
AUTO_REBOOT="true"
if [[ "$TTY_INTERACTIVE" != "true" ]]; then
  AUTO_REBOOT="false"
fi
AUTO_REBOOT_DELAY=15
FIX_CONFLICTS="false"

PROBE_HOSTS=("cloudflare.com" "deb.debian.org" "www.microsoft.com")
HTTPS_URLS=("https://cloudflare.com" "https://deb.debian.org" "https://www.microsoft.com")

OS_ID="unknown"
OS_VERSION="unknown"
OS_PRETTY="unknown"
VIRT_TYPE="unknown"
IS_CONTAINER="false"

ROUTE_FAMILY="none"
IFACE=""
GATEWAY=""
LINK_STATE="unknown"
MTU=""
IPV4_ADDRS=""
IPV6_ADDRS=""

ROOT_QDISC="unknown"
LEAF_QDISCS=""
DEFAULT_QDISC="unknown"
CC_CURRENT="unknown"
CC_AVAILABLE=""
HAS_BBR="false"

MEM_KB=0
MEM_MIB=0
CPU_COUNT=1

RX_DROPPED=0
TX_DROPPED=0
RX_ERRORS=0
TX_ERRORS=0

DNS_NAMESERVERS=0
DNS_OK="unknown"
IP_OK="unknown"
HTTPS_OK="unknown"

CONNTRACK_COUNT=0
CONNTRACK_MAX=0
CONNTRACK_BUCKETS=0
CONNTRACK_RATIO=0

FILE_NR_USED=0
FILE_MAX_CURRENT=0
FILE_RATIO=0
NR_OPEN_CURRENT=0

CUR_RMEM_MAX=0
CUR_WMEM_MAX=0
CUR_SOMAXCONN=0
CUR_SYN_BACKLOG=0
CUR_NETDEV_BACKLOG=0
CUR_FILE_MAX=0
CUR_TCP_RMEM_MIN=4096
CUR_TCP_RMEM_DEF=131072
CUR_TCP_RMEM_MAX=0
CUR_TCP_WMEM_MIN=4096
CUR_TCP_WMEM_DEF=16384
CUR_TCP_WMEM_MAX=0

TARGET_RMEM_MAX=""
TARGET_WMEM_MAX=""
TARGET_TCP_RMEM=""
TARGET_TCP_WMEM=""
TARGET_SOMAXCONN=""
TARGET_SYN_BACKLOG=""
TARGET_NETDEV_BACKLOG=""
TARGET_FILE_MAX=""
TARGET_CONNTRACK_MAX=""
TARGET_CC=""
TARGET_DEFAULT_QDISC=""
TARGET_TCP_MTU_PROBING="1"
TARGET_TCP_MODERATE_RCVBUF="1"

BACKUP_DIR=""
BACKUP_SYSCTL_TSV=""
BACKUP_PREV_CONF=""
BACKUP_MANIFEST=""
PRE_LIVE_ROOT_QDISC=""
PRE_LIVE_QDISC_RESTORE=""
LIVE_QDISC_CHANGED="false"
PRE_APPLY_IFACE=""
PRE_APPLY_CC_CURRENT=""
PRE_APPLY_DEFAULT_QDISC=""
PRE_APPLY_ROOT_QDISC=""
PRE_APPLY_LEAF_QDISCS=""
REBOOT_REQUIRED="false"
REBOOT_REASONS=()
CHANGE_SUMMARY_LINES=()
CHANGE_SUMMARY_ITEMS=()

ISSUES=()
WARNINGS=()
ACTIONS=()
CONF_LINES=()
CHANGED_KEYS=()

SYSCTL_SOURCE_ORDER=()
SYSCTL_CONFLICTS=()
SYSCTL_CONFLICT_FILES=()
BACKUP_CONFLICT_MAP=""
CONFLICTS_FIXED="false"
CONFLICTS_FIXED_COUNT=0

log() {
  local level="$1"; shift
  local color="$PLAIN"
  case "$level" in
    INFO) color="$BLUE" ;;
    OK) color="$GREEN" ;;
    WARN) color="$YELLOW" ;;
    FAIL) color="$RED" ;;
  esac
  if [[ "$QUIET" == "false" ]]; then
    printf '%b[%s]%b %s\n' "$color" "$level" "$PLAIN" "$*"
  fi
}

info() { log INFO "$@"; }
ok() { log OK "$@"; }
warn() { log WARN "$@"; }
fail() { log FAIL "$@"; }

die() {
  fail "$*"
  exit 1
}

on_error() {
  local exit_code="$?"
  fail "执行失败（line=${1:-unknown}, exit=${exit_code}）: ${BASH_COMMAND:-unknown}"
  exit "$exit_code"
}
trap 'on_error "$LINENO"' ERR

run() {
  if [[ "$DRY_RUN" == "true" ]]; then
    printf '+ %q ' "$@"
    printf '\n'
    return 0
  fi
  "$@"
}

have_cmd() { command -v "$1" >/dev/null 2>&1; }

require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "该命令需要 root 权限。"
}

root_maybe_required() {
  case "$MODE" in
    apply|rollback)
      [[ "$DRY_RUN" == "true" ]] || require_root
      ;;
    menu)
      require_root
      ;;
  esac
}

need_cmd() {
  have_cmd "$1" || die "缺少必要命令: $1"
}

resolve_lock_file() {
  if [[ -n "$LOCK_FILE" ]]; then
    return 0
  fi

  if [[ -n "${XDG_RUNTIME_DIR:-}" && -d "${XDG_RUNTIME_DIR:-}" && -w "${XDG_RUNTIME_DIR:-}" ]]; then
    LOCK_FILE="${XDG_RUNTIME_DIR}/${APP_NAME}.lock"
  elif [[ -d /run && -w /run ]]; then
    LOCK_FILE="/run/${APP_NAME}.lock"
  else
    LOCK_FILE="/tmp/${APP_NAME}.lock"
  fi
}

lock_self() {
  if ! have_cmd flock; then
    add_warning "系统缺少 flock，已跳过并发保护。"
    return 0
  fi

  resolve_lock_file
  exec 9>"$LOCK_FILE" || die "无法创建锁文件: ${LOCK_FILE}"
  flock -n 9 || die "已有另一个 ${APP_NAME} 实例在运行。"
}

sysctl_path() {
  local key="$1"
  printf '/proc/sys/%s' "${key//./\/}"
}

sysctl_exists() {
  [[ -e "$(sysctl_path "$1")" ]]
}

sysctl_writable() {
  [[ -w "$(sysctl_path "$1")" ]]
}

sysctl_get() {
  local key="$1"
  sysctl -n "$key" 2>/dev/null || true
}

sysctl_set_best_effort() {
  local key="$1" value="$2" context="${3:-}" output=""

  if [[ "$DRY_RUN" == "true" ]]; then
    printf '+ sysctl -w %q=%q\n' "$key" "$value"
    return 0
  fi

  if ! output="$(sysctl -w "$key=$value" 2>&1 >/dev/null)"; then
    output="$(squash_inline_text "$output")"
    if [[ -n "$context" ]]; then
      add_warning "${context}: ${key}=${value} 即时写入失败: ${output}"
    else
      add_warning "sysctl ${key}=${value} 即时写入失败: ${output}"
    fi
    return 0
  fi

  output="$(squash_inline_text "$output")"
  if [[ -n "$output" ]]; then
    if [[ -n "$context" ]]; then
      add_warning "${context}: ${key}=${value} 内核返回信息: ${output}"
    else
      add_warning "sysctl ${key}=${value} 内核返回信息: ${output}"
    fi
  fi
}

is_integer() {
  [[ "${1:-}" =~ ^[0-9]+$ ]]
}

max_int() {
  local a="${1:-0}" b="${2:-0}"
  (( a > b )) && printf '%s\n' "$a" || printf '%s\n' "$b"
}

min_int() {
  local a="${1:-0}" b="${2:-0}"
  (( a < b )) && printf '%s\n' "$a" || printf '%s\n' "$b"
}

join_by() {
  local sep="$1"; shift || true
  local out=""
  local first="true"
  local item
  for item in "$@"; do
    if [[ "$first" == "true" ]]; then
      out="$item"
      first="false"
    else
      out+="$sep$item"
    fi
  done
  printf '%s' "$out"
}

add_issue() { ISSUES+=("$1"); }
add_warning() { WARNINGS+=("$1"); }
add_action() { ACTIONS+=("$1"); }

warning_exists() {
  local needle="$1" item
  for item in "${WARNINGS[@]-}"; do
    [[ "$item" == "$needle" ]] && return 0
  done
  return 1
}

action_exists() {
  local needle="$1" item
  for item in "${ACTIONS[@]-}"; do
    [[ "$item" == "$needle" ]] && return 0
  done
  return 1
}

array_contains() {
  local needle="$1"; shift || true
  local item
  for item in "$@"; do
    [[ "$item" == "$needle" ]] && return 0
  done
  return 1
}

escape_ere() {
  printf '%s' "${1:-}" | sed -e 's/[][(){}.^$*+?|\\/]/\\&/g'
}

squash_inline_text() {
  local text="${1:-}" max_len="${2:-240}"
  text="${text//$'\r'/ }"
  text="${text//$'\n'/ ; }"
  while [[ "$text" == *"  "* ]]; do
    text="${text//  / }"
  done
  if (( ${#text} > max_len )); then
    text="${text:0:max_len-3}..."
  fi
  printf '%s' "$text"
}

display_value() {
  local value="${1:-}" fallback="${2:-未设置}"
  if [[ -n "$value" ]]; then
    printf '%s' "$value"
  else
    printf '%s' "$fallback"
  fi
}

capture_pre_apply_state() {
  PRE_APPLY_IFACE="$IFACE"
  PRE_APPLY_CC_CURRENT="$CC_CURRENT"
  PRE_APPLY_DEFAULT_QDISC="$DEFAULT_QDISC"
  PRE_APPLY_ROOT_QDISC="$ROOT_QDISC"
  PRE_APPLY_LEAF_QDISCS="$LEAF_QDISCS"
}

planned_value_for_key() {
  local key="$1" line
  for line in "${CONF_LINES[@]}"; do
    if [[ "$line" == "${key} = "* ]]; then
      printf '%s\n' "${line#${key} = }"
      return 0
    fi
  done
  return 1
}

reset_sysctl_conflicts() {
  SYSCTL_CONFLICTS=()
  SYSCTL_CONFLICT_FILES=()
}

list_sysctl_sources() {
  local base file dir priority
  local -A selected_paths=()
  local -A selected_priorities=()
  local -a sorted_bases=()

  while IFS='|' read -r dir priority; do
    [[ -d "$dir" ]] || continue
    while IFS= read -r -d '' file; do
      base="$(basename "$file")"
      if [[ -z "${selected_priorities[$base]:-}" || ${selected_priorities[$base]} -lt $priority ]]; then
        selected_priorities["$base"]="$priority"
        selected_paths["$base"]="$file"
      fi
    done < <(find "$dir" -maxdepth 1 -type f -name '*.conf' -print0 2>/dev/null)
  done <<'EOF'
/etc/sysctl.d|50
/run/sysctl.d|40
/usr/local/lib/sysctl.d|30
/usr/lib/sysctl.d|20
/lib/sysctl.d|10
EOF

  base="$(basename "$CONF_FILE")"
  selected_priorities["$base"]="50"
  selected_paths["$base"]="$CONF_FILE"

  mapfile -t sorted_bases < <(printf '%s\n' "${!selected_paths[@]}" | LC_ALL=C sort)

  SYSCTL_SOURCE_ORDER=()
  for base in "${sorted_bases[@]}"; do
    SYSCTL_SOURCE_ORDER+=("${selected_paths[$base]}")
  done
  if [[ -f /etc/sysctl.conf ]]; then
    SYSCTL_SOURCE_ORDER+=("/etc/sysctl.conf")
  fi
}

sysctl_source_index() {
  local target="$1" idx
  for idx in "${!SYSCTL_SOURCE_ORDER[@]}"; do
    if [[ "${SYSCTL_SOURCE_ORDER[$idx]}" == "$target" ]]; then
      printf '%s\n' "$idx"
      return 0
    fi
  done
  return 1
}

extract_sysctl_key_lines() {
  local file="$1" key="$2" key_re
  [[ -f "$file" ]] || return 0
  key_re="$(escape_ere "$key")"
  awk -v key_re="$key_re" '
    /^[[:space:]]*#/ { next }
    {
      raw=$0
      line=$0
      sub(/[[:space:]]*#.*/, "", line)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
      if (line == "") {
        next
      }
      if (line ~ "^" key_re "[[:space:]]*=") {
        value=line
        sub("^" key_re "[[:space:]]*=[[:space:]]*", "", value)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
        print FNR "\t" value "\t" raw
      }
    }
  ' "$file"
}

scan_sysctl_conflicts() {
  local emit_messages="${1:-true}"
  local conf_index=-1 idx key planned src line_no value raw

  reset_sysctl_conflicts
  list_sysctl_sources
  conf_index="$(sysctl_source_index "$CONF_FILE" 2>/dev/null || printf '%s' '-1')"

  for key in "${CHANGED_KEYS[@]-}"; do
    planned="$(planned_value_for_key "$key" 2>/dev/null || true)"
    [[ -n "$planned" ]] || continue

    for idx in "${!SYSCTL_SOURCE_ORDER[@]}"; do
      src="${SYSCTL_SOURCE_ORDER[$idx]}"
      [[ "$src" == "$CONF_FILE" ]] && continue
      (( idx > conf_index )) || continue

      while IFS=$'\t' read -r line_no value raw; do
        [[ -n "$line_no" ]] || continue
        [[ "$value" == "$planned" ]] && continue
        SYSCTL_CONFLICTS+=("${key}"$'\t'"${planned}"$'\t'"${src}"$'\t'"${line_no}"$'\t'"${value}")
        if ! array_contains "$src" "${SYSCTL_CONFLICT_FILES[@]-}"; then
          SYSCTL_CONFLICT_FILES+=("$src")
        fi
      done < <(extract_sysctl_key_lines "$src" "$key")
    done
  done

  if [[ "$emit_messages" == "true" && ${#SYSCTL_CONFLICTS[@]} -gt 0 ]]; then
    add_issue "检测到 ${#SYSCTL_CONFLICTS[@]} 处后置 sysctl 定义会在重启后覆盖 ${CONF_FILE} 中的配置。"
    if [[ "$MODE" == "apply" && "$FIX_CONFLICTS" != "true" ]]; then
      add_action "如需自动注释这些覆盖项，请使用 --fix-conflicts 重新执行 apply。"
    fi
  fi
}

backup_conflict_files() {
  local file rel backup_path

  [[ "$DRY_RUN" == "true" ]] && return 0
  [[ ${#SYSCTL_CONFLICT_FILES[@]} -gt 0 ]] || return 0

  BACKUP_CONFLICT_MAP="${BACKUP_DIR}/conflict-files.tsv"
  : > "$BACKUP_CONFLICT_MAP"

  for file in "${SYSCTL_CONFLICT_FILES[@]}"; do
    [[ -f "$file" ]] || continue
    rel="${file#/}"
    backup_path="${BACKUP_DIR}/conflict-backups/${rel}"
    mkdir -p "$(dirname "$backup_path")"
    cp -a "$file" "$backup_path"
    printf '%s\t%s\n' "$file" "$backup_path" >> "$BACKUP_CONFLICT_MAP"
  done
}

comment_selected_lines_in_file() {
  local file="$1" targets_csv="$2" tmp_file

  [[ -f "$file" ]] || return 0
  tmp_file="$(mktemp)"

  awk -v targets_csv="$targets_csv" -v prefix="# ${APP_NAME} conflict-suppressed: " '
    BEGIN {
      count = split(targets_csv, items, ",")
      for (i = 1; i <= count; i++) {
        if (items[i] != "") {
          wanted[items[i]] = 1
        }
      }
    }
    {
      if (wanted[FNR]) {
        sub(/^[[:space:]]*/, "", $0)
        print prefix $0
      } else {
        print
      }
    }
  ' "$file" > "$tmp_file"

  if [[ "$DRY_RUN" == "true" ]]; then
    info "DRY RUN：将注释 ${file} 中的冲突行: ${targets_csv}"
    rm -f "$tmp_file"
    return 0
  fi

  install -m 0644 "$tmp_file" "$file"
  rm -f "$tmp_file"
}

fix_sysctl_conflicts() {
  local entry key planned file line_no value targets
  local -A file_targets=()

  [[ ${#SYSCTL_CONFLICTS[@]} -gt 0 ]] || return 0

  if [[ "$DRY_RUN" != "true" ]]; then
    backup_conflict_files
  fi

  CONFLICTS_FIXED="false"
  CONFLICTS_FIXED_COUNT=0

  for entry in "${SYSCTL_CONFLICTS[@]}"; do
    IFS=$'\t' read -r key planned file line_no value <<< "$entry"
    [[ -n "$file" && -n "$line_no" ]] || continue
    if [[ -n "${file_targets[$file]:-}" ]]; then
      file_targets["$file"]+=",${line_no}"
    else
      file_targets["$file"]="${line_no}"
    fi
  done

  for file in "${!file_targets[@]}"; do
    targets="${file_targets[$file]}"
    if [[ "$DRY_RUN" != "true" && ! -w "$file" ]]; then
      add_warning "冲突文件 ${file} 当前不可写，无法自动注释其覆盖项。"
      continue
    fi
    comment_selected_lines_in_file "$file" "$targets"
    IFS=',' read -r -a __target_lines <<< "$targets"
    CONFLICTS_FIXED_COUNT=$(( CONFLICTS_FIXED_COUNT + ${#__target_lines[@]} ))
    CONFLICTS_FIXED="true"
  done

  if [[ "$CONFLICTS_FIXED" == "true" ]]; then
    if [[ "$DRY_RUN" == "true" ]]; then
      add_action "DRY RUN：若实际执行，将自动注释 ${CONFLICTS_FIXED_COUNT} 处后置 sysctl 覆盖项。"
    else
      add_action "已自动注释 ${CONFLICTS_FIXED_COUNT} 处后置 sysctl 覆盖项，避免重启后被其他配置反向覆盖。"
    fi
  fi
}

append_change_summary_line() {
  local label="$1" before="$2" after="$3"
  local before_text after_text rendered
  before_text="$(display_value "$before")"
  after_text="$(display_value "$after")"
  if [[ "$before_text" == "$after_text" ]]; then
    rendered="${label}: ${after_text} (未变化)"
  else
    rendered="${label}: ${before_text} -> ${after_text}"
  fi
  CHANGE_SUMMARY_LINES+=("$rendered")
  CHANGE_SUMMARY_ITEMS+=("$rendered")
}

qdisc_leaves_are_all_fq() {
  local leaves="${1:-}" leaf
  [[ -n "$leaves" ]] || return 1
  local IFS=','
  read -r -a leaf_list <<< "$leaves"
  for leaf in "${leaf_list[@]}"; do
    [[ -n "$leaf" ]] || continue
    [[ "$leaf" == "fq" ]] || return 1
  done
  return 0
}

build_change_summary() {
  CHANGE_SUMMARY_LINES=()
  CHANGE_SUMMARY_ITEMS=()

  local iface_label before after key planned
  iface_label="$(display_value "${IFACE:-$PRE_APPLY_IFACE}" "未检测到")"

  if [[ "$DRY_RUN" == "true" ]]; then
    planned="$(planned_value_for_key net.ipv4.tcp_congestion_control 2>/dev/null || printf '%s' "$PRE_APPLY_CC_CURRENT")"
    append_change_summary_line "net.ipv4.tcp_congestion_control" "$PRE_APPLY_CC_CURRENT" "$planned"
    planned="$(planned_value_for_key net.core.default_qdisc 2>/dev/null || printf '%s' "$PRE_APPLY_DEFAULT_QDISC")"
    append_change_summary_line "net.core.default_qdisc" "$PRE_APPLY_DEFAULT_QDISC" "$planned"
    append_change_summary_line "实时 root qdisc(${iface_label})" "$PRE_APPLY_ROOT_QDISC" "$PRE_APPLY_ROOT_QDISC"
    append_change_summary_line "实时 leaf qdisc(${iface_label})" "$PRE_APPLY_LEAF_QDISCS" "$PRE_APPLY_LEAF_QDISCS"

    if (( ${#CHANGED_KEYS[@]} > 0 )); then
      for key in "${CHANGED_KEYS[@]}"; do
        case "$key" in
          net.ipv4.tcp_congestion_control|net.core.default_qdisc)
            continue
            ;;
        esac
        before="$(sysctl_get "$key")"
        planned="$(planned_value_for_key "$key" 2>/dev/null || true)"
        [[ -n "$planned" ]] || continue
        [[ "$before" == "$planned" ]] && continue
        append_change_summary_line "$key" "$before" "$planned"
      done
    fi
    return 0
  fi

  append_change_summary_line "net.ipv4.tcp_congestion_control" "$PRE_APPLY_CC_CURRENT" "$CC_CURRENT"
  append_change_summary_line "net.core.default_qdisc" "$PRE_APPLY_DEFAULT_QDISC" "$DEFAULT_QDISC"
  append_change_summary_line "实时 root qdisc(${iface_label})" "$PRE_APPLY_ROOT_QDISC" "$ROOT_QDISC"
  append_change_summary_line "实时 leaf qdisc(${iface_label})" "$PRE_APPLY_LEAF_QDISCS" "$LEAF_QDISCS"

  [[ -r "$BACKUP_SYSCTL_TSV" ]] || return 0
  while IFS=$'\t' read -r key before; do
    [[ -z "$key" || "$key" == \#* ]] && continue
    case "$key" in
      net.ipv4.tcp_congestion_control|net.core.default_qdisc)
        continue
        ;;
    esac
    after="$(sysctl_get "$key")"
    [[ "$before" == "$after" ]] && continue
    append_change_summary_line "$key" "$before" "$after"
  done < "$BACKUP_SYSCTL_TSV"
}

print_change_summary() {
  local title="变更摘要" item
  [[ "$DRY_RUN" == "true" ]] && title="计划变更摘要"

  printf '\n%b%s%b\n' "$BOLD" "$title" "$PLAIN"
  if (( ${#CHANGE_SUMMARY_LINES[@]} == 0 )); then
    printf '  - 本次没有需要展示的参数变更。\n'
    return 0
  fi

  for item in "${CHANGE_SUMMARY_LINES[@]}"; do
    printf '  - %s\n' "$item"
  done
}

evaluate_reboot_requirement() {
  REBOOT_REQUIRED="false"
  REBOOT_REASONS=()

  [[ "$DRY_RUN" == "true" ]] && return 0
  [[ "$IS_CONTAINER" == "false" ]] || return 0
  [[ -n "$IFACE" ]] || return 0
  [[ "$TARGET_DEFAULT_QDISC" == "fq" ]] || return 0
  [[ "$DEFAULT_QDISC" == "fq" ]] || return 0

  case "$ROOT_QDISC" in
    fq)
      return 0
      ;;
    mq)
      if ! qdisc_leaves_are_all_fq "$LEAF_QDISCS"; then
        REBOOT_REQUIRED="true"
        REBOOT_REASONS+=("出口接口 ${IFACE} 为 mq 多队列网卡，当前叶子 qdisc 仍为 $(display_value "$LEAF_QDISCS" "未知")；default_qdisc=fq 需要在接口重建或系统重启后才能完全生效。")
      fi
      ;;
    pfifo_fast\(implicit\)|pfifo_fast|fq_codel|codel|sfq)
      REBOOT_REQUIRED="true"
      REBOOT_REASONS+=("出口接口 ${IFACE} 当前实时根 qdisc 仍为 ${ROOT_QDISC}；虽然 default_qdisc 已持久化为 fq，但旧 qdisc 不会自动回溯替换，需要重启来重建网络设备。")
      ;;
  esac

  if [[ "$REBOOT_REQUIRED" == "true" ]]; then
    add_action "检测到 qdisc 仍需通过重启重建网络设备后才能完全切换到 fq。"
  fi
}

countdown_to_reboot() {
  local seconds="${1:-15}"
  if [[ ! -t 1 ]]; then
    sleep "$seconds"
    return 0
  fi

  while (( seconds > 0 )); do
    printf '\r%b自动重启倒计时%b: %2ss  按 Ctrl+C 取消本次重启。' "$YELLOW" "$PLAIN" "$seconds"
    sleep 1
    ((seconds--))
  done
  printf '\n'
}

perform_reboot() {
  if have_cmd systemctl; then
    if systemctl reboot; then
      return 0
    fi
  fi
  if have_cmd shutdown; then
    if shutdown -r now; then
      return 0
    fi
  fi
  if have_cmd reboot; then
    if reboot; then
      return 0
    fi
  fi
  return 1
}

maybe_auto_reboot() {
  local reason

  if [[ "$REBOOT_REQUIRED" != "true" ]]; then
    ok "本次网络栈调优已即时生效，无需重启服务器。"
    return 0
  fi

  printf '\n%b需要重启服务器%b\n' "$BOLD" "$PLAIN"
  for reason in "${REBOOT_REASONS[@]}"; do
    printf '  - %s\n' "$reason"
  done
  if [[ -n "${SSH_CONNECTION:-}${SSH_TTY:-}" ]]; then
    printf '  - 当前 SSH 会话会在重启开始后断开，请确认这符合你的预期。\n'
  fi

  if [[ "$AUTO_REBOOT" != "true" ]]; then
    warn "当前不会自动重启；上述配置会在你稍后手动重启后完全生效。"
    return 0
  fi

  printf '\n%b即将自动重启%b: %s 秒后执行重启，让新的 qdisc 配置完整落地。\n' "$YELLOW" "$PLAIN" "$AUTO_REBOOT_DELAY"
  printf '如果你想稍后再重启，现在可以按 Ctrl+C 取消；已写入的持久化配置不会丢失。\n'
  countdown_to_reboot "$AUTO_REBOOT_DELAY"

  info "开始执行系统重启，当前会话即将断开。"
  sync || true
  perform_reboot || die "已判断需要重启，但自动重启命令执行失败；请手动执行 reboot。"
}

ensure_dirs() {
  [[ "$DRY_RUN" == "true" ]] && return 0
  if mkdir -p "$STATE_DIR" "$BACKUP_ROOT" "$CONF_DIR" 2>/dev/null; then
    return 0
  fi
  add_warning "无法创建状态目录（可能因为当前不是 root）；将跳过持久化报告，但不会影响诊断输出。"
  return 0
}

write_latest_backup_pointer() {
  [[ "$DRY_RUN" == "true" ]] && return 0
  printf '%s\n' "$BACKUP_MANIFEST" > "$LATEST_BACKUP_FILE"
}

detect_os() {
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_VERSION="${VERSION_ID:-unknown}"
    OS_PRETTY="${PRETTY_NAME:-${NAME:-unknown}}"
  elif [[ -r /etc/redhat-release ]]; then
    OS_ID="rhel"
    OS_VERSION="$(grep -oE '[0-9]+(\.[0-9]+)?' /etc/redhat-release | head -1 || true)"
    OS_PRETTY="$(cat /etc/redhat-release)"
  fi
}

detect_virtualization() {
  if have_cmd systemd-detect-virt; then
    VIRT_TYPE="$(systemd-detect-virt 2>/dev/null || true)"
    [[ -z "$VIRT_TYPE" ]] && VIRT_TYPE="none"
    if systemd-detect-virt --container >/dev/null 2>&1; then
      IS_CONTAINER="true"
    fi
  else
    VIRT_TYPE="none"
    if [[ -f /.dockerenv ]] || grep -qaE '(docker|lxc|containerd|kubepods|podman)' /proc/1/cgroup 2>/dev/null; then
      IS_CONTAINER="true"
      VIRT_TYPE="container"
    fi
  fi
}

detect_default_route() {
  IFACE=""
  GATEWAY=""
  ROUTE_FAMILY="none"

  if ! have_cmd ip; then
    add_warning "缺少 ip 命令，无法完整检测默认路由与接口。"
    return 0
  fi

  IFACE="$(ip route show default 2>/dev/null | awk 'NR==1 {print $5; exit}')"
  GATEWAY="$(ip route show default 2>/dev/null | awk 'NR==1 {print $3; exit}')"
  if [[ -n "$IFACE" ]]; then
    ROUTE_FAMILY="ipv4"
    return 0
  fi

  IFACE="$(ip -6 route show default 2>/dev/null | awk 'NR==1 {print $5; exit}')"
  GATEWAY="$(ip -6 route show default 2>/dev/null | awk 'NR==1 {print $3; exit}')"
  if [[ -n "$IFACE" ]]; then
    ROUTE_FAMILY="ipv6"
  fi
}

detect_iface() {
  detect_default_route
  [[ -z "$IFACE" ]] && return 0

  LINK_STATE="$(cat "/sys/class/net/${IFACE}/operstate" 2>/dev/null || true)"
  [[ -z "$LINK_STATE" ]] && LINK_STATE="unknown"

  MTU="$(cat "/sys/class/net/${IFACE}/mtu" 2>/dev/null || true)"

  if have_cmd ip; then
    IPV4_ADDRS="$(ip -o -4 addr show dev "$IFACE" 2>/dev/null | awk '{print $4}' | paste -sd ',' - || true)"
    IPV6_ADDRS="$(ip -o -6 addr show dev "$IFACE" scope global 2>/dev/null | awk '{print $4}' | paste -sd ',' - || true)"
  fi

  RX_DROPPED="$(cat "/sys/class/net/${IFACE}/statistics/rx_dropped" 2>/dev/null || echo 0)"
  TX_DROPPED="$(cat "/sys/class/net/${IFACE}/statistics/tx_dropped" 2>/dev/null || echo 0)"
  RX_ERRORS="$(cat "/sys/class/net/${IFACE}/statistics/rx_errors" 2>/dev/null || echo 0)"
  TX_ERRORS="$(cat "/sys/class/net/${IFACE}/statistics/tx_errors" 2>/dev/null || echo 0)"

  if have_cmd tc; then
    local qdisc_lines
    qdisc_lines="$(tc qdisc show dev "$IFACE" 2>/dev/null || true)"
    if [[ -z "$qdisc_lines" ]]; then
      ROOT_QDISC="pfifo_fast(implicit)"
      LEAF_QDISCS=""
    else
      ROOT_QDISC="$(awk 'NR==1 {print $2}' <<<"$qdisc_lines")"
      [[ -z "$ROOT_QDISC" ]] && ROOT_QDISC="unknown"
      LEAF_QDISCS="$(awk 'NR>1 {print $2}' <<<"$qdisc_lines" | paste -sd ',' - || true)"
    fi
  else
    ROOT_QDISC="unavailable"
    LEAF_QDISCS=""
  fi
}

detect_memory_cpu() {
  MEM_KB="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
  is_integer "$MEM_KB" || MEM_KB=0
  MEM_MIB=$(( MEM_KB / 1024 ))

  if have_cmd nproc; then
    CPU_COUNT="$(nproc 2>/dev/null || echo 1)"
  else
    CPU_COUNT="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)"
  fi
  is_integer "$CPU_COUNT" || CPU_COUNT=1
}

maybe_load_bbr_modules() {
  if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    return 0
  fi
  have_cmd modprobe || return 0
  modprobe sch_fq >/dev/null 2>&1 || true
  modprobe tcp_bbr >/dev/null 2>&1 || true
}

parse_triplet_into_globals() {
  local value="$1" prefix="$2"
  local a b c
  a="$(awk '{print $1}' <<<"$value" 2>/dev/null || true)"
  b="$(awk '{print $2}' <<<"$value" 2>/dev/null || true)"
  c="$(awk '{print $3}' <<<"$value" 2>/dev/null || true)"

  case "$prefix" in
    rmem)
      if is_integer "$a"; then CUR_TCP_RMEM_MIN="$a"; fi
      if is_integer "$b"; then CUR_TCP_RMEM_DEF="$b"; fi
      if is_integer "$c"; then CUR_TCP_RMEM_MAX="$c"; fi
      ;;
    wmem)
      if is_integer "$a"; then CUR_TCP_WMEM_MIN="$a"; fi
      if is_integer "$b"; then CUR_TCP_WMEM_DEF="$b"; fi
      if is_integer "$c"; then CUR_TCP_WMEM_MAX="$c"; fi
      ;;
  esac
}

detect_tcp_state() {
  DEFAULT_QDISC="$(sysctl_get net.core.default_qdisc)"
  [[ -z "$DEFAULT_QDISC" ]] && DEFAULT_QDISC="unknown"

  CC_CURRENT="$(sysctl_get net.ipv4.tcp_congestion_control)"
  [[ -z "$CC_CURRENT" ]] && CC_CURRENT="unknown"
  CC_AVAILABLE="$(sysctl_get net.ipv4.tcp_available_congestion_control)"
  [[ -z "$CC_AVAILABLE" ]] && CC_AVAILABLE=""

  if grep -qw bbr <<<"$CC_AVAILABLE"; then
    HAS_BBR="true"
  else
    HAS_BBR="false"
  fi

  CUR_RMEM_MAX="$(sysctl_get net.core.rmem_max)"
  CUR_WMEM_MAX="$(sysctl_get net.core.wmem_max)"
  CUR_SOMAXCONN="$(sysctl_get net.core.somaxconn)"
  CUR_SYN_BACKLOG="$(sysctl_get net.ipv4.tcp_max_syn_backlog)"
  CUR_NETDEV_BACKLOG="$(sysctl_get net.core.netdev_max_backlog)"
  CUR_FILE_MAX="$(sysctl_get fs.file-max)"
  is_integer "$CUR_RMEM_MAX" || CUR_RMEM_MAX=0
  is_integer "$CUR_WMEM_MAX" || CUR_WMEM_MAX=0
  is_integer "$CUR_SOMAXCONN" || CUR_SOMAXCONN=0
  is_integer "$CUR_SYN_BACKLOG" || CUR_SYN_BACKLOG=0
  is_integer "$CUR_NETDEV_BACKLOG" || CUR_NETDEV_BACKLOG=0
  is_integer "$CUR_FILE_MAX" || CUR_FILE_MAX=0

  parse_triplet_into_globals "$(sysctl_get net.ipv4.tcp_rmem)" rmem
  parse_triplet_into_globals "$(sysctl_get net.ipv4.tcp_wmem)" wmem
}

detect_conntrack() {
  CONNTRACK_COUNT=0
  CONNTRACK_MAX=0
  CONNTRACK_BUCKETS=0
  CONNTRACK_RATIO=0

  if [[ -r /proc/sys/net/netfilter/nf_conntrack_count ]]; then
    CONNTRACK_COUNT="$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null || echo 0)"
    CONNTRACK_MAX="$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null || echo 0)"
    CONNTRACK_BUCKETS="$(cat /proc/sys/net/netfilter/nf_conntrack_buckets 2>/dev/null || echo 0)"
    is_integer "$CONNTRACK_COUNT" || CONNTRACK_COUNT=0
    is_integer "$CONNTRACK_MAX" || CONNTRACK_MAX=0
    is_integer "$CONNTRACK_BUCKETS" || CONNTRACK_BUCKETS=0
    if (( CONNTRACK_MAX > 0 )); then
      CONNTRACK_RATIO=$(( CONNTRACK_COUNT * 100 / CONNTRACK_MAX ))
    fi
  fi
}

detect_file_limits() {
  FILE_NR_USED=0
  FILE_MAX_CURRENT=0
  FILE_RATIO=0
  NR_OPEN_CURRENT=0

  if [[ -r /proc/sys/fs/file-nr ]]; then
    FILE_NR_USED="$(awk '{print $1}' /proc/sys/fs/file-nr 2>/dev/null || echo 0)"
  fi
  FILE_MAX_CURRENT="$(sysctl_get fs.file-max)"
  NR_OPEN_CURRENT="$(sysctl_get fs.nr_open)"
  is_integer "$FILE_NR_USED" || FILE_NR_USED=0
  is_integer "$FILE_MAX_CURRENT" || FILE_MAX_CURRENT=0
  is_integer "$NR_OPEN_CURRENT" || NR_OPEN_CURRENT=0
  if (( FILE_MAX_CURRENT > 0 )); then
    FILE_RATIO=$(( FILE_NR_USED * 100 / FILE_MAX_CURRENT ))
  fi
}

test_dns() {
  DNS_NAMESERVERS="$(grep -Ec '^[[:space:]]*nameserver[[:space:]]+' /etc/resolv.conf 2>/dev/null || echo 0)"
  is_integer "$DNS_NAMESERVERS" || DNS_NAMESERVERS=0

  DNS_OK="unknown"
  have_cmd getent || return 0

  DNS_OK="false"
  local host
  for host in "${PROBE_HOSTS[@]}"; do
    if getent ahosts "$host" >/dev/null 2>&1; then
      DNS_OK="true"
      return 0
    fi
  done
}

test_ip_connectivity() {
  IP_OK="unknown"
  if ! have_cmd ping; then
    return 0
  fi

  case "$ROUTE_FAMILY" in
    ipv4)
      IP_OK="false"
      if [[ -n "$GATEWAY" ]] && ping -4 -c 1 -W 2 "$GATEWAY" >/dev/null 2>&1; then
        IP_OK="true"
        return 0
      fi
      if ping -4 -c 1 -W 2 1.1.1.1 >/dev/null 2>&1 || ping -4 -c 1 -W 2 8.8.8.8 >/dev/null 2>&1; then
        IP_OK="true"
      fi
      ;;
    ipv6)
      IP_OK="false"
      if [[ -n "$GATEWAY" ]] && ping -6 -c 1 -W 2 "$GATEWAY" >/dev/null 2>&1; then
        IP_OK="true"
        return 0
      fi
      if ping -6 -c 1 -W 2 2606:4700:4700::1111 >/dev/null 2>&1 || ping -6 -c 1 -W 2 2001:4860:4860::8888 >/dev/null 2>&1; then
        IP_OK="true"
      fi
      ;;
  esac
}

test_https_connectivity() {
  HTTPS_OK="unknown"
  if ! have_cmd curl; then
    return 0
  fi
  HTTPS_OK="false"
  local url
  for url in "${HTTPS_URLS[@]}"; do
    if curl -fsSI --connect-timeout 3 --max-time 5 "$url" >/dev/null 2>&1; then
      HTTPS_OK="true"
      return 0
    fi
  done
}

collect_snapshot() {
  detect_os
  detect_virtualization
  detect_iface
  detect_memory_cpu
  detect_tcp_state
  detect_conntrack
  detect_file_limits
  test_dns
  test_ip_connectivity
  test_https_connectivity
}

analyze_issues() {
  ISSUES=()
  WARNINGS=()
  ACTIONS=()

  if [[ -z "$IFACE" ]]; then
    add_issue "未检测到默认路由接口（IPv4/IPv6）。"
  fi

  if [[ -n "$IFACE" && "$LINK_STATE" != "up" && "$LINK_STATE" != "unknown" ]]; then
    add_issue "默认出口接口 ${IFACE} 当前状态为 ${LINK_STATE}。"
  fi

  if (( DNS_NAMESERVERS == 0 )); then
    add_issue "/etc/resolv.conf 中没有 nameserver。"
  elif [[ "$DNS_OK" == "false" && "$IP_OK" == "true" ]]; then
    add_issue "原始 IP 连通，但 DNS 解析失败。"
  fi

  if [[ "$IP_OK" == "false" ]]; then
    add_warning "原始 IP 连通性探测失败；如果机器禁 ICMP，这可能是预期现象。"
  fi

  if [[ "$HTTPS_OK" == "false" && "$IP_OK" != "false" ]]; then
    add_warning "HTTPS 探测失败；如果出站被防火墙或代理策略限制，这可能是预期现象。"
  fi

  if [[ "$HAS_BBR" == "false" ]]; then
    add_warning "当前内核未暴露 BBR；脚本不会自动更换内核。"
  fi

  if [[ "$HAS_BBR" == "true" && "$CC_CURRENT" != "bbr" ]]; then
    add_issue "内核已支持 BBR，但当前拥塞控制仍为 ${CC_CURRENT}。"
  fi

  if [[ "$HAS_BBR" == "true" && "$DEFAULT_QDISC" != "fq" ]]; then
    add_issue "BBR 最佳搭配应为 fq，但当前 default_qdisc 为 ${DEFAULT_QDISC}。"
  fi

  if [[ "$ROOT_QDISC" == "pfifo_fast(implicit)" ]]; then
    add_issue "当前接口仍在使用隐式 pfifo_fast；设置 default_qdisc 后也不会回溯替换已存在 qdisc。"
  elif [[ "$ROOT_QDISC" == "mq" ]]; then
    add_warning "当前出口设备根 qdisc 为 mq；default_qdisc 仅影响其叶子 qdisc。"
  elif [[ "$ROOT_QDISC" == "noqueue" ]]; then
    add_warning "当前出口设备实际 qdisc 为 noqueue；这通常出现在 veth/容器虚拟设备上。"
  fi

  if (( RX_DROPPED > 0 || TX_DROPPED > 0 || RX_ERRORS > 0 || TX_ERRORS > 0 )); then
    add_issue "接口统计存在丢包/错误：rx_drop=${RX_DROPPED}, tx_drop=${TX_DROPPED}, rx_err=${RX_ERRORS}, tx_err=${TX_ERRORS}。"
  fi

  if (( CONNTRACK_MAX > 0 && CONNTRACK_RATIO >= 80 )); then
    add_issue "nf_conntrack 使用率已达 ${CONNTRACK_RATIO}%（${CONNTRACK_COUNT}/${CONNTRACK_MAX}）。"
  fi

  if (( FILE_MAX_CURRENT > 0 && FILE_RATIO >= 80 )); then
    add_warning "文件句柄使用率已达 ${FILE_RATIO}%（${FILE_NR_USED}/${FILE_MAX_CURRENT}）；如服务端并发高，需同时检查 RLIMIT_NOFILE/LimitNOFILE。"
  fi

  if [[ "$IS_CONTAINER" == "true" ]]; then
    add_warning "当前运行在容器环境，部分 sysctl / qdisc / 模块能力可能受宿主机限制。"
  fi

  if [[ "$OS_ID" == "centos" && "${OS_VERSION%%.*}" == "7" ]]; then
    add_warning "CentOS 7 已于 2024-06-30 EOL；建议迁移，而不是继续在老系统上堆参数。"
  fi
}

choose_targets() {
  TARGET_RMEM_MAX=""
  TARGET_WMEM_MAX=""
  TARGET_TCP_RMEM=""
  TARGET_TCP_WMEM=""
  TARGET_SOMAXCONN=""
  TARGET_SYN_BACKLOG=""
  TARGET_NETDEV_BACKLOG=""
  TARGET_FILE_MAX=""
  TARGET_CONNTRACK_MAX=""
  TARGET_CC=""
  TARGET_DEFAULT_QDISC=""

  local buf_floor somax_floor syn_floor backlog_floor file_floor

  if (( MEM_MIB <= 1024 )); then
    buf_floor=$((16 * 1024 * 1024))
    somax_floor=2048
    syn_floor=4096
    backlog_floor=2048
    file_floor=262144
  elif (( MEM_MIB <= 4096 )); then
    buf_floor=$((32 * 1024 * 1024))
    somax_floor=4096
    syn_floor=8192
    backlog_floor=4096
    file_floor=524288
  elif (( MEM_MIB <= 16384 )); then
    buf_floor=$((64 * 1024 * 1024))
    somax_floor=8192
    syn_floor=16384
    backlog_floor=8192
    file_floor=1048576
  else
    buf_floor=$((128 * 1024 * 1024))
    somax_floor=16384
    syn_floor=16384
    backlog_floor=16384
    file_floor=2097152
  fi

  TARGET_RMEM_MAX="$(max_int "$CUR_RMEM_MAX" "$buf_floor")"
  TARGET_WMEM_MAX="$(max_int "$CUR_WMEM_MAX" "$buf_floor")"
  TARGET_TCP_RMEM="${CUR_TCP_RMEM_MIN} ${CUR_TCP_RMEM_DEF} $(max_int "$CUR_TCP_RMEM_MAX" "$TARGET_RMEM_MAX")"
  TARGET_TCP_WMEM="${CUR_TCP_WMEM_MIN} ${CUR_TCP_WMEM_DEF} $(max_int "$CUR_TCP_WMEM_MAX" "$TARGET_WMEM_MAX")"
  TARGET_SOMAXCONN="$(max_int "$CUR_SOMAXCONN" "$somax_floor")"
  TARGET_SYN_BACKLOG="$(max_int "$CUR_SYN_BACKLOG" "$syn_floor")"

  if (( RX_DROPPED > 0 || TX_DROPPED > 0 || CUR_NETDEV_BACKLOG < 1000 )); then
    TARGET_NETDEV_BACKLOG="$(max_int "$CUR_NETDEV_BACKLOG" "$backlog_floor")"
  fi

  if (( FILE_MAX_CURRENT > 0 && FILE_RATIO >= 80 )); then
    TARGET_FILE_MAX="$(max_int "$FILE_MAX_CURRENT" "$file_floor")"
    if (( NR_OPEN_CURRENT > 0 )); then
      TARGET_FILE_MAX="$(min_int "$TARGET_FILE_MAX" "$NR_OPEN_CURRENT")"
    fi
  fi

  if (( CONNTRACK_MAX > 0 && CONNTRACK_RATIO >= 75 )); then
    local proposed ceiling
    proposed="$(max_int "$CONNTRACK_MAX" "$(( CONNTRACK_COUNT * 2 ))")"
    proposed="$(max_int "$proposed" "$(( CONNTRACK_MAX * 2 ))")"
    if (( CONNTRACK_BUCKETS > 0 )); then
      ceiling=$(( CONNTRACK_BUCKETS * 4 ))
      ceiling="$(max_int "$ceiling" "$CONNTRACK_MAX")"
      proposed="$(min_int "$proposed" "$ceiling")"
    fi
    if (( proposed > CONNTRACK_MAX )); then
      TARGET_CONNTRACK_MAX="$proposed"
    fi
  fi

  if [[ "$HAS_BBR" == "true" ]]; then
    TARGET_CC="bbr"
    TARGET_DEFAULT_QDISC="fq"
  fi
}

append_conf() {
  local key="$1" value="$2"
  if ! sysctl_exists "$key"; then
    add_warning "sysctl ${key} 不存在，已跳过。"
    return 0
  fi
  if [[ "$DRY_RUN" != "true" ]] && ! sysctl_writable "$key"; then
    add_warning "sysctl ${key} 当前不可写，已跳过。"
    return 0
  fi
  CONF_LINES+=("${key} = ${value}")
  CHANGED_KEYS+=("$key")
}

prepare_conf() {
  local emit_actions="${1:-true}"

  CONF_LINES=()
  CHANGED_KEYS=()

  CONF_LINES+=("# ${APP_NAME} ${APP_VERSION}")
  CONF_LINES+=("# generated at $(date -u +'%Y-%m-%dT%H:%M:%SZ')")
  CONF_LINES+=("")

  if [[ -n "$TARGET_DEFAULT_QDISC" && -n "$TARGET_CC" ]]; then
    append_conf net.core.default_qdisc "$TARGET_DEFAULT_QDISC"
    append_conf net.ipv4.tcp_congestion_control "$TARGET_CC"
    [[ "$emit_actions" == "true" ]] && add_action "启用 BBR，并将 default_qdisc 调整为 fq。"
  else
    [[ "$emit_actions" == "true" ]] && add_action "保留当前拥塞控制 ${CC_CURRENT}；因为当前内核没有暴露 BBR。"
  fi

  append_conf net.ipv4.tcp_moderate_rcvbuf "$TARGET_TCP_MODERATE_RCVBUF"
  append_conf net.ipv4.tcp_mtu_probing "$TARGET_TCP_MTU_PROBING"
  append_conf net.core.rmem_max "$TARGET_RMEM_MAX"
  append_conf net.core.wmem_max "$TARGET_WMEM_MAX"
  append_conf net.ipv4.tcp_rmem "$TARGET_TCP_RMEM"
  append_conf net.ipv4.tcp_wmem "$TARGET_TCP_WMEM"
  append_conf net.core.somaxconn "$TARGET_SOMAXCONN"
  append_conf net.ipv4.tcp_max_syn_backlog "$TARGET_SYN_BACKLOG"

  if [[ -n "$TARGET_NETDEV_BACKLOG" ]]; then
    append_conf net.core.netdev_max_backlog "$TARGET_NETDEV_BACKLOG"
    [[ "$emit_actions" == "true" ]] && add_action "提高 netdev_max_backlog 到 ${TARGET_NETDEV_BACKLOG}。"
  fi

  if [[ -n "$TARGET_FILE_MAX" ]]; then
    append_conf fs.file-max "$TARGET_FILE_MAX"
    [[ "$emit_actions" == "true" ]] && add_action "文件句柄使用率偏高，持久化提高 fs.file-max 到 ${TARGET_FILE_MAX}。"
  fi

  if [[ -n "$TARGET_CONNTRACK_MAX" ]]; then
    append_conf net.netfilter.nf_conntrack_max "$TARGET_CONNTRACK_MAX"
    [[ "$emit_actions" == "true" ]] && add_action "nf_conntrack 使用率偏高，持久化提高 nf_conntrack_max 到 ${TARGET_CONNTRACK_MAX}。"
  fi
}

normalize_qdisc_for_restore() {
  case "$1" in
    pfifo_fast\(implicit\)|pfifo_fast)
      printf '%s\n' "pfifo_fast"
      ;;
    fq|fq_codel|codel|sfq)
      printf '%s\n' "$1"
      ;;
    *)
      return 1
      ;;
  esac
}

write_backup_manifest() {
  [[ "$DRY_RUN" == "true" ]] && return 0

  {
    printf 'backup_dir=%q\n' "$BACKUP_DIR"
    printf 'sysctl_tsv=%q\n' "$BACKUP_SYSCTL_TSV"
    printf 'prev_conf=%q\n' "$BACKUP_PREV_CONF"
    printf 'conf_file=%q\n' "$CONF_FILE"
    printf 'iface=%q\n' "${IFACE:-}"
    printf 'pre_live_root_qdisc=%q\n' "$PRE_LIVE_ROOT_QDISC"
    printf 'pre_live_qdisc_restore=%q\n' "$PRE_LIVE_QDISC_RESTORE"
    printf 'live_qdisc_changed=%q\n' "$LIVE_QDISC_CHANGED"
    printf 'conflict_backup_map=%q\n' "$BACKUP_CONFLICT_MAP"
    printf 'conflicts_fixed=%q\n' "$CONFLICTS_FIXED"
    printf 'conflicts_fixed_count=%q\n' "$CONFLICTS_FIXED_COUNT"
  } > "$BACKUP_MANIFEST"

  write_latest_backup_pointer
}

create_backup_bundle() {
  local ts key value normalized
  ts="$(date +%Y%m%d-%H%M%S)"
  BACKUP_DIR="${BACKUP_ROOT}/${ts}"
  BACKUP_SYSCTL_TSV="${BACKUP_DIR}/sysctl-before.tsv"
  BACKUP_PREV_CONF="${BACKUP_DIR}/prev-conf.conf"
  BACKUP_MANIFEST="${BACKUP_DIR}/manifest.env"
  BACKUP_CONFLICT_MAP=""
  CONFLICTS_FIXED="false"
  CONFLICTS_FIXED_COUNT=0

  PRE_LIVE_ROOT_QDISC="${ROOT_QDISC}"
  PRE_LIVE_QDISC_RESTORE=""
  LIVE_QDISC_CHANGED="false"
  if normalized="$(normalize_qdisc_for_restore "$ROOT_QDISC" 2>/dev/null)"; then
    PRE_LIVE_QDISC_RESTORE="$normalized"
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    info "DRY RUN：将生成回滚点 ${BACKUP_DIR}（当前不落盘）。"
    return 0
  fi

  mkdir -p "$BACKUP_DIR"

  {
    printf '# %s\n' "$APP_NAME"
    printf '# generated_at\t%s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    if (( ${#CHANGED_KEYS[@]} > 0 )); then
      for key in "${CHANGED_KEYS[@]}"; do
        value="$(sysctl_get "$key")"
        printf '%s\t%s\n' "$key" "$value"
      done
    fi
  } > "$BACKUP_SYSCTL_TSV"

  if [[ -f "$CONF_FILE" ]]; then
    cp -a "$CONF_FILE" "$BACKUP_PREV_CONF"
  fi

  write_backup_manifest
}

write_conf() {
  local tmp_file line
  tmp_file="$(mktemp)"
  {
    for line in "${CONF_LINES[@]}"; do
      printf '%s\n' "$line"
    done
  } > "$tmp_file"

  if [[ "$DRY_RUN" == "true" ]]; then
    info "DRY RUN：以下是将写入 ${CONF_FILE} 的内容："
    cat "$tmp_file"
    rm -f "$tmp_file"
    return 0
  fi

  install -m 0644 "$tmp_file" "$CONF_FILE"
  rm -f "$tmp_file"
}

apply_conf_file() {
  local file="$1" output=""
  if [[ "$DRY_RUN" == "true" ]]; then
    info "DRY RUN：不会真的应用 sysctl 文件 ${file}。"
    return 0
  fi

  if ! output="$(sysctl -e -p "$file" 2>&1 >/dev/null)"; then
    output="$(squash_inline_text "$output")"
    if [[ -n "$output" ]]; then
      add_warning "应用 ${file} 时存在未能即时写入的项: ${output}"
    else
      add_warning "应用 ${file} 时存在未能即时写入的项；持久化配置文件已写入，但部分值可能需要宿主机权限或重启后才会生效。"
    fi
    return 0
  fi

  output="$(squash_inline_text "$output")"
  if [[ -n "$output" ]]; then
    add_warning "应用 ${file} 时内核返回信息: ${output}"
  fi
}

apply_live_qdisc() {
  [[ "$LIVE_QDISC" == "true" ]] || return 0
  [[ "$DRY_RUN" == "true" ]] && return 0
  [[ "$HAS_BBR" == "true" ]] || return 0
  [[ -n "$IFACE" ]] || return 0
  [[ "$IS_CONTAINER" == "false" ]] || return 0
  have_cmd tc || return 0

  local current_root
  current_root="$ROOT_QDISC"

  case "$current_root" in
    fq)
      add_action "接口 ${IFACE} 已在使用 fq，无需替换实时 qdisc。"
      return 0
      ;;
    mq)
      add_action "接口 ${IFACE} 为多队列网卡（mq 根 qdisc）；已设置 default_qdisc=fq，下一次接口重建/重启后其叶子 qdisc 会按默认值创建。"
      return 0
      ;;
    noqueue|unavailable|unknown)
      return 0
      ;;
    pfifo_fast\(implicit\)|pfifo_fast|fq_codel|codel|sfq)
      if tc qdisc replace dev "$IFACE" root fq >/dev/null 2>&1; then
        LIVE_QDISC_CHANGED="true"
        write_backup_manifest
        add_action "已将接口 ${IFACE} 的实时根 qdisc 替换为 fq。"
      else
        add_warning "未能实时替换接口 ${IFACE} 的根 qdisc；持久化 default_qdisc 仍会生效于后续设备初始化。"
      fi
      ;;
    *)
      add_warning "接口 ${IFACE} 当前根 qdisc 为 ${current_root}；为避免打断现有整形/策略，未强行实时替换。"
      ;;
  esac
}

restore_conflict_files_from_backup_map() {
  local map_file="$1" orig_path backup_path

  [[ -n "$map_file" && -r "$map_file" ]] || return 0

  while IFS=$'\t' read -r orig_path backup_path; do
    [[ -n "$orig_path" && -n "$backup_path" ]] || continue
    if [[ "$DRY_RUN" == "true" ]]; then
      printf '+ install -m 0644 %q %q\n' "$backup_path" "$orig_path"
    else
      mkdir -p "$(dirname "$orig_path")"
      install -m 0644 "$backup_path" "$orig_path"
    fi
  done < "$map_file"
}

restore_from_manifest() {
  local manifest="$1"
  [[ -r "$manifest" ]] || die "找不到回滚清单: ${manifest}"

  # shellcheck disable=SC1090
  . "$manifest"

  [[ -n "${sysctl_tsv:-}" && -r "${sysctl_tsv:-}" ]] || die "回滚所需的 sysctl 快照缺失。"

  local key value
  while IFS=$'\t' read -r key value; do
    [[ -z "$key" || "$key" == \#* ]] && continue
    if sysctl_exists "$key"; then
      sysctl_set_best_effort "$key" "$value" "rollback"
    fi
  done < "$sysctl_tsv"

  if [[ "${live_qdisc_changed:-false}" == "true" ]]; then
    if [[ -n "${iface:-}" && -n "${pre_live_qdisc_restore:-}" ]]; then
      if [[ "$DRY_RUN" == "true" ]]; then
        printf '+ tc qdisc replace dev %q root %q\n' "$iface" "$pre_live_qdisc_restore"
      elif have_cmd tc; then
        if tc qdisc replace dev "$iface" root "$pre_live_qdisc_restore" >/dev/null 2>&1; then
          add_action "已恢复接口 ${iface} 的实时 qdisc 为 ${pre_live_qdisc_restore}。"
        else
          add_warning "未能恢复接口 ${iface} 的实时 qdisc（目标 ${pre_live_qdisc_restore}）。"
        fi
      else
        add_warning "系统缺少 tc，无法恢复接口 ${iface} 的实时 qdisc。"
      fi
    else
      add_warning "上次 apply 修改过实时 qdisc，但缺少可恢复元数据；已只回滚 sysctl 与配置文件。"
    fi
  fi

  if [[ "${conflicts_fixed:-false}" == "true" ]]; then
    if [[ -n "${conflict_backup_map:-}" && -r "${conflict_backup_map:-}" ]]; then
      restore_conflict_files_from_backup_map "$conflict_backup_map"
      add_action "已恢复 apply 前的其他 sysctl 配置文件内容。"
    else
      add_warning "上次 apply 修改过其他 sysctl 配置文件，但缺少可恢复备份；已只回滚 sysctl 与 ${CONF_FILE}。"
    fi
  fi

  if [[ -f "${prev_conf:-}" ]]; then
    if [[ "$DRY_RUN" == "true" ]]; then
      printf '+ install -m 0644 %q %q\n' "$prev_conf" "$CONF_FILE"
    else
      install -m 0644 "$prev_conf" "$CONF_FILE"
    fi
  else
    if [[ -f "$CONF_FILE" ]]; then
      run rm -f "$CONF_FILE"
    fi
  fi
}

print_snapshot() {
  local container_note=""
  [[ "$IS_CONTAINER" == "true" ]] && container_note=" (container)"

  printf '%b系统%b: %s\n' "$BOLD" "$PLAIN" "$OS_PRETTY"
  printf '%b内核%b: %s\n' "$BOLD" "$PLAIN" "$(uname -r)"
  printf '%b虚拟化%b: %s%s\n' "$BOLD" "$PLAIN" "$VIRT_TYPE" "$container_note"
  printf '%b默认路由%b: %s\n' "$BOLD" "$PLAIN" "$ROUTE_FAMILY"
  printf '%b出口接口%b: %s\n' "$BOLD" "$PLAIN" "${IFACE:-未检测到}"
  printf '%b链路状态%b: %s\n' "$BOLD" "$PLAIN" "$LINK_STATE"
  printf '%b网关/MTU%b: %s / %s\n' "$BOLD" "$PLAIN" "${GATEWAY:-未知}" "${MTU:-未知}"
  printf '%bIPv4/IPv6%b: %s / %s\n' "$BOLD" "$PLAIN" "${IPV4_ADDRS:-未分配}" "${IPV6_ADDRS:-未分配}"
  printf '%b拥塞控制%b: 当前=%s；可用=%s\n' "$BOLD" "$PLAIN" "$CC_CURRENT" "${CC_AVAILABLE:-未知}"
  printf '%bqdisc%b: root=%s；leaves=%s；default_qdisc=%s\n' "$BOLD" "$PLAIN" "$ROOT_QDISC" "${LEAF_QDISCS:-无}" "$DEFAULT_QDISC"
  printf '%b内存/CPU%b: %s MiB / %s\n' "$BOLD" "$PLAIN" "$MEM_MIB" "$CPU_COUNT"
  printf '%bDNS/IP/HTTPS%b: %s / %s / %s\n' "$BOLD" "$PLAIN" "$DNS_OK" "$IP_OK" "$HTTPS_OK"
  printf '%b接口统计%b: rx_drop=%s tx_drop=%s rx_err=%s tx_err=%s\n' "$BOLD" "$PLAIN" "$RX_DROPPED" "$TX_DROPPED" "$RX_ERRORS" "$TX_ERRORS"
  if (( CONNTRACK_MAX > 0 )); then
    printf '%bnf_conntrack%b: %s/%s (%s%%)\n' "$BOLD" "$PLAIN" "$CONNTRACK_COUNT" "$CONNTRACK_MAX" "$CONNTRACK_RATIO"
  fi
  if (( FILE_MAX_CURRENT > 0 )); then
    printf '%bfile handles%b: %s/%s (%s%%), nr_open=%s\n' "$BOLD" "$PLAIN" "$FILE_NR_USED" "$FILE_MAX_CURRENT" "$FILE_RATIO" "$NR_OPEN_CURRENT"
  fi
}

write_report_file() {
  local reboot_reasons_text="" change_summary_text="" issues_text="" warnings_text="" actions_text="" sysctl_conflict_files_text=""
  [[ "$DRY_RUN" == "true" ]] && return 0
  [[ -d "$STATE_DIR" ]] || return 0

  if (( ${#REBOOT_REASONS[@]} > 0 )); then
    reboot_reasons_text="$(join_by '; ' "${REBOOT_REASONS[@]}")"
  fi
  if (( ${#CHANGE_SUMMARY_ITEMS[@]} > 0 )); then
    change_summary_text="$(join_by '; ' "${CHANGE_SUMMARY_ITEMS[@]}")"
  fi
  if (( ${#ISSUES[@]} > 0 )); then
    issues_text="$(join_by '; ' "${ISSUES[@]}")"
  fi
  if (( ${#WARNINGS[@]} > 0 )); then
    warnings_text="$(join_by '; ' "${WARNINGS[@]}")"
  fi
  if (( ${#ACTIONS[@]} > 0 )); then
    actions_text="$(join_by '; ' "${ACTIONS[@]}")"
  fi
  if (( ${#SYSCTL_CONFLICT_FILES[@]} > 0 )); then
    sysctl_conflict_files_text="$(join_by '; ' "${SYSCTL_CONFLICT_FILES[@]}")"
  fi

  {
    printf '%s\n' "${APP_NAME} ${APP_VERSION}"
    printf '%s\n' "generated_at=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    printf '%s\n' "os=${OS_PRETTY}"
    printf '%s\n' "kernel=$(uname -r)"
    printf '%s\n' "virt=${VIRT_TYPE}"
    printf '%s\n' "route_family=${ROUTE_FAMILY}"
    printf '%s\n' "iface=${IFACE}"
    printf '%s\n' "gateway=${GATEWAY}"
    printf '%s\n' "mtu=${MTU}"
    printf '%s\n' "cc_current=${CC_CURRENT}"
    printf '%s\n' "cc_available=${CC_AVAILABLE}"
    printf '%s\n' "root_qdisc=${ROOT_QDISC}"
    printf '%s\n' "leaf_qdiscs=${LEAF_QDISCS}"
    printf '%s\n' "default_qdisc=${DEFAULT_QDISC}"
    printf '%s\n' "dns_ok=${DNS_OK}"
    printf '%s\n' "ip_ok=${IP_OK}"
    printf '%s\n' "https_ok=${HTTPS_OK}"
    printf '%s\n' "rx_dropped=${RX_DROPPED}"
    printf '%s\n' "tx_dropped=${TX_DROPPED}"
    printf '%s\n' "rx_errors=${RX_ERRORS}"
    printf '%s\n' "tx_errors=${TX_ERRORS}"
    printf '%s\n' "conntrack=${CONNTRACK_COUNT}/${CONNTRACK_MAX} (${CONNTRACK_RATIO}%)"
    printf '%s\n' "file_handles=${FILE_NR_USED}/${FILE_MAX_CURRENT} (${FILE_RATIO}%) nr_open=${NR_OPEN_CURRENT}"
    printf '%s\n' "reboot_required=${REBOOT_REQUIRED}"
    printf '%s\n' "reboot_reasons=${reboot_reasons_text}"
    printf '%s\n' "change_summary=${change_summary_text}"
    printf '%s\n' "sysctl_conflicts=${#SYSCTL_CONFLICTS[@]}"
    printf '%s\n' "sysctl_conflict_files=${sysctl_conflict_files_text}"
    printf '%s\n' "issues=${issues_text}"
    printf '%s\n' "warnings=${warnings_text}"
    printf '%s\n' "actions=${actions_text}"
  } > "$REPORT_FILE"
}

show_issues_and_actions() {
  local item
  if (( ${#ISSUES[@]} > 0 )); then
    printf '\n%b发现的问题%b\n' "$BOLD" "$PLAIN"
    for item in "${ISSUES[@]}"; do
      printf '  - %s\n' "$item"
    done
  else
    printf '\n%b发现的问题%b\n  - 未发现明显的本机网络栈配置问题。\n' "$BOLD" "$PLAIN"
  fi

  if (( ${#WARNINGS[@]} > 0 )); then
    printf '\n%b注意事项%b\n' "$BOLD" "$PLAIN"
    for item in "${WARNINGS[@]}"; do
      printf '  - %s\n' "$item"
    done
  fi

  if (( ${#ACTIONS[@]} > 0 )); then
    printf '\n%b本次动作%b\n' "$BOLD" "$PLAIN"
    for item in "${ACTIONS[@]}"; do
      printf '  - %s\n' "$item"
    done
  fi
}

print_sysctl_conflicts() {
  local entry key planned file line_no value

  (( ${#SYSCTL_CONFLICTS[@]} > 0 )) || return 0

  printf '\n%b后置 sysctl 覆盖项%b\n' "$BOLD" "$PLAIN"
  for entry in "${SYSCTL_CONFLICTS[@]}"; do
    IFS=$'\t' read -r key planned file line_no value <<< "$entry"
    printf '  - %s: 计划值=%s；%s:%s 为 %s\n' "$key" "$planned" "$file" "$line_no" "$value"
  done
}

audit() {
  collect_snapshot
  analyze_issues
  choose_targets
  prepare_conf "false"
  scan_sysctl_conflicts "true"
  ensure_dirs
  print_snapshot
  show_issues_and_actions
  print_sysctl_conflicts
  write_report_file
  if [[ -f "$REPORT_FILE" ]]; then
    printf '\n报告已保存到: %s\n' "$REPORT_FILE"
  fi
  if [[ "$HAS_BBR" == "false" ]]; then
    printf '\n%b建议%b: 先升级到发行版正式支持 BBR 的内核，再重新执行本脚本的 apply。\n' "$BOLD" "$PLAIN"
  fi
}

apply() {
  local -a runtime_warnings=() runtime_actions=() post_warnings=() post_actions=()

  maybe_load_bbr_modules
  ensure_dirs
  collect_snapshot
  analyze_issues
  choose_targets
  capture_pre_apply_state
  prepare_conf "true"
  scan_sysctl_conflicts "false"
  create_backup_bundle
  if [[ "$FIX_CONFLICTS" == "true" && ${#SYSCTL_CONFLICTS[@]} -gt 0 ]]; then
    fix_sysctl_conflicts
    write_backup_manifest
  fi
  scan_sysctl_conflicts "true"
  write_conf
  apply_conf_file "$CONF_FILE"
  apply_live_qdisc
  write_backup_manifest
  if (( ${#WARNINGS[@]} > 0 )); then
    runtime_warnings=("${WARNINGS[@]}")
  fi
  if (( ${#ACTIONS[@]} > 0 )); then
    runtime_actions=("${ACTIONS[@]}")
  fi
  collect_snapshot
  analyze_issues
  if (( ${#WARNINGS[@]} > 0 )); then
    post_warnings=("${WARNINGS[@]}")
  fi
  if (( ${#ACTIONS[@]} > 0 )); then
    post_actions=("${ACTIONS[@]}")
  fi
  WARNINGS=()
  ACTIONS=()
  if (( ${#runtime_warnings[@]} > 0 )); then
    for item in "${runtime_warnings[@]}"; do
      warning_exists "$item" || WARNINGS+=("$item")
    done
  fi
  if (( ${#post_warnings[@]} > 0 )); then
    for item in "${post_warnings[@]}"; do
      warning_exists "$item" || WARNINGS+=("$item")
    done
  fi
  if (( ${#runtime_actions[@]} > 0 )); then
    for item in "${runtime_actions[@]}"; do
      action_exists "$item" || ACTIONS+=("$item")
    done
  fi
  if (( ${#post_actions[@]} > 0 )); then
    for item in "${post_actions[@]}"; do
      action_exists "$item" || ACTIONS+=("$item")
    done
  fi
  evaluate_reboot_requirement
  build_change_summary
  write_report_file

  if [[ "$DRY_RUN" == "true" ]]; then
    info "DRY RUN：预演完成，系统未被修改。"
  else
    ok "配置已写入 ${CONF_FILE}"
    ok "回滚点已写入 ${BACKUP_DIR}"
  fi

  print_change_summary
  print_snapshot
  show_issues_and_actions
  print_sysctl_conflicts
  if [[ -f "$REPORT_FILE" ]]; then
    printf '\n报告已保存到: %s\n' "$REPORT_FILE"
  fi
  if [[ "$DRY_RUN" != "true" ]]; then
    maybe_auto_reboot
  fi
}

rollback() {
  ensure_dirs
  ISSUES=()
  WARNINGS=()
  ACTIONS=()
  local manifest=""

  if [[ -r "$LATEST_BACKUP_FILE" ]]; then
    manifest="$(cat "$LATEST_BACKUP_FILE")"
  fi
  [[ -n "$manifest" ]] || die "未找到最近一次回滚点。"

  info "使用回滚点: ${manifest}"
  restore_from_manifest "$manifest"

  if [[ "$DRY_RUN" == "true" ]]; then
    info "DRY RUN：回滚预演完成，系统未被修改。"
  else
    ok "已回滚最近一次由 ${APP_NAME} 持久化的 sysctl 改动，并恢复先前的配置文件状态。"
  fi

  if (( ${#ISSUES[@]} > 0 || ${#WARNINGS[@]} > 0 || ${#ACTIONS[@]} > 0 )); then
    show_issues_and_actions
  fi
}

status() {
  collect_snapshot
  analyze_issues
  choose_targets
  prepare_conf "false"
  scan_sysctl_conflicts "true"
  print_snapshot
  show_issues_and_actions
  print_sysctl_conflicts
}

usage() {
  cat <<USAGE
${APP_NAME} ${APP_VERSION}

用法:
  $0                      默认直接应用自适应 BBR/TCP 调优
  $0 apply                应用自适应 BBR/TCP 调优
  $0 menu                 交互菜单
  $0 audit                只做诊断，不改系统
  $0 status               显示当前状态
  $0 rollback             回滚最近一次改动

可选参数:
  --dry-run               预演，不落盘、不改 sysctl
  --quiet                 安静模式
  --no-live-qdisc         不尝试实时替换当前接口的 qdisc
  --no-auto-reboot        需要重启时只提示，不自动执行 reboot
  --auto-reboot           即使在非交互环境中，也允许需要时自动重启
  --fix-conflicts         自动注释会在重启后覆盖本脚本配置的后置 sysctl 定义
  --help, -h              显示帮助

说明:
  1. 脚本优先检测当前内核是否真正暴露了 bbr，而不是只看 uname 版本。
  2. audit / status 保持只读，不再为了检测状态而主动 modprobe 模块。
  3. 调优原则是“启用 BBR + fq，放大自动调优上限，避免无证据地堆高副作用参数”。
  4. 对 fs.file-max / nf_conntrack_max / netdev_max_backlog 的提升，只有在确实接近瓶颈时才会触发。
  5. 如果 apply 曾实时替换过当前出口接口的简单根 qdisc，rollback 会一并尝试恢复。
  6. 脚本会扫描后置 sysctl 覆盖项；需要时可配合 --fix-conflicts 清理冲突。
  7. 当 default_qdisc 已持久化但当前活跃 qdisc 仍需靠接口重建才能生效时，交互式默认自动重启，非交互默认只提示。
USAGE
}

menu() {
  while true; do
    echo
    echo "${APP_NAME} ${APP_VERSION}"
    echo "1) 审计诊断"
    echo "2) 应用自适应 BBR/TCP 调优"
    echo "3) 回滚最近一次改动"
    echo "4) 查看当前状态"
    echo "0) 退出"
    read -r -p "请选择 [0-4]: " choice
    case "$choice" in
      1) audit ;;
      2) apply ;;
      3) rollback ;;
      4) status ;;
      0) exit 0 ;;
      *) warn "无效选项。" ;;
    esac
  done
}

parse_args() {
  MODE=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      audit|apply|rollback|status|menu)
        [[ -z "$MODE" ]] || die "重复指定命令: $1"
        MODE="$1"
        ;;
      help|--help|-h)
        MODE="help"
        ;;
      --dry-run)
        DRY_RUN="true"
        ;;
      --quiet)
        QUIET="true"
        ;;
      --no-live-qdisc)
        LIVE_QDISC="false"
        ;;
      --no-auto-reboot)
        AUTO_REBOOT="false"
        ;;
      --auto-reboot)
        AUTO_REBOOT="true"
        ;;
      --fix-conflicts)
        FIX_CONFLICTS="true"
        ;;
      *)
        die "未知参数: $1"
        ;;
    esac
    shift
  done
  [[ -n "$MODE" ]] || MODE="apply"
}

main() {
  need_cmd sysctl
  parse_args "$@"
  root_maybe_required

  case "$MODE" in
    apply|rollback|menu)
      resolve_lock_file
      lock_self
      ;;
  esac

  case "$MODE" in
    audit) audit ;;
    apply) apply ;;
    rollback) rollback ;;
    status) status ;;
    menu) menu ;;
    help) usage ;;
    *) die "未知命令: ${MODE}" ;;
  esac
}

main "$@"
