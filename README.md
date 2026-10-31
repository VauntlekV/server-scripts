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
bash <(curl -fsSL https://sh.vauntlek.cc/server-harden.sh) --landing       # 落地机（sing-box SS-2022）
```

不要用 `curl ... | bash`：脚本是交互式的，管道会占用 stdin。

## 功能

- SSH：改端口、公钥（粘贴 / GitHub 导入）、关闭密码登录、加固参数，改动带定时自动回滚
- Fail2ban、UFW（含 Docker 端口绕过 UFW 修复）、自动安全更新、sysctl 加固、BBR
- Telegram 通知（零常驻进程）：SSH 登录（所用公钥备注、新来源 IP 高亮、常用 IP 静音、密码登录告警，
  pam_exec 立即转后台不拖慢登录）；异常告警（定时器每 5 分钟：服务停止、磁盘、内存、证书到期、
  按账单日统计的月流量，状态变化才推送并报告恢复）；开机通知（判断上次是否正常关机）；
  每日摘要（按显示时区定时静音推送：负载、内存、磁盘、流量、SSH 与封禁统计、更新、服务、证书）；
  主机备注名，推送时间可按多个时区显示
- IPv4 优先（/etc/gai.conf，保留 IPv6）；IPv6 状态查看（公网地址、出口连通性）与持久化禁用 / 启用
  （sysctl，保留 lo 的 ::1；通过 IPv6 登录时拒绝禁用）
- EasyTier 私有组网 / 中继：从 GitHub Release 安装（sha256 校验）、组网节点或纯中继、对等节点管理、
  systemd 托管、自动放行端口；始终开启 private_mode，只有网络名 + 密钥相同的节点能接入
- Nginx + 3x-ui：443 留给 Xray（面板里自建 VLESS + Reality），nginx 只听 127.0.0.1 作为 Reality
  回落目标，托管随机生成的伪装站；certbot webroot 签证书（不用 3x-ui 自带申请），未知 SNI 拒绝握手、
  未知 Host 返回 444；订阅挂在伪装站域名的随机路径下；面板只听 127.0.0.1、路径 `/`，经 `ssh -L` 访问
- 落地机：只跑一个 sing-box Shadowsocks 2022 入站（TCP + UDP）供中转机 3x-ui 出站连接，不装面板；
  可装指定版本回退，升级前先用新版校验配置、不兼容则保留旧版；
  本机防火墙只放行中转机 IP，出站默认仅 IPv4，屏蔽 BT / SMTP / 内网地址，不记访问日志，
  systemd DynamicUser 运行；部署后直接打印 3x-ui 出站 JSON 和路由设置步骤
- 用 Debian 官方网络安装器一键重装为 Debian 13（签名校验、仅下次启动生效、可撤销）

## 结构

- `public/server-harden.sh` — 脚本本体
- `public/_headers`、`public/_redirects` — 以纯文本返回 `.sh`，根路径跳转到脚本
- `wrangler.jsonc` — Worker 配置，绑定自定义域名 sh.vauntlek.cc
