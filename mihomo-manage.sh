#!/usr/bin/env bash
# Mihomo Linux 管理工具 v2.0（Debian 系：Ubuntu / Kali 等）
# 用法：sudo mihomo-manage
set -uo pipefail

DEFAULT_SERVICE_NAME="system-secure"
DEFAULT_TARGET_DIR="/opt/mihomo"
MANAGER_DIR="/usr/local/lib/mihomo-manage"
MANAGER_BIN="/usr/local/bin/mihomo-manage"
STATE_DIR="/var/lib/mihomo-manage"
STATE_FILE="$STATE_DIR/manager.conf"
LOG_DIR="/var/log/mihomo-manage"
LOG_FILE="$LOG_DIR/sub-update.log"
UNIT_DIR="/etc/systemd/system"
TIMER_SERVICE_NAME="mihomo-manage-sub-update.service"
TIMER_UNIT_NAME="mihomo-manage-sub-update.timer"
RAW_BASE="https://raw.githubusercontent.com/pursork/mihomo-manage/main"
MIHOMO_VERSION="${MIHOMO_VERSION:-v1.19.35}"
GH_PROXY="${MIHOMO_GH_PROXY-https://gh-proxy.com/}"
PROXY_ACTIVE=0
AUTO_MODE=0
SAVED_EXTERNAL_CONTROLLER=""
TMP_DIR=""
LAST_BACKUP_DIR=""
VALIDATION_ERROR=""

# ── Root check（普通用户自动用 sudo 重新执行）─────────────────────────────────
if [[ $EUID -ne 0 ]]; then
    if command -v sudo >/dev/null 2>&1; then
        exec sudo bash "$0" "$@"
    fi
    echo "[错误] 请以 root 身份运行：sudo mihomo-manage" >&2
    exit 1
fi

# ── 状态与路径 ────────────────────────────────────────────────────────────────
SAVED_SERVICE_NAME="$DEFAULT_SERVICE_NAME"
SAVED_TARGET_DIR="$DEFAULT_TARGET_DIR"
if [[ -f "$STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$STATE_FILE" 2>/dev/null || true
fi

SERVICE_NAME="${MIHOMO_SERVICE_NAME:-${SAVED_SERVICE_NAME:-$DEFAULT_SERVICE_NAME}}"
TARGET_DIR="${MIHOMO_TARGET_DIR:-${SAVED_TARGET_DIR:-$DEFAULT_TARGET_DIR}}"
CONF_DIR="$TARGET_DIR/conf"
MIHOMO_BIN="$TARGET_DIR/mihomo-linux-amd64"
SERVICE_FILE="$UNIT_DIR/${SERVICE_NAME}.service"
SETTINGS_FILE="$CONF_DIR/user-settings.json"
SUBSCRIPTION_FILE="$CONF_DIR/subscription.yaml"
CONFIG_FILE="$CONF_DIR/config.yaml"
BACKUP_ROOT="$CONF_DIR/backups"
TIMER_SERVICE_FILE="$UNIT_DIR/$TIMER_SERVICE_NAME"
TIMER_UNIT_FILE="$UNIT_DIR/$TIMER_UNIT_NAME"

# ── 输出函数 ──────────────────────────────────────────────────────────────────
ok()   { printf '\033[32m  [OK] %s\033[0m\n' "$*"; }
fail() { printf '\033[31m\n  [错误] %s\033[0m\n' "$*"; }
step() { printf '\033[36m\n[步骤] %s\033[0m\n' "$*"; }
warn() { printf '\033[33m  [警告] %s\033[0m\n' "$*"; }
info() { printf '\033[36m  [*] %s\033[0m\n' "$*"; }

pause_return() {
    [[ "$AUTO_MODE" -eq 1 ]] && return 0
    read -r -p "  按 Enter 返回" _ || true
}

cleanup_tmp() {
    if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
    TMP_DIR=""
}
trap cleanup_tmp EXIT

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

bool_is_true() {
    case "${1,,}" in
        true|1|yes|y|on) return 0 ;;
        *) return 1 ;;
    esac
}

resp_header_value() {
    local name="${1,,}"
    printf '%s\n' "${SUB_RESP_HEADERS:-}" | tr -d '\r' | awk -v key="$name" '
        BEGIN { IGNORECASE=1 }
        tolower($0) ~ ("^" key ":") {
            sub(/^[^:]*:[[:space:]]*/, "", $0)
            print $0
            exit
        }' | sed 's/[[:space:]]*$//'
}

# ── 设备身份与 HWID ──────────────────────────────────────────────────────────
# 与 FlClashX / Remnawave / 3x-ui 标准兼容：x-hwid / x-device-os / x-ver-os / x-device-model
compact_hwid_hash() {
    local source="$1"
    printf '%s' "$source" | sha256sum | awk '{print substr($1, 1, 16)}' | tr '[:lower:]' '[:upper:]'
}

platform_hwid_auto() {
    local source=""
    if [[ -r /etc/machine-id ]]; then
        source="$(tr -d '[:space:]' < /etc/machine-id 2>/dev/null || true)"
    fi
    if [[ -z "$source" && -r /var/lib/dbus/machine-id ]]; then
        source="$(tr -d '[:space:]' < /var/lib/dbus/machine-id 2>/dev/null || true)"
    fi
    if [[ -z "$source" && -r /sys/class/dmi/id/product_uuid ]]; then
        source="$(tr -d '[:space:]' < /sys/class/dmi/id/product_uuid 2>/dev/null || true)"
    fi
    if [[ -z "$source" ]]; then
        source="$(hostname 2>/dev/null || echo unknown-linux-host)"
    fi
    compact_hwid_hash "$source"
}

get_effective_hwid() {
    local manual=""
    manual="$(trim "${hwid_override:-}")"
    if [[ -n "$manual" ]]; then
        printf '%s' "$manual"
    else
        platform_hwid_auto
    fi
}

os_release_value() {
    local key="$1" file="/etc/os-release" line=""
    [[ -r "$file" ]] || return 1
    line="$(grep -E "^${key}=" "$file" 2>/dev/null | head -n 1 || true)"
    [[ -n "$line" ]] || return 1
    line="${line#*=}"
    line="${line%\"}"; line="${line#\"}"
    line="${line%\'}"; line="${line#\'}"
    printf '%s' "$line"
}

device_os_name() { printf 'Linux'; }
device_os_version() {
    local v=""
    v="$(os_release_value VERSION_ID || true)"
    [[ -z "$v" ]] && v="$(uname -r 2>/dev/null || echo unknown)"
    printf '%s' "$v"
}
device_model_name() {
    local n=""
    n="$(os_release_value NAME || true)"
    [[ -z "$n" ]] && n="$(uname -s 2>/dev/null || echo Linux)"
    printf '%s' "$n"
}

