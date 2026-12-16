#!/usr/bin/env bash
# Mihomo 管理工具 Linux 一行安装脚本 v2.0（Debian 系：Ubuntu / Kali 等）
# 用法：
#   apt update && apt install -y curl ca-certificates && bash <(curl -Ls https://raw.githubusercontent.com/pursork/mihomo-manage/main/install.sh)
set -euo pipefail

RAW_BASE="https://raw.githubusercontent.com/pursork/mihomo-manage/main"
GH_PROXY="${MIHOMO_GH_PROXY-https://gh-proxy.com/}"
MANAGER_DIR="/usr/local/lib/mihomo-manage"
MANAGER_BIN="/usr/local/bin/mihomo-manage"
MANAGER_STATE_DIR="/var/lib/mihomo-manage"
MANAGER_LOG_DIR="/var/log/mihomo-manage"
PROXY_ACTIVE=0

info() { printf '\033[36m  [*] %s\033[0m\n' "$*"; }
ok()   { printf '\033[32m  [OK] %s\033[0m\n' "$*"; }
fail() { printf '\033[31m\n  [错误] %s\033[0m\n' "$*" >&2; }

fetch_url() {
    local url="$1" out="$2"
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
        if curl -fsSL --connect-timeout 10 --max-time 180 --retry 1 -o "$out" "$u" 2>/dev/null && [[ -s "$out" ]]; then
            if [[ "$u" != "$url" ]]; then
                PROXY_ACTIVE=1
                info "已通过备用代理（gh-proxy）下载成功。"
            fi
            return 0
        fi
        rm -f "$out"
    done
    return 1
}

# ── 普通用户自动用 sudo 重新执行 ──────────────────────────────────────────────
if [[ $EUID -ne 0 ]]; then
    if ! command -v curl >/dev/null 2>&1; then
        fail "缺少 curl，请先执行：apt update && apt install -y curl ca-certificates"
        exit 1
    fi
    if command -v sudo >/dev/null 2>&1; then
        info "需要 root 权限，正在通过 sudo 继续..."
        TMP_SELF="$(mktemp /tmp/mihomo-install-XXXXXX.sh)"
        if ! fetch_url "$RAW_BASE/install.sh" "$TMP_SELF"; then
            fail "重新获取安装脚本失败。"
            exit 1
        fi
        chmod +x "$TMP_SELF"
        exec sudo bash "$TMP_SELF" "$@"
    fi
    fail "请以 root 身份运行，或先安装 sudo。"
    exit 1
fi

# ── 确保基础依赖 ──────────────────────────────────────────────────────────────
if ! command -v curl >/dev/null 2>&1 || ! command -v systemctl >/dev/null 2>&1; then
    if ! command -v apt-get >/dev/null 2>&1; then
        fail "缺少 curl 或 systemd，且未找到 apt-get，当前系统不受支持。"
        exit 1
    fi
    info "正在安装基础依赖：curl ca-certificates ..."
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends curl ca-certificates python3 >/dev/null 2>&1 || {
        fail "基础依赖安装失败。"
        exit 1
    }
fi

if ! command -v python3 >/dev/null 2>&1; then
    if command -v apt-get >/dev/null 2>&1; then
        info "正在安装依赖：python3 ..."
        DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends python3 >/dev/null 2>&1 || {
            fail "python3 安装失败。"
            exit 1
        }
    fi
fi

if ! command -v curl >/dev/null 2>&1; then
    fail "未找到 curl，无法继续。"
    exit 1
fi
if ! command -v systemctl >/dev/null 2>&1; then
    fail "未找到 systemd（systemctl），当前系统不受支持。"
    exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
    fail "未找到 python3，无法继续。"
    exit 1
fi

# ── 获取并安装管理器 ──────────────────────────────────────────────────────────
info "正在获取 mihomo-manage 管理器..."
TMP_MANAGER="$(mktemp /tmp/mihomo-manage-XXXXXX.sh)"
trap 'rm -f "$TMP_MANAGER"' EXIT

if ! fetch_url "$RAW_BASE/mihomo-manage.sh" "$TMP_MANAGER"; then
    fail "管理器下载失败，请检查网络连接或尝试 gh-proxy 链接。"
    exit 1
fi
if ! bash -n "$TMP_MANAGER"; then
    fail "管理器脚本校验失败（下载内容可能不完整）。"
    exit 1
fi

install -d -m 755 "$MANAGER_DIR"
install -m 755 "$TMP_MANAGER" "$MANAGER_DIR/mihomo-manage.sh"
install -d -m 755 "$MANAGER_STATE_DIR"

cat > "$MANAGER_BIN" <<'EOF'
#!/usr/bin/env bash
exec /usr/local/lib/mihomo-manage/mihomo-manage.sh "$@"
EOF
chmod 755 "$MANAGER_BIN"
rm -f "$TMP_MANAGER"
trap - EXIT
ok "mihomo-manage 管理器已安装至 $MANAGER_BIN"

# ── 进入交互式安装 ────────────────────────────────────────────────────────────
exec "$MANAGER_BIN" --bootstrap-install
