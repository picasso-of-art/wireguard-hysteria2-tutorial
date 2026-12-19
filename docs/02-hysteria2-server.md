# 02 · Hysteria2 部署与客户端配置（v2.14 / sing-box 1.14）

Hysteria2 基于 QUIC，适合高丢包、高延迟线路。它的 Brutal 拥塞控制按设定速率发送，不会像普通 TCP 那样遇到丢包就立刻降速，因此在高丢包环境下可能比 WireGuard 更稳。代价是更消耗带宽和流量。

本文覆盖：服务端安装、证书与 pinSHA256、客户端、sing-box 1.14、手机/桌面客户端、调优、升级和卸载。

## 0. 准备

- 一台有公网 IPv4 的 Debian 12（或其他 Linux）服务器
- 一个空闲 UDP 端口（示例 8443；不要和 Caddy 的 UDP 443 冲突）
- 云防火墙可放行 UDP 8443
- 一个用于 TLS SNI 的域名占位值（本教程用 `vpn.example.com`，不要求该域名实际解析到服务器；但证书 SAN 和客户端 `sni` 必须一致）

检查端口：

```bash
sudo ss -lun | grep 8443 || echo "8443 空闲"
```

## 1. 安装 Hysteria2

### 1.1 下载官方二进制

以最新 release 为例：

```bash
set -e
TAG=$(curl -sL https://api.github.com/repos/apernet/hysteria/releases/latest \
  | grep -m1 '"tag_name"' | sed -E 's/.*"tag_name": *"([^"]+)".*/\1/')
echo "版本: $TAG"
curl -fL -o /tmp/hysteria \
  "https://github.com/apernet/hysteria/releases/download/${TAG}/hysteria-linux-amd64"
sudo install -m 755 /tmp/hysteria /usr/local/bin/hysteria
hysteria version
```

**更推荐固定版本**，避免自动升级带来行为变化。例如：

```bash
HY_VERSION="app/v2.14.0"
curl -fL -o /tmp/hysteria \
  "https://github.com/apernet/hysteria/releases/download/${HY_VERSION}/hysteria-linux-amd64"
```

下载后可在 release 页面核对官方提供的校验值（如果有）。

### 1.2 GitHub 下载慢

可以通过可信代理/镜像下载，但务必核对 SHA256 或签名；不要使用来源不明的二进制。

## 2. 生成密码和自签证书

```bash
sudo mkdir -p /etc/hysteria
umask 077

AUTH_PASS="$(openssl rand -base64 24 | tr -d '/+=' | cut -c1-24)"
OBFS_PASS="$(openssl rand -base64 24 | tr -d '/+=' | cut -c1-24)"
```

生成自签证书（推荐用 Hysteria 自带命令）：

```bash
sudo hysteria cert \
  --host vpn.example.com \
  --cert /etc/hysteria/cert.pem \
  --key /etc/hysteria/key.pem \
  --overwrite
```

输出示例：

```
Generated self-signed certificate:
  Certificate: /etc/hysteria/cert.pem
  Private key: /etc/hysteria/key.pem
  pinSHA256: <64位十六进制指纹>

Sample TLS config:
tls:
  insecure: true
  pinSHA256: <64位十六进制指纹>
```

关键点：

- `pinSHA256` 是 **hex 字符串（64 个字符）**，不是 base64-sha256。客户端填错报错：`no certificate matches the pinned hash`
- 客户端需要同时配置 `insecure: true` 和 `pinSHA256`：`insecure` 跳过 CA 链验证，`pinSHA256` 固定证书指纹防中间人
- 只开 `insecure: true` 不配 pin 会降低安全性
- `--host` 可填域名或 IP；客户端的 `tls.sni`（或 `server_name`）要和证书匹配
- 自签证书默认有效期 1 年；到期前重新生成并更新客户端 pin
- 也可以使用受信任 CA 签发的证书（Let's Encrypt 等），此时客户端不需要 `insecure` 和 pin

## 3. 服务端配置

创建 `/etc/hysteria/config.yaml`：

```yaml
listen: :8443

tls:
  cert: /etc/hysteria/cert.pem
  key: /etc/hysteria/key.pem

auth:
  type: password
  password: "<AUTH_PASS>"

obfs:
  type: salamander
  salamander:
    password: "<OBFS_PASS>"

bandwidth:
  up: 100 mbps
  down: 500 mbps

masquerade:
  type: proxy
  proxy:
    url: https://example.com/
    rewriteHost: true

quic:
  initStreamReceiveWindow: 8388608
  maxStreamReceiveWindow: 8388608
  initConnReceiveWindow: 20971520
  maxConnReceiveWindow: 20971520
```

