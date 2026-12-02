# rainbow

## 使用方式

```bash
bash <(curl -Ls https://raw.githubusercontent.com/linct96/rainbow/main/rainbow.sh)
```

仅完成初始化安装并注册 `rb` 命令，不进入交互菜单：

```bash
bash <(curl -Ls https://raw.githubusercontent.com/linct96/rainbow/main/rainbow.sh) --install
```

首次执行后会安装为 `/usr/local/bin/rb`，后续直接运行：

```bash
rb
```

## 切换入站 IP 模式

主菜单第 `10` 项「切换入站 IP 模式」可分别设置 Xray 和 sing-box：

```bash
rb xray ip-mode                              # 查看模式和绑定地址
rb xray ip-mode ipv6                         # 仅 IPv6
rb sing-box ip-mode dual                     # 双栈
rb sing-box ip-mode ipv4 --bind 10.0.0.2      # 多网卡时指定 ip addr 显示的本机地址
```

只影响 Rainbow 管理的直连 VLESS（TCP、XHTTP、XHTTP + H3）、AnyTLS、TUIC、Hysteria2；Cloudflare CDN / Tunnel、自定义入站、凭据和出站不变。旧配置不会自动迁移。设置成功后，新建和重建节点沿用该内核的模式。

- `dual`：使用 `::`，须通过两族监听验证。
- `ipv4` / `ipv6`：按该族的出口路由选择网卡上的具体地址，也可用 `--bind` 指定。不能把 NAT 的公网 IPv4 当成绑定地址；IPv6 必须是本机网卡上的非临时公网地址，不使用 WARP。地址变化后，重新执行切换命令选取新地址。
- 有直连节点时先校验、备份并确认，重启选中的内核。按进程、TCP/UDP、端口和地址族验证监听，失败回滚。同一内核的模式切换与其他配置写入（如搭建、删除、改端口）互斥，需要 Linux 的 `flock`。CLI 可用 `--yes` 跳过确认。有暂存节点时请先应用或丢弃，再切换。重启会中断该内核的连接，临时 Tunnel 域名也可能变化。没有直连节点时只保存默认值。

## 查看节点与 IPv6 分享链接

`rb list` 和菜单「所有节点」在双栈或未设置模式时保留原链接，并按实际 IPv6 监听追加 `-IPv6` 链接；双栈时也会替换已不属于本机的旧 IPv6 字面地址。仅 IPv6 时只显示对应的 `[IPv6]:端口` 链接；仅 IPv4 时，原地址与本机绑定 IPv4 或探测到的公网 IPv4 一致才保留，否则使用探测到的公网 IPv4。列表不改写磁盘上的原链接；SNI、凭据、端口和出站不变。Cloudflare CDN / Tunnel 始终显示原链接。

监听验证不等于公网可达。客户端须有对应的 IP 网络，服务器防火墙和云安全组也要放行相应的 TCP 或 UDP 端口；脚本不改防火墙或 DNS。

## 重启服务

主菜单第 `8` 项「重启服务」提供：

- `1) 重启 Xray`
- `2) 重启 sing-box`
- `3) 重启 cloudflared（临时隧道）`
- `4) 重启 cloudflared（固定隧道）`
- `0) 返回`

Xray / sing-box 重启前会验证配置，cloudflared 会检查对应的 Tunnel 服务是否已安装。
所有重启均需确认，直接回车默认取消。重启会中断经过该服务的连接；若 SSH 也经过它代理，请先改为直连后重新建立 SSH。
临时隧道重启后域名可能变化，菜单会展示本机回调更新后的最新分享链接，请重新导入客户端。

交互式搭建或重建默认不立即重启。新配置、凭据、链接以及 Tunnel 的修改保存在对应内核的私有 `.pending-node/` 目录中；运行配置、当前链接和 cloudflared 不变。每个内核同时只能暂存一次修改。
从「重启服务」选择对应内核：输入 `y` 应用，输入 `DISCARD` 放弃暂存，回车保留。直接运行 `systemctl restart` 不会应用暂存。应用前重新检查端口，应用后核对进程的监听；失败则尝试恢复原配置与服务状态，暂存保留供重试。如提示回滚未完成，请保留提示中的恢复目录。
CLI 的 `rb xray add` 和 `rb sing-box add` 保持自动重启并应用配置，不新增交互询问。

## 切换节点 WARP 出口

主菜单第 `9` 项「切换节点 WARP 出口」按账号列出 Xray 和 sing-box 节点。同一入口的两条链接可以各自切换，端口、凭据和分享链接不变；名称中的 `-WARP` 不代表当前出站。菜单和 `rb list` 根据服务端配置中的路由显示状态，自定义路由无法判定时不允许切换。

