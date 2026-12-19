# 03 · 分层排障手册（WireGuard / Hysteria2）

> 原则：**先确认服务是否在工作，再看包到了哪里，最后再看客户端/本地网络。**
> 不要一开始就换端口、重装系统、改 DNS 或重配密钥。每一次改动都要能解释"为什么改"。

本文所有 IP、域名、密钥均为占位符。

---

## A. 连接不通时先画三条线

```
客户端 A ──(接入网)──> 运营商/公网 ──> 云服务器 ──> 目标网站/公网出口
      1) 本地/接入        2) 去程/回程          3) 服务与转发
```

按顺序确认：

1. **服务端**：进程活着吗？端口在监听吗？UDP/TCP 端口在云防火墙放行了吗？`wg show` / `hysteria-server` 日志有握手/连接记录吗？
2. **网络路径**：ICMP 能通吗？TCP 能到吗？UDP 能到吗？回包能回来吗？
3. **客户端/接入层**：同一位置换手机蜂窝/热点是否正常？换另一台设备是否正常？

---

## B. 服务端检查命令

### WireGuard

```bash
sudo wg show
systemctl status wg-quick@wg0 --no-pager
sudo ss -lunp | grep -E '4500|51820|8443'
sudo journalctl -u wg-quick@wg0 -n 30 --no-pager
sudo iptables -S
sudo iptables -t nat -S
sudo iptables -t mangle -S
```

看 `latest handshake`：

- 有握手时间、流量计数增长 → 隧道已建立
- 只有请求、无握手 → 看下文的抓包/回程判断
- `listening port` 与客户端 `Endpoint` 不一致 → 先改客户端配置

### Hysteria2

```bash
systemctl is-active hysteria-server
sudo ss -lunp | grep 8443
sudo journalctl -u hysteria-server -n 30 --no-pager
sudo openssl x509 -in /etc/hysteria/cert.pem -noout -dates -subject
```

如果日志出现 `client connected`，说明 TLS、认证、混淆都通过；之后出现大量 `TCP error`/`client disconnected` 则要看后续链路或目标站点。

---

## C. 抓包：区分"服务器没回"还是"回包到不了客户端"

### 1) 服务器上抓 WireGuard（UDP）

```bash
sudo tcpdump -ni eth0 -n -l -vv udp port 51820
```

典型流量：

- 客户端 → 服务器：148 字节（handshake initiation）
- 服务器 → 客户端：92 字节（handshake response）

如果只有 148 没有 92：服务器没回（可能端口拦截、服务没监听、认证失败）。
如果 148 有、92 也有，但客户端 `wg show` 没有 handshake：**回程在服务器之后被丢弃**，或者客户端侧没收到/没处理。

### 2) 纯 UDP 回声，排除 WireGuard 本身

在服务器临时用另一个端口跑一个 UDP echo：

```bash
python3 - <<'PY'
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("0.0.0.0", 51821))
print("echo ready")
while True:
    data, addr = s.recvfrom(4096)
    s.sendto(b"ECHO:" + data, addr)
PY
```

在客户端用 PowerShell 测：

```powershell
$u = New-Object System.Net.Sockets.UdpClient
$u.Client.ReceiveTimeout = 4000
$ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Parse("<SERVER_IP>"), 51821)
[void]$u.Send([Text.Encoding]::ASCII.GetBytes("probe"), 5, $ep)
$r = $u.Receive([ref]$ep)
[Text.Encoding]::ASCII.GetString($r)
```

- UDP echo 回包也收不到 → 与该端口/WG 配置无关，是网络路径/端口问题
- 回声正常但 WG 不通 → 回到 WG 配置、密钥、PSK、MTU、服务端防火墙

### 3) TCP 测试：闭端口应该返回 RST

正常 TCP 堆栈对于**未监听端口**会立刻返回 RST。如果连没开的端口都超时，说明 SYN 没有到达主机，或 SYN-ACK/RST 回不来。

### 4) 同时抓 SYN/SYN-ACK

服务器上：

```bash
sudo tcpdump -ni eth0 -n -l -c 10 'tcp port 443'
```

客户端探测：

```powershell
Test-NetConnection <SERVER_IP> -Port 443
```

如果抓到：

```
client:port > server:443  Flags [S]     ← 客户端 SYN 到达服务器
server:443 > client:port  Flags [S.]    ← 服务器发出 SYN-ACK
client:port > server:443  Flags [S]     ← 客户端重传 SYN（没收到 SYN-ACK）
```

