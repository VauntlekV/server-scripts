# v · 服务器工具箱

一行命令把新服务器安顿好：安全加固、Telegram 通知、节点部署、私有组网、一键重装。
经 Cloudflare Worker 发布到 <https://sh.vauntlek.cc>，push 到 main 自动部署。

## 使用

```bash
bash <(curl -fsSL https://sh.vauntlek.cc/v-core.sh)                 # 交互菜单（首次运行后输入 v 即可）
bash <(curl -fsSL https://sh.vauntlek.cc/v-core.sh) --status        # 安全状态
bash <(curl -fsSL https://sh.vauntlek.cc/v-core.sh) --reinstall     # 重装为 Debian 13
bash <(curl -fsSL https://sh.vauntlek.cc/v-core.sh) --ipv6          # IPv4 优先 / IPv6 管理
bash <(curl -fsSL https://sh.vauntlek.cc/v-core.sh) --easytier      # EasyTier 组网 / 中继
bash <(curl -fsSL https://sh.vauntlek.cc/v-core.sh) --xui           # Nginx + 3x-ui
bash <(curl -fsSL https://sh.vauntlek.cc/v-core.sh) --landing       # 落地机 / 直连节点（SS-2022 / VLESS-Reality / AnyTLS / Hysteria2）
bash <(curl -fsSL https://sh.vauntlek.cc/v-core.sh) --landing-info  # 打印节点链接 / 中转机配置
bash <(curl -fsSL https://sh.vauntlek.cc/v-core.sh) --relay         # 本机作中转（粘贴上游落地机 ss:// 链接）
bash <(curl -fsSL https://sh.vauntlek.cc/v-core.sh) --swap          # Swap 虚拟内存（自动定大小）
```

不要用 `curl ... | bash`：脚本是交互式的，管道会占用 stdin。

脚本原名 `server-harden.sh`，旧地址 301 跳转到 `v-core.sh`（见 `public/_redirects`），旧版快捷命令照常可用，
首次运行新版时自动升级启动器并清理旧缓存。写到服务器上的文件名、systemd 单元、注释标记仍沿用 `server-harden`
（脚本靠它识别自己部署的东西），不要改。

快捷命令 `v`（首次运行后自动安装启动器 `v.sh`，POSIX sh，每次拉取最新版，断网用缓存）：

```sh
v                 # 打开菜单
v --status        # 直达参数照常可用
v nat             # 落地机 / 直连节点，v nat --info 打印节点链接
```

Alpine（默认没有 bash / curl）：

```sh
apk add bash curl && bash <(curl -fsSL https://sh.vauntlek.cc/v-core.sh)
```

原 `nat-node.sh` 已删除，功能并入「落地机 / 直连节点」；在旧机器上运行上面的命令后，
检测到旧 nat-node 部署时菜单里可一键迁移，密钥、端口、证书不变，客户端无需改动。

## 功能

- SSH：改端口、公钥（粘贴 / GitHub 导入）、关闭密码登录、加固参数，改动带定时自动回滚
- Fail2ban、UFW（含 Docker 端口绕过 UFW 修复）、自动安全更新（每天定时安装，默认 17:00；需要重启时可定时自动重启；时间和时区可设）、sysctl 加固、BBR
- Telegram 通知（零常驻进程）：SSH 登录（所用公钥备注、新来源 IP 高亮、常用 IP 静音、密码登录告警，
  pam_exec 立即转后台不拖慢登录）；异常告警（定时器每 5 分钟：服务停止、磁盘、内存、证书到期、
  按账单日统计的月流量，状态变化才推送并报告恢复）；开机通知（判断上次是否正常关机）；
  每日摘要（按显示时区定时静音推送：负载、内存、磁盘、流量、SSH 与封禁统计、更新、服务、证书）；
  主机备注名，推送时间可按多个时区显示
- IPv4 优先（/etc/gai.conf，保留 IPv6）；IPv6 状态查看（公网地址、出口连通性）与持久化禁用 / 启用
  （sysctl，保留 lo 的 ::1；通过 IPv6 登录时拒绝禁用）
- EasyTier 私有组网 / 中继：从 GitHub Release 安装（sha256 校验）、组网节点或纯中继、对等节点管理、
  systemd 托管、自动放行端口；始终开启 private_mode，只有网络名 + 密钥相同的节点能接入
