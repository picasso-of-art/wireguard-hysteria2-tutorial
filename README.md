# WireGuard + Hysteria2 部署与排障手册

面向 **Debian 12 云服务器（VPS / ECS / 轻量应用服务器）** 的完整实践教程：

- 在已有 Web 服务（Caddy 占用 TCP 80/443）的机器上，**不冲突地**部署 WireGuard
- 补充部署 **Hysteria2**，用于丢包较高、需要 Brutal 拥塞控制的线路
- 客户端覆盖 Windows / iOS / Android / macOS，以及 sing-box 1.14 的配置格式
- 一套**分层排障方法**：区分“服务器问题 / 端口问题 / MTU 问题 / 国际链路问题 / 家宽会话问题”

> 本文所有 IP、域名、密钥、密码、证书指纹均为占位符。
> 请只在自己的服务器上部署，并遵守当地法律法规及云厂商服务条款。

## 适合谁

- 你有一台公网 VPS，想给手机/电脑搭建个人网络连接
- 服务器上已经跑了网站或其他服务，想避免端口冲突
- 遇到“连不上 / 能连但没网 / 网页能开但视频卡”，想按证据排查而不是乱改
- 想同时保留 WireGuard 和 Hysteria2 两套方案，按场景切换

**不适合**：想匿名攻击、绕过平台安全机制、或其他违反法律与服务条款的用途。

## 环境要求

| 项目 | 要求 |
|---|---|
| 系统 | Debian 12（Ubuntu 22.04/24.04 也可，软件包名基本一致） |
| 权限 | root 或可 `sudo` 的用户 |
| 网络 | 有公网 IPv4；云安全组/防火墙可自行修改 |
| 内核 | 推荐 5.6+（原生 WireGuard 模块）；Debian 12 默认 6.1 已验证 |
| 端口 | 至少一个空闲 UDP 端口（WireGuard 默认 51820，Hysteria2 示例 8443） |
| 工具 | `bash`、`curl`、`ss`、`ip`、`systemctl`、`apt` |

### 部署前 60 秒检查清单

```bash
cat /etc/os-release
uname -r
sudo ss -lntup          # 看现有 TCP/UDP 监听
ip -br addr
ip route
```

确认：

1. 目标 UDP 端口没有被其他程序占用
2. 虚拟网段（默认 `10.88.88.0/24`）不与 VPC/内网/其他 VPN 重叠
3. 云防火墙准备放行对应 UDP 端口
4. 你有服务器 SSH 或云控制台远程连接方式，避免改网络配置后把自己锁在门外

## 目录

| 文件 | 内容 |
|---|---|
| [`docs/01-wireguard-server.md`](docs/01-wireguard-server.md) | WireGuard 服务端部署、端口规划、客户端、MTU/MSS、改端口、备份恢复、回滚、常见报错 |
| [`docs/02-hysteria2-server.md`](docs/02-hysteria2-server.md) | Hysteria2 服务端、自签证书 + pinSHA256、sing-box 1.14 客户端、手机客户端、证书续期、调优 |
| [`docs/03-troubleshooting.md`](docs/03-troubleshooting.md) | 分层排障手册、每个测试的证据边界、真实案例复盘 |
| [`scripts/install-wireguard.sh`](scripts/install-wireguard.sh) | WireGuard 一键部署脚本（已脱敏） |
| [`scripts/wg-handshake-test.js`](scripts/wg-handshake-test.js) | Node.js 最小 WireGuard 握手测试工具 |
| [`examples/`](examples/) | 配置模板（所有 IP、密钥、域名均为占位符） |

### 建议阅读顺序

1. 先读完本 README 的“快速开始”和“安全提醒”
2. 按 [`docs/01-wireguard-server.md`](docs/01-wireguard-server.md) 部署 WireGuard 并验证
3. 需要第二套方案时再看 [`docs/02-hysteria2-server.md`](docs/02-hysteria2-server.md)
4. 出问题时看 [`docs/03-troubleshooting.md`](docs/03-troubleshooting.md)，**按顺序做测试，不要一次改多个变量**

## 架构总览

```
客户端 ──UDP──> 云服务器 (Debian 12)
                  ├─ Caddy        TCP 80 / 443 (+ UDP 443，HTTP/3)
                  ├─ Web 后端     TCP 127.0.0.1:18080（示例）
                  ├─ WireGuard    UDP 51820（示例，可自定义）
                  └─ Hysteria2    UDP 8443（可选）
```

两条隧道互不冲突，可以同时存在，按场景使用：

- **WireGuard**：内核态转发、配置简单、省电，线路质量好时首选
- **Hysteria2**：基于 QUIC，丢包较高时可使用 Brutal 拥塞控制，但会消耗更多流量

## 快速开始

### 第 1 步：部署 WireGuard

```bash
# 上传脚本后，在服务器上执行
chmod +x install-wireguard.sh
sudo bash install-wireguard.sh --port 51820 --clients 3
```

脚本会：

