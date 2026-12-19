# 01 · WireGuard 服务端部署（与现有 Web 服务共存）

目标：在一台已经运行 Caddy（TCP 80/443）和可能还有其他后端服务的 Debian 12 VPS 上部署 WireGuard，**不占用、不修改既有服务端口**。

## 0. 准备与检查

### 0.1 系统准备

以 root 或 sudo 用户登录后执行：

```bash
cat /etc/os-release
uname -r
free -m
df -h /
```

Debian 12 的 6.1 内核自带 WireGuard 模块。可以提前确认：

```bash
modprobe wireguard && lsmod | grep wireguard
```

如果加载失败，说明内核没有 WireGuard 模块或启用了不允许加载模块的策略；在 Debian 12 上通常不会遇到。

### 0.2 查看现有监听端口

```bash
sudo ss -lntup
sudo ss -lun
```

例子：

```
tcp  LISTEN 0.0.0.0:80      caddy
tcp  LISTEN 0.0.0.0:443     caddy
udp  UNCONN *:443           caddy        ← HTTP/3
tcp  LISTEN 127.0.0.1:18080 后端服务
tcp  LISTEN 0.0.0.0:22      sshd
```

选择 WireGuard 端口的原则：

1. WireGuard 是 **UDP** 协议，优先检查 `ss -lun`。
2. 不要选已被占用的端口（例如 Caddy 已占 UDP 443）。
3. 常见选择：`51820`、`51821`、`4500`、或一个高位端口。
4. 选好后，云安全组/防火墙入方向放行 **UDP** 端口。

### 0.3 查看网络接口和路由

```bash
ip -br addr
ip route
```

记下默认出口网卡（通常是 `eth0` 或 `ens3`）。脚本会自动识别；手动配置时需要使用它做 MASQUERADE。

如果 VPC/内网网段是 `172.19.0.0/18`，隧道网段就不要用 `172.19.x.x`。脚本默认使用 `10.88.88.0/24`。

---

## 1. 使用安装脚本

```bash
chmod +x install-wireguard.sh
sudo bash install-wireguard.sh --port 51820 --clients 3
```

### 1.1 参数说明

```text
--port       UDP 监听端口（默认 51820）
--clients    首次安装时生成的客户端数量（默认 3）
--iface      网卡名（默认 wg0）
--net        虚拟网段（默认 10.88.88.0/24）
--split      只代理虚拟网段，不接管全部上网流量
--add NAME   追加一个客户端，例如 --add phone
--apply-port 只修改已有部署的端口，并同步客户端 Endpoint 和二维码
```

示例：

```bash
# 首次安装
sudo bash install-wireguard.sh --port 51820 --clients 3

# 追加客户端
sudo bash install-wireguard.sh --add ipad

# 修改已有端口
sudo bash install-wireguard.sh --port 51830 --apply-port

# 指定虚拟网段
sudo bash install-wireguard.sh --net 10.99.99.0/24

# 仅访问隧道网段
sudo bash install-wireguard.sh --split
```

### 1.2 脚本做了什么

1. 检查 UDP 端口是否被占用；如果已被本机 `wg0` 占用则视为更新
2. 检查目标网段是否已在路由表中
3. 安装 `wireguard-tools`、`iptables`、`qrencode`
4. 加载内核模块，写入 `/etc/modules-load.d/wireguard.conf`
5. 写入 `/etc/sysctl.d/99-wireguard.conf`，打开 IPv4 转发
6. 生成 `/etc/wireguard/server.key` 和 `server.pub`
7. 生成 `/etc/wireguard/wg0.conf`
8. 生成 `/etc/wireguard/clients/clientN.conf`、`.png`、`.txt`
9. 启用 `wg-quick@wg0` 并启动
10. 再次执行时，如果服务已激活，使用 `wg syncconf` 热加载

### 1.3 公网 IP 自动识别

脚本依次尝试：

1. 环境变量 `WG_PUBLIC_IP`
2. 阿里云元数据 `http://100.100.100.200/latest/meta-data/eipv4`
3. `https://ifconfig.me`

都失败时会报错。也可以显式传入：