- Nginx + 3x-ui：只需填域名、节点名、客户端名和流量（上限 GB + 每月重置日），经面板 API（临时 API token，用完即删）
  自动建好 443 VLESS + Reality 入站与客户端，订阅节点名模板 `{{INBOUND}}|🫠{{TRAFFIC_LEFT}}`，
  开启 Clash / Mihomo 订阅（独立随机路径 + 反向代理 URI，通用链接按 User-Agent 自动识别），部署完直接打印订阅链接；
  已有 443 入站时重新部署不重复创建；nginx 只听 127.0.0.1 作为 Reality 回落目标，托管随机生成的伪装站；certbot webroot 签证书（不用 3x-ui 自带申请），未知 SNI 拒绝握手、
  未知 Host 返回 444；订阅挂在伪装站域名的随机路径下；面板只听 127.0.0.1、路径 `/`，经 `ssh -L` 访问
- 落地机 / 直连节点：一个 sing-box 进程，入站任选，不装面板——
  SS-2022（TCP + UDP）供中转机 3x-ui 出站连接（可只放行中转机 IP，部署后打印 3x-ui 出站 JSON 和路由设置步骤），
  不限来源时也输出 ss:// 链接给客户端直连；VLESS-Reality、AnyTLS、Hysteria2 供客户端直连；
  每个协议填「内网端口:公网端口」适配 NAT 端口映射，Hy2 走 UDP 可与 VLESS 共用端口号，
  AnyTLS 可选自签证书或 Reality（与 VLESS 共用目标网站与密钥；免证书免跳过验证，但 mihomo 不支持，只给 sing-box 核心客户端），
  Hy2 用自签证书（内嵌配置）并给出指纹，可开端口跳跃（nftables 把一段 UDP 端口重定向到 Hy2 端口，随服务启停加载 / 删除，
  客户端链接带 mport、mihomo 带 ports）；Reality 目标网站部署时实测 TLS1.3 + H2 与连接耗时，不合格时列出候选站耗时；
  输出分享链接、mihomo 配置、sing-box 客户端出站（自签证书内嵌，无需 insecure）、base64 订阅，存到 /etc/landing/links.txt，
  终端可显示二维码（qrencode）；
  本机作中转（`--relay` 或菜单 4）：粘贴落地机 `v nat --info` 给出的 ss:// 链接，客户端入站的流量经 SS-2022 转给落地机，
  不用 3x-ui 也能搭「中转机 → 落地机」，可随时取消恢复直连；
  可装指定版本回退，升级前先用新版校验配置、不兼容则保留旧版；Alpine 用 musl 静态版；
  出站默认仅 IPv4，屏蔽 BT / SMTP / 内网地址，不记访问日志；专用系统用户运行；
  按内存调优：≤1G 用 GOMEMLIMIT 限制 Go 堆（≤256M 48MiB、≤512M 64MiB、≤1G 128MiB），≤512M 再加 GOGC=50，
  ≤256M 日志只记致命错误，开 Hy2 且内存 ≥256M 时调大 UDP 缓冲；128M 内存 + 1G 硬盘的 NAT 小鸡也能跑
  （安装时只解出单个二进制，临时文件放 /var/tmp）；可从旧 nat-node.sh 一键迁移
- Swap：按内存定推荐总量（<2G 为 2 倍、最多 2G，2-8G 与内存相同，>8G 为一半、4-8G），
  再受硬盘限制（不超过根分区可用空间 25%，至少留 2G）；已有的分区 / 云厂商 swap 计入总量、不改动；
  本脚本只管理 /swapfile（fstab 带标记，btrfs 自动关 CoW），可调整大小或删除，swappiness 设为 10（小内存 20）
