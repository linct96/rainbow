# rainbow

基于 [gum](https://github.com/charmbracelet/gum) 的极简个人代理一键部署脚本，支持 Xray 与 sing-box 常用协议，按需安装组件、纯交互式操作。

## 快速开始

以 `root` 身份在 Linux 服务器执行：

```bash
bash <(curl -Ls https://raw.githubusercontent.com/linct96/rainbow/main/rainbow.sh)
```

首次运行会自动补齐基础依赖（`curl`/`jq`/`openssl`/`tar`/`unzip`）、下载 `gum`，并将脚本注册为 `/usr/local/bin/rb`。之后直接运行即可：

```bash
rb
```

> **jq 版本要求：** 需要 jq 1.5 或更新版本，且须启用正则支持（Oniguruma）。脚本只检查 `jq` 是否存在，不检查版本或自动升级；可用 `jq --version` 查看当前版本。

## 支持的协议

### Xray
- **VLESS + REALITY + RAW**
- **VLESS + REALITY + XHTTP**
- **VLESS + XHTTP + TLS H2**（支持直连或 Cloudflare CDN + 回源规则 + 优选，需先配置 ACME 证书并放行 TCP 端口）
- **VLESS + XHTTP + H3**（直连 QUIC，需先配置 ACME 证书并放行 UDP 端口）
- **VLESS + TLS + WebSocket + Cloudflare CDN**（需先配置 ACME 证书，可选启用 VLESS ENC）
- **VLESS + WebSocket + Cloudflare Tunnel**（支持 Quick 临时隧道与 Named 固定隧道，可选启用 VLESS ENC）

> 有有效 ACME 证书时，WS CDN 默认 SNI 为 `<节点前缀>-ws.<证书根域名>`，新建 XHTTP H2/H3 分别为 `<节点前缀>-h2.<证书根域名>` 和 `<节点前缀>-h3.<证书根域名>`，固定隧道预填 `<节点前缀>-tunnel.<证书根域名>`。节点前缀与分享链接一致，未自定义时使用服务器短主机名；XHTTP H2 默认直连 IP，也支持在搭建或编辑时切换为 Cloudflare CDN（开启小黄云、Origin Rule 回源与优选域名/IP）。

### sing-box
- **TUIC**
- **AnyTLS**
- **Hysteria2**

> 已配置 ACME 证书时，sing-box 节点自动使用正式证书；否则自动生成自签证书并附带客户端直连参数。

## 主要功能

- **首次运行线性引导**：当尚未搭建任何节点时，自动提示进入 4 步快速引导（设置节点前缀 -> 配置 ACME 证书 -> 多选协议 -> 自动默认参数一键部署并汇总输出全部链接），无需研究菜单顺序。
- **统一搭建入口**：主菜单合并为单一「搭建节点」多选清单，不区分 Xray / sing-box 内核，自动标注已搭建协议并在覆盖前确认。
- **公网地址面板**：每次启动查询并显示公网 IPv4 / IPv6，搭建直连节点复用本次结果。默认用 IPv4，未探测到时可手填（若有 IPv6 则作为建议值）。探测结果是出口地址，不代表入站端口可达。
- **按需安装**：仅在搭建对应协议或开启 WARP / ACME / Tunnel 时才下载安装 `xray`、`sing-box`、`wgcf`、`lego`、`cloudflared`。
- **单数据源驱动**：节点状态保存在 `/root/rainbow/nodes.json`，增删节点或切换 WARP 时自动重新渲染配置、校验并重启服务。WS CDN、开启 Cloudflare CDN 的 XHTTP H2 以及两种 Tunnel 的分享链接优先使用优选域名/IP，留空时使用当前 SNI；搭建与编辑保存后自动生成对应的 Cloudflare DNS / Origin Rule / 优选操作清单。
- **属性面板微调节点**：支持按字段查看并微调已有节点的端口、连接地址、伪装/服务域名、优选域名、路径、VLESS ENC、WARP 出站与重置凭据，点击「保存并应用」一次性生效。
- **ACME 自动续期**：通过 `lego` + Cloudflare DNS-01 申请根域名与泛域名证书（`example.com` + `*.example.com`），并注册 `rainbow-acme.timer` 每日检查续期。
- **独立目录与服务**：全部文件位于 `/root/rainbow/`，systemd 服务名为 `rainbow-xray`、`rainbow-sing-box`、`rainbow-cloudflared-quick`、`rainbow-cloudflared-named`、`rainbow-acme.timer`，支持主菜单一键彻底卸载。

> `nodes.json` 不会自动迁移。已有 `tcp` 节点时，请在运行新版前备份文件，把顶层键 `tcp` 和该条记录的 `"type": "tcp"` 都改为 `raw`，其他字段保持不变。不要直接导入其他旧格式文件。

## 本地测试

```bash
bash tests/run.sh
```

检查 Bash 语法（有 `shellcheck` 时也做静态检查），再离线验证首次引导、批量搭建、查看链接、编辑保存和卸载节点。内核与外部服务用模拟替代。