### 配置说明

| 字段 | 作用 | 建议 |
|---|---|---|
| `listen` | 监听地址和 UDP 端口 | 示例 `:8443`；确认端口空闲 |
| `tls.cert/key` | 服务端证书和私钥 | 自签或 CA 证书 |
| `auth` | 客户端认证 | 使用强随机密码 |
| `obfs` | Salamander 混淆 | 客户端必须相同；不配置混淆也能工作 |
| `bandwidth` | 服务端上行/下行带宽设置 | 按 VPS 实际带宽设置，不要虚高 |
| `masquerade` | 伪装成普通 HTTP/3 服务 | 可选；不要指向不可信站点 |
| `quic` | QUIC 流/连接窗口 | 默认通常够用；大流量可调大，注意内存 |

`masquerade` 只是让端口看起来像普通 HTTP/3，不能代替认证；不要把 `auth` 设弱。

## 4. systemd 托管

创建 `/etc/systemd/system/hysteria-server.service`：

```ini
[Unit]
Description=Hysteria2 Server
After=network.target

[Service]
Type=simple
ExecStart=/usr/local/bin/hysteria server -c /etc/hysteria/config.yaml
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
```

启动：

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now hysteria-server
systemctl status hysteria-server --no-pager
sudo ss -lunp | grep 8443
sudo journalctl -u hysteria-server -n 30 --no-pager
```

日志出现：

```
server mode
server up and running {"listen": ":8443"}
```

说明服务端启动正常。

防火墙放行 **UDP 8443**（入方向）。

## 5. 服务端自测（可选）

可以在服务器上用同一份客户端配置指向 `127.0.0.1:8443` 做回环自测，确认 TLS、认证、混淆都正确：

```yaml
# /tmp/hy-client.yaml（仅测试用，测完删除）
server: 127.0.0.1:8443
auth: "<AUTH_PASS>"
tls:
  sni: vpn.example.com
  insecure: true
  pinSHA256: "<HEX_PIN_64>"
obfs:
  type: salamander
  salamander:
    password: "<OBFS_PASS>"
bandwidth:
  up: 50 mbps
  down: 100 mbps
socks5:
  listen: 127.0.0.1:11080
```

运行：

```bash
sudo systemd-run --unit=hy-selftest --collect /usr/local/bin/hysteria client -c /tmp/hy-client.yaml
sleep 4
curl -s --socks5-hostname 127.0.0.1:11080 https://ifconfig.me/ip
sudo systemctl stop hy-selftest
sudo rm -f /tmp/hy-client.yaml
```

出口 IP 应为服务器公网 IP。自测通过不代表外部链路可达；外部访问仍需检查云防火墙。

## 6. 客户端配置

### 6.1 官方 Hysteria 客户端 YAML

`client.yaml`：

```yaml
server: 203.0.113.10:8443

auth: "<AUTH_PASS>"

tls:
  sni: vpn.example.com
  insecure: true
  pinSHA256: "<HEX_PIN_64>"

obfs:
  type: salamander
  salamander:
    password: "<OBFS_PASS>"

bandwidth:
  up: 15 mbps
  down: 40 mbps

socks5:
  listen: 127.0.0.1:1080

http:
  listen: 127.0.0.1:8080
