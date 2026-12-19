# 发布说明（给仓库托管方 / AI 助手）

本文件夹是已整理好、可直接作为开源仓库根目录的内容。

## 建议仓库信息

- 仓库名：`wireguard-hysteria2-tutorial`
- 简介：WireGuard + Hysteria2 在 Debian 12 上的部署、客户端配置和分层排障手册（WireGuard/Hysteria2 setup and troubleshooting on Debian 12）
- 标签：`wireguard`, `hysteria2`, `sing-box`, `debian`, `vpn`, `networking`, `troubleshooting`
- 默认分支：`main`

## 上传步骤

1. 新建空仓库（不要勾选自动生成 README，避免冲突）。
2. 把**本文件夹内的所有内容**上传到仓库根目录：
   - `README.md`
   - `PUBLISHING.md`
   - `docs/`
   - `examples/`
   - `scripts/`
   - `.gitignore`
3. 建议添加 `LICENSE` 文件；如果用户没有指定，可先不加或让仓库所有者选择（MIT / Apache-2.0 均可）。
4. 提交信息示例：`docs: add WireGuard and Hysteria2 deployment guide`
5. 确认仓库里没有真实密钥、服务器 IP、域名、二维码或客户端配置。

## 目录结构

```text
README.md
PUBLISHING.md
.gitignore
docs/
  ├── 01-wireguard-server.md
  ├── 02-hysteria2-server.md
  └── 03-troubleshooting.md
examples/
  ├── wg0.conf.example
  ├── wireguard-client.conf.example
  ├── hysteria-server.yaml.example
  ├── hysteria-server.service.example
  ├── hysteria-client.yaml.example
  ├── singbox-client.json.example
  └── hysteria2-uri.example.txt
scripts/
  ├── install-wireguard.sh
  └── wg-handshake-test.js
```

## 发布前检查

- 所有 IP 均为 `203.0.113.10` 占位；所有域名均为 `vpn.example.com` / `example.com` 占位
- 密码/密钥/证书指纹均为 `<...>` 占位符
- 无真实客户端配置、二维码、私钥、证书或截图
- `scripts/install-wireguard.sh` 已通过 Bash 语法检查
- `examples/singbox-client.json.example` 是合法 JSON

## 说明

- 文档内容为通用教学用途，实际部署时请替换占位符为真实值。
- 自签证书 + `insecure: true` 仅适合个人测试；生产环境建议使用受信任 CA 证书或正确配置证书指纹固定。
- 用户需遵守当地法律法规及云服务商条款。
