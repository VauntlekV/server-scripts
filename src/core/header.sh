#!/usr/bin/env bash
# v-core.sh — v 服务器工具箱本体（快捷命令 v 每次运行它的最新版）：root 安全加固 + Debian 13 一键重装 + IPv4 优先 / IPv6 管理 + EasyTier 组网 + Nginx/3x-ui + 落地机
# 适用：Debian 12 / 13，Ubuntu 24.04 / 26.04（其它 Debian 系会提示后继续），Alpine 3.18+（OpenRC）
#   Alpine：首次运行自动 apk 安装 bash / coreutils / iproute2 等 GNU 工具；systemd 定时器改用 crond，
#   日志改读 syslog（/var/log/messages），服务用 OpenRC supervise-daemon 托管；重装 Debian 13 不支持
#
# 用法（无需上传文件，直接从网上运行；不要用 curl | bash，交互输入会失效）：
#   bash <(curl -fsSL <脚本地址>)                      交互菜单（首次运行后输入 v 即可再次打开；v nat 直达落地机 / 直连节点）
#   Alpine 没有 bash / curl 时：apk add bash curl 后同上，或已装快捷命令时直接 v h
#   bash <(curl -fsSL <脚本地址>) --status             仅输出安全状态
#   bash <(curl -fsSL <脚本地址>) --rollback           回滚 SSH 配置
#   bash <(curl -fsSL <脚本地址>) --reinstall          重装为 Debian 13
#   bash <(curl -fsSL <脚本地址>) --reinstall-cancel   撤销已准备的重装
#   bash <(curl -fsSL <脚本地址>) --ipv6               IPv4 优先 / IPv6 管理
#   bash <(curl -fsSL <脚本地址>) --easytier           EasyTier 私有组网 / 中继
#   bash <(curl -fsSL <脚本地址>) --xui                Nginx + 3x-ui（Reality 伪装站 + 订阅）
#   bash <(curl -fsSL <脚本地址>) --landing            落地机 / 直连节点（sing-box：SS-2022 / VLESS-Reality / AnyTLS / Hysteria2）
#   bash <(curl -fsSL <脚本地址>) --relay              本机作中转（粘贴上游落地机 ss:// 链接）
#   bash <(curl -fsSL <脚本地址>) --swap               Swap 虚拟内存（按内存与硬盘自动定大小）
#
# 设计要点：
#   - SSH 修改全部写入 /etc/ssh/sshd_config.d/00-server-harden.conf。sshd 对同一选项
#     "首次出现生效"，00- 前缀保证优先于云镜像的 50-cloud-init.conf 等。
#   - 每次 SSH 变更前打包备份；sshd -t 校验失败立即还原。
#   - 改端口 / 关密码等高风险操作重启 sshd 后挂一个 systemd 定时回滚，
#     必须在新终端测试登录成功后回来确认，否则到时自动回滚（断线也会回滚）。
#   - 重装：从 Debian 镜像下载官方 netboot 安装器，用本机 debian-archive-keyring 验证
#     InRelease 签名 → SHA256SUMS → 内核与 initrd；preseed 打进 initrd，GRUB 启动项用
#     grub-reboot 只对下一次启动生效（安装器起不来再重启即回原系统）。新系统沿用本脚本
#     的 SSH 配置文件，重装后可直接继续加固。

set -uo pipefail

# Alpine（musl + OpenRC + busybox）：服务、定时任务、日志、包管理走另一套实现
IS_ALPINE=0
[[ -f /etc/alpine-release ]] && IS_ALPINE=1