validate_subscription_request_settings() {
    local norm
    if ! norm="$(normalize_bool "${hwid_enabled:-false}")"; then
        fail "hwid_enabled 只能是 true 或 false。"
        return 1
    fi
    hwid_enabled="$norm"
    hwid_override="$(trim "${hwid_override:-}")"
    if [[ -n "$hwid_override" && ! "$hwid_override" =~ ^[a-zA-Z0-9=-]{10,64}$ ]]; then
        fail "手动 HWID 必须为 10-64 位，仅允许字母、数字、= 和 -。"
        return 1
    fi
    subscription_user_agent="$(trim "${subscription_user_agent:-}")"
    if [[ -z "$subscription_user_agent" ]]; then
        subscription_user_agent="FlClashX/0.5.12"
    fi
    if [[ "$subscription_user_agent" == *$'\r'* || "$subscription_user_agent" == *$'\n'* || ${#subscription_user_agent} -gt 255 ]]; then
        fail "User-Agent 不能包含换行且长度不能超过 255。"
        return 1
    fi
    return 0
}

# ── 下载（GitHub 直连失败自动切换 gh-proxy）──────────────────────────────────
fetch_url() {
    local url="$1" out="$2" desc="${3:-资源}"
    local -a urls=()
    if [[ "$PROXY_ACTIVE" -eq 1 && -n "$GH_PROXY" ]]; then
        urls+=("${GH_PROXY%/}/$url")
    fi
    urls+=("$url")
    if [[ "$PROXY_ACTIVE" -eq 0 && -n "$GH_PROXY" ]]; then
        urls+=("${GH_PROXY%/}/$url")
    fi

    local u
    for u in "${urls[@]}"; do
        rm -f "$out"
        if curl -fsSL --connect-timeout 10 --max-time 300 --retry 1 -o "$out" "$u" 2>/dev/null && [[ -s "$out" ]]; then
            if [[ "$u" != "$url" ]]; then
                PROXY_ACTIVE=1
                info "$desc 通过备用代理（gh-proxy）下载成功。"
            fi
            return 0
        fi
        rm -f "$out"
    done
    return 1
}

fetch_subscription() {
    local url="$1" out="$2"
    if [[ ! "$url" =~ ^https?:// ]]; then
        SUB_FETCH_ERROR="订阅链接格式无效。"
        return 1
    fi
    SUB_HTTP_CODE="000"
    SUB_FETCH_ERROR=""
    SUB_RESP_HEADERS=""

    local ua="${subscription_user_agent:-FlClashX/0.5.12}"
    ua="$(trim "$ua")"
    [[ -z "$ua" ]] && ua="FlClashX/0.5.12"
    local -a curl_headers=(-A "$ua")

    if bool_is_true "${hwid_enabled:-false}"; then
        local hwid
        hwid="$(get_effective_hwid)"
        if [[ ! "$hwid" =~ ^[a-zA-Z0-9=-]{10,64}$ ]]; then
            SUB_FETCH_ERROR="当前 HWID 无效（需 10-64 位字母、数字、= 或 -），请检查手动 HWID 设置。"
            return 1
        fi
        local dev_os dev_ver dev_model
        dev_os="$(device_os_name)"
        dev_ver="$(device_os_version)"
        dev_model="$(device_model_name)"
        curl_headers+=(-H "x-hwid: $hwid" -H "x-device-os: $dev_os" -H "x-ver-os: $dev_ver" -H "x-device-model: $dev_model")
    fi

    local header_file
    header_file="$(mktemp /tmp/mihomo-sub-hdr-XXXXXX)" || { SUB_FETCH_ERROR="创建临时文件失败。"; return 1; }
    local code rc=0
    code="$(curl -sSL --connect-timeout 30 --max-time 60 -D "$header_file" -o "$out" -w '%{http_code}' "${curl_headers[@]}" "$url" 2>/dev/null)" || rc=$?
    if [[ $rc -ne 0 ]]; then
        SUB_FETCH_ERROR="网络请求失败，请检查订阅链接和网络连接（curl 退出码 $rc）。"
        rm -f "$header_file" "$out"
        return 1
    fi
    SUB_HTTP_CODE="${code:-000}"
    # 只保留最后一次重定向后的响应头（curl -D 会写入多个响应块）
    SUB_RESP_HEADERS="$(awk 'BEGIN{IGNORECASE=1} /^HTTP\//{buf=""} {buf=buf $0 "\n"} END{printf "%s", buf}' "$header_file" 2>/dev/null)"
    rm -f "$header_file"

    local hwid_not_supported hwid_max_reached hwid_limit hwid_active
    hwid_active="$(resp_header_value x-hwid-active)"
    hwid_not_supported="$(resp_header_value x-hwid-not-supported)"
    hwid_max_reached="$(resp_header_value x-hwid-max-devices-reached)"
    hwid_limit="$(resp_header_value x-hwid-limit)"
    local current_hwid="[未启用]"
    if bool_is_true "${hwid_enabled:-false}"; then
        current_hwid="$(get_effective_hwid)"
    fi

    if bool_is_true "$hwid_max_reached" || bool_is_true "$hwid_limit"; then
        SUB_FETCH_ERROR="设备数量已达服务端上限（当前 HWID: ${current_hwid}）。请在服务商面板删除旧设备或联系客服后重试。"
        rm -f "$out"
        return 1
    fi
    if bool_is_true "$hwid_not_supported"; then
        SUB_FETCH_ERROR="服务端提示不支持当前 HWID 格式（当前 HWID: ${current_hwid}）。请检查手动 HWID 或使用 FlClashX 兼容模式。"
        rm -f "$out"
        return 1
    fi

    if [[ "$SUB_HTTP_CODE" -eq 404 || "$SUB_HTTP_CODE" -eq 403 ]]; then
        if bool_is_true "${hwid_enabled:-false}"; then
            SUB_FETCH_ERROR="订阅拉取失败（HTTP ${SUB_HTTP_CODE}）。服务端可能拒绝了当前设备的 HWID（${current_hwid}）或订阅链接已失效。"
        else
            SUB_FETCH_ERROR="订阅拉取失败（HTTP ${SUB_HTTP_CODE}）。该面板可能启用了 HWID 设备限制，请在 mihomo-manage 的“7. 订阅请求设置”中开启 HWID 后重试。"
        fi
        rm -f "$out"
        return 1
    fi
    if [[ ! "$SUB_HTTP_CODE" =~ ^2[0-9][0-9]$ ]]; then
        SUB_FETCH_ERROR="订阅拉取失败（HTTP ${SUB_HTTP_CODE}）。"
        rm -f "$out"
        return 1
    fi
    return 0
}

ensure_deps() {
    if ! command -v systemctl >/dev/null 2>&1; then
        fail "未找到 systemd（systemctl），当前系统不受支持。"
        return 1
    fi
    local -a missing=()
    command -v curl >/dev/null 2>&1 || missing+=(curl)
    command -v python3 >/dev/null 2>&1 || missing+=(python3)
    if [[ ${#missing[@]} -gt 0 ]]; then
        if ! command -v apt-get >/dev/null 2>&1; then
            fail "缺少依赖：${missing[*]}，且未找到 apt-get，请手动安装后重试。"
            return 1
        fi
        info "正在安装依赖：${missing[*]} ..."
        if ! DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 ||
           ! DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends ca-certificates "${missing[@]}" >/dev/null 2>&1; then
            fail "依赖安装失败，请检查网络或手动安装：${missing[*]}"
            return 1
        fi
    fi
    return 0
}

# ── 配置/状态持久化 ───────────────────────────────────────────────────────────
set_default_settings() {
    secret=""
    auth=""
    external_ui_name="Default"
    external_controller="127.0.0.1:9090"
    external_ui="ui"
    subscription_url=""
    mixed_port=""
    allow_lan=""
    ipv6=""
    tun_enable="true"
    tun_stack="mixed"
    tun_device="utun10123"
    tun_auto_route="true"
    tun_auto_detect_interface="true"
    tun_strict_route="true"
    dns_enable=""
    dns_listen=""
    dns_nameserver=""
    dns_fallback=""
    auto_update_sub="off"
    hwid_enabled="false"
    hwid_override=""
    subscription_user_agent="FlClashX/0.5.12"
}

load_settings() {
    set_default_settings
    SAVED_EXTERNAL_CONTROLLER="$external_controller"
    [[ -f "$SETTINGS_FILE" ]] || return 0
    local dump
    dump="$(python3 - "$SETTINGS_FILE" <<'PY'
import json, shlex, sys

defaults = {
    "secret": "", "auth": "", "external_ui_name": "Default", "subscription_url": "",
    "external_controller": "127.0.0.1:9090", "external_ui": "ui",
    "mixed_port": "", "allow_lan": "", "ipv6": "",
    "tun_enable": "true", "tun_stack": "mixed", "tun_device": "utun10123",
    "tun_auto_route": "true", "tun_auto_detect_interface": "true",
    "tun_strict_route": "true",
    "dns_enable": "", "dns_listen": "", "dns_nameserver": "", "dns_fallback": "",
    "auto_update_sub": "off",
    "hwid_enabled": "false", "hwid_override": "", "subscription_user_agent": "FlClashX/0.5.12",
}
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    data = {}
if not isinstance(data, dict):
    data = {}
for k, default in defaults.items():
    v = data.get(k, default)
    if v is None:
        v = default
    if isinstance(v, bool):
        v = "true" if v else "false"
    elif isinstance(v, (int, float)):
        v = str(v)
    elif not isinstance(v, str):
        v = ""
    print(f"{k}={shlex.quote(v)}")
PY
)" || { warn "读取 user-settings.json 失败，使用默认值。"; return 0; }
    eval "$dump"
    SAVED_EXTERNAL_CONTROLLER="${external_controller:-}"
}

save_settings() {
    mkdir -p "$CONF_DIR"
    python3 - "$SETTINGS_FILE" \
        "secret=$secret" \
        "auth=$auth" \
        "external_ui_name=$external_ui_name" \
        "external_controller=$external_controller" \
        "external_ui=$external_ui" \
        "subscription_url=$subscription_url" \
        "mixed_port=$mixed_port" \
        "allow_lan=$allow_lan" \
        "ipv6=$ipv6" \
        "tun_enable=$tun_enable" \
        "tun_stack=$tun_stack" \
        "tun_device=$tun_device" \
        "tun_auto_route=$tun_auto_route" \
        "tun_auto_detect_interface=$tun_auto_detect_interface" \
        "tun_strict_route=$tun_strict_route" \
        "dns_enable=$dns_enable" \
        "dns_listen=$dns_listen" \
        "dns_nameserver=$dns_nameserver" \
        "dns_fallback=$dns_fallback" \
        "auto_update_sub=$auto_update_sub" \
        "hwid_enabled=$hwid_enabled" \
        "hwid_override=$hwid_override" \
        "subscription_user_agent=$subscription_user_agent" <<'PY'
import json, os, sys, tempfile

path = sys.argv[1]
try:
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        data = {}
except Exception:
    data = {}

for item in sys.argv[2:]:
    key, _, value = item.partition("=")
    data[key] = value

directory = os.path.dirname(path) or "."
fd, tmp = tempfile.mkstemp(prefix=".settings-", dir=directory)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
finally:
    if os.path.exists(tmp):
        os.unlink(tmp)
PY
    local rc=$?
    chmod 600 "$SETTINGS_FILE" 2>/dev/null || true
    return $rc
}

save_state() {
    mkdir -p "$STATE_DIR"
    chmod 700 "$STATE_DIR"
    {
        printf 'SAVED_SERVICE_NAME=%q\n' "$SERVICE_NAME"
        printf 'SAVED_TARGET_DIR=%q\n' "$TARGET_DIR"
    } > "$STATE_FILE"
    chmod 600 "$STATE_FILE"
}

# ── 控制块与配置组装 ──────────────────────────────────────────────────────────
yaml_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '%s' "$s"
}

ui_folder_path() {
    local base="${1:-ui}"
    local name="${2:-Default}"
    base="${base%/}"
    [[ -z "$base" ]] && base="ui"
    printf '%s' "$CONF_DIR/$base/$name"
}

split_comma_lines() {
    local raw="$1" item
    local -a items=()
    IFS=',' read -ra items <<< "$raw"
    for item in "${items[@]}"; do
        item="$(trim "$item")"
        [[ -n "$item" ]] && printf '    - "%s"\n' "$(yaml_escape "$item")"
    done
}

build_control_block() {
    local ui="${external_ui_name:-Default}"
    printf '# ── Managed by mihomo-manage ──────────────────────\n'
    if [[ -n "$secret" ]]; then
        printf 'secret: "%s"\n' "$(yaml_escape "$secret")"
    fi
    if [[ -n "$auth" ]]; then
        printf 'authentication:\n  - "%s"\n' "$(yaml_escape "$auth")"
    fi
    # mihomo 的 HTTP UI 路由固定为 /ui，且只按 external-ui 指向的目录提供文件；
    # 因此这里写入“基础目录/UI 子目录名”，不再单独写 external-ui-name（否则下载路径会二次拼接）。
    if [[ -n "$external_ui" ]]; then
        local ui_base="${external_ui%/}"
        printf 'external-ui: "%s"\n' "$(yaml_escape "${ui_base}/${ui}")"
    fi
    printf 'external-ui-url: "https://codeload.github.com/MetaCubeX/metacubexd/zip/refs/heads/gh-pages"\n'
    if [[ -n "$external_controller" ]]; then
        printf 'external-controller: "%s"\n' "$(yaml_escape "$external_controller")"
    fi
    [[ -n "$mixed_port" ]] && printf 'mixed-port: %s\n' "$mixed_port"
    [[ -n "$allow_lan" ]] && printf 'allow-lan: %s\n' "$allow_lan"
    [[ -n "$ipv6" ]] && printf 'ipv6: %s\n' "$ipv6"
    printf 'tun:\n'
    printf '  enable: %s\n' "${tun_enable:-true}"
    printf '  stack: %s\n' "${tun_stack:-mixed}"
    printf '  device: "%s"\n' "$(yaml_escape "${tun_device:-utun10123}")"
    printf '  auto-route: %s\n' "${tun_auto_route:-true}"
    printf '  auto-detect-interface: %s\n' "${tun_auto_detect_interface:-true}"
    printf '  strict-route: %s\n' "${tun_strict_route:-true}"
    printf '  dns-hijack:\n    - any:53\n    - tcp://any:53\n'
    if [[ -n "$dns_enable$dns_listen$dns_nameserver$dns_fallback" ]]; then
        printf 'dns:\n'
        [[ -n "$dns_enable" ]] && printf '  enable: %s\n' "$dns_enable"
        [[ -n "$dns_listen" ]] && printf '  listen: "%s"\n' "$(yaml_escape "$dns_listen")"
        if [[ -n "$dns_nameserver" ]]; then
            printf '  nameserver:\n'
            split_comma_lines "$dns_nameserver"
        fi
        if [[ -n "$dns_fallback" ]]; then
            printf '  fallback:\n'
            split_comma_lines "$dns_fallback"
        fi
    fi
    printf '# ─────────────────────────────────────────────────\n\n'
}

build_candidate_config() {
    local sub_file="$1" out="$2" cb_file
    cb_file="$(mktemp /tmp/mihomo-cb-XXXXXX)" || return 1
    build_control_block > "$cb_file"
    python3 - "$cb_file" "$sub_file" "$out" <<'PY'
import re, sys

control_path, sub_path, out_path = sys.argv[1], sys.argv[2], sys.argv[3]
control_text = open(control_path, "r", encoding="utf-8", errors="replace").read()
sub_text = open(sub_path, "r", encoding="utf-8", errors="replace").read()

controlled = set()
for line in control_text.splitlines():
    m = re.match(r"^([A-Za-z0-9_-]+):", line)
    if m:
        controlled.add(m.group(1))

out_lines = []
skipping = False
for line in sub_text.splitlines():
    if line and not line[0].isspace() and line[0] not in "#-":
        m = re.match(r"^([A-Za-z0-9_-]+):", line)
        if m:
            if m.group(1) in controlled:
                skipping = True
                continue
            skipping = False
        else:
            skipping = False
    if skipping:
        if line.strip() == "" or line[0] in " \t" or line.startswith("#"):
            continue
        skipping = False
    out_lines.append(line)

merged = control_text
if out_lines:
    merged += "\n".join(out_lines) + "\n"
with open(out_path, "w", encoding="utf-8", newline="\n") as f:
    f.write(merged)
PY
    local rc=$?
    rm -f "$cb_file"
    return $rc
}

# ── 配置校验 / 备份 / 回滚 ────────────────────────────────────────────────────
validate_candidate() {
    local candidate="$1" stage
    VALIDATION_ERROR=""
    if [[ ! -x "$MIHOMO_BIN" ]]; then
        VALIDATION_ERROR="未找到可执行的内核：$MIHOMO_BIN"
        return 1
    fi
    stage="$(mktemp -d /tmp/mihomo-validate-XXXXXX)" || return 1
    cp "$candidate" "$stage/config.yaml"
    [[ -f "$CONF_DIR/GeoIP.dat" ]] && cp "$CONF_DIR/GeoIP.dat" "$stage/GeoIP.dat"
    [[ -f "$CONF_DIR/GeoSite.dat" ]] && cp "$CONF_DIR/GeoSite.dat" "$stage/GeoSite.dat"
    local output rc
    output="$("$MIHOMO_BIN" -t -d "$stage" 2>&1)"
    rc=$?
    rm -rf "$stage"
    if [[ $rc -ne 0 ]]; then
        VALIDATION_ERROR="$output"
        return 1
    fi
    return 0
}

create_backup() {
    local ts dir f
    ts="$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$BACKUP_ROOT"
    chmod 700 "$BACKUP_ROOT"
    dir="$BACKUP_ROOT/backup-$ts"
    [[ -e "$dir" ]] && dir="$BACKUP_ROOT/backup-${ts}-$$"
    mkdir -p "$dir"
    chmod 700 "$dir"
    for f in config.yaml subscription.yaml user-settings.json; do
        if [[ -f "$CONF_DIR/$f" ]]; then
            cp -p "$CONF_DIR/$f" "$dir/$f"
            chmod 600 "$dir/$f"
        fi
    done
    LAST_BACKUP_DIR="$dir"

    local -a dirs=()
    mapfile -t dirs < <(find "$BACKUP_ROOT" -maxdepth 1 -mindepth 1 -type d -name 'backup-*' \
        -printf '%T@ %p\n' 2>/dev/null | sort -rn | cut -d' ' -f2-)
    local i
    for ((i = 5; i < ${#dirs[@]}; i++)); do
        rm -rf "${dirs[$i]}"
    done
    return 0
}

restore_backup() {
    local dir="$1" f
    [[ -d "$dir" ]] || return 1
    for f in config.yaml subscription.yaml user-settings.json; do
        if [[ -f "$dir/$f" ]]; then
            cp -p "$dir/$f" "$CONF_DIR/$f"
            chmod 600 "$CONF_DIR/$f"
        else
            rm -f "$CONF_DIR/$f"
        fi
    done
    return 0
}

apply_permissions() {
    chown -R root:root "$TARGET_DIR" 2>/dev/null || true
    find "$TARGET_DIR" -type d -exec chmod 700 {} + 2>/dev/null || true
    find "$TARGET_DIR" -type f -exec chmod 600 {} + 2>/dev/null || true
    [[ -f "$MIHOMO_BIN" ]] && chmod 755 "$MIHOMO_BIN"
    chmod 600 "$CONF_DIR"/*.yaml "$CONF_DIR"/*.json 2>/dev/null || true
    [[ -d "$BACKUP_ROOT" ]] && chmod 700 "$BACKUP_ROOT" 2>/dev/null || true
}

extract_zip_strip_root() {
    local zip_file="$1" dest="$2"
    python3 - "$zip_file" "$dest" <<'PY'
import os, shutil, sys, zipfile

src, dest = sys.argv[1], sys.argv[2]
os.makedirs(dest, exist_ok=True)
with zipfile.ZipFile(src) as z:
    names = [n for n in z.namelist()
             if not n.endswith('/') and not n.startswith('__MACOSX/')
             and not os.path.basename(n) == '.DS_Store']
    if not names:
        raise SystemExit('压缩包为空')
    top = {n.split('/', 1)[0] for n in names if '/' in n}
    prefix = next(iter(top)) if len(top) == 1 and all('/' in n for n in names) else ''
    dest_abs = os.path.abspath(dest)
    for info in z.infolist():
        name = info.filename
        if info.is_dir() or name.startswith('__MACOSX/') or os.path.basename(name) == '.DS_Store':
            continue
        rel = name[len(prefix) + 1:] if prefix and name.startswith(prefix + '/') else name
        if not rel:
            continue
        target = os.path.abspath(os.path.join(dest_abs, rel))
        if not (target == dest_abs or target.startswith(dest_abs + os.sep)):
            continue
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with z.open(info) as fsrc, open(target, 'wb') as fdst:
            shutil.copyfileobj(fsrc, fdst)
PY
}

# ── 校验用户输入 ──────────────────────────────────────────────────────────────
normalize_bool() {
    local v="${1,,}"
    case "$v" in
        true|yes|y|1) printf 'true' ;;
        false|no|n|0) printf 'false' ;;
        *) return 1 ;;
    esac
}

normalize_external_controller() {
    local input trimmed lower host port
    input="${1:-}"
    trimmed="$(trim "$input")"
    lower="${trimmed,,}"
    if [[ -z "$trimmed" || "$trimmed" == "-" || "$lower" == "off" || "$lower" == "none" || "$lower" == "disabled" || "$lower" == "false" || "$trimmed" == "关闭" ]]; then
        NORMALIZED_CONTROLLER=""
        NORMALIZED_CONTROLLER_PORT=""
        return 0
    fi
    if [[ "$trimmed" =~ ^[0-9]+$ ]]; then
        trimmed="127.0.0.1:$trimmed"
    elif [[ "$trimmed" =~ ^:([0-9]+)$ ]]; then
        trimmed="0.0.0.0:${BASH_REMATCH[1]}"
    fi
    if [[ "$trimmed" =~ ^\[([0-9A-Fa-f:]+)\]:([0-9]+)$ ]]; then
        host="[${BASH_REMATCH[1]}]"
        port="${BASH_REMATCH[2]}"
    elif [[ "$trimmed" =~ ^([A-Za-z0-9._-]+):([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
    else
        fail "external-controller 格式无效：$trimmed（示例：127.0.0.1:9090 或仅端口 9090）"
        return 1
    fi
    port=$((10#$port))
    if (( port < 1 || port > 65535 )); then
        fail "external-controller 端口必须是 1-65535 的整数。"
        return 1
    fi
    NORMALIZED_CONTROLLER="${host}:${port}"
    NORMALIZED_CONTROLLER_PORT="$port"
    return 0
}

current_mihomo_pid() {
    local p=""
    if command -v systemctl >/dev/null 2>&1; then
        p="$(systemctl show -p MainPID --value "$SERVICE_NAME" 2>/dev/null | tr -d '[:space:]' || true)"
    fi
    if [[ "$p" =~ ^[0-9]+$ ]] && (( p > 0 )); then
        printf '%s' "$p"
    fi
}

port_listener_pid() {
    local port="$1" line
    if command -v ss >/dev/null 2>&1; then
        line="$(ss -H -ltnp "sport = :$port" 2>/dev/null | head -n 1 || true)"
        if [[ -z "$line" ]]; then
            return 0
        fi
        if [[ "$line" =~ pid=([0-9]+) ]]; then
            printf '%s' "${BASH_REMATCH[1]}"
        else
            printf 'unknown'
        fi
        return 0
    fi
    if command -v lsof >/dev/null 2>&1; then
        lsof -nP -iTCP:"$port" -sTCP:LISTEN -t 2>/dev/null | head -n 1 || true
        return 0
    fi
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$port" <<'PY' 2>/dev/null || true
import socket, sys
port = int(sys.argv[1])
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
try:
    s.bind(('127.0.0.1', port))
except OSError:
    print('unknown')
finally:
    s.close()
PY
    fi
}

check_controller_port_available() {
    local port="$1" owner cur pname="" saved_port=""
    owner="$(port_listener_pid "$port")"
    [[ -z "$owner" ]] && return 0
    cur="$(current_mihomo_pid)"
    if [[ -n "${SAVED_EXTERNAL_CONTROLLER:-}" && "$SAVED_EXTERNAL_CONTROLLER" =~ :([0-9]+)$ ]]; then
        saved_port="${BASH_REMATCH[1]}"
    fi
    # 仅允许“当前正运行的本服务此前已配置的 external-controller 端口”
    if [[ "$owner" != "unknown" && -n "$cur" && "$owner" == "$cur" && "$port" == "$saved_port" ]]; then
        return 0
    fi
    if [[ "$owner" =~ ^[0-9]+$ ]]; then
        pname="$(cat "/proc/$owner/comm" 2>/dev/null || true)"
    fi
    if [[ "$owner" == "unknown" ]]; then
        fail "Web 管理端口 ${port} 已被占用，请更换端口后重试。"
    else
        fail "Web 管理端口 ${port} 已被进程占用（PID=${owner}${pname:+，进程=${pname}}），请更换端口后重试。"
    fi
    return 1
}

validate_settings_values() {
    validate_subscription_request_settings || return 1
    if [[ -z "$external_ui_name" ]]; then
        external_ui_name="Default"
    fi
    if [[ ! "$external_ui_name" =~ ^[A-Za-z0-9._-]+$ || "$external_ui_name" == "." || "$external_ui_name" == ".." ]]; then
        fail "UI 目录名称不合法：只能是字母、数字、点、下划线和连字符。"
        return 1
    fi
    if [[ -n "$mixed_port" ]]; then
        if [[ ! "$mixed_port" =~ ^[0-9]+$ ]] || (( mixed_port < 1 || mixed_port > 65535 )); then
            fail "mixed-port 必须是 1-65535 的整数。"
            return 1
        fi
    fi
    local key val norm
    if ! normalize_external_controller "$external_controller"; then
        return 1
    fi
    external_controller="$NORMALIZED_CONTROLLER"
    if [[ -n "$external_ui" && "$external_ui" != "-" ]]; then
        external_ui="${external_ui//\\//}"
        if [[ "$external_ui" == /* || "$external_ui" =~ ^[A-Za-z]: ]] || \
           [[ ! "$external_ui" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ ]] || \
           [[ "$external_ui" == *"/../"* || "$external_ui" == ".." || "$external_ui" == ../* || "$external_ui" == */.. ]]; then
            fail "external-ui 必须是相对 conf 目录的安全子路径，例如 ui。"
            return 1
        fi
    else
        external_ui=""
    fi
    if [[ -n "$external_controller" ]]; then
        check_controller_port_available "$NORMALIZED_CONTROLLER_PORT" || return 1
    fi
    # 可选布尔项（留空表示沿用订阅）
    for key in allow_lan ipv6 dns_enable; do
        val="${!key}"
        if [[ -n "$val" ]]; then
            if ! norm="$(normalize_bool "$val")"; then
                fail "$key 只能是 true 或 false。"
                return 1
            fi
            printf -v "$key" '%s' "$norm"
        fi
    done
    # TUN 布尔项（留空回落到 true）
    for key in tun_enable tun_auto_route tun_auto_detect_interface tun_strict_route; do
        val="${!key}"
        if [[ -z "$val" ]]; then
            printf -v "$key" '%s' "true"
            continue
        fi
        if ! norm="$(normalize_bool "$val")"; then
            fail "$key 只能是 true 或 false。"
            return 1
        fi
        printf -v "$key" '%s' "$norm"
    done
    if [[ -z "$tun_stack" ]]; then
        tun_stack="mixed"
    fi
    case "$tun_stack" in
        mixed|system|gvisor) ;;
        *) fail "tun stack 只能是 mixed、system 或 gvisor。"; return 1 ;;
    esac
    if [[ -z "$tun_device" ]]; then
        tun_device="utun10123"
    fi
    return 0
}

# ── 交互输入 ──────────────────────────────────────────────────────────────────
read_keep() {
    local label="$1" current="$2" clearable="${3:-1}" display input
    if [[ -n "$current" ]]; then
        display="$current"
    else
        display="空"
    fi
    read -r -p "  $label [当前: $display]：" input
    input="$(trim "$input")"
    if [[ -z "$input" ]]; then
        REPLY="$current"
    elif [[ "$input" == "-" && "$clearable" == "1" ]]; then
        REPLY=""
    else
        REPLY="$input"
    fi
}

prompt_extended_settings() {
    echo "  留空（Enter）保留当前值；输入 - 可清空可选项。" >&2

    read_keep "mixed-port（留空沿用订阅）" "$mixed_port" 1
    mixed_port="$REPLY"
    read_keep "allow-lan (true/false，留空沿用订阅)" "$allow_lan" 1
    allow_lan="$REPLY"
    read_keep "ipv6 (true/false，留空沿用订阅)" "$ipv6" 1
    ipv6="$REPLY"
    read_keep "TUN 启用 (true/false)" "$tun_enable" 0
    tun_enable="$REPLY"
    read_keep "TUN stack (mixed/system/gvisor)" "$tun_stack" 0
    tun_stack="$REPLY"
    read_keep "TUN device" "$tun_device" 0
    tun_device="$REPLY"
    read_keep "TUN auto-route (true/false)" "$tun_auto_route" 0
    tun_auto_route="$REPLY"
    read_keep "DNS 启用 (true/false，留空沿用订阅)" "$dns_enable" 1
    dns_enable="$REPLY"
    read_keep "DNS listen（如 0.0.0.0:1053，可留空）" "$dns_listen" 1
    dns_listen="$REPLY"
    read_keep "DNS nameserver（逗号分隔 IP/URL，可留空）" "$dns_nameserver" 1
    dns_nameserver="$REPLY"
    read_keep "DNS fallback（逗号分隔 IP/URL，可留空）" "$dns_fallback" 1
    dns_fallback="$REPLY"
    if [[ -n "$tun_auto_route" ]]; then
        local norm
        if norm="$(normalize_bool "$tun_auto_route")"; then
            tun_auto_route="$norm"
        fi
    fi
    validate_settings_values
}

# ── 服务管理 ──────────────────────────────────────────────────────────────────
service_installed() {
    [[ -f "$SERVICE_FILE" ]] && return 0
    systemctl list-unit-files 2>/dev/null | grep -q "^${SERVICE_NAME}\.service" && return 0
    return 1
}

service_running() {
    systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null
}

wait_active() {
    local timeout="${1:-10}" i
    for ((i = 0; i < timeout; i++)); do
        sleep 1
        service_running && return 0
    done
    return 1
}

wait_inactive() {
    local timeout="${1:-15}" i
    for ((i = 0; i < timeout; i++)); do
        sleep 1
        service_running || return 0
    done
    return 1
}

write_service_file() {
    mkdir -p "$UNIT_DIR"
    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Better Secure System.
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart="${MIHOMO_BIN}" -d "${CONF_DIR}"
Restart=on-failure
RestartSec=5
User=root

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$SERVICE_FILE"
}

# ── 选项 1：安装 / 重新安装 ───────────────────────────────────────────────────
do_install() {
    step "安装 Mihomo"
    if service_installed; then
        warn "服务 '$SERVICE_NAME' 已注册。如需重新安装，请先通过选项 3 卸载。"
        return 1
    fi
    ensure_deps || return 1

    echo "  请输入 Mihomo 订阅链接：" >&2
    local input_sub
    read -r -p "  > " input_sub
    input_sub="$(trim "$input_sub")"
    if [[ ! "$input_sub" =~ ^https?:// ]]; then
        fail "订阅链接必须是以 http:// 或 https:// 开头的非空地址。"
        return 1
    fi

    # 从头初始化配置变量（保留默认值）
    set_default_settings
    subscription_url="$input_sub"

    echo "  以下字段可留空：" >&2
    read -r -p "  Web 管理密钥 (secret)：" input_secret
    secret="$(trim "$input_secret")"
    read -r -p "  HTTP/SOCKS 认证 (格式 user:pass)：" input_auth
    auth="$(trim "$input_auth")"
    read -r -p "  Web UI 目录名称，留空默认 \"Default\"：" input_ui
    input_ui="$(trim "$input_ui")"
    external_ui_name="${input_ui:-Default}"
    read -r -p "  Web 管理监听 external-controller（回车默认 127.0.0.1:9090，输入 off 关闭）：" input_ctrl
    input_ctrl="$(trim "$input_ctrl")"
    if [[ -z "$input_ctrl" ]]; then
        external_controller="127.0.0.1:9090"
    elif [[ "$input_ctrl" == "-" ]]; then
        external_controller=""
    else
        external_controller="$input_ctrl"
    fi
    read -r -p "  Web UI 目录 external-ui（回车默认 ui）：" input_extui
    input_extui="$(trim "$input_extui")"
    external_ui="${input_extui:-ui}"
    read -r -p "  是否发送 HWID 设备标识以兼容 Remnawave / 3x-ui 面板？[y/N]：" input_hwid
    if [[ "${input_hwid,,}" == "y" ]]; then
        hwid_enabled="true"
    else
        hwid_enabled="false"
    fi
    hwid_override=""
    subscription_user_agent="FlClashX/0.5.12"
    validate_settings_values || return 1
    if bool_is_true "$hwid_enabled"; then
        info "已启用 HWID 请求头，当前设备 HWID：$(get_effective_hwid)（User-Agent：$subscription_user_agent）"
    fi

    local custom_ext
    read -r -p "  是否自定义扩展配置（端口/TUN/DNS）？[y/N]：" custom_ext
    if [[ "${custom_ext,,}" == "y" ]]; then
        prompt_extended_settings || return 1
    fi

    local arch
    case "$(uname -m)" in
        x86_64|amd64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        *) fail "不支持的 CPU 架构：$(uname -m)"; return 1 ;;
    esac

    TMP_DIR="$(mktemp -d /tmp/mihomo-install-XXXXXX)" || { fail "创建临时目录失败。"; return 1; }
    local tmp="$TMP_DIR"
    local target_existed=0
    [[ -d "$TARGET_DIR" ]] && target_existed=1

    step "下载 Mihomo 内核 (${arch})"
    local core_url="https://github.com/MetaCubeX/mihomo/releases/download/${MIHOMO_VERSION}/mihomo-linux-${arch}-${MIHOMO_VERSION}.gz"
    if ! fetch_url "$core_url" "$tmp/core.gz" "Mihomo 内核"; then
        fail "Mihomo 内核下载失败，请检查网络连接或设置 MIHOMO_GH_PROXY。"
        return 1
    fi
    if ! gzip -dc "$tmp/core.gz" > "$tmp/mihomo" 2>/dev/null || [[ ! -s "$tmp/mihomo" ]]; then
        fail "Mihomo 内核解压失败。"
        return 1
    fi
    chmod 755 "$tmp/mihomo"

    step "下载 GeoIP / GeoSite 数据"
    if ! fetch_url "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.dat" "$tmp/geoip.dat" "GeoIP 数据"; then
        fail "GeoIP 数据下载失败。"
        return 1
    fi
    if ! fetch_url "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geosite.dat" "$tmp/geosite.dat" "GeoSite 数据"; then
        fail "GeoSite 数据下载失败。"
        return 1
    fi

    step "下载 Web UI"
    if ! fetch_url "https://codeload.github.com/MetaCubeX/metacubexd/zip/refs/heads/gh-pages" "$tmp/ui.zip" "Web UI"; then
        fail "Web UI 下载失败。"
        return 1
    fi
    if ! extract_zip_strip_root "$tmp/ui.zip" "$tmp/ui"; then
        fail "Web UI 解压失败。"
        return 1
    fi

    step "拉取订阅配置"
    if ! fetch_subscription "$subscription_url" "$tmp/subscription.yaml"; then
        fail "${SUB_FETCH_ERROR:-拉取订阅失败，请检查订阅链接和网络连接。}"
        return 1
    fi
    if [[ ! -s "$tmp/subscription.yaml" ]]; then
        fail "订阅内容为空。"
        return 1
    fi

    step "组装并校验配置"
    build_candidate_config "$tmp/subscription.yaml" "$tmp/config.yaml"
    mkdir -p "$CONF_DIR"
    install -m 755 "$tmp/mihomo" "$MIHOMO_BIN"
    cp "$tmp/geoip.dat" "$CONF_DIR/GeoIP.dat"
    cp "$tmp/geosite.dat" "$CONF_DIR/GeoSite.dat"
    if ! validate_candidate "$tmp/config.yaml"; then
        fail "配置校验失败，安装已中止：\n$VALIDATION_ERROR"
        if [[ "$target_existed" -eq 0 ]]; then
            rm -rf "$TARGET_DIR"
        fi
        return 1
    fi

    step "写入配置与文件"
    ui_dest="$(ui_folder_path "$external_ui" "$external_ui_name")"
    mkdir -p "$(dirname "$ui_dest")"
    rm -rf "$ui_dest"
    cp -r "$tmp/ui" "$ui_dest"
    cp "$tmp/subscription.yaml" "$SUBSCRIPTION_FILE"
    cp "$tmp/config.yaml" "$CONFIG_FILE"
    save_settings || { fail "保存用户配置失败。"; return 1; }
    save_state

    step "注册 systemd 服务"
    write_service_file
    apply_permissions
    systemctl daemon-reload
    if ! systemctl enable "$SERVICE_NAME" >/dev/null 2>&1; then
        fail "systemctl enable 失败。"
        return 1
    fi
    systemctl start "$SERVICE_NAME" >/dev/null 2>&1 || true
    if wait_active 10; then
        sleep 2
        if service_running; then
            ok "服务已启动并运行。"
        else
            warn "服务启动后很快退出，请检查：journalctl -u $SERVICE_NAME -n 30 --no-pager"
            return 1
        fi
    else
        fail "服务未能在 10 秒内进入运行状态。"
        warn "请检查：journalctl -u $SERVICE_NAME -n 30 --no-pager"
        return 1
    fi

    echo ""
    echo "================================================"
    echo "  [成功] Mihomo 安装完成！"
    echo ""
    echo "  后续请使用以下命令管理（需 root 权限）："
    echo "    sudo mihomo-manage"
    echo "================================================"
    return 0
}

# ── 选项 2：状态 ──────────────────────────────────────────────────────────────
do_status() {
    step "检查服务状态"
    if ! service_installed; then
        warn "服务 '$SERVICE_NAME' 未安装。"
        return 0
    fi
    systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 || true
    echo ""
    info "安装目录：$TARGET_DIR"
    info "配置文件：$CONFIG_FILE"
    load_settings
    if [[ -n "$external_controller" ]]; then
        info "Web UI: http://${external_controller}/ui/ （密钥：${secret:-未设置}）"
    else
        info "Web UI: 未启用（external-controller 为空）"
    fi
    if systemctl list-timers "$TIMER_UNIT_NAME" --no-pager 2>/dev/null | grep -q "$TIMER_UNIT_NAME"; then
        info "订阅自动更新：已启用"
    else
        info "订阅自动更新：未启用"
    fi
    return 0
}

# ── 选项 3：卸载 ──────────────────────────────────────────────────────────────
do_uninstall() {
    step "卸载"
    echo ""
    warn "此操作将删除服务及 $TARGET_DIR 目录下所有数据，且不可恢复！"
    local confirm
    read -r -p "  确认卸载？输入 y 确认，其他取消 [y/N]：" confirm
    if [[ ! "${confirm,,}" =~ ^y$ ]]; then
        info "已取消。"
        return 0
    fi
    local purge_ans purge=0
    read -r -p "  是否同时彻底卸载 mihomo-manage 管理器、日志与状态？[y/N]：" purge_ans
    [[ "${purge_ans,,}" == "y" ]] && purge=1

    # 移除订阅自动更新定时器
    systemctl disable --now "$TIMER_UNIT_NAME" >/dev/null 2>&1 || true
    rm -f "$TIMER_UNIT_FILE" "$TIMER_SERVICE_FILE"
    systemctl daemon-reload >/dev/null 2>&1 || true

    if service_installed; then
        step "停止并删除服务"
        systemctl disable "$SERVICE_NAME" >/dev/null 2>&1 || true
        systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
        if ! wait_inactive 15; then
            warn "服务在 15 秒内未停止，强制继续卸载。"
        fi
        rm -f "$SERVICE_FILE"
        systemctl daemon-reload >/dev/null 2>&1 || true
        ok "服务 '$SERVICE_NAME' 已删除。"
    else
        warn "服务不存在，跳过服务清理。"
    fi

    if [[ -d "$TARGET_DIR" ]]; then
        step "删除安装目录 $TARGET_DIR"
        if ! rm -rf "$TARGET_DIR" 2>/dev/null; then
            chmod -R u+rwX "$TARGET_DIR" 2>/dev/null || true
            rm -rf "$TARGET_DIR" 2>/dev/null || warn "删除目录失败，请手动删除：$TARGET_DIR"
        fi
        [[ -d "$TARGET_DIR" ]] || ok "目录已删除。"
    fi

    if [[ "$purge" -eq 1 ]]; then
        step "彻底卸载管理器"
        rm -f "$MANAGER_BIN"
        rm -rf "$MANAGER_DIR" "$STATE_DIR" "$LOG_DIR"
        ok "mihomo-manage 已彻底卸载。"
        exit 0
    fi

    echo ""
    echo "================================================"
    ok "Mihomo 服务已卸载，mihomo-manage 管理器保留。"
    echo "  可随时运行 sudo mihomo-manage 重新安装。"
    echo "================================================"
    return 0
}

# ── 选项 4：更新订阅（事务式）─────────────────────────────────────────────────
update_subscription_core() {
    local new_url="$1"
    if [[ ! -x "$MIHOMO_BIN" ]]; then
        fail "未找到内核 $MIHOMO_BIN，请先通过选项 1 安装/修复。"
        return 1
    fi
    if ! validate_settings_values; then
        fail "配置变量校验失败（可能是新 Web 管理端口被占用），请先通过选项 5 修正。"
        return 1
    fi
    local tmp
    tmp="$(mktemp -d /tmp/mihomo-update-XXXXXX)" || { fail "创建临时目录失败。"; return 1; }
    TMP_DIR="$tmp"

    step "拉取订阅配置"
    if ! fetch_subscription "$new_url" "$tmp/subscription.yaml"; then
        fail "${SUB_FETCH_ERROR:-拉取失败，请检查订阅链接和网络连接。}现有配置未改动。"
        return 1
    fi
    if [[ ! -s "$tmp/subscription.yaml" ]]; then
        fail "订阅内容为空，现有配置未改动。"
        return 1
    fi
    ok "配置拉取成功。"

    step "组装并校验候选配置"
    local old_url="$subscription_url"
    subscription_url="$new_url"
    build_candidate_config "$tmp/subscription.yaml" "$tmp/config.yaml"
    if ! validate_candidate "$tmp/config.yaml"; then
        subscription_url="$old_url"
        fail "新配置校验失败，现有配置未改动：\n$VALIDATION_ERROR"
        return 1
    fi
    ok "候选配置校验通过。"

    local was_running=0
    if service_running; then
        was_running=1
        step "停止服务"
        systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
        if ! wait_inactive 15; then
            warn "服务在 15 秒内未停止，尝试继续更新。"
        fi
    fi

    step "备份旧配置"
    if ! create_backup; then
        fail "备份配置失败，已中止更新。"
        subscription_url="$old_url"
        (( was_running )) && { systemctl start "$SERVICE_NAME" >/dev/null 2>&1 || true; }
        return 1
    fi
    local backup_dir="$LAST_BACKUP_DIR"

    step "写入新配置"
    if ! cp "$tmp/subscription.yaml" "$SUBSCRIPTION_FILE" ||
       ! cp "$tmp/config.yaml" "$CONFIG_FILE" ||
       ! save_settings; then
        fail "写入配置失败，正在回滚..."
        restore_backup "$backup_dir"
        load_settings
        if (( was_running )); then
            systemctl start "$SERVICE_NAME" >/dev/null 2>&1 || true
        fi
        return 1
    fi
    apply_permissions

    if (( was_running )); then
        step "启动服务"
        systemctl start "$SERVICE_NAME" >/dev/null 2>&1 || true
        if wait_active 10 && { sleep 2; service_running; }; then
            ok "服务已重新启动，订阅更新完成。"
        else
            fail "服务启动失败，正在回滚到旧配置..."
            restore_backup "$backup_dir"
            load_settings
            systemctl start "$SERVICE_NAME" >/dev/null 2>&1 || true
            wait_active 10 || warn "旧配置也未能启动，请检查：journalctl -u $SERVICE_NAME -n 30 --no-pager"
            return 1
        fi
    else
        ok "配置文件已更新（服务当前未运行，下次启动生效）。"
    fi
    return 0
}

do_update_sub() {
    step "更新订阅"
    load_settings
    local new_url input
    if [[ -n "$subscription_url" ]]; then
        echo "  已保存订阅链接。直接按 Enter 使用已保存链接，或输入新的订阅链接：" >&2
        read -r -p "  > " input
        input="$(trim "$input")"
        if [[ -z "$input" ]]; then
            new_url="$subscription_url"
        else
            new_url="$input"
        fi
    else
        read -r -p "  请输入订阅链接：" input
        new_url="$(trim "$input")"
    fi
    if [[ ! "$new_url" =~ ^https?:// ]]; then
        fail "订阅链接必须是以 http:// 或 https:// 开头的非空地址。"
        return 1
    fi
    update_subscription_core "$new_url"
}

# ── 选项 5：修改配置变量 ──────────────────────────────────────────────────────
do_update_vars() {
    step "修改配置变量"
    load_settings
    if [[ ! -f "$SUBSCRIPTION_FILE" ]]; then
        fail "订阅文件不存在，请先通过选项 4 更新订阅或选项 1 安装。"
        return 1
    fi

    local old_ui_name="${external_ui_name:-Default}"
    local old_ui_base="${external_ui:-ui}"
    echo "  直接按 Enter 保留当前值；输入 - 清空可选项。" >&2
    read_keep "Web 管理密钥 (secret)" "$secret" 1
    secret="$REPLY"
    read_keep "HTTP/SOCKS 认证 (user:pass)" "$auth" 1
    auth="$REPLY"
    read_keep "Web UI 目录名称 (external-ui-name)" "${external_ui_name:-Default}" 0
    external_ui_name="$REPLY"
    read_keep "Web 管理监听 external-controller（如 127.0.0.1:9090 或仅端口，输入 - 关闭）" "$external_controller" 1
    external_controller="$REPLY"
    read_keep "Web UI 目录 external-ui（默认 ui，输入 - 留空）" "${external_ui:-ui}" 1
    external_ui="$REPLY"
    validate_settings_values || return 1

    local ext_ans
    read -r -p "  是否修改扩展配置（端口/TUN/DNS）？[y/N]：" ext_ans
    if [[ "${ext_ans,,}" == "y" ]]; then
        prompt_extended_settings || return 1
    fi
    validate_settings_values || return 1

    local tmp
    tmp="$(mktemp -d /tmp/mihomo-vars-XXXXXX)" || { fail "创建临时目录失败。"; return 1; }
    TMP_DIR="$tmp"
    cp "$SUBSCRIPTION_FILE" "$tmp/subscription.yaml"
    build_candidate_config "$tmp/subscription.yaml" "$tmp/config.yaml"
    if ! validate_candidate "$tmp/config.yaml"; then
        fail "新配置校验失败，配置未改动：\n$VALIDATION_ERROR"
        return 1
    fi
    ok "新配置校验通过。"

    local new_ui_dir old_ui_dir legacy_ui_dir src_ui_dir=""
    new_ui_dir="$(ui_folder_path "$external_ui" "$external_ui_name")"
    old_ui_dir="$(ui_folder_path "$old_ui_base" "$old_ui_name")"
    legacy_ui_dir="$CONF_DIR/ui/$external_ui_name"
    if [[ ! -d "$new_ui_dir" ]]; then
        if [[ "$old_ui_dir" != "$new_ui_dir" && -d "$old_ui_dir" ]]; then
            src_ui_dir="$old_ui_dir"
        elif [[ "$legacy_ui_dir" != "$new_ui_dir" && -d "$legacy_ui_dir" ]]; then
            src_ui_dir="$legacy_ui_dir"
        fi
        if [[ -n "$src_ui_dir" ]]; then
            mkdir -p "$(dirname "$new_ui_dir")"
            cp -r "$src_ui_dir" "$new_ui_dir" 2>/dev/null || true
        fi
    fi

    local was_running=0 restart_now=0
    if service_running; then
        was_running=1
        local restart_ans
        read -r -p "  服务正在运行，是否立即重启以应用新配置？[Y/n]：" restart_ans
        if [[ ! "${restart_ans,,}" == "n" ]]; then
            restart_now=1
        fi
    fi

    step "备份旧配置"
    if ! create_backup; then
        fail "备份配置失败，已中止。"
        return 1
    fi
    local backup_dir="$LAST_BACKUP_DIR"

    if (( restart_now )); then
        step "停止服务"
        systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
        if ! wait_inactive 15; then
            warn "服务在 15 秒内未停止，尝试继续。"
        fi
    fi

    step "写入新配置"
    if ! cp "$tmp/config.yaml" "$CONFIG_FILE" || ! save_settings; then
        fail "写入配置失败，正在回滚..."
        restore_backup "$backup_dir"
        load_settings
        (( was_running )) && { systemctl start "$SERVICE_NAME" >/dev/null 2>&1 || true; }
        return 1
    fi
    apply_permissions

    if (( restart_now )); then
        step "重启服务"
        systemctl start "$SERVICE_NAME" >/dev/null 2>&1 || true
        if wait_active 10 && { sleep 2; service_running; }; then
            ok "服务已重启，新配置已生效。"
        else
            fail "服务启动失败，正在回滚到旧配置..."
            restore_backup "$backup_dir"
            load_settings
            systemctl start "$SERVICE_NAME" >/dev/null 2>&1 || true
            wait_active 10 || warn "旧配置也未能启动，请检查：journalctl -u $SERVICE_NAME -n 30 --no-pager"
            return 1
        fi
    else
        ok "配置变量已保存（重启服务后生效）。"
    fi
    return 0
}

# ── 选项 6：订阅自动更新 ──────────────────────────────────────────────────────
write_timer_files() {
    local mode="$1" calendar
    case "$mode" in
        daily)  calendar="*-*-* 04:00:00" ;;
        12h)    calendar="*-*-* 04,16:00:00" ;;
        weekly) calendar="Sun *-*-* 04:00:00" ;;
        *) return 1 ;;
    esac

    cat > "$TIMER_SERVICE_FILE" <<EOF
[Unit]
Description=Mihomo subscription auto update
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${MANAGER_BIN} --auto-update-sub
EOF
    cat > "$TIMER_UNIT_FILE" <<EOF
[Unit]
Description=Timer for Mihomo subscription auto update

[Timer]
OnCalendar=${calendar}
Persistent=true

[Install]
WantedBy=timers.target
EOF
    chmod 644 "$TIMER_SERVICE_FILE" "$TIMER_UNIT_FILE"
}

do_schedule_config() {
    step "订阅自动更新设置"
    load_settings
    echo "  当前设置：$auto_update_sub"
    echo "  1. 关闭"
    echo "  2. 每天 04:00"
    echo "  3. 每 12 小时（04:00 / 16:00）"
    echo "  4. 每周日 04:00"
    local choice mode
    read -r -p "  请选择 [1-4]：" choice
    case "$(trim "$choice")" in
        1) mode="off" ;;
        2) mode="daily" ;;
        3) mode="12h" ;;
        4) mode="weekly" ;;
        *) fail "无效选项，设置未改动。"; return 1 ;;
    esac

    auto_update_sub="$mode"
    save_settings || { fail "保存设置失败。"; return 1; }

    if [[ "$mode" == "off" ]]; then
        systemctl disable --now "$TIMER_UNIT_NAME" >/dev/null 2>&1 || true
        rm -f "$TIMER_UNIT_FILE" "$TIMER_SERVICE_FILE"
        systemctl daemon-reload >/dev/null 2>&1 || true
        ok "订阅自动更新已关闭。"
    else
        mkdir -p "$LOG_DIR"
        chmod 700 "$LOG_DIR"
        write_timer_files "$mode" || { fail "写入定时器文件失败。"; return 1; }
        systemctl daemon-reload
        if systemctl enable --now "$TIMER_UNIT_NAME" >/dev/null 2>&1; then
            ok "订阅自动更新已启用（$mode）。"
        else
            fail "启用定时器失败，请检查 systemctl 日志。"
            return 1
        fi
    fi
    return 0
}

