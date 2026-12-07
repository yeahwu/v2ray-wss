#!/usr/bin/env bash
# 该脚本使用 nftables 实现端口转发功能，支持 TCP 和 UDP 协议
# 只管理独立的 port_forward 表，不会清空系统中已有的防火墙规则（firewalld / docker / ufw 等）
# Author: https://1024.day

# 遇到错误立即退出，未定义变量报错
set -euo pipefail

# 检查是否以 root 权限运行
if [[ "${EUID}" -ne 0 ]]; then
  echo "请以 root 权限运行此脚本。"
  exit 1
fi

# 配置文件路径
NFT_DIR="/etc/nftables.d"
RULE_FILE="${NFT_DIR}/port_forward.nft"
SYSCTL_CONF="/etc/sysctl.d/99-nft-forward.conf"
TABLE_NAME="port_forward"

# nftables 服务开机加载的主配置文件：RHEL/CentOS 系为 /etc/sysconfig/nftables.conf，Alpine 为 /etc/nftables.nft
if [[ -f /etc/sysconfig/nftables.conf ]]; then
  MAIN_CONF="/etc/sysconfig/nftables.conf"
elif [[ -f /etc/nftables.nft ]]; then
  MAIN_CONF="/etc/nftables.nft"
else
  MAIN_CONF="/etc/nftables.conf"
fi

# 交互式读取转发参数
read -rp "请输入本机转发端口 (FORWARD_PORT): " FORWARD_PORT
read -rp "请输入目标 IP (TARGET_IP): " TARGET_IP
read -rp "请输入目标端口 (TARGET_PORT): " TARGET_PORT

FORWARD_PORT=$(printf '%s' "${FORWARD_PORT}" | tr -d '[:space:]')
TARGET_IP=$(printf '%s' "${TARGET_IP}" | tr -d '[:space:]')
TARGET_PORT=$(printf '%s' "${TARGET_PORT}" | tr -d '[:space:]')

# 自动安装 nftables，支持主流 Linux 发行版
install_nftables() {
  echo "未找到 nft 命令，正在尝试自动安装 nftables..."

  if command -v apt-get >/dev/null 2>&1; then
    # Debian / Ubuntu
    apt-get update -qq && apt-get install -y nftables
  elif command -v dnf >/dev/null 2>&1; then
    # Fedora / RHEL 8+ / AlmaLinux / Rocky Linux
    dnf install -y nftables
  elif command -v yum >/dev/null 2>&1; then
    # CentOS 7 / 旧版 RHEL
    yum install -y nftables
  elif command -v zypper >/dev/null 2>&1; then
    # openSUSE / SLES
    zypper install -y nftables
  elif command -v pacman >/dev/null 2>&1; then
    # Arch Linux / Manjaro
    pacman -Sy --noconfirm nftables
  elif command -v apk >/dev/null 2>&1; then
    # Alpine Linux
    apk add --no-cache nftables
  elif command -v emerge >/dev/null 2>&1; then
    # Gentoo
    emerge --ask=n net-firewall/nftables
  else
    echo "无法识别的包管理器，请手动安装 nftables 后重试。"
    exit 1
  fi

  # 安装后再次确认
  if ! command -v nft >/dev/null 2>&1; then
    echo "nftables 安装失败，请手动排查。"
    exit 1
  fi

  echo "nftables 安装成功。"
}

valid_port() {
  [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

valid_ipv4() {
  local ip="$1" octet
  local -a octets
  # 每段 0-255，且不允许前导零（nft 不接受 08.8.8.8 这类写法）
  [[ "$ip" =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
  IFS='.' read -ra octets <<< "$ip"
  for octet in "${octets[@]}"; do
    (( 10#$octet <= 255 )) || return 1
  done
}

# 校验端口：纯数字且在 1-65535 范围内
if ! valid_port "${FORWARD_PORT}" || ! valid_port "${TARGET_PORT}"; then
  echo "端口必须为 1-65535 之间的数字。"
  exit 1
fi
FORWARD_PORT=$((10#${FORWARD_PORT}))
TARGET_PORT=$((10#${TARGET_PORT}))

# 校验目标 IP（table ip 仅支持 IPv4）
if ! valid_ipv4 "${TARGET_IP}"; then
  echo "目标 IP 必须是有效的 IPv4 地址。"
  exit 1
fi

# 检查 nft 命令是否存在，不存在则自动安装
if ! command -v nft >/dev/null 2>&1; then
  install_nftables
fi

# 写入 sysctl 配置，开启内核 IP 转发，仅加载本文件，避免其他 sysctl 项出错导致脚本中断
cat > "${SYSCTL_CONF}" <<EOF
net.ipv4.ip_forward=1
EOF
sysctl -p "${SYSCTL_CONF}" >/dev/null

# 生成独立的 port_forward 表规则文件
# 先声明再删除表，保证重复执行时只替换本表，不影响其他表
mkdir -p "${NFT_DIR}"
cat > "${RULE_FILE}" <<EOF
table ip ${TABLE_NAME}
delete table ip ${TABLE_NAME}

table ip ${TABLE_NAME} {
    chain prerouting {
        type nat hook prerouting priority -100; policy accept;
        # 将 TCP/UDP 流量 DNAT 到目标地址
        tcp dport ${FORWARD_PORT} dnat to ${TARGET_IP}:${TARGET_PORT}
        udp dport ${FORWARD_PORT} dnat to ${TARGET_IP}:${TARGET_PORT}
        # 转发多台落地服务器，在下面直接复写添加就行，然后执行: nft -f ${RULE_FILE}
        # tcp dport 3333 dnat to 7.7.7.7:7777
        # udp dport 3333 dnat to 7.7.7.7:7777
    }

    chain postrouting {
        type nat hook postrouting priority 100; policy accept;
        # 仅对被 DNAT 转发的连接做 MASQUERADE（源地址伪装）
        ct status dnat masquerade
    }
}
EOF

# 立即加载规则（只替换 port_forward 表）
nft -f "${RULE_FILE}"

# 确保开机时 nftables 服务会加载本规则文件
if [[ ! -f "${MAIN_CONF}" ]]; then
  printf '#!/usr/sbin/nft -f\n\n' > "${MAIN_CONF}"
fi
if ! grep -qF "${RULE_FILE}" "${MAIN_CONF}" && ! grep -qE '^[[:space:]]*include[[:space:]]+"/etc/nftables\.d/\*\.nft"' "${MAIN_CONF}"; then
  printf '\n# port_forward 端口转发规则\ninclude "%s"\n' "${RULE_FILE}" >> "${MAIN_CONF}"
fi

# 若系统使用 systemd，则启用 nftables 服务（使规则开机自动生效）
# 不在此处重启服务：发行版默认配置含 flush ruleset，重启会清掉 docker 等运行时规则
if command -v systemctl >/dev/null 2>&1; then
  systemctl enable nftables >/dev/null 2>&1 || true
elif command -v rc-update >/dev/null 2>&1; then
  rc-update add nftables default >/dev/null 2>&1 || true
fi

# 输出最终配置信息
echo "nftables 端口转发配置成功。"
echo "本机转发端口 : ${FORWARD_PORT}"
echo "目标主机     : ${TARGET_IP}"
echo "目标端口     : ${TARGET_PORT}"
echo "规则文件     : ${RULE_FILE}"
echo "开机加载入口 : ${MAIN_CONF}"
