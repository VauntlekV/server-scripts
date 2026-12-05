# 改动清单与撤销

v 只在你选了某个功能时才改系统。下表列出每个功能写到服务器上的东西，以及怎么撤销。
vkit 沿用已有的文件名、服务名和配置标记，以兼容旧版部署。

## 每次运行都会有的

| 写入 | 说明 | 撤销 |
|---|---|---|
| `/root/.server-harden/` | 状态、SSH 配置备份、脚本缓存、时区选择（`timezone`） | 删掉目录即可（先撤销下面各功能） |
| 系统时区（`/etc/localtime`、`/etc/timezone`） | 只在首次运行、你选了别的时区时改 | `timedatectl set-timezone 时区` |
| `/usr/local/bin/v` | 快捷命令（启动器），进菜单时安装；`v` 已被别的程序占用时装成 `/usr/local/bin/vkit` | 菜单 26 移除 |
| `/usr/local/bin/sb` | 部署 sing-box 节点后安装，等于 `v nat` | 菜单 26 移除 |

`v --help` 不改任何东西；`v --status` 只读，不问时区、不迁移旧配置。

## SSH 与账户

| 功能 | 写入 | 撤销 |
|---|---|---|
| 1 / 4 / 5 / 6 SSH 端口、密码登录、加固 | `/etc/ssh/sshd_config.d/00-server-harden.conf`；把其它配置里的 `Port` 行注释掉（标 `# server-harden:`）；`sshd_config` 顶部确保有 `Include`；Ubuntu 的 socket 激活另写 `/etc/systemd/system/ssh.socket.d/addresses.conf`、`ssh.service.d/00-socket.conf` | 改之前自动打包备份到 `/root/.server-harden/backups/`，菜单 23 或 `v --rollback` 还原。高风险改动不确认就自动回滚 |
| 2 / 3 公钥 | 追加到 `/root/.ssh/authorized_keys` | 菜单 3 删除 |
| 7 root 密码 | `/etc/shadow` | 再改一次 |

## 防护

| 功能 | 写入 | 撤销 |
|---|---|---|
| 8 Fail2ban | 装 `fail2ban`；`/etc/fail2ban/jail.d/server-harden.local` | 删这个文件后 `systemctl restart fail2ban`，或卸载 fail2ban |
| 10 / 11 UFW | 装 `ufw`；默认拒绝入站，放行 SSH 和在用端口 | `ufw disable`；规则在菜单 11 删 |
| 12 Docker 与 UFW | `/etc/ufw/after.rules`、`after6.rules` 里一段 `BEGIN server-harden UFW-DOCKER` | 菜单 12 →「撤销修复」 |
| 13 自动安全更新 | Debian / Ubuntu：装 `unattended-upgrades`；`/etc/apt/apt.conf.d/20auto-upgrades`、`52server-harden`；`/etc/systemd/system/apt-daily.timer.d/server-harden.conf`、`apt-daily-upgrade.timer.d/server-harden.conf`；选了自动重启时另有 `server-harden-reboot.service/.timer`。Alpine：`/usr/local/sbin/server-harden-apk-upgrade`、root 的 crontab 条目、日志 `/var/log/server-harden-apk.log` | 删掉这些文件后 `systemctl daemon-reload`（Alpine 删 crontab 里带 `server-harden` 的行） |
| 14 内核参数加固 | `/etc/sysctl.d/90-server-harden.conf` | 删掉文件，重启后恢复默认 |
| 15 Telegram 通知 | `/usr/local/sbin/server-harden-notify`；`/root/.server-harden/notify.conf` 和 `notify/`；`server-harden-monitor.service/.timer`、`server-harden-daily.service/.timer`、`server-harden-boot.service`（Alpine 用 OpenRC 服务 + crontab）；登录通知在 `/etc/pam.d/sshd` 加一行（Alpine 写 `/etc/ssh/sshrc`）；AI 巡检 / 备份公钥是 `authorized_keys` 里的受限条目；开了 3x-ui 用户监控时打开 Xray 访问日志 | 菜单 15 →「全部停用」，以上全部删除、访问日志关闭 |

## 网络

| 功能 | 写入 | 撤销 |
|---|---|---|
| 16 BBR | `/etc/sysctl.d/91-server-harden-bbr.conf`；initcwnd 调优 `/usr/local/sbin/server-harden-initcwnd` + `server-harden-initcwnd.service`（Alpine：`/etc/local.d/server-harden-initcwnd.start`）。systemd-networkd 255+ 管理的 DHCPv4 默认路由另写 `/etc/systemd/network/<名称>.network.d/50-server-harden-initcwnd.conf`，由 networkd 下次启动时读取。原值备份在 `/root/.server-harden/bbr.orig`。BBRv3 另装 XanMod 内核和 `/etc/apt/sources.list.d/xanmod-server-harden.list`、`/etc/apt/keyrings/xanmod-server-harden.asc` | 菜单 16 →「恢复默认」「卸载 BBRv3 内核」 |
| 17 IPv4 / IPv6 | IPv4 优先：`/etc/gai.conf` 里一段 `BEGIN server-harden IPv4-first`；禁用 IPv6：`/etc/sysctl.d/92-server-harden-ipv6.conf` | 菜单 17 →「恢复默认优先级」「启用 IPv6」 |
| 18 EasyTier | `/usr/local/bin/easytier-core`、`easytier-cli`；`/etc/easytier/`；`easytier.service`（Alpine：`/etc/init.d/easytier`） | 菜单 18 →「卸载」 |
| 19 3x-ui | `/usr/local/x-ui/`、`/etc/x-ui/`、`x-ui.service`；伪装站 / 订阅用的 nginx 配置 `server-harden-xui.conf`、`99-server-harden-xui-stream.conf` 和 `/etc/nginx/server-harden.d/`，停用 nginx 默认站点；Let's Encrypt 证书；访问日志 `/var/log/x-ui/` | 菜单 19 →「卸载」，数据库、证书、伪装站、防火墙端口逐项确认 |
| 20 sing-box 节点 | `/usr/local/bin/sing-box-landing`；`/etc/landing/`（配置、证书、分流规则集）；`landing.service`（Alpine：`/etc/init.d/landing`）；`/etc/sysctl.d/89-server-harden-landing.conf`；分流规则每日更新 `landing-rules-update.service/.timer`；`/root/.server-harden/landing.conf`、`landing-routes.json` | 菜单 20 →「卸载」 |

## 系统

| 功能 | 写入 | 撤销 |
|---|---|---|
| 24 重装 Debian 13 | 重启前：`/boot/debian13-reinstall/`、`/etc/grub.d/45_debian13_reinstall`。**重启后清空系统盘** | 重启前菜单 25 或 `v --reinstall-cancel` |
| 27 Swap | `/swapfile`、`/etc/fstab` 一行（带 `server-harden` 注释）、`/etc/sysctl.d/92-server-harden-swap.conf` | 菜单 27 →「删除 swap」 |
| 28 日志大小上限 | `/etc/systemd/journald.conf.d/90-server-harden.conf` | 菜单 28 →「恢复系统默认」 |

没有「一键全部还原」：远程服务器上一次性撤销 SSH、防火墙等改动，很容易把自己关在外面。请按上表逐项撤销，SSH 放最后。
