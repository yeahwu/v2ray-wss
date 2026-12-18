#!/bin/bash
#
# represents3 一键安装管理脚本
# 项目地址：https://github.com/yeahwu/represents3
# 功能：Go 语言编写的高性能 HTTPS 正向代理（支持 HTTP/2 & HTTP/1.1 CONNECT、自动 ACME 证书、防探测与 SSRF 防护）
#

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
PLAIN='\033[0m'

# ===================== 全局变量 =====================
INSTALL_DIR="/usr/local/bin"
CONFIG_DIR="/etc/represents3"
DATA_DIR="/var/lib/represents3"
SERVICE_NAME="represents3"
SERVICE_USER="represents3"
BINARY_NAME="represents3"
REPO="yeahwu/represents3"
API_URL="https://api.github.com/repos/${REPO}/releases/latest"
TMP_DIR=""

# ===================== 清理钩子 =====================
cleanup() {
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

# ===================== 工具函数 =====================
info()  { echo -e "${GREEN}[INFO]${PLAIN} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${PLAIN} $*"; }
error() { echo -e "${RED}[ERROR]${PLAIN} $*" >&2; }

# 兼容管道运行 (curl ... | sudo bash) 的交互式读取
prompt_read() {
    local prompt="$1"
    local __var="$2"
    local input=""
    if [[ -t 0 ]]; then
        read -rp "$prompt" input || return 1
    elif [[ -r /dev/tty ]]; then
        read -rp "$prompt" input </dev/tty || return 1
    else
        return 1
    fi
    printf -v "$__var" '%s' "$input"
}

check_root() {
    if [[ $EUID -ne 0 ]]; then
        error "请以 root 用户运行此脚本（例如 sudo bash $0）！"
        exit 1
    fi
}

check_systemd() {
    if ! command -v systemctl &>/dev/null || [[ ! -d /run/systemd/system ]]; then
        error "当前环境不支持 systemd，无法管理服务！"
        exit 1
    fi
}

get_os() {
    local os
    os=$(uname -s | tr '[:upper:]' '[:lower:]')
    case "$os" in
        linux) echo "linux" ;;
        *)
            error "不支持的系统: ${os}（本脚本仅支持 Linux + systemd 环境）"
            exit 1
            ;;
    esac
}

get_arch() {
    local arch
    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64)  echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        armv7l)        echo "armv7" ;;
        armv6l)        echo "armv6" ;;
        i386|i686)     echo "386"   ;;
        *)
            error "不支持的架构: ${arch}"
            exit 1
            ;;
    esac
}

get_installed_version() {
    if [[ -x "${INSTALL_DIR}/${BINARY_NAME}" ]]; then
        local out
        out=$("${INSTALL_DIR}/${BINARY_NAME}" --version 2>/dev/null || true)
        if [[ -n "$out" ]]; then
            printf '%s' "$out" | awk '{print $2}'
            return 0
        fi
        printf 'unknown'
    else
        printf '未安装'
    fi
}