```

运行：

```bash
hysteria client -c client.yaml
```

然后用代理测试：

```bash
curl --socks5-hostname 127.0.0.1:1080 https://ifconfig.me/ip
```

`bandwidth` 是 Brutal 的发送速率目标；建议从实测带宽的 60–70% 起步，例如 15/40 Mbps，观察是否稳定后再调整。设置过高会造成拥塞和更严重的丢包。

### 6.2 Hysteria2 URI / 二维码

```text
hysteria2://<AUTH_PASS>@203.0.113.10:8443/?sni=vpn.example.com&obfs=salamander&obfs-password=<OBFS_PASS>&insecure=1&pinSHA256=<HEX_PIN_64>#Node-Name
```

生成二维码：

```bash
qrencode -t ansiutf8 -o - <<< "$URI"
qrencode -t png -o node.png <<< "$URI"
```

注意：密码含特殊字符时 URL 编码；不同客户端对 URI 参数支持可能有差异。

### 6.3 sing-box 1.14 客户端

```json
{
  "log": { "level": "info", "timestamp": true },
  "dns": {
    "servers": [
      { "type": "https", "tag": "remote", "server": "1.1.1.1", "detour": "proxy" },
      { "type": "local", "tag": "local" }
    ],
    "final": "remote"
  },
  "inbounds": [
    {
      "type": "tun",
      "tag": "tun-in",
      "address": ["172.19.0.1/30"],
      "auto_route": true,
      "strict_route": true,
      "stack": "gvisor"
    }
  ],
  "outbounds": [
    {
      "type": "hysteria2",
      "tag": "proxy",
      "server": "203.0.113.10",
      "server_port": 8443,
      "up_mbps": 15,
      "down_mbps": 40,
      "password": "<AUTH_PASS>",
      "obfs": { "type": "salamander", "password": "<OBFS_PASS>" },
      "tls": {
        "enabled": true,
        "server_name": "vpn.example.com",
        "insecure": true
      }
    },
    { "type": "direct", "tag": "direct" }
  ],
  "route": {
    "default_domain_resolver": "local",
    "rules": [
      { "ip_is_private": true, "outbound": "direct" }
    ],
    "final": "proxy",
    "auto_detect_interface": true
  }
}
```

注意事项：

- sing-box 1.14 的 DNS 必须用新对象格式，否则导入报错（旧格式在 1.12 弃用、1.14 移除）
- 必须设置 `route.default_domain_resolver`
- 当前 sing-box 的 hysteria2 outbound **不支持 `pinSHA256`**，所以示例里只能 `insecure: true`。若在意中间人风险，请使用支持 pin 的客户端或配置受信任 CA 证书
- 导入前可用同版本检查：

```bash
sing-box check -c config.json
```

### 6.4 手机和桌面客户端

| 平台 | 推荐客户端 | 说明 |
|---|---|---|
| iOS | Shadowrocket（付费）、sing-box（免费） | 中国区 App Store 可能不可用，需要外区 Apple ID |
| Android | Hysteria 官方客户端、v2rayNG、NekoBox、sing-box | 可导入 URI/二维码或配置 |
| Windows | Hysteria 官方 CLI、Karing、v2rayN、NekoRay、Clash Verge Rev | 官方 GUI 支持情况以发布页为准 |
| macOS | Hysteria 官方客户端、sing-box、Shadowrocket 等 | 注意架构（arm64/x86_64） |

使用官方 CLI 时，`bandwidth` 要按实际线路设置；第三方 GUI 可能不暴露所有参数。

## 7. 证书续期和更换

自签证书到期前：

```bash
sudo hysteria cert --host vpn.example.com \
  --cert /etc/hysteria/cert.pem --key /etc/hysteria/key.pem --overwrite
sudo systemctl restart hysteria-server
```

重新生成会得到新的 `pinSHA256`，所有客户端配置都要更新并重导。使用 CA 证书则按签发工具续期，并重启服务。

> 证书更新后，如果客户端仍用旧 pin，会报 `no certificate matches the pinned hash`。

## 8. 升级和卸载

### 升级

先备份配置（不需要备份私钥到公开位置）：

```bash
sudo cp /etc/hysteria/config.yaml /root/hysteria-config-$(date +%F).yaml
```

下载新版本替换 `/usr/local/bin/hysteria`，然后：

```bash
sudo systemctl restart hysteria-server
hysteria version
```

### 卸载

```bash
sudo systemctl disable --now hysteria-server
sudo rm -f /etc/systemd/system/hysteria-server.service
sudo rm -rf /etc/hysteria
sudo rm -f /usr/local/bin/hysteria
sudo systemctl daemon-reload
```

云防火墙里的 UDP 8443 规则一并删除。

## 9. 排障速查

| 现象/错误 | 原因 | 处理 |
|---|---|---|
| 客户端 `x509: certificate signed by unknown authority` | 自签证书但没配 `insecure: true` + pin | 使用 `hysteria cert` 输出的 TLS 配置 |
| `no certificate matches the pinned hash` | pin 用了 base64 或填错 | 用 hex（64 位）pin |
| 服务端没监听 | 配置错误/端口被占 | `journalctl -u hysteria-server`、`ss -lunp` |
| 云防火墙不通 | 安全组没放行 UDP | 检查协议、端口、来源 |
| 连接成功但网页打不开 | 客户端代理/路由、DNS、伪装配置 | 检查 SOCKS/TUN、DNS、服务端日志 |
| 新版本 sing-box 导入失败 | DNS 格式或缺少 resolver | 见排障文档 §F |
| 带宽设置很高但更卡 | Brutal 速率超过实际带宽，造成拥塞 | 调低 `bandwidth`，从 60–70% 实测带宽开始 |
| 日志大量 `TCP error` | 目标网站重置、连接被关闭、链路问题 | 结合客户端日志和网络测试判断，不一定是服务端故障 |

分层排查（包括抓包、换端口、家宽/蜂窝对照）见 [`03-troubleshooting.md`](03-troubleshooting.md)。