则结论明确：**服务器接收正常、也发出了响应；问题在服务器 → 客户端的回程或客户端本身。**

### 5) 用境外/另一条线路对照

- 手机切蜂窝流量测试同一 URL/服务
- 用境外 HTTP 探测服务请求你的站点，确认服务器对公网可用
- 服务器内部 `curl` 自测只能确认本机服务；回环/hairpin 不一定支持，不能单独作为"公网可达"的证据

### 6) 换一个全新端口验证

如果怀疑端口被针对：

1. 云防火墙放行一个全新端口的规则
2. 服务器上起临时 HTTP 服务（如 `python3 -m http.server 8888`）
3. 从客户端访问该端口

结果判读：

| 新端口结果 | 说明 |
|---|---|
| 通 | 原端口可能被针对性拦截，换端口可能有效 |
| 也超时 | 不是端口问题；看 IP/线路/会话层 |
| 云防火墙原因不通 | 检查安全组来源 IP、协议、端口范围是否写对 |

> 注意：用"新端口也超时"直接断言"IP 被封"之前，一定先用蜂窝和境外节点确认服务器在公网是否可达。

---

## D. MTU 问题：网页能开但视频卡、刷新慢

### 症状

- 能打开页面、文字/小图片正常
- 视频一直转圈/卡顿，下载速度忽高忽低
- 测速工具显示带宽不低但延迟/丢包异常
- ping 正常

### 原因

隧道 MTU 过大时，大包在中间链路被分片或丢弃；小包（DNS、TCP 握手）正常，大流量（视频）卡顿。

### 处理

1. 客户端 WireGuard 配置：

```ini
MTU = 1280
```

2. 服务端 MSS 钳制（防止客户端忘记改 MTU 时 TCP 仍协商大包）：

```bash
iptables -t mangle -A FORWARD -o wg0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1240
iptables -t mangle -A FORWARD -i wg0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss 1240
```

用 `sudo iptables -t mangle -S FORWARD` 验证；脚本已写入 PostUp/PostDown。

> 注意：WireGuard 没有可靠的"全自动 MTU 探测"；留空通常按默认值（常见 1420）计算，看不到中间链路真实瓶颈，遇到 PPPoE/5G 低 MTU 时反而更容易踩坑。

---

## E. DNS 选择

客户端 DNS 推荐使用出口所在地附近的公共解析器，例如 `1.1.1.1, 8.8.8.8`，而不是出口在海外却用国内解析器：

- 避免 DNS 查询绕回国内
- 避免按解析器位置返回不合适的 CDN 节点
- 降低 DNS 被污染/伪造的风险

修改后客户端需重新导入配置或手动修改 DNS。IP 直连测试（如 `curl -4 https://1.1.1.1`）可以排除 DNS 因素。

---

## F. sing-box 1.14 导入报错

### 错误 1

```
decode config: dns.servers[0]: legacy DNS server formats are deprecated in sing-box 1.12.0
and removed in sing-box 1.14.0
```

原因：旧版把 DNS 写成字符串 `"https://1.1.1.1/dns-query"`。1.14 要使用新对象格式：

```json
"dns": {
  "servers": [
    { "type": "https", "tag": "remote", "server": "1.1.1.1", "detour": "proxy" },
    { "type": "local", "tag": "local" }
  ],
  "final": "remote"
}
```

### 错误 2

```
missing `route.default_domain_resolver` or `domain_resolver` in dial fields is deprecated...
```

在 `route` 中加：

```json
"default_domain_resolver": "local"
```

修改后可用同版本 `sing-box check -c config.json` 验证（Linux/Windows 二进制均可）。

### 错误 3

```
Failed to create profile decode config ...
```

检查 JSON 语法（逗号、引号）以及是否使用了旧版字段；用 `sing-box check` 是最快的定位方法。

---

## G. Hysteria2 / 证书 / pinSHA256

### 常见错误

| 错误 | 原因 | 处理 |
|---|---|---|
| `x509: certificate signed by unknown authority` | 自签证书 + 没配 `insecure: true` + pin | 按 `hysteria cert` 输出配置 `insecure: true` 和 `pinSHA256` |
| `no certificate matches the pinned hash` | pin 用了 base64 或填错 | 使用 `hysteria cert` 输出的 **hex** 指纹（64 位） |
| 客户端连接成功但无网 | 服务端没开转发/路由或伪装配置错误 | 看服务端日志、检查 `masquerade`、DNS、出口规则 |
| 新版本 sing-box 不支持 pin | sing-box hysteria2 outbound 没有 pinSHA256 字段 | 使用 `insecure: true`（注意风险），或换支持 pin 的客户端，或使用 CA 证书 |