# ── systemd 定时任务入口 ──────────────────────────────────────────────────────
do_auto_update_sub() {
    AUTO_MODE=1
    mkdir -p "$LOG_DIR"
    chmod 700 "$LOG_DIR"

    # 日志轮转（超过 1MB 保留最近 500 行）
    if [[ -f "$LOG_FILE" ]] && (( $(stat -c%s "$LOG_FILE" 2>/dev/null || echo 0) > 1048576 )); then
        tail -n 500 "$LOG_FILE" > "${LOG_FILE}.tmp" 2>/dev/null && mv "${LOG_FILE}.tmp" "$LOG_FILE"
    fi

    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    printf '[%s] 开始自动更新订阅\n' "$ts" >> "$LOG_FILE" 2>/dev/null || true

    load_settings
    if [[ -z "$subscription_url" ]]; then
        local line="[$(date '+%Y-%m-%d %H:%M:%S')] 失败：未保存订阅链接"
        echo "$line" >> "$LOG_FILE"
        return 1
    fi

    local output rc=0
    output="$(update_subscription_core "$subscription_url" 2>&1)" || rc=$?
    {
        printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$([[ $rc -eq 0 ]] && echo '自动更新成功' || echo '自动更新失败')"
        [[ -n "$output" ]] && printf '%s\n' "$output" | sed -r 's/\x1B\[[0-9;]*[mK]//g'
    } >> "$LOG_FILE"
    return $rc
}

