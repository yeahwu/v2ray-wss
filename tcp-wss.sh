#!/bin/bash
# forum: https://1024.day

if [[ $EUID -ne 0 ]]; then
    clear
    echo "Error: This script must be run as root!" 1>&2
    exit 1
fi

install_precheck(){
    timedatectl set-timezone Asia/Shanghai 2>/dev/null || true
    v2path=$(LC_ALL=C tr -dc 'a-z0-9' </dev/urandom | head -c 6)
    if [[ -r /proc/sys/kernel/random/uuid ]]; then
        v2uuid=$(cat /proc/sys/kernel/random/uuid)
    elif command -v uuidgen >/dev/null 2>&1; then
        v2uuid=$(uuidgen | tr '[:upper:]' '[:lower:]')
    else
        echo "Error: 无法生成 UUID！" 1>&2
        exit 1
    fi

    while true; do
        echo "====输入已经DNS解析好的域名===="
        read -r domain
        domain=$(printf '%s' "$domain" | tr -d '[:space:]' | sed -E 's#^[Hh][Tt][Tt][Pp][Ss]?://##; s#/+$##')
        if [[ "$domain" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+$ ]]; then
            break
        fi
        echo "Error: 域名格式无效，请重新输入（例如: sub.example.com）"
    done

    read -r -t 15 -p "回车或等待15秒为默认端口443，或者自定义端口请输入(1-65535)：" getPort || echo ""
    if [[ -z "$getPort" ]]; then
        getPort=443
    elif ! [[ "$getPort" =~ ^[0-9]{1,5}$ ]] || (( 10#$getPort < 1 || 10#$getPort > 65535 || 10#$getPort == 80 || 10#$getPort == 8080 )); then
        echo "Error: 端口号无效（必须在 1-65535 之间，且不能为 80 或 8080）！" 1>&2
        exit 1
    else
        getPort=$((10#$getPort))
    fi

    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -y
        apt-get install -y net-tools curl wget ca-certificates
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y epel-release 2>/dev/null || true
        dnf install -y net-tools curl wget ca-certificates
    elif command -v yum >/dev/null 2>&1; then
        yum install -y epel-release 2>/dev/null || true
        yum install -y net-tools curl wget ca-certificates
    else
        echo "Error: 未找到受支持的包管理器 (apt-get/dnf/yum)！" 1>&2
        exit 1
    fi

    sleep 1
    local port_regex=":(80|${getPort}|8080)[[:space:]]"
    local isPort=""
    if command -v ss >/dev/null 2>&1; then
        isPort=$(ss -ntlp | grep -E "$port_regex" || true)
    else
        isPort=$(netstat -ntlp | grep -E "$port_regex" || true)
    fi
    if [[ -n "$isPort" ]]; then
        clear
        echo " ================================================== "
        echo " 80、${getPort} 或 8080 端口被占用，请先释放端口再运行此脚本"
        echo
        echo " 端口占用信息如下："
        echo "$isPort"
        echo " ================================================== "
        exit 1
    fi
}

install_nginx(){
    if command -v apt-get >/dev/null 2>&1; then
        apt-get install -y nginx cron socat || exit 1
        systemctl enable --now cron 2>/dev/null || true
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y nginx cronie socat || exit 1
        systemctl enable --now crond 2>/dev/null || true
    else
        yum install -y nginx cronie socat || exit 1
        systemctl enable --now crond 2>/dev/null || true
    fi
    systemctl stop nginx 2>/dev/null || true
}

write_nginx_conf(){
cat >/etc/nginx/nginx.conf<<EOF
pid /var/run/nginx.pid;
worker_processes auto;
worker_rlimit_nofile 51200;
events {
    worker_connections 1024;
    multi_accept on;
    use epoll;
}
http {
    server_tokens off;
    sendfile on;
    tcp_nopush on;
    tcp_nodelay on;
    keepalive_timeout 120s;
    keepalive_requests 10000;
    types_hash_max_size 2048;
    include /etc/nginx/mime.types;
    access_log off;
    error_log /dev/null;

    server {
        listen 80;
        listen [::]:80;
        server_name $domain;
        location / {
            return 301 https://\$server_name\$request_uri;
        }
    }
    
    server {
        listen $getPort ssl http2;
        listen [::]:$getPort ssl http2;
        server_name $domain;
        ssl_protocols TLSv1.2 TLSv1.3;
        ssl_ciphers ECDHE-RSA-AES128-GCM-SHA256:HIGH:!aNULL:!MD5:!RC4:!DHE;
        ssl_prefer_server_ciphers on;
        ssl_certificate /etc/letsencrypt/live/$domain/fullchain.pem;
        ssl_certificate_key /etc/letsencrypt/live/$domain/privkey.pem;        
        location / {
            default_type text/plain;
            return 200 "Hello World !";
        }        
        location /$v2path {
            proxy_redirect off;
            proxy_pass http://127.0.0.1:8080;
            proxy_http_version 1.1;
            proxy_set_header Upgrade \$http_upgrade;
            proxy_set_header Connection "upgrade";
            proxy_set_header Host \$http_host;
        }
    }
}
EOF
}

acme_ssl(){
    if ! (curl -fsSL https://get.acme.sh | sh); then
        echo "Error: acme.sh 安装失败！" 1>&2
        exit 1
    fi
    ~/.acme.sh/acme.sh --set-default-ca --server letsencrypt

    mkdir -p "/etc/letsencrypt/live/$domain"

    local issue_rc=0
    ~/.acme.sh/acme.sh --issue -d "$domain" --standalone --keylength ec-256 \
        --pre-hook "systemctl stop nginx" \
        --post-hook "systemctl start nginx || true" || issue_rc=$?

    if [[ $issue_rc -ne 0 && $issue_rc -ne 2 ]]; then
        echo "Error: SSL 证书申请失败！请检查域名是否正确解析到本机 IP，以及防火墙是否放行 80 端口。" 1>&2
        exit 1
    fi

    write_nginx_conf

    if ! ~/.acme.sh/acme.sh --install-cert -d "$domain" --ecc \
        --fullchain-file "/etc/letsencrypt/live/$domain/fullchain.pem" \
        --key-file "/etc/letsencrypt/live/$domain/privkey.pem" \
        --reloadcmd "systemctl enable nginx && systemctl restart nginx"; then
        echo "Error: SSL 证书安装或 Nginx 启动失败！" 1>&2
        exit 1
    fi
}


install_v2ray(){    
    if ! bash <(curl -fsSL https://raw.githubusercontent.com/v2fly/fhs-install-v2ray/master/install-release.sh); then
        echo "Error: V2Ray 安装失败！" 1>&2
        exit 1
    fi
    
cat >/usr/local/etc/v2ray/config.json<<EOF
{
  "inbounds": [
    {
      "port": 8080,
      "protocol": "vmess",
      "settings": {
        "clients": [
          {
            "id": "$v2uuid"
          }
        ]
      },
      "streamSettings": {
        "network": "ws",
        "wsSettings": {
        "path": "/$v2path"
        }
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom",
      "settings": {}
    }
  ]
}
EOF

    if ! (systemctl enable v2ray.service && systemctl restart v2ray.service && systemctl restart nginx.service); then
        echo "Error: V2Ray 或 Nginx 服务启动失败！" 1>&2
        exit 1
    fi
    rm -f tcp-wss.sh install-release.sh

    wslink=$(printf '%s' "{\"v\":\"2\",\"ps\":\"1024-wss\",\"add\":\"${domain}\",\"port\":\"${getPort}\",\"id\":\"${v2uuid}\",\"aid\":\"0\",\"scy\":\"aes-128-gcm\",\"net\":\"ws\",\"type\":\"none\",\"host\":\"${domain}\",\"path\":\"/${v2path}\",\"tls\":\"tls\",\"sni\":\"${domain}\"}" | base64 | tr -d '\r\n')

cat >/usr/local/etc/v2ray/client.json<<EOF
{
  "配置参数": {
    "协议": "VMess",
    "地址": "${domain}",
    "端口": ${getPort},
    "UUID": "${v2uuid}",
    "加密方式": "aes-128-gcm",
    "传输协议": "ws",
    "路径": "/${v2path}",
    "底层传输": "tls",
    "注意": "8080是免流端口不需要打开tls"
  },
  "连接链接": "vmess://${wslink}"
}
EOF

    clear
}

run_remote_script(){
    local script_name="$1"
    local url="https://raw.githubusercontent.com/yeahwu/v2ray-wss/main/${script_name}"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL "$url" -o "$script_name" || { echo "Error: 下载 ${script_name} 失败！" 1>&2; exit 1; }
    elif command -v wget >/dev/null 2>&1; then
        wget -qO "$script_name" "$url" || { echo "Error: 下载 ${script_name} 失败！" 1>&2; exit 1; }
    else
        echo "Error: 未找到 curl 或 wget，请先安装其中一个！" 1>&2
        exit 1
    fi
    bash "$script_name"
}

install_ssrust(){
    run_remote_script "ss-rust.sh"
}

install_reality(){
    run_remote_script "reality.sh"
}

install_hy2(){
    run_remote_script "hy2.sh"
}

install_https(){
    run_remote_script "https.sh"
}

client_v2ray(){
    echo
    echo "安装已经完成"
    echo
    echo "===========v2ray配置参数============"
    echo "协议：VMess"
    echo "地址：${domain}"
    echo "端口：${getPort}"
    echo "UUID：${v2uuid}"
    echo "加密方式：aes-128-gcm"
    echo "传输协议：ws"
    echo "路径：/${v2path}"
    echo "底层传输：tls"
    echo "注意：8080是免流端口不需要打开tls"
    echo "===================================="
    echo "vmess://${wslink}"
    echo
}

start_menu(){
    while true; do
        clear
        echo " ================================================== "
        echo " 论坛：https://1024.day                              "
        echo " 介绍：一键安装SS-Rust，v2ray+wss，Reality或Hysteria2    "
        echo " 系统：Ubuntu、Debian、CentOS                        "
        echo " ================================================== "
        echo
        echo " 1. 安装 Shadowsocks-rust(用于落地)"
        echo " 2. 安装 v2ray+ws+tls"
        echo " 3. 安装 Reality(xtls-rprx-vision)"
        echo " 4. 安装 Hysteria2"
        echo " 5. 安装 Https正向代理"
        echo " 0. 退出脚本"
        echo
        read -r -p "请输入数字:" num
        case "$num" in
        1)
            install_ssrust
            break
            ;;
        2)
            install_precheck
            install_nginx
            acme_ssl
            install_v2ray
            client_v2ray
            break
            ;;
        3)
            install_reality
            break
            ;;
        4)
            install_hy2
            break
            ;;
        5)
            install_https
            break
            ;;
        0)
            exit 0
            ;;
        *)
            clear
            echo "请输入正确数字"
            sleep 2s
            ;;
        esac
    done
}

start_menu