### 服务端自签证书生成

```bash
sudo hysteria cert --host vpn.example.com \
  --cert /etc/hysteria/cert.pem --key /etc/hysteria/key.pem --overwrite
```

输出的 `pinSHA256` 是 hex，直接填进客户端。

---

## H. 带宽/丢包排查顺序

1. **服务器侧**：`uptime`、`free -m`、`ip -s link show eth0`（RX/TX errors/dropped）、`nstat -az`（UdpInErrors 等）
2. **服务器到公网**：`curl` 测下载速度（如 Cloudflare speed test）、到目标的延迟
3. **本机到服务器**：`ping` 看丢包/时延；用 `pathping`/`tracert` 看丢包从哪一跳开始（注意中间路由 ICMP 限速会造成假阳性）
4. **UDP/TCP 对照**：写 UDP echo 测包；TCP 连接成功率；不同端口
5. **不同目的地对照**：国内 vs 海外（排除是本地宽带问题还是国际出口问题）
6. **不同接入对照**：同一条宽带换 Wi-Fi/蜂窝/热点；同一设备换位置

### 如何区分"限速"和"随机丢包"

- **速率相关**：低速率正常、高速率丢包 → 可能限速/令牌桶
- **与速率无关**：1 包/秒和 20 包/秒丢包率差不多 → 更像链路/策略丢包，不是带宽限速
- **丢包形态**：连续丢一大段（如 40+ 包连续）比随机单点丢失更可疑，可能是整形/Policer 或队列溢出
- **延迟**：拥塞通常伴随 RTT 上升；稳定 RTT 但固定比例丢包可能是策略丢弃

> 单次测速的"丢包率"是统计值，先确认样本数、是否在同一时段、是否对比了不同目的地/接入方式。

---

## I. 真实案例复盘（一次完整排障）

### 现象

- 一段时间内，家里宽带访问服务器：网站打不开、SSH 超时、WireGuard 4500 不通、Hysteria2 8443 不通
- 手机切蜂窝流量可以打开网站
- 境外 HTTP 检测服务访问站点返回 `200 OK`

### 排查与证据

1. 服务器上 `systemctl is-active` 全部 active，8443/4500 在监听；`conntrack 56/5632`，iptables 无 DROP，dmesg 无异常
2. 客户端到服务器 `ping` 正常（ICMP 放行），但 TCP 22/80/443 全部超时
3. 服务器抓 `tcp port 443`：看到 `Flags [S]` 到达、`Flags [S.]` 从服务器发出，客户端随后重传 `[S]`；说明去程通、回程没到客户端
4. 新建防火墙规则放行 8888，在服务器起 `python3 -m http.server 8888`，客户端访问仍超时 → 排除单端口问题
5. 蜂窝、境外节点都正常 → 服务器公网可达，问题局限在这条家宽线路/会话
6. 重启光猫（PPPoE 重拨，换客户端会话/IP）后全部恢复

### 结论与教训

- **不要仅凭"换新端口也超时"就断言服务器 IP 被封**；一定要做蜂窝/境外/服务器自测三方对照
- 家宽运营商侧的会话级异常或线路策略也可能导致所有 TCP/UDP 回程不通而 ICMP 正常
- 排查时保留证据：`tcpdump`、服务端日志、`ss`、`conntrack`、对照测试结果
- 如果重启光猫后恢复，可在路由器/光猫日志里留时间点，必要时联系运营商

---

## I-2. 完整排障流程（建议按顺序）

### 第一步：确认服务本身

```bash
systemctl is-active wg-quick@wg0 hysteria-server caddy
sudo ss -lunp | grep -E '4500|51820|8443'
sudo wg show
sudo journalctl -u wg-quick@wg0 -n 30 --no-pager
sudo journalctl -u hysteria-server -n 30 --no-pager
```

### 第二步：确认云防火墙

检查云控制台入方向规则：

- 协议是否选对（WireGuard/Hysteria2 是 **UDP**）
- 端口是否与配置一致
- 来源是否包含你的公网 IP（0.0.0.0/0 或具体 IP/CIDR）
- 规则是否启用

### 第三步：确认服务器本机网络与转发

```bash
cat /proc/sys/net/ipv4/ip_forward
sudo iptables -S
sudo iptables -t nat -S
sudo iptables -t mangle -S
```

