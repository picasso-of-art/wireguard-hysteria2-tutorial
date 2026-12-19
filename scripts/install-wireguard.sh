#!/usr/bin/env bash
# =====================================================================
#  WireGuard 一键部署脚本（Debian 12 / Ubuntu 通用）
#
#  设计目标：在一台已有 Web 服务（如 Caddy 占用 TCP 80/443）的服务器上
#  新增一个不冲突的 UDP 端口和 wg0 虚拟网卡，不修改已有服务配置。
#
#  默认：UDP 51820，虚拟网段 10.88.88.0/24，生成 3 个客户端，全流量代理。
#
#  用法：
#      sudo bash install-wireguard.sh
#      sudo bash install-wireguard.sh --port 51830        # 指定端口
#      sudo bash install-wireguard.sh --port 51830 --apply-port  # 修改已有部署端口
#      sudo bash install-wireguard.sh --clients 5         # 客户端数量
#      sudo bash install-wireguard.sh --net 10.99.99.0/24 # 自定义虚拟网段
#      sudo bash install-wireguard.sh --split             # 只代理虚拟网段
#      sudo bash install-wireguard.sh --add phone         # 追加客户端
#
#  需要 root 权限；建议先在测试机验证。
# =====================================================================
set -euo pipefail

WG_IF="${WG_IF:-wg0}"
WG_PORT="${WG_PORT:-51820}"
WG_NET="${WG_NET:-10.88.88.0/24}"
WG_SRV="${WG_SRV:-10.88.88.1}"
WG_DIR="/etc/wireguard"
CLI_DIR="${WG_DIR}/clients"
DNS_LIST="${DNS_LIST:-1.1.1.1, 8.8.8.8}"
FULL_TUNNEL="${FULL_TUNNEL:-1}"
CLIENT_COUNT=3
MODE="install"
ADD_NAME=""
APPLY_PORT=0

log()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    sed -n '2,21p' "$0" | sed 's/^# \{0,2\}//'
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --port)    WG_PORT="$2"; shift 2 ;;
        --clients) CLIENT_COUNT="$2"; shift 2 ;;
        --iface)   WG_IF="$2"; shift 2 ;;
        --net)     WG_NET="$2"; shift 2 ;;
        --split)   FULL_TUNNEL=0; shift ;;
        --add)     MODE="add"; ADD_NAME="$2"; shift 2 ;;
        --apply-port) APPLY_PORT=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "未知参数: $1（用 --help 查看用法）" ;;
    esac
done

# 服务端地址必须是网段的第一个地址（x.y.z.1）
WG_SRV="${WG_NET%.*}.1"

[[ ${EUID} -eq 0 ]] || die "请用 root 运行：sudo bash $0"

# ---------------------------------------------------------------------
# 0. 检查端口 / 网段冲突
# ---------------------------------------------------------------------
port_in_use() {
    ss -lun 2>/dev/null | awk 'NR>1 {print $4}' | grep -qE "[:.]${WG_PORT}\$"
}

if [[ "$MODE" == "install" ]]; then
    if port_in_use; then
        if ip link show "$WG_IF" >/dev/null 2>&1; then
            log "UDP ${WG_PORT} 已由本机 ${WG_IF} 占用（既有隧道，继续）"
        else
            die "UDP ${WG_PORT} 已被其它程序占用，请用 --port 指定其他端口"
        fi
    else
        log "端口检查通过：UDP ${WG_PORT} 空闲"
    fi

    if ip -o route 2>/dev/null | grep -q " ${WG_NET} "; then
        die "网段 ${WG_NET} 已在路由表中存在，请用 --net 换一个（例如 --net 10.99.99.0/24）"
    fi
    log "网段检查通过：${WG_NET} 未被占用"
fi

# ---------------------------------------------------------------------
# 1. 安装依赖
# ---------------------------------------------------------------------
MISSING=""
for p in wireguard-tools iptables qrencode; do
    dpkg -s "$p" >/dev/null 2>&1 || MISSING="$MISSING $p"