确认后会校验配置并重启对应内核，失败则回滚。重启会中断该内核上的连接；若 Xray 正在使用临时 Tunnel，域名可能变化，请用 `rb list` 获取新链接。重建或移除时会识别旧版脚本生成的精确 WARP 规则；不会凭相似名称清理自定义规则。旧版无账号名的节点可先重建。

## 交互式重建 Xray 节点

TCP、XHTTP、XHTTP-H3、WebSocket CDN 和 Tunnel 节点统一使用完整交互：即使已有同类型节点，也重新询问出站模式及该协议的端口、地址、域名、路径等参数，不复用旧入口配置；可填写该类型原来的监听端口。
新配置以本次选择为准覆盖：只选直出或 WARP 时，会删除同类型另一种旧出站及对应分享链接；选两者则重建两条。UUID 和适用的 REALITY / VLESS ENC 密钥重新生成，其他类型节点不受影响。
WebSocket 类型重新选择是否启用 VLESS ENC；Tunnel 每次重新输入 Token，留空搭建临时隧道，非空搭建固定隧道。临时与固定隧道仍是两个独立类型。
选择暂不重启时，旧配置和旧链接继续有效，直到从「重启服务」应用暂存。
CLI 单出口替换按**当前实际路由**选择账号，而非按名称的 `-WARP` 后缀；保留另一账号的凭据和原链接。两个账号都使用同一出口或自定义规则使结果不明确时，拒绝单独替换。
可运行 `bash tests/xray-overwrite.sh` 验证各类型覆盖、端口复用、重启确认及失败回滚，测试仅操作临时目录和模拟服务。

## REALITY 伪装域名

交互式搭建或重建 TCP / XHTTP REALITY 入口时，按服务器地区推荐伪装域名：新加坡 `mirror.sg.gs`、美国 `www.stanford.edu`，其他地区或检测失败时 `www.kernel.org`。
推荐后仍需用户确认：直接回车采用推荐值，也可输入自定义域名；格式错误会要求重新输入。地区推荐不代表目标站点一定适合 REALITY 或从服务器可达。
CLI 仅替换某个出站并复用现有入口时，保留原伪装域名，不重复询问。
CLI 不新增交互：通过 `--sni` 指定域名，省略时仍按地区自动选择。

## Xray CLI

```bash
rb xray list
rb xray add xhttp                  # VLESS + REALITY + XHTTP
rb xray add xhttp-h3 --domain h3.example.com --port 443
rb xray add xhttp-h3 --domain h3.example.com --address 1.2.3.4 --warp both
```

`xhttp-h3` 为独立的 `VLESS + XHTTP + H3` 直连类型，不影响原有 REALITY 节点。
支持 `--port`、`--domain`、`--address`、`--path` 和 `--warp direct|both|warp`；
`--domain` 必填，端口和路径省略时随机生成，连接地址默认使用该域名。
与其他 Xray 类型一样，替换单个出站会复用已有入口；`--warp both` 才会重建入口及两条链接。

## sing-box CLI

```bash
rb sing-box list
rb sing-box add tuic
rb sing-box add anytls --port 443
rb sing-box add hysteria2 --address 1.2.3.4 --warp both
rb sing-box remove tuic
rb sing-box remove hysteria2 --yes
rb sing-box remove tuic anytls hysteria2 --yes
```

`--port` 省略时随机生成端口，`--address` 省略时自动检测公网 IPv4，
`--warp` 支持 `direct`、`both` 和 `warp`，默认为 `direct`。删除节点需要输入
`DELETE` 确认，自动化场景可使用 `--yes` 跳过确认。

脚本日志使用绿色 `[INFO]`、黄色 `[WARN]` 和红色 `[ERROR]` 标签。非交互输出不包含颜色，
可通过 `NO_COLOR=1` 强制关闭颜色。

## 证书 CLI

```bash
rb cert add --domain example.com --cfapitoken "Cloudflare_API_Token"
rb cert status
rb cert remove
rb cert remove --yes
```

`add` 会通过 Cloudflare DNS-01 同时申请 `example.com` 和 `*.example.com` 证书。
`--domain` 只接受根域名，`--cfapitoken` 不会输出到日志，但会出现在 Shell 历史和短暂的进程参数中。
`remove` 需要输入 `REMOVE` 确认，自动化场景可使用 `--yes` 跳过确认。移除 ACME
证书时，依赖该证书的节点和客户端信息也会一并删除。

首次执行会自动安装最新版 Xray、sing-box、wgcf 和 lego，注册 WARP 账户并生成自签 TLS 证书。

