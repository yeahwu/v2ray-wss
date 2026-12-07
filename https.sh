#!/bin/bash
# HTTPS Poxy Installation Script
# Author: https://1024.day

if [[ $EUID -ne 0 ]]; then
    clear
    echo "Error: This script must be run as root!" 1>&2
    exit 1
fi

RELEASE_URL="https://github.com/yeahwu/v2ray-wss/releases/download/v-monthly"

install_deps(){
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -y
        apt-get install -y curl wget tar ca-certificates iproute2
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y curl wget tar ca-certificates iproute
    elif command -v yum >/dev/null 2>&1; then
        yum install -y curl wget tar ca-certificates iproute
    else
        echo "Error: 未找到受支持的包管理器 (apt-get/dnf/yum)！" 1>&2
        exit 1
    fi
}

get_arch(){
    case "$(uname -m)" in
        x86_64|amd64)  echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        *)
            echo "Error: 不支持的架构: $(uname -m)（仅支持 amd64 / arm64）" 1>&2
            exit 1
            ;;
    esac
}

download_file(){
    local url="$1" out="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 15 --retry 2 "$url" -o "$out"
    else
        wget -q "$url" -O "$out"
    fi
}

read_domain(){
    while true; do
        echo "====输入已经DNS解析好的域名===="
        read -r domain
        domain=$(printf '%s' "$domain" | tr -d '[:space:]' | sed -E 's#^[Hh][Tt][Tt][Pp][Ss]?://##; s#/+$##')
        if [[ "$domain" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+$ ]]; then
            break
        fi
        echo "Error: 域名格式无效，请重新输入（例如: sub.example.com）"
    done
}

check_ports(){
    local isPort=""
    if command -v ss >/dev/null 2>&1; then
        isPort=$(ss -ntlp | grep -E ':(80|443)[[:space:]]' || true)
    elif command -v netstat >/dev/null 2>&1; then
        isPort=$(netstat -ntlp | grep -E ':(80|443)[[:space:]]' || true)
    else
        echo "Error: 未找到 ss 或 netstat，无法检查端口占用！" 1>&2
        exit 1
    fi
    if [[ -n "$isPort" ]]; then
        clear
        echo " ================================================== "
        echo " 80或443端口被占用，请先释放端口再运行此脚本"
        echo
        echo " 端口占用信息如下："
        echo "$isPort"
        echo " ================================================== "
        exit 1
    fi
}

install_caddy(){
    local arch tmpdir
    arch=$(get_arch)
    tmpdir=$(mktemp -d) || { echo "Error: 无法创建临时目录！" 1>&2; exit 1; }

    if ! download_file "${RELEASE_URL}/caddy-v-monthly-linux-${arch}.tar.gz" "${tmpdir}/caddy.tar.gz"; then
        # 兼容旧版 Release：仅有 amd64 的 caddy-v-monthly.tar.gz
        if [[ "$arch" != "amd64" ]] || ! download_file "${RELEASE_URL}/caddy-v-monthly.tar.gz" "${tmpdir}/caddy.tar.gz"; then
            rm -rf "$tmpdir"
            echo "Error: Caddy (${arch}) 下载失败！" 1>&2
            exit 1
        fi
    fi

    if ! tar -xzf "${tmpdir}/caddy.tar.gz" -C "$tmpdir" caddy; then
        rm -rf "$tmpdir"
        echo "Error: Caddy 解压失败！" 1>&2
        exit 1
    fi

    chmod +x "${tmpdir}/caddy"
    if ! "${tmpdir}/caddy" version >/dev/null 2>&1; then
        rm -rf "$tmpdir"
        echo "Error: Caddy 无法在当前系统运行（架构不匹配或文件损坏）！" 1>&2
        exit 1
    fi

    install -m 755 "${tmpdir}/caddy" /usr/local/caddy
    rm -rf "$tmpdir"
}

install_deps
read_domain
check_ports
install_caddy

Passwd=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 12)

mkdir -p /etc/caddy

cat >/etc/caddy/https.caddyfile<<EOF
:443, $domain
route {
	forward_proxy {
		basic_auth 1024 $Passwd
		hide_ip
		hide_via
	}
	file_server
}
EOF

cat >/etc/systemd/system/caddy.service<<EOF
[Unit]
Description=Caddy
Documentation=https://caddyserver.com/docs/
After=network.target network-online.target
Requires=network-online.target

[Service]
User=root
ExecStart=/usr/local/caddy run --environ --config /etc/caddy/https.caddyfile
ExecReload=/usr/local/caddy reload --config /etc/caddy/https.caddyfile --force
TimeoutStopSec=5s
LimitNOFILE=1048576
PrivateTmp=true
ProtectSystem=full
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
if ! (systemctl enable caddy.service && systemctl restart caddy.service); then
    systemctl status --no-pager caddy.service || true
    echo "Error: Caddy 服务启动失败！" 1>&2
    exit 1
fi
systemctl status --no-pager caddy.service || true
rm -f https.sh tcp-wss.sh

cat >/etc/caddy/https.json<<EOF
{
  "配置参数": {
    "代理模式": "Https正向代理",
    "地址": "${domain}",
    "端口": 443,
    "用户": "1024",
    "密码": "${Passwd}"
  },
  "Quantumult X": "http=${domain}:443, username=1024, password=${Passwd}, over-tls=true, tls-verification=true, tls-host=${domain}, udp-relay=false, tls13=true, tag=https"
}
EOF
chmod 600 /etc/caddy/https.json

    echo
    echo "安装已经完成"
    echo
    echo "===========Https配置参数============"
    echo
    echo "地址：${domain}"
    echo "端口：443"
    echo "密码：${Passwd}"
    echo "用户：1024"
    echo
    echo "========================================="
    echo "http=$domain:443, username=1024, password=$Passwd, over-tls=true, tls-verification=true, tls-host=$domain, udp-relay=false, tls13=true, tag=https"
    echo