- 用 Debian 官方网络安装器一键重装为 Debian 13（签名校验、仅下次启动生效、可撤销；仅 Debian / Ubuntu 上可发起）
- Alpine 3.18+（OpenRC，含 LXC 小鸡）：首次运行自动 apk 安装 bash / coreutils / iproute2 等 GNU 工具；
  服务用 OpenRC supervise-daemon 托管，systemd 定时器改为 busybox crond（按目标时区换算触发时间），
  日志读 syslog（/var/log/messages，没开 syslog 时自动开启）；SSH 回滚改用后台任务，断线照样回滚；
  Fail2ban 读 /var/log/messages；自动更新为每天定时 apk upgrade（内核更新后标记需重启，可定时自动重启）；
  sshd 不带 PAM，登录通知改用 /etc/ssh/sshrc + ExposeAuthInfo；sysctl / swap 自动加入开机运行级别；
  certbot 续期用 cron；3x-ui 二进制跑不起来时自动装 gcompat；musl 不支持 gai.conf，IPv4 优先不可用

## 结构

- `public/index.html` — 首页（根路径直接返回）：一屏展示安装命令（Debian / Ubuntu、Alpine 切换 + 复制）、菜单示意和六项功能；
  直达参数、`curl | bash` 提醒、nat-node 迁移说明放在「高级参数」弹窗里。无构建步骤，纯 HTML/CSS/JS；
  字体从 Google Fonts 非阻塞加载，加载不到时回落系统字体
- `public/favicon.svg` — 网站图标
- `public/v-core.sh` — 脚本本体（原 server-harden.sh）。**构建产物，不要直接改**：源码在 `src/`，改完运行 `./build.sh`
  重新生成，两者一起提交（线上照常发布这一个文件，下载一次即完整、版本一致，启动器可整份缓存）
- `src/` — 脚本源码：`core/`（输出、系统检测、服务、日志、事务回滚、防火墙、模板渲染等公共库）、`modules/`（每个菜单功能一个文件，
  落地机拆在 `modules/landing/`）、`templates/`（生成到服务器上的服务文件 / 脚本 / 配置）、`menu.sh`（菜单注册表）、`main.sh`；
  拼接顺序见 `build.sh`
- `build.sh` — 把 `src/` 拼成 `public/v-core.sh`（`--check` 只校验是否一致）
- `tests/` — 回归测试 `./tests/run.sh`（见下）；`tests/golden/` 是各服务文件的期望输出
- `.githooks/pre-commit` — 提交前校验构建结果已更新并暂存；克隆后执行一次 `git config core.hooksPath .githooks` 启用
- `.shellcheckrc` — shellcheck 基线（确认过的误报，附原因）
- `public/v.sh` — 快捷命令 `v` 启动器（每次运行拉取最新版，断网用 /root/.server-harden 下的缓存）
- `public/_headers` — 以纯文本返回 `.sh`
- `public/_redirects` — 旧地址 `/server-harden.sh` 跳转到 `/v-core.sh`
- `wrangler.jsonc` — Worker 配置，绑定自定义域名 sh.vauntlek.cc

## 开发

```bash
git config core.hooksPath .githooks   # 克隆后一次
# 改 src/ 下的文件 →
./build.sh                            # 生成 public/v-core.sh
./tests/run.sh                        # 测试；--fetch 自动下载 sing-box 校验落地机配置
git add -A && git commit              # 钩子会拦下忘了构建 / 没暂存构建结果的提交
```

- **加菜单项 / 直达参数**：只改 `src/menu.sh` 的 `menu_items` 注册表（编号|直达参数|入口函数|菜单标题|参数说明），
  主菜单、参数分发、`--help` 都由它生成；已有编号是对外约定（提示语里会写「菜单 16」），新增往后排
- **模板**：`src/templates/` 里的文件在构建时经 `#@embed` 原样嵌进 `tpl_<名>()` 函数，内容不做 shell 展开（`$`、`\` 都不用转义）；
  `tpl_render 名 KEY=值...` 替换 `@@KEY@@`，整行只有一个占位符且值为空时删掉该行，漏填的占位符报错。
  改了服务文件模板后先跑测试看 golden 差异，确认是预期的再用 `tests/render-units.sh public/v-core.sh tests/golden` 更新
- **新模块**：在 `src/modules/` 建文件（模块常量放文件开头），再加进 `build.sh` 的 `FILES` 列表；函数用模块前缀（`ld_`、`xui_`……）
- 测试不需要 root、不动本机：被测函数里的路径改写到临时目录；shellcheck 可用 `pip install shellcheck-py` 安装