done

if [[ -n "$MISSING" ]]; then
    log "安装软件包:${MISSING}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    # shellcheck disable=SC2086
    apt-get install -y -qq --no-install-recommends $MISSING >/dev/null
fi
command -v wg >/dev/null || die "wireguard-tools 安装失败"
log "wireguard-tools 就绪"

# ---------------------------------------------------------------------
# 2. 内核模块 + IPv4 转发
# ---------------------------------------------------------------------
modprobe wireguard 2>/dev/null || die "无法加载 wireguard 内核模块（内核不支持？）"
echo "wireguard" > /etc/modules-load.d/wireguard.conf

cat > /etc/sysctl.d/99-wireguard.conf <<'EOF'
# WireGuard 转发开关
net.ipv4.ip_forward = 1
net.ipv4.conf.all.src_valid_mark = 1
EOF
sysctl -q --system 2>/dev/null || true
sysctl -q -w net.ipv4.ip_forward=1
log "IPv4 转发已开启：$(cat /proc/sys/net/ipv4/ip_forward)"

WAN_IF="$(ip -o route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
[[ -n "$WAN_IF" ]] || die "找不到默认出口网卡"
log "出口网卡：${WAN_IF}"

# ---------------------------------------------------------------------
# 3. 服务端密钥
# ---------------------------------------------------------------------
umask 077
mkdir -p "$WG_DIR" "$CLI_DIR"
chmod 700 "$WG_DIR" "$CLI_DIR"

if [[ ! -f "${WG_DIR}/server.key" ]]; then
    wg genkey > "${WG_DIR}/server.key"
    wg pubkey < "${WG_DIR}/server.key" > "${WG_DIR}/server.pub"
    log "已生成服务端密钥：$(cat "${WG_DIR}/server.pub")"
fi
SRV_PRIV="$(cat "${WG_DIR}/server.key")"
SRV_PUB="$(cat "${WG_DIR}/server.pub")"

# 公网 IP：优先云厂商元数据，其次外部服务，最后要求显式指定
PUB_IP="${WG_PUBLIC_IP:-}"
if [[ -z "$PUB_IP" ]]; then
    PUB_IP="$(curl -fsS --max-time 3 http://100.100.100.200/latest/meta-data/eipv4 2>/dev/null || true)"
fi
if [[ -z "$PUB_IP" ]]; then
    PUB_IP="$(curl -4 -fsS --max-time 5 https://ifconfig.me 2>/dev/null || true)"
fi
[[ -n "$PUB_IP" ]] || die "无法自动获取公网 IP，请通过 WG_PUBLIC_IP=1.2.3.4 指定"

# ---------------------------------------------------------------------
# 4. 生成 / 校验 wg0.conf
# ---------------------------------------------------------------------
CONF="${WG_DIR}/${WG_IF}.conf"

if [[ ! -f "$CONF" ]]; then
    cat > "$CONF" <<EOF
# WireGuard 服务端配置 —— 由 install-wireguard.sh 生成
# 监听 UDP ${WG_PORT}，虚拟网段 ${WG_NET}
[Interface]
Address    = ${WG_SRV}/24
ListenPort = ${WG_PORT}
PrivateKey = ${SRV_PRIV}
SaveConfig = false

