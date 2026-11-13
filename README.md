# v · 服务器工具箱

新开一台 VPS，先跑这一行：

```bash
bash <(curl -fsSL https://sh.vauntlek.cc/v-core.sh)
```

SSH 加固、防火墙、Telegram 通知、代理节点、组网、Swap、重装系统，都在一个菜单里。
跑过一次之后，终端里敲 `v` 就能再打开，每次都是最新版。

> [!NOTE]
> 请用上面的 `bash <(curl …)`，别用 `curl … | bash`：脚本要读键盘输入，管道会把 stdin 占掉。
> Alpine 默认没有 bash 和 curl，先 `apk add bash curl`。

支持 Debian 12 / 13、Ubuntu 24.04 / 26.04、Alpine 3.18+（含 LXC 小鸡）。

---

## 它能做什么

| | |
|---|---|
| **SSH** | 改端口、导入公钥（粘贴或从 GitHub 拉）、关密码登录、收紧参数。改完 3 分钟内不回来确认就自动回滚，改坏了也锁不死自己 |
| **防护** | Fail2ban、UFW（顺手修好 Docker 绕过 UFW 的老问题）、每日定时安全更新、内核网络参数加固、BBR |
| **Telegram 通知** | SSH 登录、服务挂了、磁盘内存吃紧、证书快过期、月流量、开机，外加每日摘要。不常驻进程 |
| **代理节点** | sing-box 落地机 / 直连节点：SS-2022、VLESS-Reality、AnyTLS、Hysteria2 任选，NAT 小鸡和 128M 内存也能跑；还能一行命令把另一台机器变成中转 |
| **3x-ui** | 填个域名就搭好 Reality + 伪装站 + 订阅，面板只在本机监听 |
| **组网** | EasyTier 私有网络或纯中继 |
| **系统** | IPv4 优先 / 关 IPv6、按内存和硬盘算好大小的 Swap、一键重装成 Debian 13 |

## 常用命令

```sh
v                  # 打开菜单
v nat              # 直达落地机 / 直连节点
v nat --info       # 打印节点链接、客户端配置
v --relay          # 把本机设成中转（粘贴落地机的 ss:// 链接）
v --status         # 看一眼安全状态
v --help           # 全部直达参数
```

还没装 `v` 的机器，把 `v` 换成 `bash <(curl -fsSL https://sh.vauntlek.cc/v-core.sh)` 一样能用。

---

## 细节

想知道脚本具体做了什么，展开对应的部分。

<details>
<summary><b>SSH 与系统防护</b></summary>

- SSH 改动全部写在 `/etc/ssh/sshd_config.d/00-server-harden.conf`，排在云镜像自带配置前面，优先生效。
  每次改动前先打包备份，`sshd -t` 校验不过立即还原。
- 改端口、关密码这类高风险操作会挂一个定时回滚：在新终端确认能登录后回菜单确认，否则到点自动恢复，断线也照样恢复。
- 自动安全更新每天定时装（默认 17:00，时间和时区可改），需要重启时可以约一个时间自动重启。
- 内核参数加固：SYN Cookies、宽松的反向路径过滤、禁 ICMP 重定向和源路由等，不碰 `ip_forward`，不影响代理、WireGuard、Docker。

</details>

<details>
<summary><b>Telegram 通知</b></summary>

不跑常驻进程，全靠 PAM 钩子和定时器。

- **SSH 登录**：显示用的是哪把公钥（备注名）、来源 IP；新 IP 高亮，常用 IP 可以静音；密码登录单独告警。登录时立刻转后台，不拖慢登录。
- **异常告警**：每 5 分钟检查一次服务、磁盘、内存、证书到期、按账单日统计的月流量。只在状态变化时推送，恢复了也会说一声。
- **开机通知**：顺带判断上次是不是正常关机。
- **每日摘要**：负载、内存、磁盘、流量、SSH 与封禁统计、待更新、服务、证书，静音推送。
- 可以给主机起个备注名，推送里的时间可以同时按几个时区显示。

</details>

<details>
<summary><b>落地机 / 直连 / 中转节点（sing-box）</b></summary>

一个 sing-box 进程，四种入站随意组合，不装面板。

| 入站 | 用途 |
|---|---|
| SS-2022（TCP + UDP） | 给中转机连（可以只放行中转机 IP），不限来源时也能给客户端直连 |
| VLESS-Reality | 客户端直连，部署时会实测目标网站是否支持 TLS1.3 + H2 和连接耗时，不合格就列出候选站 |
| AnyTLS | 自签证书（通用）或 Reality（免证书，但 mihomo / Clash 不支持，只能用 sing-box 核心的客户端） |
| Hysteria2 | UDP，可开端口跳跃：nftables 把一段端口转到 Hy2，随服务启停加载 / 删除 |

**NAT 小鸡**：每个端口都可以写成 `内网端口:公网端口`；Hy2 走 UDP，能和 VLESS 用同一个端口号。

**输出**：分享链接、mihomo 配置、sing-box 客户端配置（自签证书直接内嵌，不用跳过验证）、base64 订阅，终端里还能扫二维码。
全部存在 `/etc/landing/links.txt`。

**中转**：落地机开了 SS-2022 后，在另一台机器上跑 `v --relay`，粘贴落地机给的 ss:// 链接，
那台机器就成了中转：客户端连它，流量从落地机出去。不想用 3x-ui 时这样最省事，随时能撤回直连。
用 3x-ui 做中转也行，部署完会打印出站 JSON 和路由设置步骤。

