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
- **灵活管理**：支持节点属性编辑、Cloudflare CDN 服务入口、VLESS ENC 与 WARP 出站
- **隔离部署**：所有文件集中于 `/root/rainbow/`，支持主菜单一键彻底卸载

### XHTTP H2 分享链接

新建 XHTTP H2 与 WS 一样默认走 Cloudflare CDN。业务子域名默认使用节点前缀加 `-xhttp`（如 `jp-xhttp`），服务域名留空时使用业务域名及默认服务端口 443。部署完成或查看节点时，同一个 H2 入站可导出三个入口：源站 IP 直连 H2（需探测到公网 IP 且 TCP 端口可直连）、CDN H2、CDN H3。两条 CDN 链接使用同一服务域名及服务端口，SNI、Host 和路径相同，Cloudflare 只需一条匹配该业务域名的回源端口规则。已有节点不会自动更名。「编辑节点」中的服务域名仅修改客户端连接地址（支持域名或 IP），不会修改创建时确定的 H2 SNI 和 Host。CDN H3 需要客户端、Cloudflare 和入口端口支持 QUIC，Cloudflare 仍通过 H2 回源，无需额外开放源站 UDP。已有直连节点保持原样，只显示直连链接。

内部节点标识为 `h2` 和 `h3`。从使用 `xhttp-h2` / `xhttp-h3` 的旧版升级时，请先用旧版删除这两类节点，再用新版重建；脚本不会迁移旧记录。

## 测试

```bash
bash tests/run.sh
```