# ── 选项 7：订阅请求设置（HWID / User-Agent）───────────────────────────────────
do_subscription_settings() {
    load_settings
    while true; do
        local enabled_txt="关闭"
        bool_is_true "$hwid_enabled" && enabled_txt="开启"
        local source_txt="自动生成（FlClashX 兼容）"
        [[ -n "${hwid_override:-}" ]] && source_txt="手动覆盖"
        local effective_hwid
        effective_hwid="$(get_effective_hwid)"
        echo ""
        echo "================================================"
        echo "    订阅请求设置（HWID / User-Agent）"
        echo "================================================"
        echo "  1. 发送 HWID 设备标识：$enabled_txt"
        echo "  2. 手动 HWID 覆盖 [当前: ${hwid_override:-未设置（自动）}]"
        echo "  3. User-Agent [当前: ${subscription_user_agent:-FlClashX/0.5.12}]"
        echo "  4. 测试拉取订阅"
        echo "  0. 返回主菜单"
        echo "------------------------------------------------"
        echo "  当前设备 HWID : $effective_hwid（$source_txt）"
        echo "  设备信息      : $(device_os_name) / $(device_os_version) / $(device_model_name)"
        echo "================================================"
        local choice input
        read -r -p "  请选择 [0-4]：" choice || return 0
        case "$(trim "$choice")" in
            1)
                if bool_is_true "$hwid_enabled"; then
                    hwid_enabled="false"
                    ok "已关闭 HWID 请求头。"
                else
                    hwid_enabled="true"
                    ok "已开启 HWID 请求头（User-Agent：${subscription_user_agent:-FlClashX/0.5.12}）。"
                fi
                if validate_subscription_request_settings; then
                    save_settings && ok "订阅请求设置已保存。" || warn "保存设置失败。"
                fi
                ;;
            2)
                read -r -p "  输入手动 HWID（10-64 位字母/数字/=/-, 回车保留, - 恢复自动）：" input
                input="$(trim "$input")"
                if [[ "$input" == "-" ]]; then
                    hwid_override=""
                elif [[ -n "$input" ]]; then
                    hwid_override="$input"
                fi
                if validate_subscription_request_settings; then
                    save_settings && ok "手动 HWID 设置已保存。" || warn "保存设置失败。"
                else
                    warn "HWID 格式无效，未保存。"
                    load_settings
                fi
                ;;
            3)
                echo "  当前 User-Agent：${subscription_user_agent:-FlClashX/0.5.12}"
                read -r -p "  回车保留；输入 1 使用内置预设 FlClashX/0.5.12；输入 - 恢复预设；或输入自定义 UA：" input
                input="$(trim "$input")"
                if [[ "$input" == "1" || "$input" == "-" ]]; then
                    subscription_user_agent="FlClashX/0.5.12"
                elif [[ -n "$input" ]]; then
                    subscription_user_agent="$input"
                fi
                if validate_subscription_request_settings; then
                    save_settings && ok "User-Agent 已保存：$subscription_user_agent" || warn "保存设置失败。"
                else
                    warn "User-Agent 无效，未保存。"
                    load_settings
                fi
                ;;
            4)
                local test_url="${subscription_url:-}" test_file size active
                if [[ -z "$test_url" ]]; then
                    read -r -p "  请输入测试订阅链接：" test_url
                    test_url="$(trim "$test_url")"
                fi
                if [[ ! "$test_url" =~ ^https?:// ]]; then
                    fail "订阅链接必须是以 http:// 或 https:// 开头的地址。"
                else
                    test_file="$(mktemp /tmp/mihomo-sub-test-XXXXXX)"
                    info "正在测试拉取订阅..."
                    if fetch_subscription "$test_url" "$test_file"; then
                        size="$(stat -c%s "$test_file" 2>/dev/null || echo 0)"
                        ok "订阅拉取成功（HTTP ${SUB_HTTP_CODE}，${size} 字节）。"
                        active="$(resp_header_value x-hwid-active)"
                        if bool_is_true "$active"; then
                            info "服务端已识别 HWID（x-hwid-active: true）。"
                        fi
                        if bool_is_true "$hwid_enabled"; then
                            info "本次发送 HWID：$(get_effective_hwid)"
                        fi
                    else
                        fail "${SUB_FETCH_ERROR:-拉取失败。}"
                    fi
                    rm -f "$test_file"
                fi
                pause_return
                ;;
            0) return 0 ;;
            *) warn "无效选项，请输入 0-4。" ;;
        esac
    done
}