**小内存**：按内存自动调 Go 的堆上限和 GC，256M 以下只记致命日志，开 Hy2 时调大 UDP 缓冲。
四个入站全开空载约 58M 内存，128M 内存、1G 硬盘的 NAT 小鸡也能跑。

**其它**：出站默认只走 IPv4（避免 IPv6 地区不一致），屏蔽 BT、SMTP 和内网地址，不记访问日志，用专用系统用户运行。
升级前先拿新版本校验配置，不兼容就保留旧版；也可以装指定版本回退。

</details>

<details>
<summary><b>Nginx + 3x-ui</b></summary>

填域名、节点名、客户端名和流量额度（每月重置日），剩下的经面板 API 自动完成（临时 API token，用完即删）：

- 443 上建好 VLESS + Reality 入站和客户端；重复部署不会重复创建。
- nginx 只听本机，作为 Reality 的回落目标，挂一个随机生成的伪装站；证书用 certbot webroot 签。
  不认识的 SNI 直接拒绝握手，不认识的 Host 返回 444。
- 订阅挂在伪装站域名的随机路径下，同一个链接按 User-Agent 自动给出通用 / Clash / Mihomo 格式，节点名带剩余流量。
- 面板只听 127.0.0.1，用 `ssh -L` 访问。

</details>

<details>
<summary><b>EasyTier、IPv6、Swap、重装</b></summary>

- **EasyTier**：从 GitHub Release 安装并校验 sha256，组网节点或纯中继，自动放行端口。始终开 private_mode，网络名和密钥都对上才能接入。
- **IPv4 优先**：改 `/etc/gai.conf`，IPv6 照常可用。也可以持久化关掉 IPv6（保留 `::1`）；如果你正通过 IPv6 登录着，会拒绝关闭。
- **Swap**：推荐大小按内存算（小于 2G 给两倍，2–8G 与内存相同，更大的给一半），再受硬盘余量限制；
  已有的 swap 分区会算进去、不动它。只管理 `/swapfile`，btrfs 上自动关 CoW。
- **重装 Debian 13**：用 Debian 官方网络安装器，校验签名；只对下一次启动生效，装不起来重启就回到原系统，准备好之后也能撤销。
  只能从 Debian / Ubuntu 发起。

</details>

<details>
<summary><b>Alpine 上有什么不同</b></summary>

- 首次运行自动装 bash、coreutils、iproute2 等 GNU 工具。
- 服务用 OpenRC supervise-daemon 托管，定时任务用 busybox crond（按目标时区换算触发时间），日志读 `/var/log/messages`（没开 syslog 时自动开启）。
- SSH 回滚改用后台任务，断线照样回滚；登录通知走 `/etc/ssh/sshrc`（Alpine 的 sshd 不带 PAM）。
- 自动更新是每天定时 `apk upgrade`，内核更新后标记需要重启。
- sing-box 用 musl 静态版；3x-ui 跑不起来时自动装 gcompat。
- musl 不认 `gai.conf`，所以没有 IPv4 优先，但可以关 IPv6。

</details>

<details>
<summary><b>从旧版本升级</b></summary>

- 脚本原名 `server-harden.sh`，旧地址会 301 到 `v-core.sh`，旧的快捷命令照常能用，第一次运行新版时会自动升级。
- 原来的 `nat-node.sh` 已并入落地机菜单。在旧机器上运行时会提示一键迁移，密钥、端口、证书都不变，客户端不用动。

</details>

---

## 开发

```
public/            线上发布的文件（Cloudflare Worker 静态资源，push 到 main 自动部署到 sh.vauntlek.cc）
  v-core.sh        ← 构建产物，别直接改
  v.sh             快捷命令 v 的启动器（每次拉最新版，断网用缓存）
  index.html       首页
src/
  core/            公共库：输出、系统检测、服务、日志、事务回滚、防火墙、模板渲染
  modules/         每个菜单功能一个文件，落地机拆在 modules/landing/
  templates/       生成到服务器上的服务文件、脚本、配置
  menu.sh          菜单注册表
  main.sh
build.sh           把 src/ 拼成 public/v-core.sh
tests/             回归测试
```

脚本按功能拆在 `src/` 里写，发布时拼回一个文件：用户只下载一次，拿到的一定是同一版本，启动器也好缓存。

```bash
git config core.hooksPath .githooks   # 克隆后做一次：提交前自动检查构建结果
./build.sh                            # 改完 src/ 后重新生成 public/v-core.sh
./tests/run.sh                        # 跑测试（加 --fetch 会下载 sing-box 来校验节点配置）
```

测试不需要 root，也不会动本机。shellcheck 没装的话 `pip install shellcheck-py`。

**几条约定**

- **加菜单项或直达参数**：只改 `src/menu.sh` 里的 `menu_items`，菜单、参数和 `--help` 都从这里生成。
  已有的编号别动，提示语里会写「去菜单 16」，新功能往后排。
- **模板**：`src/templates/` 里的文件原样嵌进脚本，`$` 和 `\` 都不用转义，用 `@@名字@@` 占位，由 `tpl_render` 填值。
  改了服务文件模板，测试会显示和 `tests/golden/` 的差异；确认是你想要的，再用
  `tests/render-units.sh public/v-core.sh tests/golden` 更新。
- **新模块**：在 `src/modules/` 新建文件，常量写在文件开头，再把它加进 `build.sh` 的文件列表；函数名带上模块前缀（`ld_`、`xui_`…）。
- 写到服务器上的文件名、服务名、注释标记里的 `server-harden` 不要改，脚本靠它们认出自己部署过的东西。