- 检查端口、虚拟网段冲突
- 安装 `wireguard-tools`、`iptables`、`qrencode`（Debian/Ubuntu 用 apt）
- 加载 `wireguard` 内核模块并写入 `/etc/modules-load.d/wireguard.conf`
- 开启 IPv4 转发，写入 `/etc/sysctl.d/99-wireguard.conf`
- 配置 NAT（MASQUERADE）和 FORWARD 规则
- 为隧道内 TCP 流量加 MSS 钳制（`--set-mss 1240`）
- 生成服务端/客户端密钥（含 PSK 预共享密钥）
- 写入 `/etc/wireguard/wg0.conf` 与 `/etc/wireguard/clients/clientN.conf`
- 启用 `wg-quick@wg0` 并启动

### 第 2 步：放行云防火墙

进入云厂商控制台 → 服务器 → 防火墙/安全组 → **入方向** → 添加规则：

- 协议：**UDP**
- 端口：`51820`（或你指定的 `--port`）
- 来源：`0.0.0.0/0`（如果知道客户端固定出口 IP，可以进一步收紧）
- 备注：WireGuard

轻量应用服务器通常叫“防火墙”；ECS 通常叫“安全组”。界面位置不同，但填写内容一样。

### 第 3 步：导入客户端

服务器生成：

```
/etc/wireguard/clients/client1.conf
/etc/wireguard/clients/client1.png
/etc/wireguard/clients/client1.txt
```

取回本地（示例）：

```powershell
scp user@203.0.113.10:/tmp/clients.tgz .
```

或直接在服务器上查看：

```bash
sudo cat /etc/wireguard/clients/client1.conf
sudo qrencode -t ansiutf8 < /etc/wireguard/clients/client1.conf
```

客户端：

- **Windows**：安装 WireGuard 官方客户端 →「导入隧道」→ 选择 `.conf` → 点击“激活”
- **iOS**：WireGuard App → 点「+」→「从文件导入」或「扫描二维码」
- **Android**：WireGuard App → 右下角「+」→「扫描二维码」或「从文件导入」
- **macOS**：WireGuard App Store 版本或命令行 `wg-quick`

### 第 4 步：验证

在服务器上：

```bash
sudo wg show
```

看到 peer 下出现 `latest handshake` 且 `transfer` 有增长，说明握手成功。

在客户端上：

```bash
curl ifconfig.me
# 期望显示服务器公网 IP
```

### （可选）第 5 步：部署 Hysteria2

见 [`docs/02-hysteria2-server.md`](docs/02-hysteria2-server.md)。

## 两种协议怎么选

| 场景 | 建议 |
|---|---|
| 线路质量好、追求省电稳定 | WireGuard |
| 高丢包、高延迟、视频卡 | 可试 Hysteria2（Brutal 按速率发送） |
| 只想访问服务器内网 | WireGuard `--split` 或 Hysteria2 加路由规则 |
| 不想装额外客户端 | WireGuard（各平台都有官方 App） |
| 需要伪装/混淆 | Hysteria2 + salamander，或 AmneziaWG |

## 端口规划示例

假设服务器已有：

| 服务 | 协议/端口 |
|---|---|
| Caddy（网站） | TCP 80、TCP/UDP 443 |
| 后端 API | TCP 127.0.0.1:18080 |
| SSH | TCP 22 |
| 系统 DNS | UDP/TCP 53（本地） |

你可以选择：

- WireGuard：UDP **51820**
- Hysteria2：UDP **8443**
- 不要在 Caddy 已占用的 **UDP 443** 上直接起 Hysteria2（除非你明确关闭 HTTP/3 或改用其他端口）
- 改端口前先 `sudo ss -lun` 确认空闲

## 安全与合规提醒

1. **客户端配置等于私钥**：`clients/*.conf`、二维码、Hysteria2 的密码/混淆密码/证书指纹都不要提交到 Git 仓库或公开分享。
2. 发布仓库前检查 `.gitignore`，至少忽略：
   ```
   .env
   *.conf
   *.key
   *.pem
   clients/
   ```
3. 为每台设备生成独立客户端配置，泄漏后只删除对应 peer。
4. 云防火墙只放行需要端口；管理端口（SSH）建议限制来源 IP。
5. 本文所有示例都需要替换为你的真实值；不要直接复制占位符上线。
6. 自签证书 + `insecure: true` 只适合个人测试；生产环境建议使用受信任 CA 证书，或确保客户端支持并正确配置证书指纹固定。
7. 请勿将本文用于违反法律或服务条款的用途。

## 已验证环境

- Debian GNU/Linux 12 (bookworm)，x86_64
- 内核 6.1，原生 `wireguard` 内核模块
- WireGuard tools v1.0.20210914
- Hysteria2 v2.14.x
- sing-box 1.14.x（配置格式在新版本有变更，见排障文档）
- 云环境：阿里云轻量应用服务器 / ECS 均使用过相同思路

## 常见问题索引

- 连不上 / 握手一直为空 → 见排障文档 §A、§B、§C
- 能上但网页打不开某些站点 → DNS、MTU、分流转发，见 §D、§E
- 视频卡、刷新慢 → MTU/MSS 与丢包，见 WireGuard 文档 §5、排障文档 §D
- sing-box 导入报错 → 见排障文档 §F
- Hysteria2 报证书错误 → 见排障文档 §G
- 所有端口都不通但 ping 正常 → 见排障文档 §I（真实案例）

## 许可证

建议在发布仓库时添加 `LICENSE`（例如 MIT 或 Apache-2.0）。本文档内容可按你选择的许可证发布。
