# rainbow

基于 [gum](https://github.com/charmbracelet/gum) 的交互式个人代理一键部署脚本，支持 Xray 与 sing-box 常用协议。

## 快速开始

以 `root` 身份在 Linux 服务器执行：

```bash
bash <(curl -Ls https://raw.githubusercontent.com/linct96/rainbow/main/rainbow.sh)
```

安装后可直接运行快捷命令：

```bash
rb
```

## 支持协议

| 内核 | 协议 |
| --- | --- |
| **Xray** | VLESS REALITY (RAW / XHTTP)、VLESS XHTTP (TLS H2 / H3)、VLESS WS TLS (CDN)、VLESS WS (Tunnel) |
| **sing-box** | TUIC、AnyTLS、Hysteria2 |

## 特性

- **交互式操作**：基于 `gum` 的 TUI 菜单，首次运行提供快速引导
- **按需安装**：仅在需要时下载 `xray`、`sing-box`、`wgcf`、`lego`、`cloudflared`
- **证书自动化**：内置 Cloudflare DNS-01 ACME 泛域名证书申请与自动续期
- **灵活管理**：支持节点属性编辑、Cloudflare CDN / 优选与 VLESS ENC。节点的 WARP 开关和出站 IP 优先级可独立设置，直出和 WARP 均支持默认 / 优先 IPv4 / 优先 IPv6
- **隔离部署**：所有文件集中于 `/root/rainbow/`，支持主菜单一键彻底卸载

## 更换 ACME 证书域名

在「证书管理 → 申请 / 更新 ACME 证书」输入新根域名。如果新证书不覆盖已有 ACME 节点，Rainbow 会列出这些节点并让你选择：

- **更新节点证书**：迁移 TLS 域名，保留端口、UUID、密码、路径和出站设置。先按提示配置新域名的 DNS / CDN，切换后重新导入受影响节点的分享链接。
- **卸载不兼容的节点**：仅卸载新证书无法覆盖的节点，保留其他节点。

取消或申请失败不会改动现有节点。切换时内核会短暂重启。同域名更新不需要重新导入链接；自签证书、REALITY 和 Cloudflare Tunnel 不参与迁移。

## 更新固定隧道 Token

在 Cloudflare 控制台复制**原固定隧道**的新 Tunnel Token（不是 DNS API Token）。在 `rb` 中选择「编辑节点 → VLESS WS 固定隧道 → 修改 Cloudflare Tunnel Token」。确认后立即重连隧道，重新显示原分享链接；无需修改客户端配置。连接失败时会恢复旧 Token。临时隧道没有此选项。

## 测试

```bash
bash tests/run.sh
```