# 放行本机 UDP 端口（云安全组仍需在控制台放行）
PostUp   = iptables -I INPUT -p udp --dport ${WG_PORT} -j ACCEPT
PostUp   = iptables -I FORWARD -i ${WG_IF} -j ACCEPT
PostUp   = iptables -I FORWARD -o ${WG_IF} -j ACCEPT
PostUp   = iptables -t nat -A POSTROUTING -s ${WG_NET} -o ${WAN_IF} -j MASQUERADE
PostUp   = iptables -t mangle -A FORWARD -o ${WG_IF} -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1240
PostUp   = iptables -t mangle -A FORWARD -i ${WG_IF} -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1240
PostDown = iptables -D INPUT -p udp --dport ${WG_PORT} -j ACCEPT
PostDown = iptables -D FORWARD -i ${WG_IF} -j ACCEPT
PostDown = iptables -D FORWARD -o ${WG_IF} -j ACCEPT
PostDown = iptables -t nat -D POSTROUTING -s ${WG_NET} -o ${WAN_IF} -j MASQUERADE
PostDown = iptables -t mangle -D FORWARD -o ${WG_IF} -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1240
PostDown = iptables -t mangle -D FORWARD -i ${WG_IF} -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1240
EOF
    chmod 600 "$CONF"
    log "已写入 ${CONF}"
else
    log "沿用已有配置 ${CONF}（监听端口 $(grep -m1 '^ListenPort' "$CONF" | awk '{print $3}')）"
fi

