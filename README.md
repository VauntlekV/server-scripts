# server-scripts

服务器脚本，经 Cloudflare Worker 发布到 <https://sh.vauntlek.cc>，push 到 main 自动部署。

## 使用

```bash
bash <(curl -fsSL https://sh.vauntlek.cc/server-harden.sh)                 # 交互菜单（首次运行后输入 v 即可）
bash <(curl -fsSL https://sh.vauntlek.cc/server-harden.sh) --status        # 安全状态
bash <(curl -fsSL https://sh.vauntlek.cc/server-harden.sh) --reinstall     # 重装为 Debian 13
bash <(curl -fsSL https://sh.vauntlek.cc/server-harden.sh) --ipv6          # IPv4 优先 / IPv6 管理
bash <(curl -fsSL https://sh.vauntlek.cc/server-harden.sh) --easytier      # EasyTier 组网 / 中继
bash <(curl -fsSL https://sh.vauntlek.cc/server-harden.sh) --xui           # Nginx + 3x-ui
bash <(curl -fsSL https://sh.vauntlek.cc/server-harden.sh) --landing       # 落地机 / 直连节点（SS-2022 / VLESS-Reality / AnyTLS / Hysteria2）
bash <(curl -fsSL https://sh.vauntlek.cc/server-harden.sh) --swap          # Swap 虚拟内存（自动定大小）
```

不要用 `curl ... | bash`：脚本是交互式的，管道会占用 stdin。

快捷命令 `v`（两个脚本首次运行后都会自动安装同一个启动器 `v.sh`，POSIX sh）：

```sh
v                 # 选择：1) 服务器加固  2) NAT 机节点（回车按系统默认：Alpine → NAT 节点）
v --status        # 参数以 - 开头时直达服务器加固，等同 v h --status
v nat --info      # 直达 NAT 节点
```

低配 NAT 机（Alpine，无 bash / curl）：

```sh
wget -qO nat-node.sh https://sh.vauntlek.cc/nat-node.sh && sh nat-node.sh   # 之后输入 v
v nat --info                                                                # 再次打印节点
```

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
  SS-2022（TCP + UDP）供中转机 3x-ui 出站连接，本机防火墙只放行中转机 IP，部署后打印 3x-ui 出站 JSON 和路由设置步骤；
  VLESS-Reality、AnyTLS、Hysteria2 供客户端直连，每个协议填「内网端口:公网端口」适配 NAT 端口映射，
  Hy2 走 UDP 可与 VLESS 共用端口号，AnyTLS / Hy2 用自签证书（内嵌配置）并给出指纹，打印分享链接与 mihomo 配置并存到 /etc/landing/links.txt；
  可装指定版本回退，升级前先用新版校验配置、不兼容则保留旧版；
  出站默认仅 IPv4，屏蔽 BT / SMTP / 内网地址，不记访问日志，systemd DynamicUser 运行；
  内存 ≤1G 时用 GOMEMLIMIT 限制 Go 堆（0.25G 小鸡可用，四个入站全开空载约 58M）
- NAT 节点（`nat-node.sh`，Alpine 3.2x LXC / OpenRC，128M 内存 + 1G 硬盘可用）：一个 sing-box 进程同时跑
  VLESS-Reality、AnyTLS、Hysteria2、SS-2022（可任选），每个协议填「内网端口:公网端口」适配 NAT 端口映射，
  Hy2 走 UDP 可与 VLESS 共用端口号，SS-2022（2022-blake3-aes-128-gcm）同一端口走 TCP + UDP；sing-box musl 静态版（sha256 校验），supervise-daemon 托管、
  无特权用户运行、GOMEMLIMIT 限堆（实测堆约 13M），日志只记致命错误；AnyTLS / Hy2 用自签证书并给出指纹；
  部署后打印分享链接与 mihomo 配置并存到 /etc/nat-node/links.txt；支持重配、升级、重置密钥、卸载
- Swap：按内存定推荐总量（<2G 为 2 倍、最多 2G，2-8G 与内存相同，>8G 为一半、4-8G），
  再受硬盘限制（不超过根分区可用空间 25%，至少留 2G）；已有的分区 / 云厂商 swap 计入总量、不改动；
  本脚本只管理 /swapfile（fstab 带标记，btrfs 自动关 CoW），可调整大小或删除，swappiness 设为 10（小内存 20）
- 用 Debian 官方网络安装器一键重装为 Debian 13（签名校验、仅下次启动生效、可撤销）

## 结构

- `public/index.html` — 首页（使用说明，根路径直接返回）
- `public/server-harden.sh` — 脚本本体
- `public/nat-node.sh` — NAT 机节点脚本（POSIX sh，Alpine）
- `public/v.sh` — 快捷命令 `v` 启动器（两个脚本共用，每次运行拉取最新版，断网用 /root/.server-harden 下的缓存）
- `public/_headers` — 以纯文本返回 `.sh`
- `wrangler.jsonc` — Worker 配置，绑定自定义域名 sh.vauntlek.cc