# 安全读取配置文件中的值（兼容 export 前缀、单双引号包裹以及空白后的行内注释）
get_env_val() {
    local key="$1"
    local file="${CONFIG_DIR}/env"
    [[ -r "$file" ]] || return 0

    local line val
    line=$(grep -E "^(export[[:space:]]+)?${key}=" "$file" | tail -n 1 || true)
    [[ -n "$line" ]] || return 0

    val="${line#*=}"
    val="${val#"${val%%[![:space:]]*}"}"

    # 双引号值：处理反斜杠转义，读到第一个未转义的双引号为止（与程序的解析规则一致）
    if [[ "${val:0:1}" == '"' ]]; then
        local i=1 len=${#val} ch out=""
        while (( i < len )); do
            ch="${val:i:1}"
            if [[ "$ch" == '\' ]] && (( i + 1 < len )); then
                (( i++ ))
                case "${val:i:1}" in
                    n) out+=$'\n' ;;
                    r) out+=$'\r' ;;
                    t) out+=$'\t' ;;
                    *) out+="${val:i:1}" ;;
                esac
            elif [[ "$ch" == '"' ]]; then
                printf '%s' "$out"
                return 0
            else
                out+="$ch"
            fi
            (( i++ ))
        done
    fi
    if [[ "$val" =~ ^\'([^\']*)\'([[:space:]]*#.*)?$ ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
        return 0
    fi

    # 仅剥离空白后的 # 行内注释，保留密码内部的 #
    val=$(printf '%s' "$val" | sed -E 's/[[:space:]]+#.*$//; s/[[:space:]]+$//')
    printf '%s' "$val"
}

validate_domains() {
    local input="$1"
    local d
    local IFS=','
    read -ra domains <<< "$input"
    [[ ${#domains[@]} -gt 0 ]] || return 1
    for d in "${domains[@]}"; do
        if [[ ! "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]; then
            return 1
        fi
        if [[ "${d,,}" == "example.com" || "${d,,}" == *.example.com ]]; then
            return 1
        fi
    done
    return 0
}

validate_port() {
    local p="$1"
    [[ "$p" =~ ^[0-9]{1,5}$ ]] && (( 10#$p >= 1 && 10#$p <= 65535 ))
}

extract_port() {
    local addr="$1"
    [[ -z "$addr" || "${addr,,}" == "off" ]] && return 0
    printf '%s' "${addr##*:}"
}

port_conflict_detail() {
    local port="$1"
    command -v ss &>/dev/null || return 0
    ss -tlnp "sport = :${port}" 2>/dev/null | grep -v '^State' | grep -v "\"${BINARY_NAME}\"" || true
}

check_ports() {
    command -v ss &>/dev/null || return 0

    local listen_http listen_https p port conflict
    local ports=()

    listen_http=$(get_env_val "LISTEN_HTTP")
    listen_https=$(get_env_val "LISTEN_HTTPS")

    p=$(extract_port "${listen_http:-:80}")
    [[ -n "$p" ]] && ports+=("$p")

    p=$(extract_port "${listen_https:-:443}")
    [[ -n "$p" ]] && ports+=("$p")

    (( ${#ports[@]} > 0 )) || return 0

    for port in "${ports[@]}"; do
        conflict=$(port_conflict_detail "$port")
        if [[ -n "$conflict" ]]; then
            warn "端口 ${port} 已被其他进程占用，可能导致服务启动或证书申请失败："
            echo "$conflict"
        fi
    done
}

ensure_service_user_and_dirs() {
    if ! id -u "$SERVICE_USER" &>/dev/null; then
        local nologin_shell="/usr/sbin/nologin"
        [[ -x "$nologin_shell" ]] || nologin_shell="/sbin/nologin"
        [[ -x "$nologin_shell" ]] || nologin_shell="/bin/false"
        useradd --system --no-create-home --shell "$nologin_shell" "$SERVICE_USER"
        info "已创建专用系统用户: ${SERVICE_USER}"
    fi

    install -d -m 0750 -o root -g "$SERVICE_USER" "$CONFIG_DIR"
    install -d -m 0700 -o "$SERVICE_USER" -g "$SERVICE_USER" "$DATA_DIR"
    install -d -m 0700 -o "$SERVICE_USER" -g "$SERVICE_USER" "${DATA_DIR}/cert-cache"

    # 兼容旧版遗留文件属主：证书目录归服务用户读写，配置文件归 root 所有、服务组只读 (0640)
    chown -R "${SERVICE_USER}:${SERVICE_USER}" "$DATA_DIR"
    if [[ -f "${CONFIG_DIR}/env" ]]; then
        chown "root:${SERVICE_USER}" "${CONFIG_DIR}/env"
        chmod 0640 "${CONFIG_DIR}/env"
    fi
}

# ===================== 依赖安装 =====================
install_dependencies() {
    if command -v curl &>/dev/null; then
        return 0
    fi

    info "未检测到 curl，正在安装依赖..."
    if command -v apt-get &>/dev/null; then
        apt-get update
        apt-get install -y curl ca-certificates
    elif command -v dnf &>/dev/null; then
        dnf install -y curl ca-certificates
    elif command -v yum &>/dev/null; then
        yum install -y curl ca-certificates
    elif command -v pacman &>/dev/null; then
        pacman -Sy --needed --noconfirm curl ca-certificates
    else
        error "未识别的包管理器，请先手动安装 curl 和 ca-certificates 后重试"
        exit 1
    fi
}

# ===================== 获取最新版本号 =====================
get_latest_version() {
    local effective_url version=""

    # 优先通过 releases/latest 的 302 重定向获取 tag，避免触发 GitHub API 限流
    effective_url=$(curl -fsSL -o /dev/null -w '%{url_effective}' "https://github.com/${REPO}/releases/latest" 2>/dev/null || true)
    if [[ "$effective_url" == *"/releases/tag/"* ]]; then
        version="${effective_url##*/releases/tag/}"
        version="${version%%[?#]*}"
    fi

    # 回退到 GitHub API
    if [[ -z "$version" ]]; then
        local api_resp
        api_resp=$(curl -fsSL "$API_URL" 2>/dev/null || true)
        if [[ -n "$api_resp" ]]; then
            if command -v jq &>/dev/null; then
                version=$(printf '%s' "$api_resp" | jq -r '.tag_name // empty' || true)
            else
                version=$(set +o pipefail; printf '%s' "$api_resp" | sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | head -n 1)
            fi
        fi
    fi

    printf '%s' "$version"
}

# ===================== 下载安装二进制 =====================
download_and_install() {
    local os arch version asset_name base_url download_url sums_url tmp_bin tmp_sums ver_out

    os=$(get_os)
    arch=$(get_arch)

    info "检测系统: ${os}/${arch}"
    info "正在获取最新 Release 版本..."

    version=$(get_latest_version)
    if [[ -z "$version" ]]; then
        error "无法获取最新版本号，请检查网络连接或是否触发 GitHub 限流"
        exit 1
    fi

    info "目标版本: ${version}"

    asset_name="${BINARY_NAME}-${version}-${os}-${arch}"
    base_url="https://github.com/${REPO}/releases/download/${version}"
    download_url="${base_url}/${asset_name}"
    sums_url="${base_url}/SHA256SUMS.txt"

    install -d -m 0755 "$INSTALL_DIR"
    TMP_DIR=$(mktemp -d "${INSTALL_DIR}/.${BINARY_NAME}-tmp.XXXXXX")
    tmp_bin="${TMP_DIR}/${asset_name}"
    tmp_sums="${TMP_DIR}/SHA256SUMS.txt"

    local curl_opts=(-fL)
    if [[ -t 1 ]]; then
        curl_opts+=(--progress-bar)
    else
        curl_opts+=(-sS)
    fi

    info "下载地址: ${download_url}"
    if ! curl "${curl_opts[@]}" -o "$tmp_bin" "$download_url" || [[ ! -s "$tmp_bin" ]]; then
        error "下载失败！请检查网络或确认 Release 中是否存在 ${asset_name}"
        exit 1
    fi

    # 若 Release 包含 SHA256SUMS.txt 则严格校验完整性（按文件名整列精确匹配）
    if curl -fsSL -o "$tmp_sums" "$sums_url" 2>/dev/null && [[ -s "$tmp_sums" ]]; then
        if command -v sha256sum &>/dev/null; then
            info "正在校验 SHA-256 签名..."
            if ! (cd "$TMP_DIR" && awk -v f="$asset_name" '$2 == f || $2 == "*" f { print; found=1 } END { exit !found }' SHA256SUMS.txt | sha256sum -c - --status); then
                error "二进制文件 SHA-256 校验失败，已中止安装！"
                exit 1
            fi
            info "SHA-256 校验通过"
        fi
    else
        warn "未找到 SHA256SUMS.txt，跳过哈希校验"
    fi

    chmod 0755 "$tmp_bin"

    # 自检二进制是否可在当前架构正常运行
    if ver_out=$("$tmp_bin" --version 2>/dev/null); then
        info "二进制自检通过: ${ver_out}"
    else
        error "二进制自检失败（可能架构不匹配或文件损坏），已中止安装！"
        exit 1
    fi

    # 同目录 mv 原子替换正在运行的二进制
    mv -f "$tmp_bin" "${INSTALL_DIR}/${BINARY_NAME}"
    rm -rf "$TMP_DIR"
    TMP_DIR=""

    info "二进制文件已安装到: ${INSTALL_DIR}/${BINARY_NAME}"
}

# ===================== 配置文件 =====================
configure() {
    info "配置 represents3..."
    ensure_service_user_and_dirs

    if [[ -f "${CONFIG_DIR}/env" ]]; then
        local overwrite=""
        prompt_read "检测到已有配置文件 ${CONFIG_DIR}/env，是否重新生成并覆盖？[y/N]: " overwrite || overwrite=""
        if [[ ! "$overwrite" =~ ^[Yy]$ ]]; then
            info "保留现有配置文件: ${CONFIG_DIR}/env"
            return 0
        fi
    fi

    echo ""
    echo -e "${CYAN}========== 配置 HTTPS 正向代理 ==========${PLAIN}"
    echo ""

    # 1. 域名输入与校验（禁止使用 example.com）
    local domain=""
    while true; do
        prompt_read "请输入已 DNS 解析到本机的域名（多域名用逗号分隔）: " domain || exit 1
        domain=$(printf '%s' "$domain" | tr -d '[:space:]' | sed -E 's#^[Hh][Tt][Tt][Pp][Ss]?://##; s#/+$##')
        if [[ -n "$domain" ]] && validate_domains "$domain"; then
            break
        fi
        warn "域名格式无效（且不能使用 example.com），请重新输入（例如: proxy.yourdomain.com）"
    done

    # 2. HTTPS 监听端口（支持非 443 端口，禁止使用 80 端口并检查占用）
    local https_port="" port_conflict=""
    while true; do
        prompt_read "请输入 HTTPS 代理监听端口 [回车默认 443]: " https_port || exit 1
        https_port=$(printf '%s' "$https_port" | tr -d '[:space:]')
        https_port="${https_port:-443}"
        if ! validate_port "$https_port"; then
            warn "端口号无效，请输入 1-65535 之间的整数"
            continue
        fi
        https_port=$((10#$https_port))
        if [[ "$https_port" == "80" ]]; then
            warn "HTTPS 代理端口不能设为 80（80 端口用于 ACME HTTP-01 验证），请更换其他端口"
            continue
        fi
        port_conflict=$(port_conflict_detail "$https_port")
        if [[ -n "$port_conflict" ]]; then
            warn "端口 ${https_port} 当前已被其他进程占用："
            echo "$port_conflict"
            local use_occupied=""
            prompt_read "是否仍继续使用端口 ${https_port}？[y/N]: " use_occupied || use_occupied=""
            if [[ ! "$use_occupied" =~ ^[Yy]$ ]]; then
                continue
            fi
        fi
        break
    done

    # 3. ACME HTTP-01 选项（端口为 443 时支持 TLS-ALPN-01 免 80 端口；非 443 端口必须依赖 80 端口签证书）
    local listen_http=":80" conflict_80=""
    conflict_80=$(port_conflict_detail "80")
    if [[ "$https_port" == "443" ]]; then
        if [[ -n "$conflict_80" ]]; then
            warn "检测到 80 端口已被其他进程占用，默认关闭 80 端口（仅靠 443 TLS-ALPN-01 签发证书）："
            echo "$conflict_80"
            local force_http80=""
            prompt_read "是否仍强行开启 80 端口监听？[y/N]: " force_http80 || force_http80=""
            if [[ ! "$force_http80" =~ ^[Yy]$ ]]; then
                listen_http="off"
            fi
        else
            local disable_http80=""
            prompt_read "是否开启 80 端口辅助证书验证？(若 80 被占用可选 n，仅靠 443 TLS-ALPN-01 签发) [Y/n]: " disable_http80 || disable_http80=""
            if [[ "$disable_http80" =~ ^[Nn]$ ]]; then
                listen_http="off"
            fi
        fi
    else
        if [[ -n "$conflict_80" ]]; then
            error "非 443 端口 (${https_port}) 必须依赖 80 端口签发证书，但当前 80 端口已被占用："
            echo "$conflict_80"
            error "请先释放 80 端口，或改用 443 端口后重试！"
            exit 1
        fi
        info "当前使用非 443 端口 (${https_port})，将通过 80 端口完成 Let's Encrypt 证书验证"
        warn "请确保防火墙/云安全组已放行公网 TCP 80 和 TCP ${https_port} 端口"
    fi

    # 4. ACME 联系邮箱（默认留空，避免无效邮箱导致拒签）
    local acme_email=""
    while true; do
        prompt_read "请输入 Let's Encrypt 通知邮箱 [推荐直接回车留空]: " acme_email || exit 1
        acme_email=$(printf '%s' "$acme_email" | tr -d '[:space:]')
        if [[ -z "$acme_email" ]]; then
            break
        fi
        if [[ "$acme_email" =~ ^[^@]+@[^@]+\.[^@]+$ ]] && [[ "${acme_email,,}" != *@example.com ]]; then
            break
        fi
        warn "邮箱格式无效或使用了保留域名 example.com，请重输或直接回车留空"
    done

    # 固定用户名 + 随机 16 位密码
    local proxy_user="represents3"
    local proxy_pass
    proxy_pass=$(set +o pipefail; LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 16)

    # 先以 0640 (root:represents3 只读隔离) 权限创建再写入，防止凭据短暂暴露
    install -m 0640 -o root -g "$SERVICE_USER" /dev/null "${CONFIG_DIR}/env"
    cat > "${CONFIG_DIR}/env" <<EOF
# represents3 配置文件
# 由安装脚本自动生成于 $(date '+%Y-%m-%d %H:%M:%S')

# 必填：证书与代理域名，多个域名用英文逗号分隔
PROXY_DOMAINS=${domain}

# Basic Auth 认证凭据（同时设置或同时为空）
PROXY_USER=${proxy_user}
PROXY_PASS='${proxy_pass}'

# 安全设置
ALLOW_NO_AUTH=false
ALLOW_PRIVATE_IPS=false

# ACME / Let's Encrypt 设置（留空或填写真实邮箱，切勿使用 @example.com）
ACME_EMAIL=${acme_email}
ACME_STAGING=false
CERT_CACHE_DIR=${DATA_DIR}/cert-cache

# 监听地址（LISTEN_HTTP=off 时关闭 80 端口，仅通过 443 TLS-ALPN-01 验证）
LISTEN_HTTP=${listen_http}
LISTEN_HTTPS=:${https_port}

# 连接与并发调优
UPSTREAM_DIAL_TIMEOUT=10s
TUNNEL_IDLE_TIMEOUT=5m
MAX_CONCURRENT_TUNNELS=4096

# 日志配置: LOG_LEVEL=debug|info|warn|error, LOG_FORMAT=text|json
LOG_LEVEL=info
LOG_FORMAT=text
LOG_SOURCE=false
EOF

    info "配置文件已写入: ${CONFIG_DIR}/env"
}

# ===================== systemd 服务 =====================
write_service_unit() {
    cat > "/etc/systemd/system/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=represents3 HTTPS Forward Proxy (HTTP/2 & HTTP/1.1)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
WorkingDirectory=${DATA_DIR}
ExecStart=${INSTALL_DIR}/${BINARY_NAME} --config ${CONFIG_DIR}/env

StateDirectory=${SERVICE_NAME}
StateDirectoryMode=0700

AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE

LimitNOFILE=1048576
KillSignal=SIGTERM
TimeoutStopSec=20s

Restart=on-failure
RestartSec=5s

NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${DATA_DIR}

StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
}

install_service() {
    info "配置 systemd 服务..."
    ensure_service_user_and_dirs
    check_ports
    write_service_unit

    systemctl daemon-reload
    systemctl enable "$SERVICE_NAME"
    systemctl restart "$SERVICE_NAME"

    sleep 2
    if systemctl is-active --quiet "$SERVICE_NAME"; then
        info "服务启动成功！"
    else
        warn "服务启动可能失败，请检查日志: journalctl -u ${SERVICE_NAME} -n 50 --no-pager"
    fi
}

# ===================== 状态信息 =====================
# URL 编码（用于 curl 代理地址中的用户名和密码）
urlencode() {
    local LC_ALL=C s="$1" i c
    for (( i = 0; i < ${#s}; i++ )); do
        c="${s:i:1}"
        case "$c" in
            [A-Za-z0-9.~_-]) printf '%s' "$c" ;;
            *) printf '%%%02X' "'$c" ;;
        esac
    done
}

# 转义反斜杠和双引号（用于 YAML / 双引号字段）
escape_dquote() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '%s' "$s"
}

# 含逗号、引号、空白、# 或 ; 的字段加双引号包裹（用于 Quantumult X / Surge / Loon）
quote_csv_field() {
    local s="$1"
    if [[ "$s" =~ [,\"[:space:]#\;] ]]; then
        printf '"%s"' "$(escape_dquote "$s")"
    else
        printf '%s' "$s"
    fi
}

show_info() {
    local ver domain primary_domain proxy_user proxy_pass listen_https listen_http port tag
    local url_user url_pass yaml_user yaml_pass csv_user csv_pass

    ver=$(get_installed_version)
    domain=$(get_env_val "PROXY_DOMAINS")
    primary_domain="${domain%%,*}"
    proxy_user=$(get_env_val "PROXY_USER")
    proxy_pass=$(get_env_val "PROXY_PASS")
    listen_https=$(get_env_val "LISTEN_HTTPS")
    listen_http=$(get_env_val "LISTEN_HTTP")
    port=$(extract_port "${listen_https:-:443}")
    port="${port:-443}"
    tag=$(set +o pipefail; LC_ALL=C tr -dc 'a-z0-9' </dev/urandom | head -c 6)

    url_user=$(urlencode "$proxy_user")
    url_pass=$(urlencode "$proxy_pass")
    yaml_user=$(escape_dquote "$proxy_user")
    yaml_pass=$(escape_dquote "$proxy_pass")
    csv_user=$(quote_csv_field "$proxy_user")
    csv_pass=$(quote_csv_field "$proxy_pass")

    echo ""
    echo -e "${CYAN}================================================${PLAIN}"
    echo -e "${CYAN}  represents3 HTTPS 正向代理 配置信息${PLAIN}"
    echo -e "${CYAN}================================================${PLAIN}"
    echo ""
    echo -e "  当前版本:   ${GREEN}${ver}${PLAIN}"
    echo -e "  域名:       ${GREEN}${domain}${PLAIN}"
    echo -e "  HTTPS 端口: ${GREEN}${port}${PLAIN} (HTTP/2 & HTTP/1.1)"
    echo -e "  ACME 80口:  ${GREEN}${listen_http:-:80}${PLAIN}"
    echo -e "  用户名:     ${GREEN}${proxy_user}${PLAIN}"
    echo -e "  密码:       ${GREEN}${proxy_pass}${PLAIN}"
    echo ""
    echo -e "  ${YELLOW}Quantumult X 节点配置:${PLAIN}"
    echo -e "  http=${primary_domain}:${port}, username=${csv_user}, password=${csv_pass}, over-tls=true, tls-verification=true, tls-host=${primary_domain}, udp-relay=false, tls13=true, tag=${tag}"
    echo ""
    echo -e "  ${YELLOW}Surge / Loon 节点配置:${PLAIN}"
    echo -e "  ${tag} = https, ${primary_domain}, ${port}, ${csv_user}, ${csv_pass}, sni=${primary_domain}, tls13=true"
    echo ""
    echo -e "  ${YELLOW}Clash / Mihomo 节点配置:${PLAIN}"
    echo -e "  - { name: \"${tag}\", type: http, server: \"${primary_domain}\", port: ${port}, username: \"${yaml_user}\", password: \"${yaml_pass}\", tls: true, sni: \"${primary_domain}\" }"
    echo ""
    echo -e "  ${YELLOW}命令行 HTTP/2 连通性测试:${PLAIN}"
    echo -e "  curl -I --proxy-http2 -x 'https://${url_user}:${url_pass}@${primary_domain}:${port}' https://www.cloudflare.com"
    echo ""
    echo -e "  ${YELLOW}常用管理命令:${PLAIN}"
    echo -e "  systemctl status  ${SERVICE_NAME}      # 查看状态"
    echo -e "  systemctl restart ${SERVICE_NAME}      # 重启服务"
    echo -e "  systemctl stop    ${SERVICE_NAME}      # 停止服务"
    echo -e "  journalctl -u ${SERVICE_NAME} -f       # 查看日志"
    echo -e "  vim ${CONFIG_DIR}/env                   # 编辑配置"
    echo ""
    echo -e "${CYAN}================================================${PLAIN}"
    echo ""
}

# ===================== 卸载 =====================
uninstall() {
    info "正在卸载 represents3..."

    systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    systemctl disable "$SERVICE_NAME" 2>/dev/null || true
    rm -f "/etc/systemd/system/${SERVICE_NAME}.service"
    systemctl daemon-reload 2>/dev/null || true

    rm -f "${INSTALL_DIR}/${BINARY_NAME}"

    local del_config=""
    prompt_read "是否删除配置文件、证书缓存及专用系统用户？[y/N]: " del_config || del_config=""
    if [[ "$del_config" =~ ^[Yy]$ ]]; then
        rm -rf "$CONFIG_DIR"
        rm -rf "$DATA_DIR"
        if id -u "$SERVICE_USER" &>/dev/null; then
            userdel "$SERVICE_USER" 2>/dev/null || true
        fi
        info "配置文件、证书缓存及系统用户已删除"
    else
        info "已保留配置文件 (${CONFIG_DIR}/env) 和证书缓存 (${DATA_DIR})"
    fi

    info "卸载完成！"
}

# ===================== 更新 =====================
update() {
    if [[ ! -f "/etc/systemd/system/${SERVICE_NAME}.service" ]]; then
        error "未检测到已安装的 ${SERVICE_NAME} 服务，请先执行安装"
        exit 1
    fi

    local cur_ver latest_ver
    cur_ver=$(get_installed_version)
    info "当前已安装版本: ${cur_ver}"

    install_dependencies
    latest_ver=$(get_latest_version)
    if [[ -n "$latest_ver" && "$cur_ver" == "$latest_ver" ]]; then
        local force=""
        prompt_read "当前已是最新版本 (${cur_ver})，是否仍重新下载覆盖并刷新服务单元？[y/N]: " force || force=""
        if [[ ! "$force" =~ ^[Yy]$ ]]; then
            info "已取消更新"
            return 0
        fi
    fi

    download_and_install
    # 同步刷新用户权限与新版 systemd 单元（平滑兼容从 v1.0.0 旧版升级）
    ensure_service_user_and_dirs
    write_service_unit
    systemctl daemon-reload
    systemctl restart "$SERVICE_NAME"

    sleep 2
    if systemctl is-active --quiet "$SERVICE_NAME"; then
        info "更新成功并已重启！当前版本: $(get_installed_version)"
    else
        warn "更新后服务启动失败，请检查: journalctl -u ${SERVICE_NAME} -n 50 --no-pager"
    fi
}

# ===================== 主菜单 =====================
start_menu() {
    while true; do
        [[ -t 1 ]] && clear || true
        echo -e "${CYAN} ================================================== ${PLAIN}"
        echo -e "${CYAN}  represents3 - HTTPS 正向代理 一键管理脚本${PLAIN}"
        echo -e "${CYAN}  项目: https://github.com/yeahwu/represents3${PLAIN}"
        echo -e "${CYAN}  当前版本: $(get_installed_version)${PLAIN}"
        echo -e "${CYAN}  系统: Ubuntu / Debian / CentOS / RHEL / Arch${PLAIN}"
        echo -e "${CYAN} ================================================== ${PLAIN}"
        echo ""
        echo -e " ${GREEN}1.${PLAIN} 安装 represents3"
        echo -e " ${GREEN}2.${PLAIN} 更新 represents3"
        echo -e " ${GREEN}3.${PLAIN} 卸载 represents3"
        echo -e " ${GREEN}4.${PLAIN} 查看运行状态"
        echo -e " ${GREEN}5.${PLAIN} 查看配置信息"
        echo -e " ${GREEN}6.${PLAIN} 重启服务"
        echo -e " ${GREEN}7.${PLAIN} 查看实时日志"
        echo -e " ${GREEN}0.${PLAIN} 退出脚本"
        echo ""

        local num=""
        prompt_read "请输入数字 [0-7]: " num || exit 0

        case "$num" in
            1)
                check_root
                check_systemd
                install_dependencies
                download_and_install
                configure
                install_service
                show_info
                break
                ;;
            2)
                check_root
                check_systemd
                update
                break
                ;;
            3)
                check_root
                check_systemd
                uninstall
                break
                ;;
            4)
                check_systemd
                systemctl status "$SERVICE_NAME" --no-pager || true
                break
                ;;
            5)
                check_root
                if [[ -f "${CONFIG_DIR}/env" ]]; then
                    show_info
                else
                    error "未找到配置文件，请先安装"
                fi
                break
                ;;
            6)
                check_root
                check_systemd
                systemctl restart "$SERVICE_NAME"
                sleep 2
                if systemctl is-active --quiet "$SERVICE_NAME"; then
                    info "服务已重启"
                else
                    warn "服务重启后状态异常，请检查日志"
                fi
                systemctl status "$SERVICE_NAME" --no-pager || true
                break
                ;;
            7)
                check_root
                check_systemd
                journalctl -u "$SERVICE_NAME" -f
                break
                ;;
            0)
                exit 0
                ;;
            *)
                error "请输入正确的数字 [0-7]"
                sleep 1
                ;;
        esac
    done
}

# 支持命令行子命令直达（如 ./install.sh install | update | uninstall | status | info | restart | log）
case "${1:-}" in
    install)
        check_root
        check_systemd
        install_dependencies
        download_and_install
        configure
        install_service
        show_info
        ;;
    update)
        check_root
        check_systemd
        update
        ;;
    uninstall)
        check_root
        check_systemd
        uninstall
        ;;
    status)
        check_systemd
        systemctl status "$SERVICE_NAME" --no-pager || true
        ;;
    info)
        check_root
        [[ -f "${CONFIG_DIR}/env" ]] && show_info || { error "未找到配置文件，请先安装"; exit 1; }
        ;;
    restart)
        check_root
        check_systemd
        systemctl restart "$SERVICE_NAME"
        systemctl status "$SERVICE_NAME" --no-pager || true
        ;;
    log|logs)
        check_root
        check_systemd
        journalctl -u "$SERVICE_NAME" -f
        ;;
    "")
        start_menu
        ;;
    *)
        echo "用法: $0 [install|update|uninstall|status|info|restart|log]"
        exit 1
        ;;
esac