Linux 安装固定使用 `/root/rainbow`，不依赖运行 `sudo`、定时器或 Tunnel 回调时的 `HOME`。如发现旧服务指向其他目录，脚本拒绝另建或卸载安装；先备份旧数据，确认归属，迁移到标准目录并修正配置/服务中的绝对路径，再执行 `systemctl daemon-reload`。旧脚本若曾把未重启的节点直接写入运行配置，请在升级前确认磁盘与运行态一致。

通过 Rainbow 安装的程序和配置位于：

```text
/root/rainbow/sing-box/
/root/rainbow/xray/
/root/rainbow/cloudflared/
```

对应的 systemd 服务为 `rainbow-sing-box`、`rainbow-xray`，以及可选的 `rainbow-cloudflared-quick`、`rainbow-cloudflared-named`，不会覆盖其他方式安装的同名程序和服务。脚本核对磁盘和 systemd 已加载的启动配置；修改单元后请执行 `systemctl daemon-reload`。使用 drop-in 时，读取路径需要 `busctl --json=short` 和 `jq`。

## 卸载节点

主菜单中的 `卸载节点` 会列出当前 Rainbow 管理的节点。输入多个序号时可以使用空格或逗号分隔，例如：

```text
1 3 5
1,3,5
```

删除操作只匹配 `rainbow-*` 标签。同一协议的直出和 WARP 节点会一起删除；没有其他 WARP 节点时，对应的共享 WARP 出站也会移除。删除 Tunnel 节点时会同时清理对应的 cloudflared 服务和状态文件，不会删除共享程序、证书或 WARP 账户。

主菜单的“编辑节点”可修改 Rainbow 管理节点的监听端口，修改前会检查端口占用并验证新配置。固定 Tunnel 修改后，还需将 Cloudflare Published application 的回源端口改为相同值。

## TLS 证书

主菜单会分别显示自签证书和 ACME 证书状态。自签证书会在初始化时生成，`证书管理` 只负责 ACME 证书的申请、重新配置和移除。

两类证书可以同时存在。搭建 TUIC、AnyTLS、Hysteria2 时优先用有效的 ACME 证书，否则使用自签证书。
自签 TUIC / AnyTLS 保留节点和凭据，但不再生成跳过验证的链接。请通过可信渠道复制 `/root/rainbow/tls/self-signed/cert.pem`（**不要复制私钥**），在客户端信任该证书，SNI 使用 `rainbow.local`。请从 `rb list` 重新导入，或手动移除旧客户端的跳过验证选项。
新自签证书包含 `DNS:rainbow.local`。旧的仅 CN 证书不会被静默替换；不支持仅 CN 的客户端需安排换证并重新分发信任，同时更新引用该证书的 Hysteria2 指纹。自定义入站仍引用 ACME 文件时，移除证书会拒绝操作。若暂存节点引用当前证书，请先应用或丢弃暂存，再更新证书；应用暂存的 ACME 节点时会重新检查证书和 SNI。

移除 ACME 证书时，依赖该证书的节点和客户端信息也会一并删除。

申请 ACME 证书时，输入根域名和 Cloudflare API Token。脚本会申请一张同时包含以下域名的 Let's Encrypt 证书：

```text
example.com
*.example.com
```

Cloudflare API Token 需要限定到目标 Zone，并包含以下权限：

```text
Zone / Zone / Read
Zone / DNS / Edit
```

证书和私钥分别保存在：

```text
/root/rainbow/tls/self-signed/cert.pem
/root/rainbow/tls/self-signed/key.pem
/root/rainbow/tls/acme/cert.pem
/root/rainbow/tls/acme/key.pem
```

Token 保存在 `/root/rainbow/acme/cf-token`，文件权限为 `0600`。`rainbow-acme.timer` 每天检查续期，只有证书发生变化时才会重启引用该证书的 sing-box / Xray 服务。

TUIC、AnyTLS、Hysteria2 使用的 A、AAAA 或 CNAME 记录应在 Cloudflare 中设置为 `DNS only`。

## VLESS + XHTTP + H3

Xray 节点菜单第 `3` 项可创建直连 H3 节点，无需安装 Nginx/Caddy。

- 必须先通过证书管理配置有效的 ACME 证书，不回退到自签证书。TLS 域名必须被证书覆盖，菜单默认使用 `h3.<证书根域名>`。
- 域名的 A / AAAA 记录指向服务器；Cloudflare 请设置为 **DNS only（关闭小黄云）**。也可指定服务器 IP 作为连接地址，TLS SNI 仍使用证书域名。
- 服务端仅监听所选 **UDP** 端口，两端均使用 `alpn=h3`；请自行在服务器防火墙和云安全组放行该 UDP 端口。脚本不会自动修改防火墙。
- 客户端必须支持 XHTTP + H3（推荐新版 Xray 内核），分享链接包含 `security=tls`、`type=xhttp`、`alpn=h3` 和路径。UDP 被封锁时不会自动回退 H2。
- 支持直出 / WARP、节点查看、端口编辑和卸载；移除 ACME 证书会同时删除依赖该证书的 H3 节点及分享链接。