### 第四步：确认客户端配置

- `Endpoint` 的 IP/端口和服务器一致
- 客户端公钥在服务端 `[Peer]` 中存在
- PSK 两边一致
- 客户端日期时间正确（影响证书校验）
- 客户端没有启用会拦截 VPN 的电池优化/防火墙/其他 VPN App

### 第五步：抓包

```bash
sudo tcpdump -ni eth0 -n -l -vv udp port 51820
sudo tcpdump -ni eth0 -n -l -vv udp port 8443
```

看是否有客户端请求、服务器是否有响应。

### 第六步：替换测试

- 停掉服务，用纯 UDP echo/HTTP 服务测端口
- 换一个新端口并放行云防火墙
- 换蜂窝/热点测同一条服务器
- 换另一台服务器或境外 HTTP 探测工具做对照

### 第七步：记录并收尾

把测试结果记下来；如果发现是运营商/家宽问题，重启光猫/路由器并观察。排出临时测试服务、临时防火墙规则和测试文件。

## I-3. 常见误区

1. **“ping 通就说明网络没问题”**：错。ICMP 可能被放行，而 TCP/UDP 被拦或回程丢失。
2. **“换端口没用，所以是服务器挂了”**：错。需要先看抓包和蜂窝/境外对照。
3. **“服务器能回包，所以客户端应该能收到”**：错。回程可能被丢。
4. **“测速结果低就是服务器限速”**：不一定。测速节点位置、时段、本地接入、国际路由都会影响。
5. **“关掉 VPN 再测”不是严格对照**：关掉 VPN 后测速工具可能选到不同节点。尽量比较同一目标（如固定 IP 的 ping/tcp 测试），或者记录测速服务器位置。
6. **“pathping 中间跳丢包就是那里坏了”**：中间路由常对 ICMP 限速，可能是假阳性；要看后续跳和终点。
7. **“把 DNS 改了就解决卡顿”**：DNS 只影响解析结果和解析延迟；丢包/MTU 不会因此消失。
8. **“同时改 MTU、DNS、端口、协议”**：无法判断哪个改动生效；一次只改一个变量。
9. **“显示已连接就是通了”**：还要看出口 IP 或目标网站，部分客户端会在握手未完成时也显示已连接。
10. **“端口被 DPI 学习封锁”**：除非有协议指纹识别或厂商确认，否则应表述为“该线路/端口回程丢包或策略异常”，不要把推断当定论。

## I-4. 提交问题/求助时提供这些信息

- 客户端与服务器时间、所在地区/运营商
- 服务器 OS、内核版本、WireGuard/Hysteria2/sing-box 版本
- `wg show` 输出（隐藏私钥，私钥本来就隐藏）
- `ss -lunp` 相关端口
- 抓包输出（仅保留必要字段，注意隐藏公网 IP 如果不想公开）
- 从服务器到客户端方向的测试结果
- 控制台防火墙规则截图（隐藏账号信息）
- 最近修改过什么（尤其是 DNS、MTU、端口、防火墙、系统升级）

## J. 一页速查表

| 现象 | 优先检查 | 常见原因 | 处理 |
|---|---|---|---|
| 连不上/握手一直是 0 | `wg show`、`ss -lunp`、抓包 | 端口未放行、服务未监听、密钥/PSK 错 | 放行端口、核对 `Endpoint`/公钥、重导入 |
| 服务器有回包、客户端收不到 | `tcpdump`、蜂窝/境外对照、换新端口 | 回程被丢、线路/会话策略 | 换接入/重启光猫；必要时换服务器/中转 |
| 能上但视频卡、刷新慢 | 客户端 MTU、服务端 MSS、丢包/延迟 | MTU 过大、丢包、拥塞 | MTU 1280、MSS 1240、测速对比 |
| 延迟高、丢包高 | 多目的地 ping/pathping、不同接入 | 国际出口拥塞/线路 | 换线路、等时段、Hysteria2、中转 |
| sing-box 导入失败 | 版本、`sing-box check` | 1.14 DNS 格式变化、缺 resolver | 用新格式配置 |
| Hysteria2 TLS 错误 | 客户端 `tls.insecure`、`pinSHA256` | 自签证书、pin 格式错 | 使用 hex pin + insecure |
| 全部端口超时、ICMP 正常 | 蜂窝/境外测试、服务器自测、抓 SYN/SYN-ACK | 家宽线路/会话异常 | 重启光猫/路由，联系运营商 |