readonly SCRIPT_VERSION="1.15.0"
readonly SCRIPT_URL=https://sh.vauntlek.cc/v-core.sh
readonly SHORTCUT=/usr/local/bin/v
readonly LAUNCHER_URL=https://sh.vauntlek.cc/v.sh
readonly LAUNCHER_VER=4
readonly SSHD_CONFIG=/etc/ssh/sshd_config
readonly SSHD_DIR=/etc/ssh/sshd_config.d
readonly SSHD_DROPIN=$SSHD_DIR/00-server-harden.conf
readonly STATE_DIR=/root/.server-harden
readonly BACKUP_DIR=$STATE_DIR/backups
readonly SCRIPT_CACHE=$STATE_DIR/v-core.sh
readonly SCRIPT_CACHE_OLD=$STATE_DIR/server-harden.sh   # 改名前的缓存，升级启动器时改名为新缓存或删除
readonly SHORTCUT_DISABLED=$STATE_DIR/no-shortcut
readonly AUTH_KEYS=/root/.ssh/authorized_keys
readonly F2B_JAIL=/etc/fail2ban/jail.d/server-harden.local
readonly SYSCTL_FILE=/etc/sysctl.d/90-server-harden.conf
readonly ROLLBACK_UNIT=server-harden-rollback
readonly ROLLBACK_SECS=180
readonly NOTIFY_CONF=$STATE_DIR/notify.conf
readonly NOTIFY_SCRIPT=/usr/local/sbin/server-harden-notify
readonly NOTIFY_SCRIPT_OLD=/usr/local/sbin/server-harden-login-notify
readonly NOTIFY_STATE=$STATE_DIR/notify
readonly NOTIFY_MON_UNIT=server-harden-monitor
readonly NOTIFY_BOOT_UNIT=server-harden-boot
readonly NOTIFY_DAILY_UNIT=server-harden-daily
readonly PAM_SSHD=/etc/pam.d/sshd
readonly UFW_DOCKER_BEGIN="# BEGIN server-harden UFW-DOCKER"
readonly UFW_DOCKER_END="# END server-harden UFW-DOCKER"
readonly BBR_FILE=/etc/sysctl.d/91-server-harden-bbr.conf
readonly SWAP_FILE=/swapfile
readonly SWAP_SYSCTL=/etc/sysctl.d/92-server-harden-swap.conf
readonly IPV6_FILE=/etc/sysctl.d/92-server-harden-ipv6.conf
readonly GAI_BEGIN="# BEGIN server-harden IPv4-first"
readonly GAI_END="# END server-harden IPv4-first"
readonly ET_REPO=EasyTier/EasyTier
readonly ET_CORE=/usr/local/bin/easytier-core
readonly ET_CLI=/usr/local/bin/easytier-cli
readonly ET_DIR=/etc/easytier
readonly ET_TOML=$ET_DIR/config.toml
readonly ET_CONF=$STATE_DIR/easytier.conf
readonly ET_UNIT=easytier
readonly ET_UNIT_FILE=$( ((IS_ALPINE)) && echo /etc/init.d/easytier || echo /etc/systemd/system/easytier.service)
readonly ET_DEV=easytier
readonly ET_RPC=127.0.0.1:15888
readonly XUI_REPO=MHSanaei/3x-ui
readonly XUI_DIR=/usr/local/x-ui
readonly XUI_BIN=$XUI_DIR/x-ui
readonly XUI_DB=/etc/x-ui/x-ui.db
readonly XUI_UNIT=x-ui
readonly XUI_UNIT_FILE=$( ((IS_ALPINE)) && echo /etc/init.d/x-ui || echo /etc/systemd/system/x-ui.service)
readonly XUI_CONF=$STATE_DIR/xui.conf
# Alpine 的 nginx.conf 只 include http.d/*.conf
readonly XUI_NGINX=$( ((IS_ALPINE)) && echo /etc/nginx/http.d || echo /etc/nginx/conf.d)/server-harden-xui.conf
readonly XUI_ACME=/var/www/acme
readonly LD_REPO=SagerNet/sing-box
readonly LD_BIN=/usr/local/bin/sing-box-landing
readonly LD_LEGACY_XRAY=/usr/local/bin/xray-landing
readonly LD_DIR=/etc/landing
readonly LD_JSON=$LD_DIR/config.json
readonly LD_CONF=$STATE_DIR/landing.conf
readonly LD_UNIT=landing
readonly LD_UNIT_FILE=$( ((IS_ALPINE)) && echo /etc/init.d/landing || echo /etc/systemd/system/landing.service)
readonly LD_USER=landing   # 固定系统用户（容器里 DynamicUser / LoadCredential 不可靠）
readonly LD_METHOD=2022-blake3-aes-128-gcm
readonly RI_SUITE=trixie
readonly RI_WORK=/boot/debian13-reinstall
readonly RI_GRUB=/etc/grub.d/09_debian13_reinstall
readonly RI_ENTRY=debian13-reinstall
readonly RI_KEYRING=/usr/share/keyrings/debian-archive-keyring.gpg
readonly CRONTAB=/etc/crontabs/root          # Alpine busybox crond
readonly AU_CONF=$STATE_DIR/autoupdate.conf  # Alpine 自动更新时间（cron 没有时区，按此换算）
readonly AU_SCRIPT=/usr/local/sbin/server-harden-apk-upgrade
readonly AU_LOG=/var/log/server-harden-apk.log
readonly SSHRC=/etc/ssh/sshrc                # Alpine 的 sshd 不带 PAM，登录通知改用 sshrc
readonly SSHRC_BEGIN="# BEGIN server-harden notify"
readonly SSHRC_END="# END server-harden notify"

TXN_BACKUP=""
APT_UPDATED=0