```bash
sudo WG_PUBLIC_IP=203.0.113.10 bash install-wireguard.sh --port 51820
```

---

## 2. 云防火墙 / 安全组

不同厂商入口名称不同：

- 阿里云轻量应用服务器：服务器详情 → **防火墙** → 添加规则
- 阿里云 ECS：安全组 → 入方向 → 添加规则
- 腾讯云轻量：防火墙 → 添加规则（协议选 UDP）
- 其他云：安全组/防火墙 → 入站规则

填写示例：

| 字段 | 值 |
|---|---|
| 协议 | UDP |
| 端口范围 | 51820（与脚本 `--port` 一致） |
| 来源 | 0.0.0.0/0 |
| 备注 | WireGuard |

> 云控制台的“防火墙”和服务器内的 `iptables` 是两层：即使服务器内规则放行，云控制台不放行也进不来；反过来也一样。排查时两层都要看。

---

## 3. 服务端配置结构

脚本生成 `/etc/wireguard/wg0.conf`，核心结构：

```ini
[Interface]
Address    = 10.88.88.1/24
ListenPort = 51820
PrivateKey = <SERVER_PRIVATE_KEY>
SaveConfig = false

PostUp   = iptables -I INPUT -p udp --dport 51820 -j ACCEPT
PostUp   = iptables -I FORWARD -i wg0 -j ACCEPT
PostUp   = iptables -I FORWARD -o wg0 -j ACCEPT
PostUp   = iptables -t nat -A POSTROUTING -s 10.88.88.0/24 -o eth0 -j MASQUERADE
PostUp   = iptables -t mangle -A FORWARD -o wg0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1240
PostUp   = iptables -t mangle -A FORWARD -i wg0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1240

# 对应的 PostDown 为 -D 删除同样规则

[Peer]
# client: client1 (10.88.88.2)
PublicKey    = <CLIENT1_PUBLIC_KEY>
PresharedKey = <PSK1>
AllowedIPs   = 10.88.88.2/32
```

说明：

- `SaveConfig = false`：配置以 `wg0.conf` 为准，修改后需要重启或 `wg syncconf`
- `PostUp` 里放行的是服务器本机 iptables，云安全组仍需单独放行
- `MASQUERADE` 让客户端通过服务器访问公网；如果只需要访问服务器内网，可以去掉这行
- `AllowedIPs = 10.88.88.x/32` 是服务端用来指定每个 peer 的隧道地址
- 预共享密钥（PSK）是额外的认证材料，客户端配置里也有

### 3.1 手动检查

```bash
sudo wg show
sudo ip addr show wg0
sudo ip route
sudo iptables -S
sudo iptables -t nat -S
sudo iptables -t mangle -S
cat /proc/sys/net/ipv4/ip_forward
```

预期：

- `wg show` 看到 `listening port: 51820` 和 peer
- `ip addr` 看到 `10.88.88.1/24`
- `ip_forward` 为 `1`
- NAT 表有 `MASQUERADE`
- mangle 表有两条 TCPMSS 规则

---

## 4. 客户端配置详解

脚本生成 `/etc/wireguard/clients/client1.conf`：

```ini
[Interface]
PrivateKey = <CLIENT_PRIVATE_KEY>
Address    = 10.88.88.2/32
DNS        = 1.1.1.1, 8.8.8.8
MTU        = 1280

[Peer]
PublicKey    = <SERVER_PUBLIC_KEY>
PresharedKey = <PRESHARED_KEY>
Endpoint     = 203.0.113.10:51820
AllowedIPs   = 0.0.0.0/0
PersistentKeepalive = 25
```

| 字段 | 说明 |
|---|---|
| `PrivateKey` | 客户端私钥，不能泄露 |
| `Address` | 客户端隧道内 IP，每台设备独立 |
| `DNS` | 建议使用出口所在地解析器；本文示例为 `1.1.1.1, 8.8.8.8` |
| `MTU` | 建议 1280，避免大包在 PPPoE/5G 等链路被丢弃 |
| `PublicKey` | 服务端公钥 |
| `PresharedKey` | 预共享密钥，增强安全 |
| `Endpoint` | 服务器公网 `IP:端口`，必须和 `ListenPort` 一致 |
| `AllowedIPs` | `0.0.0.0/0` 全流量；`10.88.88.0/24` 仅访问隧道 |
| `PersistentKeepalive` | 25 秒保活，适合客户端在 NAT 后 |

