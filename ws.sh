#!/bin/bash
# forum: https://1024.day

if [[ $EUID -ne 0 ]]; then
    clear
    echo "Error: This script must be run as root!" 1>&2
    exit 1
fi

v2path=$(LC_ALL=C tr -dc 'a-z0-9' </dev/urandom | head -c 6)
if [[ -r /proc/sys/kernel/random/uuid ]]; then
    v2uuid=$(cat /proc/sys/kernel/random/uuid)
elif command -v uuidgen >/dev/null 2>&1; then
    v2uuid=$(uuidgen | tr '[:upper:]' '[:lower:]')
else
    echo "Error: 无法生成 UUID！" 1>&2
    exit 1
fi

getIP(){
    local serverIP=""
    serverIP=$(curl -fs -4 --connect-timeout 10 --max-time 15 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | awk -F= '$1 == "ip" {print $2}' | tr -d '\r\n')
    if [[ -z "${serverIP}" ]]; then
        serverIP=$(curl -fs -6 --connect-timeout 10 --max-time 15 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | awk -F= '$1 == "ip" {print $2}' | tr -d '\r\n')
    fi
    if [[ -z "${serverIP}" ]]; then
        serverIP=$(curl -fs --connect-timeout 10 --max-time 15 https://api.ipify.org 2>/dev/null | tr -d '\r\n')
    fi
    echo "${serverIP}"
}

install_update(){
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -y
        apt-get install -y gawk curl ca-certificates
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y gawk curl ca-certificates
    elif command -v yum >/dev/null 2>&1; then
        yum install -y epel-release 2>/dev/null || true
        yum install -y gawk curl ca-certificates
    else
        echo "Error: 未找到受支持的包管理器 (apt-get/dnf/yum)！" 1>&2
        exit 1
    fi

    if command -v shuf >/dev/null 2>&1; then
        v2port=$(shuf -i 2000-65000 -n 1)
    else
        v2port=$((RANDOM % 63000 + 2000))
    fi
    serverIP=$(getIP)
    if [[ -z "${serverIP}" ]]; then
        echo "Error: 无法获取服务器 IP 地址！" 1>&2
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
      "port": $v2port,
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

    if ! (systemctl enable v2ray.service && systemctl restart v2ray.service); then
        echo "Error: V2Ray 服务启动失败！" 1>&2
        exit 1
    fi
    rm -f tcp-wss.sh ws.sh install-release.sh

    wslink=$(printf '%s' "{\"v\":\"2\",\"ps\":\"1024-ws\",\"add\":\"${serverIP}\",\"port\":\"${v2port}\",\"id\":\"${v2uuid}\",\"aid\":\"0\",\"scy\":\"aes-128-gcm\",\"net\":\"ws\",\"type\":\"none\",\"host\":\"\",\"path\":\"/${v2path}\",\"tls\":\"\"}" | base64 | tr -d '\r\n')

cat >/usr/local/etc/v2ray/client.json<<EOF
{
  "配置参数": {
    "协议": "VMess",
    "地址": "${serverIP}",
    "端口": ${v2port},
    "UUID": "${v2uuid}",
    "加密方式": "aes-128-gcm",
    "传输协议": "ws",
    "路径": "/${v2path}",
    "注意": "不需要打开tls"
  },
  "连接链接": "vmess://${wslink}"
}
EOF

    clear
}

client_v2ray(){
    echo
    echo "安装已经完成"
    echo
    echo "===========v2ray配置参数============"
    echo "协议：VMess"
    echo "地址：${serverIP}"
    echo "端口：${v2port}"
    echo "UUID：${v2uuid}"
    echo "加密方式：aes-128-gcm"
    echo "传输协议：ws"
    echo "路径：/${v2path}"
    echo "注意：不需要打开tls"
    echo "===================================="
    echo "vmess://${wslink}"
    echo
}

install_update
install_v2ray
client_v2ray