# ---------------------------------------------------------------------
# 4b. 仅切换端口（适用于端口不可用/需要迁移的情况）
# ---------------------------------------------------------------------
if [[ "$APPLY_PORT" == "1" ]]; then
    OLD_PORT="$(grep -m1 '^ListenPort' "$CONF" | awk '{print $3}')"
    [[ -n "$OLD_PORT" ]] || die "配置里找不到 ListenPort"
    if [[ "$OLD_PORT" == "$WG_PORT" ]]; then
        log "端口本来就是 ${WG_PORT}，仅同步客户端配置与二维码"
    else
        log "切换端口：${OLD_PORT} -> ${WG_PORT}"
    fi
    sed -i "s/^ListenPort *= *.*/ListenPort = ${WG_PORT}/" "$CONF"
    sed -i "s/--dport ${OLD_PORT} /--dport ${WG_PORT} /g" "$CONF"

    for f in "${CLI_DIR}"/*.conf; do
        [[ -f "$f" ]] || continue
        sed -i -E "s/^(Endpoint *= *[^:]+):[0-9]+/\1:${WG_PORT}/" "$f"
        if command -v qrencode >/dev/null; then
            qrencode -t png -o "${f%.conf}.png" < "$f"
            qrencode -t ansiutf8 < "$f" > "${f%.conf}.txt" 2>/dev/null || true
        fi
    done

    systemctl reset-failed "wg-quick@${WG_IF}" >/dev/null 2>&1 || true
    systemctl restart "wg-quick@${WG_IF}"
    sleep 1
    systemctl is-active "wg-quick@${WG_IF}"
    ss -lun | grep -E ":${WG_PORT}\b" || warn "没看到 ${WG_PORT} 在监听，请检查 journalctl -u wg-quick@${WG_IF}"
    iptables -S INPUT | grep -- "--dport ${WG_PORT}" || true
    echo "客户端 Endpoint 已全部改为 ${PUB_IP}:${WG_PORT}"
    echo "→ 重新导入 ${CLI_DIR}/ 下的配置即可（旧端口的客户端必须换）"
    exit 0
fi

# ---------------------------------------------------------------------
# 5. 客户端
# ---------------------------------------------------------------------
next_ip() {
    local n=2
    while :; do
        if ! grep -qE "AllowedIPs *= *${WG_NET%.*}\.${n}/32" "$CONF" 2>/dev/null; then
            echo "${WG_NET%.*}.${n}"; return
        fi
        n=$((n+1)); (( n > 254 )) && die "地址池已满"
    done
}

add_client() {
    local name="$1" ip="${2:-}"
    [[ -n "$name" ]] || die "客户端名不能为空"
    [[ -f "${CLI_DIR}/${name}.conf" ]] && { warn "客户端 ${name} 已存在，跳过"; return 0; }
    [[ -n "$ip" ]] || ip="$(next_ip)"

    local cpriv cpub psk
    cpriv="$(wg genkey)"
    cpub="$(printf '%s' "$cpriv" | wg pubkey)"
    psk="$(wg genpsk)"

    cat >> "$CONF" <<EOF

[Peer]
# client: ${name}  (${ip})
PublicKey    = ${cpub}
PresharedKey = ${psk}
AllowedIPs   = ${ip}/32
EOF

    local allowed="0.0.0.0/0"
    [[ "$FULL_TUNNEL" == "0" ]] && allowed="${WG_NET}"

    # 以配置文件里的实际监听端口为准
    local cur_port
    cur_port="$(grep -m1 '^ListenPort' "$CONF" 2>/dev/null | awk '{print $3}')"
    [[ -n "$cur_port" ]] || cur_port="$WG_PORT"

    cat > "${CLI_DIR}/${name}.conf" <<EOF
[Interface]
PrivateKey = ${cpriv}
Address    = ${ip}/32
DNS        = ${DNS_LIST}
MTU        = 1280

[Peer]
PublicKey    = ${SRV_PUB}
PresharedKey = ${psk}
Endpoint     = ${PUB_IP}:${cur_port}
AllowedIPs   = ${allowed}
PersistentKeepalive = 25
EOF
    chmod 600 "${CLI_DIR}/${name}.conf"

    if command -v qrencode >/dev/null; then
        qrencode -t png -o "${CLI_DIR}/${name}.png" < "${CLI_DIR}/${name}.conf"
        qrencode -t ansiutf8 < "${CLI_DIR}/${name}.conf" > "${CLI_DIR}/${name}.txt" 2>/dev/null || true
    fi
    log "客户端 ${name} -> ${ip}（配置：${CLI_DIR}/${name}.conf）"
}

if [[ "$MODE" == "add" ]]; then
    add_client "$ADD_NAME"
else
    for i in $(seq 1 "$CLIENT_COUNT"); do
        add_client "client${i}"
    done
fi

# ---------------------------------------------------------------------
# 6. 启动 / 重载
# ---------------------------------------------------------------------
systemctl enable "wg-quick@${WG_IF}" >/dev/null 2>&1 || true
systemctl reset-failed "wg-quick@${WG_IF}" >/dev/null 2>&1 || true

if systemctl is-active --quiet "wg-quick@${WG_IF}"; then
    wg syncconf "$WG_IF" <(wg-quick strip "$WG_IF")
    log "已热加载配置（连接未中断）"
else
    # 如果接口是被手工拉起的，先 down 再交给 systemd，避免 "already exists"
    if ip link show "$WG_IF" >/dev/null 2>&1; then
        wg-quick down "$WG_IF" >/dev/null 2>&1 || true
    fi
    systemctl start "wg-quick@${WG_IF}"
    log "wg-quick@${WG_IF} 已启动并设为开机自启"
fi

sleep 1
# ---------------------------------------------------------------------
# 7. 汇总
# ---------------------------------------------------------------------
echo
echo "============================================================"
echo " WireGuard 部署完成"
echo "------------------------------------------------------------"
echo " 服务器公网 IP : ${PUB_IP}"
echo " 监听          : UDP ${WG_PORT}"
echo " 虚拟网段      : ${WG_NET}      （服务端 ${WG_SRV}）"
echo " 客户端配置目录: ${CLI_DIR}"
echo " 客户端列表    :"
ls -1 "${CLI_DIR}"/*.conf 2>/dev/null | while read -r f; do
    printf "   - %-16s %s\n" "$(basename "$f" .conf)" "$(grep -m1 '^Address' "$f" | awk '{print $3}')"
done
echo "------------------------------------------------------------"
echo " 端口检查："
echo "   已存在的 Web 服务（如 Caddy 80/443）未改动"
echo "   新增 WireGuard UDP ${WG_PORT}"
echo "------------------------------------------------------------"
echo " 下一步：云安全组需放行 入方向 UDP ${WG_PORT}"
echo " 查看状态：wg show ${WG_IF}"
echo "============================================================"