### 4.1 Windows

1. 到 wireguard.com 下载 WireGuard 官方客户端
2. 打开 → 左下角「导入隧道」→ 选择 `clientN.conf`
3. 选中隧道 → 点击「激活」
4. 浏览器打开 `https://ifconfig.me` 确认出口 IP

### 4.2 iOS / iPadOS

1. App Store 安装 WireGuard
2. 右下角「+」→ 扫描二维码（`clientN.png`）或从文件导入
3. 打开开关，首次会弹出“添加 VPN 配置”确认
4. 打开 Safari 访问 `https://ifconfig.me`

### 4.3 Android

1. Google Play 或应用商店安装 WireGuard
2. 右下角「+」→「扫描二维码」→ 扫 `clientN.png`
3. 打开开关
4. 浏览器访问 `https://ifconfig.me`

### 4.4 macOS

- GUI：App Store 安装 WireGuard，导入 `.conf`
- 命令行：`sudo wg-quick up <配置路径>`（注意 `SaveConfig` 等行为）

### 4.5 每台设备独立配置

不要多台设备共用同一个客户端配置：`Address` 冲突、peer 混淆、泄漏风险都会增加。需要新设备时：

```bash
sudo bash install-wireguard.sh --add laptop
```

---

## 5. MTU 与 MSS（网页能开但视频卡、刷新慢）

### 5.1 症状

- 网页能打开、文字和小图片正常
- 视频一直转圈、加载慢、刷新慢
- ping 正常、测速时速度忽高忽低
- DNS 正常

### 5.2 原因

WireGuard 隧道 MTU 设为 1420 时，外层 UDP 包接近 1500 字节。如果中间链路实际 MTU 小于 1500（PPPoE 常见 1492，部分 5G/移动网络更低），大包会被丢弃，而小包仍然正常。表现就是“能上网，但视频/大文件卡”。

### 5.3 处理

客户端：

```ini
MTU = 1280
```

服务端 MSS 钳制（脚本已自动写入 PostUp/PostDown）：

```bash
iptables -t mangle -A FORWARD -o wg0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1240
iptables -t mangle -A FORWARD -i wg0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1240
```

验证：

```bash
sudo iptables -t mangle -S FORWARD
```

说明：

- 客户端 MTU=1280 对所有网络都更保守，通常能解决 MTU 黑洞
- MSS 钳制只作用于经过 `wg0` 的 TCP 流量；UDP/QUIC 不受 MSS 规则影响
- 改完客户端 MTU 后需要断开重连，或重新导入配置
- 不建议为了让测速好看而调到 1400+；除非你确认端到端 MTU

---

## 6. DNS 设置

客户端配置里的 `DNS = 1.1.1.1, 8.8.8.8` 是示例。建议：

- 出口在海外：使用海外公共解析器（如 1.1.1.1、8.8.8.8）或自建解析
- 出口在国内：使用国内解析器，避免绕路
- 不要默认用运营商的 DNS，除非你明确知道结果
- 修改 DNS 后需要重连 WireGuard；某些系统会缓存 DNS，必要时清缓存

---

## 7. 运维操作

### 7.1 查看状态

```bash
sudo wg show
systemctl status wg-quick@wg0 --no-pager
sudo journalctl -u wg-quick@wg0 -n 50 --no-pager
```

### 7.2 追加客户端

```bash
sudo bash install-wireguard.sh --add phone
```

脚本会自动读取当前 `ListenPort`，不会生成端口不一致的配置。

### 7.3 修改端口

```bash
sudo bash install-wireguard.sh --port 51830 --apply-port
```

会同步修改服务端配置、所有客户端 Endpoint、二维码。之后：

1. 云防火墙放行新 UDP 端口
2. 客户端删除旧隧道并重新导入
3. `sudo wg show` 验证

> 修改端口前先用 `ss -lun` 确认新端口空闲。

### 7.4 备份

```bash
sudo tar czf /root/wireguard-backup-$(date +%F).tgz /etc/wireguard
```