这是 **客户端到 Xray 全程 H3** 的直连方案，不是 CDN H3 接入后以 H2 回源。
[Xray 官方说明](https://github.com/XTLS/Xray-core/discussions/4113)支持直接监听 H3，但更推荐使用 Nginx/Caddy 反代以减少指纹特征；此版本不引入反代。

## VLESS + WebSocket + Cloudflare CDN

Xray 节点菜单支持创建 `VLESS + TLS + WebSocket + Cloudflare CDN` 节点。该类型强制使用有效的 ACME 证书，不会回退到自签证书；未配置证书时请先进入 `证书管理` 完成申请。

创建节点时输入域名前缀，直接回车默认使用 `cdn`。例如证书根域名为 `example.com`，默认生成的完整节点域名为：

```text
cdn.example.com
```

随后可以输入优选域名；留空时使用上述完整节点域名。优选域名只作为客户端连接地址，TLS SNI 和 WebSocket Host 始终使用完整节点域名。

可选端口仅限 Cloudflare 支持代理的 HTTPS 端口：

```text
443 2053 2083 2087 2096 8443
```

在 Cloudflare 中添加指向服务器公网 IP 的 A 记录，并开启小黄云：

```text
名称：cdn
代理状态：已代理
SSL/TLS 模式：Full (strict)
```

客户端连接端口与 Xray 回源监听端口保持一致。移除 ACME 证书时，对应的 WebSocket 节点也会一并移除。

查看续期日志：

```bash
journalctl -u rainbow-acme.service
```

创建 VLESS + WebSocket 节点时可选启用 VLESS ENC。默认关闭以保持客户端兼容性；启用后使用 Xray 生成的 ML-KEM-768 加密对，仅支持新版 Xray 内核客户端。

## VLESS + WebSocket + Cloudflare Tunnel

Xray 节点菜单使用一个入口创建 Cloudflare Tunnel 节点。Tunnel Token 留空时创建临时隧道；输入 Token 时创建固定隧道。两种节点名称均为 `{节点前缀}-TUNNEL`，WARP 节点追加 `-WARP`。

脚本会安装独立的 `cloudflared`，并创建仅监听 `127.0.0.1` 的 VLESS + WebSocket 入站。客户端固定连接 `443` 端口，可以另外输入优选域名作为连接地址。

Token 留空时注册 `rainbow-cloudflared-quick` 服务。TLS SNI 和 WebSocket Host 使用随机生成的 `*.trycloudflare.com` 域名。

Quick Tunnel 仅适合测试：没有 SLA，最多支持 200 个并发请求，服务重启后域名会变化。脚本会自动刷新服务器上的客户端文件，但已经导入客户端的旧分享链接需要重新导入。

查看隧道日志：

```bash
journalctl -u rainbow-cloudflared-quick.service
```

输入 Token 时注册 `rainbow-cloudflared-named` 服务，并复用证书管理中保存的根域名。例如根域名为 `example.com`，输入子域名前缀 `tunnel` 后使用：

```text
tunnel.example.com
```

脚本会显示需要在 Cloudflare Tunnel 的 `Published application` 中配置的内容：

```text
Hostname：tunnel.example.com
Service：http://127.0.0.1:<脚本生成的端口>
```

Token 保存在 `/root/rainbow/cloudflared/named-token`，权限为 `0600`。客户端固定连接 `443` 端口；优选域名只作为连接地址，TLS SNI 和 WebSocket Host 始终使用固定隧道域名。

查看固定隧道日志：

```bash
journalctl -u rainbow-cloudflared-named.service
```


## 一键安装

### 一键申请域名
```bash
rb cert add --domain example.com --cfapitoken "Cloudflare_API_Token" \
&& rb cert status
```

### 一键安装 sing-box 节点
```bash
rb sing-box add tuic --port 10190 \
&& rb sing-box add anytls --port 10191 \
&& rb sing-box add hysteria2 --port 10192 \
&& rb sing-box list
```

## 本地检查

```bash
bash tests/run.sh
```

从仓库根目录运行。入口先对生产脚本和测试执行 `bash -n`、ShellCheck，再逐个运行 `tests/` 下的回归测试；任一步失败即返回非零。