# ── 菜单 ──────────────────────────────────────────────────────────────────────
show_menu() {
    echo ""
    echo "================================================"
    echo "    Mihomo 管理工具 (Linux)  ${SERVICE_NAME}"
    echo "================================================"
    echo "  1. 安装 / 重新安装 Mihomo 服务"
    echo "  2. 检查服务状态"
    echo "  3. 卸载"
    echo "  4. 更新订阅"
    echo "  5. 修改配置变量"
    echo "  6. 订阅自动更新设置"
    echo "  7. 订阅请求设置（HWID / User-Agent）"
    echo "  0. 退出"
    echo "================================================"
}

case "${1:-}" in
    --bootstrap-install)
        load_settings
        do_install
        rc=$?
        pause_return
        exit $rc
        ;;
    --auto-update-sub)
        do_auto_update_sub
        exit $?
        ;;
    -h|--help)
        echo "用法：sudo mihomo-manage"
        echo "直接运行进入交互式管理菜单。"
        exit 0
        ;;
    "")
        ;;
    *)
        echo "未知参数：$1（请直接运行 mihomo-manage 进入交互菜单）" >&2
        exit 1
        ;;
esac

while true; do
    show_menu
    read -r -p "  请选择 [0-7]：" choice || exit 0
    case "$(trim "$choice")" in
        1) do_install; pause_return ;;
        2) do_status; pause_return ;;
        3) do_uninstall; pause_return ;;
        4) do_update_sub; pause_return ;;
        5) do_update_vars; pause_return ;;
        6) do_schedule_config; pause_return ;;
        7) do_subscription_settings; pause_return ;;
        0) echo "  再见！"; exit 0 ;;
        *) warn "无效选项，请输入 0-7。" ;;
    esac
done