恢复：

```bash
sudo systemctl stop wg-quick@wg0
sudo tar xzf wireguard-backup-YYYY-MM-DD.tgz -C /
sudo systemctl start wg-quick@wg0
```

### 7.5 更新

`apt update && apt upgrade` 时如果更新了内核，可能需要重启服务器以加载匹配的 WireGuard 模块。可以在重启后检查 `modprobe wireguard` 和 `wg show`。

### 7.6 删除某个客户端

编辑 `/etc/wireguard/wg0.conf`，删除对应 `[Peer]` 段：

```bash
sudo systemctl restart wg-quick@wg0
```

并删除 `/etc/wireguard/clients/<name>.conf` 及其二维码。

---

## 8. 验证连通性

服务器：

```bash
sudo wg show
sudo tcpdump -ni eth0 -n -l -vv udp port 51820
```

客户端连接后，服务器 `wg show` 应出现：

```
peer: <客户端公钥>
  endpoint: <客户端公网IP>:<端口>
  allowed ips: 10.88.88.2/32
  latest handshake: 10 seconds ago
  transfer: 1.2 KiB received, 1.4 KiB sent
```

客户端：

```bash
curl ifconfig.me
# 应显示服务器公网 IP
```

如果只允许访问内网（`--split`），出口 IP 不会变化，可改为访问服务器内网地址测试。

---

## 9. 常见错误与处理

| 现象/错误 | 可能原因 | 处理 |
|---|---|---|
| `wg-quick: 'wg0' already exists` | 接口已手动启动或被其他服务占用 | 先 `wg-quick down wg0`，再交给 systemd |
| `latest handshake` 一直空 | 客户端没收到响应、密钥/PSK 不匹配、端口不对 | 先看排障文档，抓包确认双向流量 |
| 能握手但网页打不开 | 服务端没开 `ip_forward` / 没加 MASQUERADE / 客户端 DNS 错 | 检查 `cat /proc/sys/net/ipv4/ip_forward`、`iptables -t nat -S` |
| 只有部分网站慢 | MTU 过大、DNS 解析器位置不对 | 客户端 MTU=1280、改 DNS |
| 客户端“接收”一直是 0，服务器有发包 | 回程丢包或客户端网络策略 | 见排障文档：换蜂窝/境外对照，必要时换接入 |
| `ping` 通但 TCP/UDP 不通 | 协议/端口策略或线路异常 | 用 tcpdump、SYN/SYN-ACK 判断方向 |
| 无法连接新端口 | 云防火墙没加规则或来源写错 | 检查安全组/防火墙协议、端口、来源 |
| 重启后配置丢失 | 手工 `wg set` 没写回配置 | 用 `wg0.conf` + `wg syncconf`，不要依赖临时内存配置 |

---

## 10. 回滚与卸载

```bash
sudo systemctl disable --now wg-quick@wg0
sudo rm -rf /etc/wireguard
sudo rm -f /etc/sysctl.d/99-wireguard.conf /etc/modules-load.d/wireguard.conf
sudo sysctl -w net.ipv4.ip_forward=0
```

这不会影响原有 Caddy、Web 后端或其他服务。云防火墙上的 UDP 规则可以一并删除。

---

## 11. 安全建议

- 每个设备独立密钥和 IP
- 定期备份 `/etc/wireguard` 但不要让备份进入公开仓库
- 客户端配置泄露时，删除对应 `[Peer]` 并重启服务
- 不要将 `SaveConfig = true` 和手写配置混用
- 管理端口（SSH）限制来源 IP，开启密钥登录
- 只在需要时开启全流量模式；只访问内网时使用 `--split`
- 监控异常连接和流量；配置防火墙最小权限

---

## 12. 与 Hysteria2 共存

- WireGuard：UDP 51820（或自选端口）
- Hysteria2：UDP 8443
- Caddy：TCP 80/443 + UDP 443
- 两者互不冲突，可同时开启；客户端按需切换
- 不要忘记分别放行两个 UDP 端口

配置完成并验证后，建议再阅读 [`03-troubleshooting.md`](03-troubleshooting.md) 保存一份排障思路。
