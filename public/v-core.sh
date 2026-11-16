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
# shellcheck disable=SC2034  # 留作说明：脚本发布地址（启动器里用同一个地址）
readonly SCRIPT_URL=https://sh.vauntlek.cc/v-core.sh
readonly SHORTCUT=/usr/local/bin/v
readonly LAUNCHER_URL=https://sh.vauntlek.cc/v.sh
readonly LAUNCHER_VER=6
readonly SB_SHORTCUT=/usr/local/bin/sb   # 直达 sing-box 节点管理（= v nat），部署节点后安装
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
readonly CRONTAB=/etc/crontabs/root          # Alpine busybox crond
readonly AU_CONF=$STATE_DIR/autoupdate.conf  # Alpine 自动更新时间（cron 没有时区，按此换算）
readonly AU_SCRIPT=/usr/local/sbin/server-harden-apk-upgrade
readonly AU_LOG=/var/log/server-harden-apk.log
readonly SSHRC=/etc/ssh/sshrc                # Alpine 的 sshd 不带 PAM，登录通知改用 sshrc
readonly SSHRC_BEGIN="# BEGIN server-harden notify"
readonly SSHRC_END="# END server-harden notify"

TXN_BACKUP=""
APT_UPDATED=0

# ---------- 输出 ----------
if [[ -t 1 ]]; then
  C_R=$'\e[31m' C_G=$'\e[32m' C_Y=$'\e[33m' C_B=$'\e[36m' C_W=$'\e[1m' C_D=$'\e[2m' C_0=$'\e[0m'
else
  C_R="" C_G="" C_Y="" C_B="" C_W="" C_D="" C_0=""
fi
info() { echo " ${C_B}[*]${C_0} $*"; }
ok()   { echo " ${C_G}[✓]${C_0} $*"; }
warn() { echo " ${C_Y}[!]${C_0} $*"; }
err()  { echo " ${C_R}[✗]${C_0} $*" >&2; }
pause() { read -rp " ${C_D}按回车继续…${C_0}" _ || true; }

# str_width 文本 → REPLY = 终端显示宽度：中日韩文字、全角符号、emoji 算 2 列，其余 1 列。
# 按 UTF-8 首字节判断，不依赖系统 locale（很多服务器是 C / POSIX）；文本里不能带颜色码
str_width() {
  local LC_ALL=C lead wide
  lead=${1//[$'\x80'-$'\xbf']/}                          # 去掉续字节，每个字符剩一个首字节
  wide=${lead//[^$'\xe3'-$'\xed'$'\xef'-$'\xf7']/}     # U+3000–U+DFFF、U+F000 起（含全角）、4 字节
  REPLY=$(( ${#lead} + ${#wide} ))
}

# 终端列数：tput 不一定有（Alpine 最小安装），用 stty；都拿不到时按 80
term_cols() {
  local s
  s=$(stty size </dev/tty 2>/dev/null) && [[ ${s#* } =~ ^[0-9]+$ ]] && ((${s#* } > 0)) && { echo "${s#* }"; return; }
  echo "${COLUMNS:-80}"
}

# ---- 界面元素（主菜单、子菜单、各功能页共用一种风格）
# 内容宽度：主菜单显示过就跟它一致，否则取终端宽度，最多 64
ui_width() {
  if [[ -n ${MENU_WIDTH:-} ]]; then echo "$MENU_WIDTH"; return; fi
  local c
  c=$(term_cols)
  echo $((c - 2 < 64 ? c - 2 : 64))
}

# ui_split 文本：结尾的（说明）拆出来 → UI_T 主体、UI_D 说明（不含括号）
ui_split() {
  UI_T=$1 UI_D=""
  if [[ $UI_T == *） && $UI_T == *（* ]]; then
    UI_D=${UI_T##*（}; UI_D=${UI_D%）}; UI_T=${UI_T%（*}
  fi
}

# title 文本：空一行，青色粗体标题 + 暗色分隔线补满内容宽度；结尾的（说明）放到下一行暗色显示
title() {
  local rule="" n
  ui_split "$*"
  str_width "$UI_T"
  n=$(($(ui_width) - REPLY - 1))
  ((n < 3)) && n=3
  printf -v rule '%*s' "$n" ''
  echo
  echo " ${C_B}${C_W}${UI_T}${C_0} ${C_D}${rule// /─}${C_0}"
  [[ -z $UI_D ]] || echo " ${C_D}${UI_D}${C_0}"
}

# ui_item 编号 "标题（说明）"：菜单项。结尾的（说明）去掉括号，在标题后对齐成一列暗色显示（标题宽度 ≤ 22 时对齐）
ui_item() {
  local pad=""
  ui_split "$2"
  if [[ -n $UI_D ]]; then
    str_width "$UI_T"
    printf -v pad '%*s' $((REPLY < 22 ? 22 - REPLY + 2 : 3)) ''
  fi
  printf '   %s%2s%s  %s%s\n' "$C_D" "$1" "$C_0" "$UI_T" "${UI_D:+${pad}${C_D}${UI_D}${C_0}}"
}

# ui_group 名称：子菜单里的小分组标题
ui_group() { echo " ${C_B}$1${C_0}"; }

# ui_prompt 变量 [提示，默认「选择（回车返回）」]：菜单输入
ui_prompt() {
  echo
  read -rp " ${C_B}›${C_0} ${2:-选择（回车返回）}: " "$1"
}

# confirm "问题" [Y|N]  默认值为第二个参数
confirm() {
  local q=$1 def=${2:-N} hint ans
  [[ $def == Y ]] && hint="[Y/n]" || hint="[y/N]"
  read -rp "$q $hint: " ans || return 1
  ans=${ans:-$def}
  [[ $ans =~ ^[Yy] ]]
}

# ---------- 环境检查 ----------
require_root() {
  [[ $EUID -eq 0 ]] || { err "请以 root 运行"; exit 1; }
}

check_os() {
  [[ -r /etc/os-release ]] || { err "无法识别系统"; exit 1; }
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_DESC="${PRETTY_NAME:-$ID}"
  if ((IS_ALPINE)); then
    has_openrc || { err "Alpine 需要 OpenRC（apk add openrc）"; exit 1; }
    alpine_base || exit 1
  else
    case "${ID:-}:${VERSION_ID:-}" in
      debian:12|debian:13|ubuntu:24.04|ubuntu:26.04) ;;
      *)
        if [[ "${ID:-} ${ID_LIKE:-}" == *debian* || "${ID:-} ${ID_LIKE:-}" == *ubuntu* ]]; then
          warn "当前系统 $OS_DESC 未经测试，功能大概率可用"
          confirm "继续？" N || exit 1
        else
          err "仅支持 Debian / Ubuntu 系与 Alpine（当前：$OS_DESC）"; exit 1
        fi ;;
    esac
  fi
  if ! command -v sshd >/dev/null && [[ ! -x /usr/sbin/sshd ]]; then
    if ((IS_ALPINE)); then
      err "未安装 OpenSSH 服务端（本脚本只管理 OpenSSH）。若当前用 dropbear，请在控制台执行："
      echo "      apk add openssh && rc-update add sshd default && rc-service sshd start"
      echo "      确认 OpenSSH 能登录后再：rc-update del dropbear; rc-service dropbear stop"
    else
      err "未安装 openssh-server"
    fi
    exit 1
  fi
  mkdir -p "$BACKUP_DIR" /run/sshd /usr/local/sbin /usr/local/bin
  chmod 700 "$STATE_DIR"
}

# Alpine 自带 busybox 工具功能不全（date -d、df -x、ps --sort、ss 等），首次运行补齐 GNU 版本
readonly ALPINE_BASE=(bash coreutils findutils grep sed iproute2 procps util-linux curl ca-certificates
  tzdata openssl)
alpine_base() {
  local p need=() have
  have=" $(apk info -e "${ALPINE_BASE[@]}" 2>/dev/null | tr '\n' ' ') "
  for p in "${ALPINE_BASE[@]}"; do [[ $have == *" $p "* ]] || need+=("$p"); done
  ((${#need[@]})) || return 0
  info "Alpine：安装基础工具 ${need[*]} ..."
  apk add --no-cache -q "${need[@]}" >/dev/null ||
    { err "apk 安装失败（检查 /etc/apk/repositories 与网络）"; return 1; }
  hash -r
}

# Alpine 的 community 仓库（ufw、certbot 等在里面）在很多 VPS 镜像里默认注释掉
apk_enable_community() {
  local f=/etc/apk/repositories main
  grep -Eq '^[[:space:]]*[^#].*/community[[:space:]]*$' "$f" 2>/dev/null && return 0
  if grep -Eq '^[[:space:]]*#.*/v[0-9.]+/community[[:space:]]*$|^[[:space:]]*#.*/edge/community[[:space:]]*$' "$f"; then
    main=$(grep -E '^[[:space:]]*[^#].*/main[[:space:]]*$' "$f" | head -n1 | grep -o '/v[0-9.]*/\|/edge/')
    # 只取消注释与 main 同版本的那一行
    sed -i -E "s|^[[:space:]]*#[[:space:]]*(.*${main:-/v}.*community[[:space:]]*)$|\1|" "$f"
  fi
  if ! grep -Eq '^[[:space:]]*[^#].*/community[[:space:]]*$' "$f"; then
    main=$(grep -E '^[[:space:]]*[^#].*/main[[:space:]]*$' "$f" | head -n1)
    [[ -n $main ]] || return 1
    echo "${main%/main}/community" >>"$f"
  fi
  info "已启用 Alpine community 仓库"
  APT_UPDATED=0
}

# pkg_install 包名...：按 Debian 包名写，Alpine 上自动换名 / 跳过不需要的
pkg_install() {
  local pkgs=() p
  if ((IS_ALPINE)); then
    for p in "$@"; do
      case $p in
        python3-systemd|unattended-upgrades) continue ;;
        sqlite3) p=sqlite ;;
        systemd-timesyncd) p=chrony ;;
        qrencode) p=libqrencode-tools ;;
      esac
      apk info -e "$p" &>/dev/null || pkgs+=("$p")
    done
    ((${#pkgs[@]})) || return 0
    if ((!APT_UPDATED)); then
      apk_enable_community
      apk update -q &>/dev/null || { err "apk update 失败"; return 1; }
      APT_UPDATED=1
    fi
    info "安装：${pkgs[*]}"
    apk add -q "${pkgs[@]}" >/dev/null || { err "安装 ${pkgs[*]} 失败"; return 1; }
    hash -r
    return 0
  fi
  for p in "$@"; do dpkg -s "$p" &>/dev/null || pkgs+=("$p"); done
  ((${#pkgs[@]})) || return 0
  if ((!APT_UPDATED)); then
    info "apt-get update ..."
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || { err "apt-get update 失败"; return 1; }
    APT_UPDATED=1
  fi
  info "安装：${pkgs[*]}"
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkgs[@]}" >/dev/null ||
    { err "安装 ${pkgs[*]} 失败"; return 1; }
}

has_systemd() { [[ -d /run/systemd/system ]]; }
has_openrc() { command -v openrc-run >/dev/null 2>&1 || [[ -x /sbin/openrc-run ]]; }
# 能托管常驻服务（systemd 或 Alpine OpenRC）
has_init() { has_systemd || { ((IS_ALPINE)) && has_openrc; }; }

# 容器虚拟化（LXC / OpenVZ / Docker）
in_container() {
  if command -v systemd-detect-virt >/dev/null; then systemd-detect-virt -cq 2>/dev/null; return; fi
  [[ -f /.dockerenv || -f /run/.containerenv ]] && return 0
  [[ -d /proc/vz && ! -d /proc/bc ]] && return 0
  tr '\0' '\n' </proc/1/environ 2>/dev/null | grep -q '^container='
}

# ---------- 服务（systemd / OpenRC 通用） ----------
# 服务名同 systemd 单元名（不带 .service）；OpenRC 的 ssh 服务叫 sshd
ssh_svc() { if ((IS_ALPINE)); then echo sshd; else echo ssh; fi; }
svc_active() {
  if has_systemd; then systemctl is-active --quiet "$1" 2>/dev/null
  elif has_openrc; then rc-service --exists "$1" 2>/dev/null && rc-service "$1" status &>/dev/null
  else return 1; fi
}
# 状态文字：active / inactive / failed（OpenRC 的 crashed 记为 failed）
svc_state() {
  if has_systemd; then systemctl is-active "$1" 2>/dev/null; return 0; fi
  rc-service --exists "$1" 2>/dev/null || { echo inactive; return 0; }
  rc-service "$1" status &>/dev/null
  case $? in 0) echo active ;; 32) echo failed ;; *) echo inactive ;; esac
}
svc_enabled() {
  if has_systemd; then systemctl is-enabled --quiet "$1" 2>/dev/null
  else rc-update show 2>/dev/null | awk -F'|' -v s="$1" '{gsub(/[ \t]/, "", $1)} $1 == s {f = 1} END {exit !f}'; fi
}
svc_daemon_reload() { has_systemd && systemctl daemon-reload; return 0; }
svc_enable() {
  if has_systemd; then systemctl enable "$1" &>/dev/null; else rc-update add "$1" "${2:-default}" &>/dev/null; fi
}
svc_restart() {
  if has_systemd; then systemctl restart "$1"
  else rc-service "$1" restart &>/dev/null || rc-service "$1" start &>/dev/null; fi
}
svc_start() { if has_systemd; then systemctl start "$1"; else rc-service "$1" start &>/dev/null; fi; }
svc_stop() { if has_systemd; then systemctl stop "$1"; else rc-service "$1" stop &>/dev/null; fi; }
svc_reload() {
  if has_systemd; then systemctl reload "$1" &>/dev/null || systemctl restart "$1" &>/dev/null
  else rc-service "$1" reload &>/dev/null || rc-service "$1" restart &>/dev/null; fi
}
svc_disable_now() {
  if has_systemd; then systemctl disable --now "$@" &>/dev/null; return 0; fi
  local u
  for u in "$@"; do
    rc-service --exists "$u" 2>/dev/null || continue
    rc-service "$u" stop &>/dev/null
    rc-update del "$u" &>/dev/null
  done
  return 0
}
# 启用并（重新）启动
svc_enable_restart() { svc_daemon_reload; svc_enable "$1"; svc_restart "$1"; }
# svc_logs 服务 行数：OpenRC 服务读本脚本写的 output_log，其它读 syslog 里的同名标识
svc_logs() {
  if has_systemd; then journalctl -u "$1" -n "$2" --no-pager -q 2>/dev/null; return; fi
  local f
  case $1 in
    fail2ban) f=/var/log/fail2ban.log ;;
    nginx) f=/var/log/nginx/error.log ;;
    *) f=/var/log/$1.log ;;
  esac
  if [[ -s $f ]]; then tail -n "$2" "$f"
  else cat $(syslog_files) 2>/dev/null | grep -E "[ /]$1(\[[0-9]+\])?: " | tail -n "$2"; fi
}
svc_pid() {
  if has_systemd; then systemctl show -p MainPID --value "$1" 2>/dev/null
  else pidof -s "${2:-$1}" 2>/dev/null; fi
}

# ---------- cron（Alpine：代替 systemd 定时器） ----------
# 每条任务一行，行尾带 "# server-harden:<标签>" 标记，按标签替换 / 删除
cron_set() {  # 标签 "分 时 日 月 周 命令"（空则删除）
  local tag=$1 line=${2:-}
  touch "$CRONTAB"
  sed -i "\|# server-harden:$tag\$|d" "$CRONTAB"
  [[ -n $line ]] && echo "$line  # server-harden:$tag" >>"$CRONTAB"
  if [[ -n $line ]]; then
    rc-service --exists crond 2>/dev/null || pkg_install busybox-openrc
    svc_enable crond
    svc_active crond || svc_start crond
  fi
  # busybox crond 每分钟检查 /etc/crontabs 的修改时间自动重载（它不处理 HUP，发信号会直接退出）
  return 0
}
cron_has() { grep -q "# server-harden:$1\$" "$CRONTAB" 2>/dev/null; }

# cron_daily_at HH:MM 时区 命令：busybox crond 不认 CRON_TZ，按系统时区每小时在对应分钟触发，
# 由 $CRON_AT 判断目标时区的小时再放行（夏令时切换也准确）；crontab 里不写 %
readonly CRON_AT=/usr/local/sbin/server-harden-at
cron_daily_at() {
  local at=$1 tz=$2 cmd=$3 h m off_sys off_tz msys
  h=${at%%:*} m=$((10#${at#*:}))
  # 目标时区与系统时区的分钟偏移差（印度等半小时时区）
  off_sys=$(date +%z) off_tz=$(TZ=$tz date +%z)
  off_sys=$(( ${off_sys:0:1}1 * (10#${off_sys:1:2} * 60 + 10#${off_sys:3:2}) ))
  off_tz=$(( ${off_tz:0:1}1 * (10#${off_tz:1:2} * 60 + 10#${off_tz:3:2}) ))
  msys=$(( ((m - off_tz + off_sys) % 60 + 60) % 60 ))
  cat >"$CRON_AT" <<'EOF2'
#!/bin/sh
# 由 v（server-harden） 生成：server-harden-at HH 时区 命令...，只在目标时区的 HH 点执行
h=$1 tz=$2
shift 2
[ "$(TZ=$tz date +%H)" = "$h" ] && exec "$@"
exit 0
EOF2
  chmod 755 "$CRON_AT"
  echo "$msys * * * * $CRON_AT $h $tz $cmd"
}

# ---------- 日志（journald / syslog 通用） ----------
syslog_files() {
  local f
  for f in /var/log/auth.log.1 /var/log/auth.log /var/log/messages.0 /var/log/messages; do
    [[ -s $f ]] && echo "$f"
  done
}
# 本机有可读的 sshd 日志
ssh_log_ok() { has_systemd || [[ -n $(syslog_files) ]]; }

# ssh_log 秒数：近 N 秒的 sshd 日志，每行 "YYYY-MM-DDTHH:MM:SS 消息"（本地时间）
ssh_log() {
  local since
  since=$(($(date +%s) - $1))
  if has_systemd; then
    # OpenSSH 9.8+ 认证日志来自 sshd-session，按标识符取比按单元名可靠
    journalctl -t sshd -t sshd-session --since "@$since" -o short-iso --no-pager -q 2>/dev/null |
      awk '{ts = substr($1, 1, 19); $1 = $2 = $3 = ""; sub(/^ +/, ""); print ts, $0}'
    return
  fi
  local files
  files=$(syslog_files)
  [[ -n $files ]] || return 0
  # syslog 时间戳没有年份：月份大于当前月的算去年
  # shellcheck disable=SC2086
  cat $files 2>/dev/null | awk -v since="$(date -d "@$since" +%FT%T)" -v y="$(date +%Y)" -v cm="$(date +%-m)" '
    BEGIN {split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", M, " "); for (i = 1; i <= 12; i++) mon[M[i]] = i}
    !($1 in mon) {next}
    {
      for (i = 4; i <= 6 && i <= NF; i++) if ($i ~ /^sshd(-session)?(\[[0-9]+\])?:$/) break
      if (i > 6 || i > NF) next
      mo = mon[$1]; yy = (mo > cm) ? y - 1 : y
      ts = sprintf("%04d-%02d-%02dT%s", yy, mo, $2, $3)
      if (ts < since) next
      msg = ""; for (j = i + 1; j <= NF; j++) msg = msg (j > i + 1 ? " " : "") $j
      print ts, msg
    }'
}

# 出口 IPv4（默认路由的源地址；NAT 机器上是内网地址）
local_ip4() { ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}'; }

# ---------- sshd 配置读写 ----------
sshd_bin() { command -v sshd 2>/dev/null || echo /usr/sbin/sshd; }

# 有效配置（小写键）
sshd_get() { "$(sshd_bin)" -T 2>/dev/null | awk -v k="${1,,}" '$1==k{$1="";sub(/^ /,"");print;exit}'; }
ssh_ports() { "$(sshd_bin)" -T 2>/dev/null | awk '$1=="port"{print $2}' | sort -un; }

ensure_include() {
  mkdir -p "$SSHD_DIR"
  if ! grep -Eqi '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SSHD_CONFIG"; then
    sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' "$SSHD_CONFIG"
    info "已在 sshd_config 顶部加入 Include sshd_config.d/*.conf"
  fi
  if [[ ! -f $SSHD_DROPIN ]]; then
    cat >"$SSHD_DROPIN" <<'EOF'
# 由 v（server-harden） 管理。sshd 同名选项首次出现生效，本文件优先于 50-cloud-init.conf 等。
EOF
    chmod 644 "$SSHD_DROPIN"
  fi
}

set_opt() {
  local key=$1 val=$2
  ensure_include
  if grep -Eqi "^[[:space:]]*${key}[[:space:]]" "$SSHD_DROPIN"; then
    sed -i -E "s|^[[:space:]]*${key}[[:space:]].*|${key} ${val}|I" "$SSHD_DROPIN"
  else
    echo "$key $val" >>"$SSHD_DROPIN"
  fi
}

del_opt() { [[ -f $SSHD_DROPIN ]] && sed -i -E "/^[[:space:]]*$1[[:space:]]/Id" "$SSHD_DROPIN"; }

# Port 是可累加选项，其它文件里的 Port 也会生效，需注释掉
comment_foreign_ports() {
  local f
  for f in "$SSHD_CONFIG" "$SSHD_DIR"/*.conf; do
    [[ -f $f && $f != "$SSHD_DROPIN" ]] || continue
    if grep -Eqi '^[[:space:]]*Port[[:space:]]' "$f"; then
      sed -i -E 's/^([[:space:]]*Port[[:space:]])/# server-harden: \1/I' "$f"
      info "已注释 $f 中的 Port 行"
    fi
  done
}

# ---------- 备份 / 事务 / 回滚 ----------
snapshot() {
  local f
  f="$BACKUP_DIR/ssh-$(date +%Y%m%d-%H%M%S-%N).tar.gz"
  tar -czpf "$f" -C / etc/ssh/sshd_config etc/ssh/sshd_config.d 2>/dev/null
  echo "$f"
}

restore_files() {
  [[ -f $1 ]] || { err "备份不存在：$1"; return 1; }
  rm -rf "$SSHD_DIR" && tar -xzpf "$1" -C /
}

restart_ssh() {
  if has_systemd; then
    systemctl restart ssh && sleep 1 && systemctl is-active --quiet ssh
  elif has_openrc; then
    rc-service sshd restart &>/dev/null && sleep 1 && rc-service sshd status &>/dev/null
  else
    service ssh restart
  fi
}
# 回滚任务里用的重启命令（在 sh 里执行）
restart_ssh_cmd() {
  if has_systemd; then echo "systemctl restart ssh"
  elif has_openrc; then echo "rc-service sshd restart"
  else echo "service ssh restart"; fi
}

txn_begin() { [[ -n $TXN_BACKUP ]] || TXN_BACKUP=$(snapshot); }

txn_abort() {
  [[ -n $TXN_BACKUP ]] && restore_files "$TXN_BACKUP"
  TXN_BACKUP=""
}

# Ubuntu 22.10+ 默认 ssh.socket 套接字激活，切回 ssh.service 让 sshd_config 的 Port 直接生效
handle_ssh_socket() {
  has_systemd || return 0
  if systemctl is-enabled --quiet ssh.socket 2>/dev/null || systemctl is-active --quiet ssh.socket 2>/dev/null; then
    info "检测到 ssh.socket 套接字激活，切换为常规 ssh.service"
    systemctl disable --now ssh.socket &>/dev/null
    rm -f /etc/systemd/system/ssh.service.d/00-socket.conf /etc/systemd/system/ssh.socket.d/addresses.conf
    systemctl daemon-reload
    systemctl enable ssh.service &>/dev/null
  fi
}

# txn_apply <需要登录确认 1/0>
txn_apply() {
  local need_confirm=${1:-1} backup=$TXN_BACKUP errf
  TXN_BACKUP=""
  errf=$(mktemp)
  if ! "$(sshd_bin)" -t 2>"$errf"; then
    err "sshd 配置校验失败："; sed 's/^/    /' "$errf" >&2; rm -f "$errf"
    restore_files "$backup" && warn "已还原修改前的配置（未重启 sshd）"
    return 1
  fi
  rm -f "$errf"
  handle_ssh_socket
  if ! restart_ssh; then
    err "sshd 重启失败，正在还原..."
    restore_files "$backup" && restart_ssh && warn "已还原并重启 sshd"
    return 1
  fi
  ok "sshd 已重启"
  show_ssh_summary
  ((need_confirm)) || return 0
  confirm_or_rollback "$backup"
}

# 无 systemd 时的回滚任务：脱离会话的后台 sleep，断线也照常执行；确认后 kill 掉
readonly ROLLBACK_PID=$STATE_DIR/rollback.pid
rollback_bg_stop() {
  local pid
  pid=$(cat "$ROLLBACK_PID" 2>/dev/null)
  [[ -n $pid ]] && kill "$pid" 2>/dev/null
  rm -f "$ROLLBACK_PID"
}

confirm_or_rollback() {
  local backup=$1 timer=0 ans port
  port=$(ssh_ports | head -n1)
  if has_systemd && command -v systemd-run >/dev/null; then
    systemctl stop "$ROLLBACK_UNIT.timer" "$ROLLBACK_UNIT.service" &>/dev/null
    systemctl reset-failed "$ROLLBACK_UNIT.timer" "$ROLLBACK_UNIT.service" &>/dev/null
    if systemd-run --quiet --unit="$ROLLBACK_UNIT" --on-active="$ROLLBACK_SECS" \
        --timer-property=AccuracySec=1s \
        /bin/bash -c "rm -rf '$SSHD_DIR' && tar -xzpf '$backup' -C / && systemctl restart ssh"; then
      timer=1
    fi
  elif command -v setsid >/dev/null; then
    rollback_bg_stop
    setsid sh -c "sleep $ROLLBACK_SECS; rm -f '$ROLLBACK_PID'; rm -rf '$SSHD_DIR' && tar -xzpf '$backup' -C / && $(restart_ssh_cmd)" \
      </dev/null &>/dev/null &
    echo $! >"$ROLLBACK_PID" && timer=2
  fi
  echo
  warn "${C_W}不要关闭当前会话！${C_0}请另开一个终端测试登录："
  echo "      ssh -p $port root@<服务器地址>"
  if ((timer)); then
    warn "已设置 ${ROLLBACK_SECS}s 后自动回滚（当前会话断开也会照常回滚）"
  else
    warn "无法创建后台回滚任务，超时未确认将由本脚本立即回滚"
  fi
  read -rt $((ROLLBACK_SECS - 5)) -p "新终端登录成功后输入 yes 保留配置: " ans || ans=""
  if [[ $ans == yes ]]; then
    ((timer == 1)) && systemctl stop "$ROLLBACK_UNIT.timer" &>/dev/null
    ((timer == 2)) && rollback_bg_stop
    ok "已确认，配置保留。备份：$backup"
    return 0
  fi
  echo
  ((timer == 1)) && systemctl stop "$ROLLBACK_UNIT.timer" &>/dev/null
  ((timer == 2)) && rollback_bg_stop
  restore_files "$backup" && restart_ssh
  warn "未确认，已回滚到修改前的 SSH 配置"
  return 1
}

rollback_menu() {
  title "回滚 SSH 配置"
  local list=() i n
  mapfile -t list < <(ls -1t "$BACKUP_DIR"/ssh-*.tar.gz 2>/dev/null)
  ((${#list[@]})) || { warn "没有备份"; return; }
  for i in "${!list[@]}"; do
    ui_item $((i + 1)) "$(basename "${list[$i]}")$([[ $i -eq $((${#list[@]} - 1)) ]] && echo '（← 最早，首次运行前的原始配置）')"
  done
  ui_prompt n "选择要还原的备份编号（回车取消）"
  [[ $n =~ ^[0-9]+$ ]] && ((n >= 1 && n <= ${#list[@]})) || return
  TXN_BACKUP=$(snapshot)   # 回滚本身也可再回滚
  restore_files "${list[$((n - 1))]}" || return
  fw_allow_ssh_ports   # 先放行备份里的端口，否则新终端连不上、无法确认
  txn_apply 1
}

show_ssh_summary() {
  printf "    %-24s %s\n" \
    "端口" "$(ssh_ports | paste -sd' ')" \
    "PermitRootLogin" "$(sshd_get permitrootlogin)" \
    "PasswordAuthentication" "$(sshd_get passwordauthentication)" \
    "KbdInteractiveAuth" "$(sshd_get kbdinteractiveauthentication)" \
    "PubkeyAuthentication" "$(sshd_get pubkeyauthentication)" \
    "MaxAuthTries" "$(sshd_get maxauthtries)"
}

# ---------- 防火墙 ----------
ufw_active() { command -v ufw >/dev/null && ufw status 2>/dev/null | grep '^Status: active' >/dev/null; }
firewalld_active() { has_systemd && systemctl is-active --quiet firewalld 2>/dev/null; }

# fw_allow_port 端口 [用途]  用途默认 SSH，写进 UFW 规则注释
fw_allow_port() {
  local p=$1
  if ufw_active; then
    ufw allow "$p/tcp" comment "${2:-SSH} (server-harden)" >/dev/null && ok "UFW 已放行 $p/tcp"
  elif firewalld_active; then
    firewall-cmd -q --permanent --add-port="$p/tcp" && firewall-cmd -q --reload && ok "firewalld 已放行 $p/tcp"
  elif command -v nft >/dev/null && nft list ruleset 2>/dev/null | grep 'hook input.*policy drop' >/dev/null; then
    warn "检测到自定义 nftables 默认丢弃策略，请自行放行 $p/tcp"
  fi
}

fw_allow_ssh_ports() { local p; for p in $(ssh_ports); do fw_allow_port "$p"; done; }

fw_remove_port() {
  local p=$1
  if ufw_active; then
    ufw delete allow "$p/tcp" &>/dev/null
    ufw delete allow "$p" &>/dev/null
    [[ $p == 22 ]] && ufw delete allow OpenSSH &>/dev/null
    ok "已从 UFW 删除端口 $p 的放行规则"
  elif firewalld_active; then
    firewall-cmd -q --permanent --remove-port="$p/tcp" &>/dev/null
    [[ $p == 22 ]] && firewall-cmd -q --permanent --remove-service=ssh &>/dev/null
    firewall-cmd -q --reload && ok "已从 firewalld 删除端口 $p"
  fi
}

f2b_sync_port() {
  [[ -f $F2B_JAIL ]] || return 0
  sed -i -E "s|^port[[:space:]]*=.*|port     = $(ssh_ports | paste -sd,)|" "$F2B_JAIL"
  svc_reload fail2ban
  ok "Fail2ban 已同步 SSH 端口"
}

port_used_by_other() {
  local out
  out=$(ss -Htlnp "sport = :$1" 2>/dev/null)
  [[ -n $out && $out != *'"sshd'* && $out != *'"systemd"'* ]]
}

# ---------- 模板 ----------
# 生成到服务器上的配置 / 服务文件放在 src/templates/，构建时经 #@embed 原样嵌进各模块的
# tpl_<名>() 函数（引号 heredoc，不做任何 shell 展开，模板里写 $ 和 \ 都不用转义）。
# tpl_render 名 KEY=值...：输出模板，把 @@KEY@@ 换成值（值可以是多行）。
#   一次扫描完成替换，值里即使含 @@X@@ 也原样输出，不会被再次替换；
#   整行只有一个占位符、且值为空时删掉这一行，用来写「有才出现」的行；
#   模板里有没给值的占位符视为错误（防止漏传参数把 @@X@@ 原样写进配置）
tpl_render() {
  local name=$1 t kv k rest out="" key
  local -A val=()
  declare -F "tpl_$name" >/dev/null || { err "没有模板：$name"; return 1; }
  # 末尾加个 . 再去掉：$(...) 会吃掉结尾换行，最后一行的占位符就删不掉了
  t=$("tpl_$name" && echo .) || { err "读取模板失败：$name"; return 1; }
  t=$'\n'${t%.}   # 前面补个换行，第一行的占位符也能整行删
  shift
  for kv; do
    k=${kv%%=*}
    val[$k]=${kv#*=}
    if [[ -z ${val[$k]} ]]; then
      # 循环删：相邻两行都是这个空占位符时，一次替换只能删掉一行
      while [[ $t == *$'\n'"@@$k@@"$'\n'* ]]; do t=${t//$'\n'"@@$k@@"$'\n'/$'\n'}; done
    fi
  done
  rest=$t
  while [[ $rest =~ @@([A-Z0-9_]+)@@ ]]; do
    key=${BASH_REMATCH[1]}
    [[ -v val[$key] ]] || { err "模板 $name 有未填的占位符：@@$key@@"; return 1; }
    out+=${rest%%"@@$key@@"*}${val[$key]}
    rest=${rest#*"@@$key@@"}
  done
  out+=$rest
  printf '%s' "${out#$'\n'}"
}

# tpl_write 文件 命令...：命令（如 ld_unit）的输出完整生成后才写入文件；
# 渲染失败时不动原文件，避免写出空的服务文件后照样重启服务
tpl_write() {
  local f=$1 content
  shift
  content=$("$@") && [[ -n $content ]] || { err "生成 $f 失败，未写入"; return 1; }
  printf '%s\n' "$content" >"$f"
}

# ---------- 1. 修改 SSH 端口 ----------
change_ssh_port() {
  title "修改 SSH 端口"
  local cur new old
  cur=$(ssh_ports | paste -sd' ')
  info "当前端口：${cur:-未知}"
  while :; do
    read -rp "新端口（1024-65535，回车随机生成）: " new
    if [[ -z $new ]]; then
      new=$(shuf -i 20000-60999 -n1)
      port_used_by_other "$new" && continue
      info "随机端口：$new"
    fi
    [[ $new =~ ^[0-9]+$ ]] && ((new >= 1 && new <= 65535)) || { err "无效端口"; continue; }
    ((new < 1024 && new != 22)) && { confirm "$new 是特权端口，确定使用？" N || continue; }
    port_used_by_other "$new" && { err "端口 $new 已被其它进程占用"; continue; }
    break
  done
  [[ " $cur " == *" $new "* && $cur != *" "* ]] && { info "端口未变化"; return; }

  txn_begin
  comment_foreign_ports
  set_opt Port "$new"
  fw_allow_port "$new"
  warn "如果使用云厂商安全组 / 面板防火墙，请先在控制台放行 TCP $new"
  if txn_apply 1; then
    f2b_sync_port
    for old in $cur; do
      [[ $old != "$new" ]] || continue
      if (ufw_active || firewalld_active) && confirm "从防火墙删除旧端口 $old 的放行规则？" Y; then
        fw_remove_port "$old"
      fi
    done
  fi
}

# ---------- 2/3. 公钥 ----------
# 可用于 root 登录的公钥数：带 command= 的受限公钥（如 cloud-init 写的「Please login as ubuntu」）不算
keys_count_text() {
  local n=0
  [[ -n $1 ]] && n=$(grep -v 'command=' <<<"$1" | ssh-keygen -lf /dev/stdin 2>/dev/null | wc -l)
  echo "${n:-0}"
}
key_count() { keys_count_text "$(cat "$AUTH_KEYS" 2>/dev/null)"; }
# 去掉公钥行前面的选项（no-port-forwarding,command="..." 等），只留「类型 公钥 注释」
key_strip_opts() { sed -E 's/^.*[[:space:]]((ssh-[a-z0-9]+|ecdsa-sha2-[^[:space:]]+|sk-[^[:space:]]+)[[:space:]]+AAAA)/\1/'; }

fix_ssh_perms() {
  install -d -m 700 -o root -g root /root/.ssh
  touch "$AUTH_KEYS"
  chmod 600 "$AUTH_KEYS"; chown root:root "$AUTH_KEYS"
}

# 读入若干行，校验并追加；返回新增数量（stdout）
append_keys() {
  local added=0 line tmp blob
  tmp=$(mktemp)
  fix_ssh_perms
  # 保证文件末尾有换行
  [[ -s $AUTH_KEYS && $(tail -c1 "$AUTH_KEYS" | od -An -c | tr -d ' ') != '\n' ]] && echo >>"$AUTH_KEYS"
  while IFS= read -r line; do
    line=$(sed -E 's/^[[:space:]]+|[[:space:]]+$//g; s/\r$//' <<<"$line")
    [[ -z $line || $line == \#* ]] && continue
    if [[ $line == *"PRIVATE KEY"* ]]; then
      err "检测到私钥！请只粘贴 .pub 公钥，已忽略。私钥已暴露，建议重新生成" >&2; continue
    fi
    printf '%s\n' "$line" >"$tmp"
    if ! ssh-keygen -lf "$tmp" &>/dev/null; then
      err "无效公钥，已忽略：${line:0:40}..." >&2; continue
    fi
    blob=$(awk '{for(i=1;i<=NF;i++) if($i ~ /^(ssh-|ecdsa-|sk-)/){print $(i+1); exit}}' <<<"$line")
    if [[ -n $blob ]] && grep -v 'command=' "$AUTH_KEYS" 2>/dev/null | grep -qF "$blob"; then
      warn "已存在，跳过：$(ssh-keygen -lf "$tmp" | awk '{print $2, $NF}')" >&2; continue
    fi
    # 同一把钥匙只以 command= 受限形式存在（cloud-init）：删掉受限行，换成可用的
    if [[ -n $blob ]] && grep -F "$blob" "$AUTH_KEYS" 2>/dev/null | grep -q 'command='; then
      local kept
      kept=$(awk -v b="$blob" 'index($0, b) && /command=/ {next} {print}' "$AUTH_KEYS")
      printf '%s\n' "$kept" | sed '/^$/d' >"$AUTH_KEYS"
      warn "替换了该公钥的受限条目（command=，只能提示登录别的用户）" >&2
    fi
    printf '%s\n' "$line" >>"$AUTH_KEYS"
    ok "已添加：$(ssh-keygen -lf "$tmp")" >&2
    added=$((added + 1))
  done
  rm -f "$tmp"
  echo "$added"
}

add_pubkeys() {
  title "添加公钥"
  ui_item 1 "粘贴公钥（可多行）"
  ui_item 2 "从 GitHub 用户导入（https://github.com/<用户名>.keys）"
  local c n=0 u keys
  ui_prompt c "选择 [1]"
  case ${c:-1} in
    1)
      info "粘贴公钥，每行一个（ssh-ed25519 / ssh-rsa / ecdsa-...），输入空行结束："
      local buf="" line
      while IFS= read -r line && [[ -n $line ]]; do buf+="$line"$'\n'; done
      n=$(append_keys <<<"$buf") ;;
    2)
      read -rp "GitHub 用户名: " u
      [[ $u =~ ^[A-Za-z0-9-]{1,39}$ ]] || { err "用户名不合法"; return 1; }
      if command -v curl >/dev/null; then keys=$(curl -fsSL --max-time 15 "https://github.com/$u.keys")
      elif command -v wget >/dev/null; then keys=$(wget -qO- --timeout=15 "https://github.com/$u.keys")
      else pkg_install curl && keys=$(curl -fsSL --max-time 15 "https://github.com/$u.keys"); fi
      [[ -n ${keys:-} ]] || { err "获取失败或该用户没有公钥"; return 1; }
      n=$(append_keys <<<"$keys") ;;
    *) return 1 ;;
  esac
  info "本次新增 $n 个，当前共 $(key_count) 个有效公钥"
  [[ $(sshd_get pubkeyauthentication) == yes ]] || {
    txn_begin; set_opt PubkeyAuthentication yes; txn_apply 0; }
  ((n > 0))
}

manage_keys() {
  title "管理已有公钥（$AUTH_KEYS）"
  [[ -s $AUTH_KEYS ]] || { warn "没有公钥"; return; }
  local lines=() i n tmp fp
  tmp=$(mktemp)
  mapfile -t lines < <(grep -nEv '^[[:space:]]*(#|$)' "$AUTH_KEYS")
  for i in "${!lines[@]}"; do
    printf '%s\n' "${lines[$i]#*:}" >"$tmp"
    fp=$(ssh-keygen -lf "$tmp" 2>/dev/null || echo "（无法解析）")
    ui_item $((i + 1)) "$fp"
  done
  rm -f "$tmp"
  read -rp "输入要删除的编号（空格分隔，回车返回）: " n
  [[ -n $n ]] || return
  local del=() k
  for k in $n; do
    [[ $k =~ ^[0-9]+$ ]] && ((k >= 1 && k <= ${#lines[@]})) || { err "忽略无效编号 $k"; continue; }
    del+=("${lines[$((k - 1))]%%:*}d")
  done
  ((${#del[@]})) || return
  local remain=$(( ${#lines[@]} - ${#del[@]} ))
  if ((remain < 1)) && [[ $(sshd_get passwordauthentication) == no ]]; then
    err "密码登录已关闭，不能删除全部公钥（会彻底锁死）"; return 1
  fi
  confirm "确认删除 ${#del[@]} 个公钥？" N || return
  cp -p "$AUTH_KEYS" "$STATE_DIR/authorized_keys.$(date +%Y%m%d-%H%M%S)"
  sed -i "$(IFS=';'; echo "${del[*]}")" "$AUTH_KEYS"
  ok "已删除，剩余 $(key_count) 个（原文件已备份到 $STATE_DIR）"
}

# ---------- 4/5. 密码登录 ----------
stage_disable_password() {
  set_opt PubkeyAuthentication yes
  set_opt PasswordAuthentication no
  set_opt KbdInteractiveAuthentication no
  set_opt PermitEmptyPasswords no
  set_opt PermitRootLogin prohibit-password
}

disable_password_login() {
  title "关闭密码登录"
  local akf
  akf=$(sshd_get authorizedkeysfile)
  [[ $akf == *".ssh/authorized_keys"* ]] || warn "AuthorizedKeysFile 被改为：$akf，请确认公钥位置"
  if (($(key_count) == 0)); then
    err "root 没有任何有效公钥，关闭密码登录会锁死服务器"
    confirm "现在添加公钥？" Y && add_pubkeys || return 1
    (($(key_count) > 0)) || return 1
  fi
  info "root 当前有 $(key_count) 个公钥"
  txn_begin
  stage_disable_password
  txn_apply 1
}

enable_password_login() {
  title "重新开启密码登录"
  warn "开启后务必确保 root 密码足够强，并建议配合 Fail2ban"
  confirm "确定开启 root 密码登录？" N || return
  txn_begin
  set_opt PasswordAuthentication yes
  set_opt KbdInteractiveAuthentication no
  set_opt PermitRootLogin yes
  txn_apply 1
}

# ---------- 6. SSH 加固 ----------
stage_ssh_hardening() {
  set_opt MaxAuthTries 4
  set_opt LoginGraceTime 30
  set_opt MaxStartups 10:30:60
  set_opt MaxSessions 10
  set_opt ClientAliveInterval 300
  set_opt ClientAliveCountMax 2
  set_opt X11Forwarding no
  set_opt PermitEmptyPasswords no
  set_opt PermitUserEnvironment no
  set_opt LogLevel VERBOSE
  ((IS_ALPINE)) || set_opt DebianBanner no   # Debian 补丁专有选项，其它 OpenSSH 不认
  set_opt UseDNS no
  # 去掉 SHA1 MAC、64 位 UMAC 与 2048 位 DH；"-" 前缀为在默认列表上剔除，兼容各版本 OpenSSH
  set_opt MACs -umac-64-etm@openssh.com,umac-64@openssh.com,hmac-sha1-etm@openssh.com,hmac-sha1
  set_opt KexAlgorithms -diffie-hellman-group14-sha256,diffie-hellman-group14-sha1
  if ! "$(sshd_bin)" -t &>/dev/null; then
    del_opt MACs; del_opt KexAlgorithms
    warn "当前 OpenSSH 不支持算法剔除语法，已跳过算法调整"
  fi
  # 删除 3072 位以下的 DH 模数
  if [[ -f /etc/ssh/moduli ]]; then
    [[ -f $STATE_DIR/moduli.orig ]] || cp -p /etc/ssh/moduli "$STATE_DIR/moduli.orig"
    local tmp; tmp=$(mktemp)
    awk '$5 >= 3071' /etc/ssh/moduli >"$tmp"
    if [[ -s $tmp ]]; then cat "$tmp" >/etc/ssh/moduli; fi
    rm -f "$tmp"
  fi
}

ssh_hardening() {
  title "SSH 加固"
  cat <<'EOF'
  将设置：MaxAuthTries 4、LoginGraceTime 30s、MaxStartups 10:30:60、
          空闲 10 分钟断开（ClientAlive 300×2）、禁用 X11 转发、禁止空密码、
          LogLevel VERBOSE（记录登录所用公钥指纹）、隐藏 Debian 版本号（Debian 系）、UseDNS no、
          剔除 SHA1 MAC / 小 DH 组、删除 <3072 位 DH 模数
  提示：本地 ssh-agent 里超过 4 把钥匙可能报 Too many authentication failures，
        可在客户端用 IdentitiesOnly=yes + IdentityFile 指定
EOF
  confirm "应用？" Y || return
  txn_begin
  stage_ssh_hardening
  txn_apply 1
}

# ---------- 7. root 密码 ----------
change_root_password() {
  title "修改 root 密码"
  ui_item 1 "手动输入"
  ui_item 2 "随机生成 24 位强密码"
  local c p1 p2
  ui_prompt c "选择 [2]"
  case ${c:-2} in
    1)
      while :; do
        read -rp "新密码: " p1
        read -rp "再次输入: " p2
        [[ $p1 == "$p2" ]] || { err "两次不一致"; continue; }
        [[ -n $p1 ]] || { err "密码不能为空"; continue; }
        ((${#p1} >= 12)) || { warn "建议至少 12 位"; confirm "仍然使用该密码？" N || continue; }
        break
      done ;;
    2)
      p1=$(LC_ALL=C tr -dc 'A-Za-z0-9@#%+=_' </dev/urandom 2>/dev/null | head -c 24) ;;
    *) return ;;
  esac
  if printf 'root:%s\n' "$p1" | chpasswd; then
    ok "root 密码已修改"
    [[ ${c:-2} == 2 ]] && echo "    新密码：${C_W}$p1${C_0}    ← 请立即存入密码管理器，不会再次显示"
    [[ $(sshd_get passwordauthentication) == no ]] && info "SSH 密码登录已关闭，该密码用于 VNC/控制台救援登录"
  else
    err "修改失败"
  fi
  unset p1 p2
}

# ---------- 8. Fail2ban ----------
# 没有 journald 时 sshd 日志靠 syslog（Alpine 默认 busybox syslogd 写 /var/log/messages）
ensure_syslog() {
  if pidof syslogd rsyslogd syslog-ng &>/dev/null; then
    [[ -n $(syslog_files) ]] && return 0
    sleep 1; [[ -n $(syslog_files) ]] && return 0
    err "syslog 在运行但没有 /var/log/messages 或 auth.log，无法读取 sshd 日志"; return 1
  fi
  if ((IS_ALPINE)) && rc-service --exists syslog 2>/dev/null; then
    info "启用 syslog（sshd 日志写入 /var/log/messages）"
    svc_enable syslog boot
    svc_start syslog
    sleep 1
    pidof syslogd &>/dev/null && return 0
  fi
  err "没有运行中的 syslog，sshd 日志无处可读（Alpine：rc-update add syslog boot && rc-service syslog start）"
  return 1
}

setup_fail2ban() {
  title "Fail2ban 防爆破"
  pkg_install fail2ban python3-systemd nftables || return 1
  local ports ignore="127.0.0.1/8 ::1" cip bantime maxretry logf=""
  if ! has_systemd; then
    ensure_syslog || return 1
    logf=$(syslog_files | grep -E 'auth\.log$|messages$' | tail -n1)
    logf=${logf:-/var/log/messages}
  fi
  ports=$(ssh_ports | paste -sd,)
  cip=${SSH_CLIENT:-}; cip=${cip%% *}
  if [[ -n $cip ]] && confirm "把当前登录 IP 加入白名单（永不封禁）？家宽动态 IP 不建议" N; then
    ignore+=" $cip"
  fi
  read -rp "最大失败次数 [5]: " maxretry
  [[ $maxretry =~ ^[1-9][0-9]*$ ]] || maxretry=5
  read -rp "首次封禁时长（如 30m、1h、1d）[1h]: " bantime
  [[ $bantime =~ ^[1-9][0-9]*[smhdw]?$ ]] || bantime=1h
  info "失败 $maxretry 次封禁 $bantime"
  cat >"$F2B_JAIL" <<EOF
# 由 v（server-harden） 生成
[DEFAULT]
ignoreip = $ignore
banaction = nftables-multiport
banaction_allports = nftables-allports
# 屡犯者封禁时间翻倍，最长 1 周
bantime.increment = true
bantime.maxtime = 1w

[sshd]
enabled  = true
# OpenSSH 9.8+ 的认证日志来自 sshd-session；Alpine 3.21/3.22 的 fail2ban 1.1.0 过滤器只认 sshd，会一条都抓不到
filter   = sshd[_daemon="sshd(?:-session)?"]
$(if [[ -z $logf ]]; then
  echo "backend  = systemd"
  echo "# Debian/Ubuntu 的单元名是 ssh.service，上游默认匹配 sshd.service 会漏抓"
  echo "journalmatch = _SYSTEMD_UNIT=ssh.service + _SYSTEMD_UNIT=sshd.service"
else
  echo "backend  = auto"
  echo "logpath  = $logf"
fi)
port     = $ports
maxretry = $maxretry
findtime = 10m
bantime  = $bantime
EOF
  svc_enable fail2ban
  if svc_restart fail2ban && sleep 2 && fail2ban-client status sshd &>/dev/null; then
    ok "Fail2ban 已运行，监控端口 $ports${logf:+（读取 $logf）}"
    fail2ban-client status sshd | sed 's/^/    /'
  else
    err "Fail2ban 启动失败，查看：$(has_systemd && echo "journalctl -u fail2ban -n 30" || echo "tail -n 30 /var/log/fail2ban.log")"
  fi
}

valid_ip() { [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ || $1 =~ ^[0-9A-Fa-f:]*:[0-9A-Fa-f:.]*(/[0-9]{1,3})?$ ]]; }

# 当前 SSH 客户端 IP
client_ip() { local c=${SSH_CLIENT:-}; echo "${c%% *}"; }

# ---------- 9. Fail2ban 管理 ----------
f2b_manage() {
  title "Fail2ban 管理"
  if ! svc_active fail2ban; then
    warn "Fail2ban 未运行，请先用菜单安装"; return 1
  fi
  fail2ban-client status sshd 2>/dev/null | sed 's/^/    /'
  echo
  ui_item 1 "解封 IP"
  ui_item 2 "手动封禁 IP"
  ui_item 3 "最近封禁记录"
  ui_item 4 "近 24 小时 SSH 失败来源 Top 10"
  local c ip
  ui_prompt c
  case $c in
    1)
      read -rp "要解封的 IP: " ip
      valid_ip "$ip" || { err "IP 格式不对"; return 1; }
      fail2ban-client set sshd unbanip "$ip" >/dev/null && ok "已解封 $ip" ;;
    2)
      read -rp "要封禁的 IP: " ip
      valid_ip "$ip" || { err "IP 格式不对"; return 1; }
      [[ $ip == "$(client_ip)" ]] && { err "这是你当前的登录 IP"; return 1; }
      fail2ban-client set sshd banip "$ip" >/dev/null && ok "已封禁 $ip" ;;
    3)
      if [[ -s /var/log/fail2ban.log ]]; then
        grep -hE '\] (Ban|Unban) ' /var/log/fail2ban.log* 2>/dev/null | sort | tail -n 20
      else
        svc_logs fail2ban 2000 | grep -E '\] (Ban|Unban) ' | tail -n 20
      fi | sed 's/^/    /' ;;
    4) ssh_fail_sources | head -n 10 | sed 's/^/    /' ;;
  esac
}

# 近 24 小时 SSH 失败来源，输出 "次数 IP"（每次尝试通常只计一行，近似值）
ssh_fail_sources() {
  ssh_log 86400 |
    awk '/Invalid user / || /Connection closed by authenticating user / ||
         (/Failed password for / && !/for invalid user/) {
           for(i=2;i<=NF;i++) if($i=="port"){print $(i-1);break}}' |
    sort | uniq -c | sort -rn
}

# ---------- 10. UFW ----------
# 端口规格：80  443/udp  10000:10100/tcp（范围必须带协议）
valid_port_spec() {
  [[ $1 =~ ^[0-9]+(:[0-9]+)?(/(tcp|udp))?$ ]] || { err "格式不对，忽略：$1"; return 1; }
  [[ $1 == *:* && $1 != */* ]] && { err "端口范围必须指定 /tcp 或 /udp，忽略：$1"; return 1; }
  return 0
}

setup_ufw() {
  title "UFW 防火墙"
  if firewalld_active; then err "检测到 firewalld 正在运行，请勿同时使用 UFW"; return 1; fi
  pkg_install ufw || return 1
  local p extra ok_ports=()
  info "默认策略：拒绝所有入站，允许所有出站；自动放行 SSH 端口：$(ssh_ports | paste -sd' ')"
  read -rp "额外放行端口（空格分隔，如 80 443 443/udp 10000:10100/tcp，回车跳过）: " extra
  for p in $extra; do valid_port_spec "$p" && ok_ports+=("$p"); done
  confirm "启用 UFW？" Y || return
  [[ -n $(ssh_ports) ]] || { err "读不到 SSH 端口（sshd -T 失败），为防锁死不启用 UFW"; return 1; }
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  for p in $(ssh_ports); do ufw allow "$p/tcp" comment 'SSH (server-harden)' >/dev/null; done
  for p in "${ok_ports[@]}"; do ufw allow "$p" >/dev/null && ok "放行 $p"; done
  ufw --force enable >/dev/null && ok "UFW 已启用"
  # Alpine：ufw.conf 的 ENABLED=yes 只在 ufw 服务开机运行时生效
  ((IS_ALPINE)) && svc_enable ufw boot
  ufw status verbose | sed 's/^/    /'
  if command -v docker >/dev/null && ! docker_ufw_enabled; then
    warn "检测到 Docker：Docker 发布的端口默认绕过 UFW，对公网全开"
    confirm "现在修复？" Y && setup_docker_ufw
  fi
}

# ---------- 11. UFW 规则管理 ----------
ufw_manage() {
  title "UFW 规则管理"
  ufw_active || { warn "UFW 未启用，请先用菜单配置"; return 1; }
  ufw status numbered | sed 's/^/    /'
  echo
  ui_item 1 "放行端口"
  ui_item 2 "删除规则（按编号）"
  ui_item 3 "端口仅允许指定 IP 访问"
  ui_item 4 "封禁 IP（所有端口）"
  local c p ip n rule sp
  ui_prompt c
  case $c in
    1)
      local ports
      read -rp "端口（空格分隔，如 80 443/udp 10000:10100/tcp）: " ports
      for p in $ports; do valid_port_spec "$p" && ufw allow "$p" >/dev/null && ok "放行 $p"; done ;;
    2)
      read -rp "规则编号: " n
      [[ $n =~ ^[0-9]+$ ]] || return 1
      rule=$(ufw status numbered | grep -E "^\[ *$n\]") || { err "没有编号 $n"; return 1; }
      for sp in $(ssh_ports); do
        if [[ $rule =~ \]\ +$sp(/tcp)?\  && $rule == *ALLOW* ]]; then
          warn "这是 SSH 端口 $sp 的放行规则，删除后可能无法连接！"
          confirm "仍然删除？" N || return
        fi
      done
      echo "    $rule"
      confirm "删除该规则？" Y && ufw --force delete "$n" >/dev/null && ok "已删除" ;;
    3)
      read -rp "端口（如 8080 或 8080/tcp）: " p
      valid_port_spec "$p" || return 1
      read -rp "允许的来源 IP / 网段: " ip
      valid_ip "$ip" || { err "IP 格式不对"; return 1; }
      sp=${p%%/*}
      if [[ $p == */* ]]; then
        ufw allow from "$ip" to any port "$sp" proto "${p#*/}" >/dev/null
      else
        ufw allow from "$ip" to any port "$sp" >/dev/null
      fi && ok "已允许 $ip 访问 $p"
      warn "若之前有对所有人放行 $p 的规则，请用「删除规则」去掉，否则限制不生效" ;;
    4)
      read -rp "要封禁的 IP / 网段: " ip
      valid_ip "$ip" || { err "IP 格式不对"; return 1; }
      [[ $ip == "$(client_ip)" ]] && { err "这是你当前的登录 IP"; return 1; }
      ufw prepend deny from "$ip" >/dev/null && ok "已封禁 $ip（规则置顶）" ;;
  esac
}

# ---------- 12. Docker 端口绕过 UFW ----------
# Docker 发布的端口经 nat 表 DNAT 后走 FORWARD 链，UFW 的 INPUT 规则管不到。
# 方案同 ufw-docker：在 DOCKER-USER 链先过 ufw-user-forward（ufw route 规则），
# 再拒绝对私有网段（即容器）新建的入站连接；源为私有网段的流量放行。
docker_ufw_enabled() { grep -qF "$UFW_DOCKER_BEGIN" /etc/ufw/after.rules 2>/dev/null; }

docker_ufw_block() {
  local v=$1 fwd=ufw-user-forward deny=ufw-docker-logging-deny nets n
  if [[ $v == 6 ]]; then
    fwd=ufw6-user-forward deny=ufw6-docker-logging-deny nets="fd00::/8"
  else
    nets="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16"
  fi
  echo "$UFW_DOCKER_BEGIN"
  echo "*filter"
  echo ":$fwd - [0:0]"
  echo ":$deny - [0:0]"
  echo ":DOCKER-USER - [0:0]"
  echo "-A DOCKER-USER -j $fwd"
  for n in $nets; do echo "-A DOCKER-USER -j RETURN -s $n"; done
  echo "-A DOCKER-USER -p udp -m udp --sport 53 --dport 1024:65535 -j RETURN"
  for n in $nets; do
    echo "-A DOCKER-USER -j $deny -p tcp -m tcp --tcp-flags FIN,SYN,RST,ACK SYN -d $n"
    echo "-A DOCKER-USER -j $deny -p udp -m udp --dport 0:32767 -d $n"
  done
  echo "-A DOCKER-USER -j RETURN"
  echo "-A $deny -m limit --limit 3/min --limit-burst 10 -j LOG --log-prefix \"[UFW DOCKER BLOCK] \""
  echo "-A $deny -j DROP"
  echo "COMMIT"
  echo "$UFW_DOCKER_END"
}

# 对公网发布的容器端口，输出 "容器名 容器端口/协议 宿主机端口"
docker_published() {
  command -v docker >/dev/null || return 0
  docker ps --format '{{.Names}}|{{.Ports}}' 2>/dev/null | while IFS='|' read -r name ports; do
    tr ',' '\n' <<<"$ports" | sed 's/^ *//' | grep -- '->' | grep -vE '^(127\.|\[::1\])' |
      sed -E 's/^.*:([0-9-]+)->([0-9-]+)\/(tcp|udp)$/\2\/\3 \1/' | awk -v n="$name" 'NF==2{print n, $1, $2}'
  done | sort -u
}

# docker_route_allow <容器端口/协议> [备注]
docker_route_allow() {
  local port=${1%/*} proto=${1#*/}
  ufw route allow proto "$proto" from any to any port "${port/-/:}" comment "docker${2:+ $2}" >/dev/null &&
    ok "已对公网开放容器端口 $1"
}

setup_docker_ufw() {
  title "Docker 端口绕过 UFW 修复"
  cat <<'EOF'
  问题：docker run -p 8080:80 发布的端口不经过 UFW 的入站规则，默认对公网全开。
  修复后：容器端口默认不对公网开放；需要公开的用 ufw route allow 放行，
          注意规则写的是「容器内端口」（-p 8080:80 里的 80），不是宿主机端口。
  不受影响：容器访问外网、容器之间互访、来自内网网段的访问、只绑 127.0.0.1 的端口。
  注意：本机若做 WireGuard 等转发，从公网转发到内网网段的入站连接也会被拦。
EOF
  local c
  if docker_ufw_enabled; then
    ok "当前状态：已修复"
    echo
    ui_item 1 "开放容器端口"
    ui_item 2 "查看 / 删除已开放的端口（UFW 规则管理）"
    ui_item 3 "撤销修复"
    ui_prompt c
    case $c in
      1) docker_allow_menu ;;
      2) ufw_manage ;;
      3)
        confirm "撤销后所有发布的容器端口将重新对公网开放，继续？" N || return
        sed -i "/^$UFW_DOCKER_BEGIN\$/,/^$UFW_DOCKER_END\$/d" /etc/ufw/after.rules /etc/ufw/after6.rules
        iptables -F DOCKER-USER &>/dev/null; ip6tables -F DOCKER-USER &>/dev/null
        ufw_active && ufw reload >/dev/null
        ok "已撤销" ;;
    esac
    return
  fi
  command -v docker >/dev/null || warn "当前未安装 Docker，修复会预先生效，安装 Docker 后自动起作用"
  if [[ $(docker info -f '{{.FirewallBackend.Driver}}' 2>/dev/null) == nftables ]]; then
    err "Docker 使用 nftables 防火墙后端，没有 DOCKER-USER 链，本方案不适用"; return 1
  fi
  confirm "应用修复？" Y || return
  pkg_install ufw || return 1
  local f ts
  ts=$(date +%Y%m%d-%H%M%S)
  for f in after.rules after6.rules; do
    cp -p "/etc/ufw/$f" "$STATE_DIR/$f.$ts"
  done
  { echo; docker_ufw_block 4; } >>/etc/ufw/after.rules
  { echo; docker_ufw_block 6; } >>/etc/ufw/after6.rules
  if ufw_active; then
    if ! ufw reload >/dev/null; then
      err "UFW 重载失败，正在还原..."
      for f in after.rules after6.rules; do cp -p "$STATE_DIR/$f.$ts" "/etc/ufw/$f"; done
      ufw reload >/dev/null; return 1
    fi
    if command -v docker >/dev/null && ! iptables -S FORWARD 2>/dev/null | grep -- '-j DOCKER-USER' >/dev/null; then
      warn "FORWARD 链里没有跳转到 DOCKER-USER，请重启 Docker 后再检查：$(has_systemd && echo systemctl restart docker || echo rc-service docker restart)"
    fi
    ok "已修复（原文件备份在 $STATE_DIR）"
  else
    ok "已写入规则，UFW 启用后生效"
  fi
  docker_allow_menu
}

docker_allow_menu() {
  local list=() i n k name cport hport
  mapfile -t list < <(docker_published)
  if ((${#list[@]})); then
    info "当前对外发布的容器端口："
    for i in "${!list[@]}"; do
      read -r name cport hport <<<"${list[$i]}"
      ui_item $((i + 1)) "$(printf '%-20s 宿主机 %-8s → 容器 %s' "$name" "$hport" "$cport")"
    done
    ui_prompt n "选择要对公网开放的编号（空格分隔，回车跳过）"
    for k in $n; do
      [[ $k =~ ^[0-9]+$ ]] && ((k >= 1 && k <= ${#list[@]})) || continue
      read -r name cport hport <<<"${list[$((k - 1))]}"
      docker_route_allow "$cport" "$name"
    done
  fi
  read -rp "手动开放容器端口（如 80/tcp 443/udp，空格分隔，回车跳过）: " n
  for k in $n; do
    [[ $k =~ ^[0-9]+(-[0-9]+)?/(tcp|udp)$ ]] || { err "格式应为 端口/协议，忽略：$k"; continue; }
    docker_route_allow "$k"
  done
}

# ---------- 13. 自动安全更新 ----------
# 安装时间用 systemd timer drop-in 覆盖 apt 默认（apt-daily 每天两次随机、apt-daily-upgrade 06:00 随机）：
# 提前 1 小时刷新软件源，到点安装，不加随机延迟
UU_UPGRADE_DROPIN=/etc/systemd/system/apt-daily-upgrade.timer.d/server-harden.conf
UU_UPDATE_DROPIN=/etc/systemd/system/apt-daily.timer.d/server-harden.conf
# 需要重启时按设定时间重启：自建 timer，不用 unattended-upgrades 的 Automatic-Reboot-Time（只认系统时区）
UU_REBOOT_UNIT=server-harden-reboot

# 读取 timer 文件里设定的「HH:MM 时区」，未设置则无输出
uu_timer_at() {
  [[ -f $1 ]] || return 0
  awk -F'[ =]+' '/^OnCalendar=\*-\*-\*/{sub(/:00$/, "", $3); print $3, $4}' "$1"
}
uu_current_at() {
  if ((IS_ALPINE)); then cron_has apk-upgrade && au_conf_get AU_AT; else uu_timer_at "$UU_UPGRADE_DROPIN"; fi
}
uu_reboot_at() {
  if ((IS_ALPINE)); then cron_has apk-reboot && au_conf_get AU_RB; else uu_timer_at "/etc/systemd/system/$UU_REBOOT_UNIT.timer"; fi
}
# Alpine：AU_CONF 里存 "HH:MM 时区"
au_conf_get() { [[ -s $AU_CONF ]] && awk -F= -v k="$1" '$1 == k {print $2}' "$AU_CONF"; }
auto_updates_on() {
  if ((IS_ALPINE)); then cron_has apk-upgrade
  else [[ -f /etc/apt/apt.conf.d/20auto-upgrades ]] && grep -q 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/20auto-upgrades; fi
}

# 系统时区名
sys_tz() {
  local t
  t=$(timedatectl show -p Timezone --value 2>/dev/null)
  [[ -n $t ]] || t=$(cat /etc/timezone 2>/dev/null)
  [[ -n $t ]] || { t=$(readlink /etc/localtime 2>/dev/null); [[ $t == *zoneinfo/* ]] && t=${t#*zoneinfo/} || t=""; }
  echo "${t:-UTC}"
}

# ask_hhmm 提示 默认值：读入 HH:MM 到 REPLY_HHMM
ask_hhmm() {
  local v
  read -rp "$1 [$2]: " v
  v=${v:-$2}
  [[ $v =~ ^[0-9]:[0-5][0-9]$ ]] && v="0$v"
  [[ $v =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || { err "时间格式不对，如 17:00"; return 1; }
  REPLY_HHMM=$v
}

setup_auto_updates() {
  title "自动安全更新"
  pkg_install unattended-upgrades || return 1
  local cur at tz v h m rb
  cur=$(uu_current_at)
  at=${cur%% *} tz=${cur#* }
  [[ -n $cur ]] || { at=17:00 tz=""; }
  if [[ -z $tz ]]; then
    [[ -f $NOTIFY_CONF ]] && { notify_load; tz=$(notify_tz1); }
    [[ -n $tz && $tz != UTC ]] || tz=$(sys_tz)
  fi
  ask_hhmm "每天几点安装安全更新（HH:MM）" "$at" || return 1
  at=$REPLY_HHMM
  echo "  时区示例：America/Los_Angeles、Asia/Shanghai、UTC"
  read -rp "按哪个时区 [$tz]: " v
  v=${v:-$tz}
  [[ -d /usr/share/zoneinfo ]] || pkg_install tzdata || return 1
  [[ $v =~ ^[A-Za-z0-9_+/-]+$ && -f /usr/share/zoneinfo/$v ]] || { err "未知时区：$v"; return 1; }
  tz=$v
  h=$((10#${at%%:*})) m=${at#*:}
  rb=$(uu_reboot_at); rb=${rb%% *}
  if confirm "内核等更新需要重启时，是否定时自动重启？" "$([[ -n $rb ]] && echo Y || echo N)"; then
    ask_hhmm "每天几点检查并重启（HH:MM，$tz）" "${rb:-04:00}" || return 1
    rb=$REPLY_HHMM
  else
    rb=""
  fi
  if ((IS_ALPINE)); then au_apply_alpine "$at" "$tz" "$rb"; return; fi

  cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF2'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF2
  {
    echo '// 由 v（server-harden） 生成'
    echo 'Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";'
    echo 'Unattended-Upgrade::Remove-Unused-Dependencies "true";'
    echo 'Unattended-Upgrade::Automatic-Reboot "false";  // 重启由 server-harden-reboot.timer 负责'
  } >/etc/apt/apt.conf.d/52server-harden

  mkdir -p "${UU_UPGRADE_DROPIN%/*}" "${UU_UPDATE_DROPIN%/*}"
  cat >"$UU_UPGRADE_DROPIN" <<EOF2
# 由 v（server-harden） 生成：每天 $at（$tz）安装安全更新
[Timer]
OnCalendar=
OnCalendar=*-*-* $at:00 $tz
RandomizedDelaySec=0
Persistent=true
EOF2
  cat >"$UU_UPDATE_DROPIN" <<EOF2
# 由 v（server-harden） 生成：安装前 1 小时刷新软件源
[Timer]
OnCalendar=
OnCalendar=*-*-* $(printf '%02d' $(((h + 23) % 24))):$m:00 $tz
RandomizedDelaySec=10m
Persistent=true
EOF2
  if [[ -n $rb ]]; then
    cat >"/etc/systemd/system/$UU_REBOOT_UNIT.service" <<'EOF2'
# 由 v（server-harden） 生成：有待重启标记（/run/reboot-required）时才重启
# 正在进行的自动更新由 unattended-upgrades.service 关机时等待完成
[Unit]
Description=server-harden 更新后自动重启
ConditionPathExists=/run/reboot-required

[Service]
Type=oneshot
ExecStart=/bin/systemctl reboot
EOF2
    cat >"/etc/systemd/system/$UU_REBOOT_UNIT.timer" <<EOF2
# 由 v（server-harden） 生成
[Unit]
Description=server-harden 更新后自动重启（$rb $tz）

[Timer]
OnCalendar=*-*-* $rb:00 $tz
Persistent=false

[Install]
WantedBy=timers.target
EOF2
  else
    systemctl disable --now "$UU_REBOOT_UNIT.timer" &>/dev/null
    rm -f "/etc/systemd/system/$UU_REBOOT_UNIT".{service,timer}
  fi
  systemctl daemon-reload
  [[ -n $rb ]] && systemctl enable "$UU_REBOOT_UNIT.timer" &>/dev/null && systemctl restart "$UU_REBOOT_UNIT.timer" &>/dev/null
  systemctl enable unattended-upgrades apt-daily.timer apt-daily-upgrade.timer &>/dev/null
  systemctl restart apt-daily.timer apt-daily-upgrade.timer &>/dev/null
  systemctl start unattended-upgrades &>/dev/null
  ok "已开启自动安装安全更新：每天 $at（$tz）（日志：/var/log/unattended-upgrades/）"
  if [[ -n $rb ]]; then ok "需要重启时：每天 $rb（$tz）自动重启"
  else info "需要重启时不自动重启，请自行安排（状态页会提示）"; fi
  local next
  next=$(systemctl show apt-daily-upgrade.timer -p NextElapseUSecRealtime --value 2>/dev/null)
  [[ -n $next && $next != n/a ]] && info "下次执行：$next（系统时间）"
}

# Alpine 稳定分支只推安全与修复更新，apk upgrade 即相当于 Debian 的安全更新。
# crond 每天定时执行 $AU_SCRIPT；内核包更新后 /lib/modules 下没有当前内核目录，据此标记需要重启。
au_apply_alpine() {
  local at=$1 tz=$2 rb=$3
  cat >"$AU_SCRIPT" <<EOF2
#!/bin/sh
# 由 v（server-harden） 生成：Alpine 自动更新（apk upgrade），日志 $AU_LOG
#   $AU_SCRIPT          更新
#   $AU_SCRIPT reboot   有待重启标记时重启
LOG=$AU_LOG
if [ "\${1:-}" = reboot ]; then
  [ -f /run/reboot-required ] || exit 0
  echo "== \$(date '+%F %T') 自动重启" >>"\$LOG"
  exec reboot
fi
[ -f "\$LOG" ] && [ "\$(wc -c <"\$LOG")" -gt 1048576 ] && tail -n 2000 "\$LOG" >"\$LOG.tmp" && mv -f "\$LOG.tmp" "\$LOG"
{
  echo "== \$(date '+%F %T')"
  apk update -q && apk upgrade --no-progress
  r=\$(uname -r)
  # 容器里通常没有 /lib/modules，不判断
  if [ -n "\$(ls /lib/modules 2>/dev/null)" ] && [ ! -d "/lib/modules/\$r" ]; then
    echo "内核已更新（当前运行 \$r），需要重启"
    touch /run/reboot-required
    echo linux >/run/reboot-required.pkgs
  fi
} >>"\$LOG" 2>&1
EOF2
  chmod 700 "$AU_SCRIPT"
  printf 'AU_AT=%s %s\nAU_RB=%s\n' "$at" "$tz" "${rb:+$rb $tz}" >"$AU_CONF"
  cron_set apk-upgrade "$(cron_daily_at "$at" "$tz" "$AU_SCRIPT")"
  if [[ -n $rb ]]; then
    cron_set apk-reboot "$(cron_daily_at "$rb" "$tz" "$AU_SCRIPT reboot")"
  else
    cron_set apk-reboot ""
  fi
  ok "已开启自动更新：每天 $at（$tz）apk upgrade（日志：$AU_LOG）"
  if [[ -n $rb ]]; then ok "内核更新需要重启时：每天 $rb（$tz）自动重启"
  else info "需要重启时不自动重启，请自行安排（状态页会提示）"; fi
  info "Alpine 不会在升级后自动重启服务，sshd / nginx 等更新后建议择机 rc-service <服务> restart"
}

# ---------- 14. sysctl ----------
# Alpine 开机由 OpenRC 的 sysctl 服务加载 /etc/sysctl.d，部分镜像（尤其 LXC）没加进 boot 运行级别
sysctl_persist() {
  ((IS_ALPINE)) || return 0
  rc-service --exists sysctl 2>/dev/null && ! svc_enabled sysctl && svc_enable sysctl boot
  return 0
}

setup_sysctl() {
  title "内核网络参数加固"
  cat <<'EOF'
  SYN Cookies、反向路径过滤(宽松模式)、禁止 ICMP 重定向与源路由、忽略广播 ping、
  记录异常包、限制内核指针/dmesg 访问。不修改 ip_forward，不影响代理 / WireGuard / Docker。
EOF
  confirm "应用？" Y || return
  cat >"$SYSCTL_FILE" <<'__TPL__'
# 由 v（server-harden） 生成
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_rfc1337 = 1
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
net.ipv4.conf.all.log_martians = 1
net.ipv4.conf.default.log_martians = 1
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
fs.suid_dumpable = 0
__TPL__
  local out
  out=$(sysctl -p "$SYSCTL_FILE" 2>&1 >/dev/null)
  if [[ -n $out ]]; then
    warn "部分参数未生效（OpenVZ/LXC 等容器虚拟化常见，可忽略）："
    sed 's/^/    /' <<<"$out"
  fi
  sysctl_persist
  ok "已写入 $SYSCTL_FILE"
}

# ---------- 15. Telegram 通知 ----------
# 所有推送由 $NOTIFY_SCRIPT 完成，配置在 $NOTIFY_CONF：
#   SSH 登录：pam_exec 调用后立即转入后台，不拖慢登录；显示所用公钥备注、新来源 IP、密码登录告警
#   异常告警：systemd 定时器每 5 分钟跑一次（毫秒级，最低优先级，不写日志），状态变化才推送
#   开机通知：oneshot 单元，关机时记标记，开机时据此判断上次是否正常关机
#   每日摘要：定时器按第一个显示时区的固定时间静音推送（负载、流量、SSH、封禁、更新、服务、证书）
# 时间按 TG_TZ 显示，可设多个时区（不同用户看各自的时间）。
notify_enabled() { [[ -x $NOTIFY_SCRIPT && -s $NOTIFY_CONF ]]; }

# 第一个显示时区：每日摘要按它定时（未设置时与推送时间一致，用 UTC）
notify_tz1() { local t=${TG_TZ:-UTC}; echo "${t%% *}"; }

notify_load() {
  TG_TOKEN="" TG_CHAT="" TG_ALIAS="" TG_TZ="" TG_LOGIN=1 TG_QUIET_KNOWN=1 TG_ALERT=0 TG_BOOT=0
  TG_UNITS="" TG_QUOTA_GB=0 TG_BILL_DAY=1 TG_QUOTA_MODE=sum TG_DAILY=0 TG_DAILY_AT=09:00
  TG_XR=0 TG_XR_LOG="" TG_XR_LOGSET=0 TG_XR_SKIP="" TG_XR_DST=300 TG_XR_PORTS=100 TG_XR_BLOCK=20 TG_XR_SRC=5 TG_XR_GB=10
  # shellcheck disable=SC1090
  [[ -s $NOTIFY_CONF ]] && . "$NOTIFY_CONF"
}

notify_save() {
  (umask 077; printf 'TG_TOKEN=%q\nTG_CHAT=%q\nTG_ALIAS=%q\nTG_TZ=%q\nTG_LOGIN=%q\nTG_QUIET_KNOWN=%q\nTG_ALERT=%q\nTG_BOOT=%q\nTG_UNITS=%q\nTG_QUOTA_GB=%q\nTG_BILL_DAY=%q\nTG_QUOTA_MODE=%q\nTG_DAILY=%q\nTG_DAILY_AT=%q\n' \
    "$TG_TOKEN" "$TG_CHAT" "$TG_ALIAS" "$TG_TZ" "$TG_LOGIN" "$TG_QUIET_KNOWN" "$TG_ALERT" "$TG_BOOT" \
    "$TG_UNITS" "$TG_QUOTA_GB" "$TG_BILL_DAY" "$TG_QUOTA_MODE" "$TG_DAILY" "$TG_DAILY_AT" >"$NOTIFY_CONF"
   printf 'TG_XR=%q\nTG_XR_LOG=%q\nTG_XR_LOGSET=%q\nTG_XR_SKIP=%q\nTG_XR_DST=%q\nTG_XR_PORTS=%q\nTG_XR_BLOCK=%q\nTG_XR_SRC=%q\nTG_XR_GB=%q\n' \
    "$TG_XR" "$TG_XR_LOG" "$TG_XR_LOGSET" "$TG_XR_SKIP" "$TG_XR_DST" "$TG_XR_PORTS" "$TG_XR_BLOCK" "$TG_XR_SRC" "$TG_XR_GB" >>"$NOTIFY_CONF")
  chmod 600 "$NOTIFY_CONF"   # 含 token；umask 只影响新建文件
}

# tg_send <文本>：配置 Bot 时验证 token / chat id 用（token 经 stdin 传给 curl）
tg_send() {
  curl -fsS --max-time 10 -K - -o /dev/null \
    --data-urlencode "chat_id=$TG_CHAT" --data-urlencode "text=$1" \
    <<<"url = \"https://api.telegram.org/bot$TG_TOKEN/sendMessage\""
}

notify_helper() {
  echo '#!/bin/bash'
  echo '# 由 v（server-harden） 生成：Telegram 通知（SSH 登录 / 异常告警 / 开机），请用菜单修改'
  printf 'CONF=%q\nSTATE=%q\nIS_ALPINE=%q\nXUI_DB=%q\n' "$NOTIFY_CONF" "$NOTIFY_STATE" "$IS_ALPINE" "$XUI_DB"
  # 与主脚本共用：日志读取、服务状态
  declare -f has_systemd syslog_files ssh_log svc_logs
  cat <<'__TPL__'
set -u
umask 077

# 消息头用的主机名：有备注名用备注名
host() { echo "${TG_ALIAS:-$(hostname)}"; }

# fmt_time [时间戳]：按 TG_TZ（可多个）各显示一行
fmt_time() {
  local ts=${1:-$(date +%s)} z out=""
  for z in ${TG_TZ:-UTC}; do
    out+="${out:+$'\n'　 }$(TZ=$z date -d "@$ts" '+%F %T') ${z##*/} (UTC$(TZ=$z date -d "@$ts" +%:z))"
  done
  echo "$out"
}

fmt_dur() {
  local s=$1
  if ((s >= 86400)); then echo "$((s / 86400)) 天 $((s % 86400 / 3600)) 小时"
  elif ((s >= 3600)); then echo "$((s / 3600)) 小时 $((s % 3600 / 60)) 分"
  else echo "$((s / 60)) 分钟"; fi
}

fmt_gb() { awk -v b="$1" 'BEGIN{printf "%.2f GB", b / 1e9}'; }

# ---------- 发送 ----------
# 消息写法（纯文本 + 几个标记，send 统一转成 Telegram HTML，其余内容全部转义）：
#   第一行是标题（加粗）；单独一行 -- 是分隔线；## 开头是小节标题（加粗）；`…` 是等宽（点按可复制）
readonly SEP='━━━━━━━━━━━━━━━━'
tg_html() {
  sed -e 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g' -e '1s/.*/<b>&<\/b>/' -e "s/^--\$/$SEP/" \
    -e 's/^## \(.*\)/<b>\1<\/b>/' -e 's/`\([^`]\{1,\}\)`/<code>\1<\/code>/g' <<<"$1"
}
tg_plain() { sed -e "s/^--\$/$SEP/" -e 's/^## //' -e 's/`\([^`]\{1,\}\)`/\1/g' <<<"$1"; }

# tg_post <文本> [parse_mode] [silent]：token 经 stdin 传给 curl，不出现在进程列表
tg_post() {
  curl -fsS --max-time 10 --retry 2 -K - -o /dev/null \
    --data-urlencode "chat_id=$TG_CHAT" --data-urlencode "text=$1" \
    ${2:+--data parse_mode=$2} ${3:+--data disable_notification=true} --data disable_web_page_preview=true \
    <<<"url = \"https://api.telegram.org/bot$TG_TOKEN/sendMessage\"" 2>/dev/null
}

# send <文本> [silent]：HTML 发送失败（如内容里有意外字符）时退回纯文本
send() { tg_post "$(tg_html "$1")" HTML "${2:-}" || tg_post "$(tg_plain "$1")" "" "${2:-}"; }

# ---------- 状态（key=value） ----------
declare -A S
st_load() {
  local k v
  [[ -r $STATE/monitor.state ]] || return 0
  while IFS='=' read -r k v; do [[ -n $k ]] && S[$k]=$v; done <"$STATE/monitor.state"
}
st_save() {
  local k
  for k in "${!S[@]}"; do printf '%s=%s\n' "$k" "${S[$k]}"; done >"$STATE/monitor.state.new" &&
    mv -f "$STATE/monitor.state.new" "$STATE/monitor.state"
}

# ---------- SSH 登录 ----------
# sshd 在打开 PAM 会话时总会导出 SSH_AUTH_INFO_0（认证方式 + 所用公钥），拿不到时退回日志
login_bg() {
  local ip=${PAM_RHOST:-?} user=${PAM_USER:-?} info=${SSH_AUTH_INFO_0:-} now methods line fp="" name="" home
  local mtext kind hdr known=0 silent=""
  now=$(date +%s)
  if [[ -n $info ]]; then
    methods=$(awk 'NF {print $1}' <<<"$info" | paste -sd, -)
    line=$(grep -m1 '^publickey ' <<<"$info")
    [[ -n $line ]] && fp=$(ssh-keygen -lf - <<<"${line#publickey }" 2>/dev/null | awk '{print $2}')
  else
    sleep 1
    line=$(journalctl -t sshd -t sshd-session --since "-2min" -o cat -q 2>/dev/null |
      grep '^Accepted ' | grep -F " from $ip " | tail -n 1)
    methods=$(awk '{print $2}' <<<"$line")
    fp=$(grep -o 'SHA256:[^ ]*' <<<"$line")
  fi
  if [[ -n $fp ]]; then
    home=$(getent passwd "$user" | cut -d: -f6)
    name=$(ssh-keygen -lf "$home/.ssh/authorized_keys" 2>/dev/null |
      awk -v f="$fp" '$2 == f {$1 = $2 = $NF = ""; gsub(/^ +| +$/, ""); print; exit}')
  fi
  case $methods in
    publickey) mtext="公钥「${name:-无备注}」${fp:+ ${fp:0:19}…}" ;;
    *password*) mtext="密码 🚨（本机应只用密钥，确认是否本人）" ;;
    keyboard-interactive*) mtext="键盘交互（密码 / OTP）" ;;
    "") mtext="未知" ;;
    *) mtext=$methods ;;
  esac
  [[ ${PAM_TTY:-} == */* ]] && kind="交互终端" || kind="无终端（sftp / scp / 远程命令）"

  # 常用 IP：最近 50 个登录来源
  awk -v ip="$ip" '$1 == ip {f = 1} END {exit !f}' "$STATE/known-ips" 2>/dev/null && known=1
  { awk -v ip="$ip" '$1 != ip' "$STATE/known-ips" 2>/dev/null; echo "$ip $now"; } |
    sort -k2,2n | tail -n 50 >"$STATE/known-ips.new" && mv -f "$STATE/known-ips.new" "$STATE/known-ips"

  hdr="🔐 SSH 登录 · $(host)"
  if [[ $methods == *password* ]]; then hdr="🚨 SSH 密码登录 · $(host)"
  elif ((known)) && [[ ${TG_QUIET_KNOWN:-1} == 1 ]]; then silent=1; fi
  send "$hdr
--
👤 用户　\`$user\`
🌍 来源　\`$ip\`$( ((known)) && echo "（常用）" || echo "  ⚠️ 新来源")
🔑 方式　$mtext
💻 会话　$kind
--
🕐 $(fmt_time "$now")" $silent
}

# ---------- 异常告警（定时器每 5 分钟） ----------
# 只在状态变化时推送，恢复时也推送；发送失败不记状态，下次重试

# 监控的服务中已启用的，每行 "名称|ActiveState"（一次 systemctl 调用）
svc_list() {
  local -a units=()
  local u
  if ! has_systemd; then
    # OpenRC：加入了运行级别的算已启用；status 返回 0 运行、32 崩溃
    local enabled
    enabled=" $(rc-update show 2>/dev/null | awk -F'|' '{gsub(/[ \t]/, "", $1); printf "%s ", $1}')"
    for u in landing x-ui easytier nginx fail2ban docker ${TG_UNITS:-}; do
      u=${u%.service}
      [[ $enabled == *" $u "* ]] || continue
      rc-service "$u" status &>/dev/null
      case $? in 0) echo "$u|active" ;; 32) echo "$u|failed" ;; *) echo "$u|inactive" ;; esac
    done
    lc_state
    return 0
  fi
  for u in landing x-ui easytier nginx fail2ban docker ${TG_UNITS:-}; do units+=("${u%.service}.service"); done
  systemctl show -p Id -p ActiveState -p UnitFileState "${units[@]}" 2>/dev/null |
    awk -F= '/^Id=/ {id = $2} /^ActiveState=/ {a = $2} /^UnitFileState=/ {f = $2}
             /^$/ {if (f == "enabled") print id "|" a; id = a = f = ""}
             END {if (f == "enabled") print id "|" a}' | sed 's/\.service|/|/'
  lc_state
}

# 商家 LazyCat 多出口代理（/usr/local/bin/proxy 菜单）：不是系统服务，由 `proxy -watchdog`
# 拉起核心 pproxy，建 tun 网卡 cat0。三者都在才算运行；装了才输出一行 "lazycat-proxy|状态"
readonly LC_DIR=/opt/.lazycat
lc_state() {
  [[ -x $LC_DIR/pproxy ]] || return 0
  local pid bad=()
  pid=$(cat "$LC_DIR/dog.pid" 2>/dev/null)
  [[ $pid =~ ^[0-9]+$ ]] && { tr '\0' ' ' <"/proc/$pid/cmdline"; } 2>/dev/null | grep -q -- ' -watchdog' || bad+=(看门狗)
  pgrep -x pproxy >/dev/null || bad+=(pproxy)
  [[ -e /sys/class/net/cat0 ]] || bad+=(cat0)
  if ((${#bad[@]})); then echo "lazycat-proxy|已停止（缺 ${bad[*]}）"; else echo "lazycat-proxy|active"; fi
}

chk_services() {
  local u act logs
  while IFS='|' read -r u act; do
    if [[ $act == active ]]; then
      S[svcn_$u]=0
      if [[ -n ${S[svcd_$u]:-} ]]; then
        send "✅ 服务恢复 · $(host)
--
⚙️ \`$u\` 已恢复运行
⏱ 中断约 $(fmt_dur $((NOW - S[svcd_$u])))
--
🕐 $(fmt_time "$NOW")" && unset "S[svcd_$u]"
      fi
    else
      S[svcn_$u]=$((${S[svcn_$u]:-0} + 1))
      if ((S[svcn_$u] >= 2)) && [[ -z ${S[svcd_$u]:-} ]]; then
        if [[ $u == lazycat-proxy ]]; then
          logs="节点：$(head -c 100 "$LC_DIR/current_node" 2>/dev/null || echo ?)
$(tail -n 3 "$LC_DIR/proxy.log" 2>/dev/null | cut -c1-200)
用 proxy 菜单重新启动；重启机器后它不会自动恢复"
        else
          logs=$(if has_systemd; then journalctl -u "$u" -n 5 -o cat -q --no-pager 2>/dev/null; else svc_logs "$u" 5; fi | cut -c1-200)
        fi
        send "🔴 服务异常 · $(host)
--
⚙️ 服务　\`$u\`
❌ 状态　$act（连续 2 次检测）
--
## 📜 最近日志
$(tr -d '`' <<<"${logs:-（无）}")
--
🕐 $(fmt_time "$NOW")" && S[svcd_$u]=$((NOW - 300))
      fi
    fi
  done < <(svc_list)
}

chk_disk() {
  local pct avail mnt key
  while read -r pct avail mnt; do
    key="disk_${mnt//[^A-Za-z0-9]/_}"
    if ((pct >= 90)) && [[ -z ${S[$key]:-} ]]; then
      send "🟠 磁盘空间不足 · $(host)
--
💽 \`$mnt\` 已用 $pct%
📦 剩余 $(fmt_gb $((avail * 1024)))
--
🕐 $(fmt_time "$NOW")" && S[$key]=1
    elif ((pct < 85)) && [[ -n ${S[$key]:-} ]]; then
      send "✅ 磁盘空间恢复 · $(host)
--
💽 \`$mnt\` 已用 $pct%
--
🕐 $(fmt_time "$NOW")" && unset "S[$key]"
    fi
  done < <(df -P -l -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null |
    awk 'NR > 1 {sub(/%/, "", $5); print $5, $4, $6}')
}

chk_mem() {
  local total avail pct top
  read -r total avail < <(awk '/^MemTotal:/ {t = $2} /^MemAvailable:/ {a = $2} END {print t, a}' /proc/meminfo)
  ((total > 0)) || return 0
  pct=$((avail * 100 / total))
  if ((pct < 5)); then
    S[memn]=$((${S[memn]:-0} + 1))
    if ((S[memn] >= 2)) && [[ -z ${S[memd]:-} ]]; then
      top=$(ps -eo rss=,comm= --sort=-rss 2>/dev/null | head -n 3 | awk '{printf "▫️ %s　%d MB\n", $2, $1 / 1024}')
      send "🟠 内存不足 · $(host)
--
🧠 可用 $((avail / 1024)) MB / 共 $((total / 1024)) MB（$pct%）
⏱ 已持续 10 分钟
--
## 📊 占用最高
$top
--
🕐 $(fmt_time "$NOW")" && S[memd]=1
    fi
  else
    S[memn]=0
    if ((pct >= 10)) && [[ -n ${S[memd]:-} ]]; then
      send "✅ 内存恢复 · $(host)
--
🧠 可用 $((avail / 1024)) MB（$pct%）
--
🕐 $(fmt_time "$NOW")" && unset "S[memd]"
    fi
  fi
}

# 流量：自己累计 /proc/net/dev（重启后计数器归零也能接上），按账单日分期；
# tot_rx / tot_tx 永不清零，每日摘要用它算两次摘要之间的流量
tr_on() { ((${TG_QUOTA_GB:-0} > 0)) || [[ ${TG_DAILY:-0} == 1 ]]; }
tr_period() {
  local bd=${TG_BILL_DAY:-1}
  if (($(date +%-d) >= bd)); then date +%Y-%m; else date -d "$(date +%Y-%m-15) -1 month" +%Y-%m; fi
}
tr_reset_date() {
  local bd=${TG_BILL_DAY:-1}
  if (($(date +%-d) >= bd)); then date -d "$(date +%Y-%m-01) +1 month +$((bd - 1)) days" +%F
  else date -d "$(date +%Y-%m-01) +$((bd - 1)) days" +%F; fi
}
tr_raw() {  # 按计费方式算本期原始用量
  local rx=${S[tr_rx]:-0} tx=${S[tr_tx]:-0}
  case ${TG_QUOTA_MODE:-sum} in
    out) echo "$tx" ;;
    max) echo $((rx > tx ? rx : tx)) ;;
    *) echo $((rx + tx)) ;;
  esac
}
tr_used() { echo $((${S[tr_base]:-0} + $(tr_raw))); }

tr_update() {
  local dev rx tx period drx dtx
  dev=$(ip route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
  [[ -n $dev ]] || return 1
  read -r rx tx < <(awk -v d="$dev" '{sub(/^ +/, ""); split($0, a, ":"); if (a[1] == d) {split(a[2], f, " "); print f[1], f[9]}}' /proc/net/dev)
  [[ -n ${rx:-} ]] || return 1
  period=$(tr_period)
  if [[ ${S[tr_period]:-} != "$period" ]]; then
    if [[ -n ${S[tr_period]:-} ]]; then
      send "📊 流量账期结算 · $(host)
--
📅 上期　${S[tr_period]}
📦 用量　$(fmt_gb "$(tr_used)")$( ((${TG_QUOTA_GB:-0} > 0)) && echo " / ${TG_QUOTA_GB} GB")
--
🕐 $(fmt_time "$NOW")" silent
    fi
    S[tr_period]=$period S[tr_rx]=0 S[tr_tx]=0 S[tr_base]=0 S[tr_lvl]=0
  fi
  if [[ ${S[tr_dev]:-} == "$dev" ]]; then
    drx=$((rx >= S[tr_lrx] ? rx - S[tr_lrx] : rx))
    dtx=$((tx >= S[tr_ltx] ? tx - S[tr_ltx] : tx))
    S[tr_rx]=$((S[tr_rx] + drx)) S[tr_tx]=$((S[tr_tx] + dtx))
    S[tot_rx]=$((${S[tot_rx]:-0} + drx)) S[tot_tx]=$((${S[tot_tx]:-0} + dtx))
  fi
  S[tr_dev]=$dev S[tr_lrx]=$rx S[tr_ltx]=$tx
  if [[ -s $STATE/traffic-calibrate ]]; then
    S[tr_base]=$(($(<"$STATE/traffic-calibrate") - $(tr_raw)))
    rm -f "$STATE/traffic-calibrate"
  fi
}

chk_traffic() {
  ((${TG_QUOTA_GB:-0} > 0)) || return 0
  tr_update || return 0
  local used quota pct lvl=0
  used=$(tr_used) quota=$((TG_QUOTA_GB * 1000000000))
  pct=$((used * 100 / quota))
  if ((pct >= 100)); then lvl=100; elif ((pct >= 95)); then lvl=95; elif ((pct >= 80)); then lvl=80; fi
  if ((lvl > ${S[tr_lvl]:-0})); then
    send "$( ((lvl >= 100)) && echo 🔴 || echo 🟠) 流量已用 $pct% · $(host)
--
📦 本期　$(fmt_gb "$used") / ${TG_QUOTA_GB} GB
🔄 重置　$(tr_reset_date)
--
🕐 $(fmt_time "$NOW")" && S[tr_lvl]=$lvl
  fi
}

# 证书：每天查一次，剩余不足 14 天提醒（certbot 本应自动续期，提醒即续期失败）
chk_certs() {
  ((NOW - ${S[cert_ts]:-0} >= 86400)) || return 0
  S[cert_ts]=$NOW
  local f name end endts left key
  for f in /etc/letsencrypt/live/*/fullchain.pem; do
    [[ -r $f ]] || continue
    name=${f%/fullchain.pem}; name=${name##*/}
    end=$(openssl x509 -enddate -noout -in "$f" 2>/dev/null | cut -d= -f2)
    endts=$(date -d "$end" +%s 2>/dev/null) || continue
    left=$(((endts - NOW) / 86400))
    key="cert_${name//[^A-Za-z0-9]/_}"
    if ((left < 14)) && [[ ${S[$key]:-} != "$endts" ]]; then
      send "🟠 证书即将过期 · $(host)
--
🔒 \`$name\`
⏳ 剩 $left 天（$(fmt_time "$endts" | head -n 1) 到期）
--
💡 certbot 自动续期可能失败，检查：
\`certbot renew --dry-run\`
--
🕐 $(fmt_time "$NOW")" && S[$key]=$endts
    fi
  done
}

# ---------- 3x-ui 代理用户滥用监控（只告警） ----------
# 每次检查读 Xray 访问日志里上次之后新增的部分，按用户（客户端 email）统计；流量取 3x-ui 的 client_traffics。
# 3x-ui 每天清空访问日志、超过 64 MB 时截断：文件变小或 inode 变了就从头读。
readonly XR_COOL=21600      # 同一用户同一类告警 6 小时内只推一次
readonly XR_MAXREAD=33554432  # 单次最多读 32 MB（定时器停过很久时只看最近的）

xr_key() { echo "${1//[^A-Za-z0-9_.@-]/_}"; }
xr_skip() { [[ " ${XR_SKIP:-} " == *" $1 "* ]]; }

# 不监控的用户：配置里的名单 + 3x-ui 里备注含 #self 的客户端（每次检查现查，面板里改了立即生效）
xr_skip_list() {
  local self=""
  [[ -r ${XUI_DB:-} ]] && self=$(sqlite3 -readonly -cmd '.timeout 5000' "$XUI_DB" \
    "SELECT email FROM clients WHERE comment LIKE '%#self%';" 2>/dev/null | paste -sd' ')
  printf '%s\n' ${TG_XR_SKIP:-} $self | sort -u | paste -sd' '
}
xr_cooling() { ((NOW - ${S[xra_${2}_$(xr_key "$1")]:-0} < XR_COOL)); }

# 算出上次检查以来新增的日志范围（XR_FROM 起 XR_LEN 字节）；首次只记下位置，不回看旧日志。
# 必须在当前 shell 里调用（要更新状态），不能放进管道 / 进程替换
xr_range() {
  local log=${TG_XR_LOG:-} size ino pino=${S[xr_ino]:-} poff=${S[xr_off]:-}
  XR_FROM=0 XR_LEN=0
  [[ -n $log && -r $log ]] || return 0
  read -r size ino < <(stat -c '%s %i' "$log" 2>/dev/null) || return 0
  [[ $size =~ ^[0-9]+$ ]] || return 0
  S[xr_off]=$size S[xr_ino]=$ino
  [[ -n $poff ]] || return 0
  [[ $pino == "$ino" ]] && ((size >= poff)) || poff=0
  ((size - poff > XR_MAXREAD)) && poff=$((size - XR_MAXREAD))
  XR_FROM=$poff XR_LEN=$((size - poff))
}

# 访问日志行：<时间> from [tcp:]源IP:端口 accepted|rejected tcp:目标:端口 [入站 >>|->|==> 出站] email: 用户
# 每个用户输出一行：用户 连接数 来源IP数 目标端口数 目标IP数 被拦次数 常见端口 被拦端口 被拦示例
xr_scan() {
  awk -v skip=" ${XR_SKIP:-} " '
    function top(e, arr, keys,   k, p, best, bv, out, n, i, used) {
      out = ""
      for (n = 0; n < 5; n++) {
        best = ""; bv = 0
        for (i = 1; i <= keys[e]; i++) {
          p = KL[e, i]
          if (((e, p) in arr) && arr[e, p] > bv && !((e, p) in used)) { best = p; bv = arr[e, p] }
        }
        if (best == "") break
        used[e, best] = 1
        out = out (out == "" ? "" : " ") best "×" bv
      }
      return out
    }
    {
      i = index($0, " email: "); if (!i) next
      e = substr($0, i + 8); sub(/[ \t\r].*$/, "", e)
      if (e == "" || index(skip, " " e " ")) next
      for (f = 1; f < NF; f++) if ($f == "from") break
      if (f + 3 > NF) next
      src = $(f + 1); st = $(f + 2); dst = $(f + 3)
      sub(/^(tcp|udp):/, "", src); sub(/:[0-9]+$/, "", src); gsub(/[\[\]]/, "", src)
      sub(/^(tcp|udp):/, "", dst)
      port = dst; sub(/^.*:/, "", port)
      host = dst; sub(/:[0-9]+$/, "", host); gsub(/[\[\]]/, "", host)
      out = ""; b = index($0, " ["); if (b) { d = substr($0, b + 2); c = index(d, "]"); if (c) { d = substr(d, 1, c - 1); n = split(d, a, " "); out = a[n] } }
      if (!(e in N)) { U[++nu] = e }
      N[e]++
      if (!((e, src) in SS)) { SS[e, src] = 1; NS[e]++ }
      if (!((e, port) in PC)) { NP[e]++; KL[e, NP[e]] = port }
      PC[e, port]++
      if (host ~ /^[0-9.]+$/ || host ~ /:/) if (!((e, host) in HS)) { HS[e, host] = 1; NH[e]++ }
      if (st == "rejected" || out == "blocked") { NB[e]++; BC[e, port]++; if (!(e in BX)) BX[e] = dst }
    }
    END {
      for (j = 1; j <= nu; j++) {
        e = U[j]
        printf "%s\t%d\t%d\t%d\t%d\t%d\t%s\t%s\t%s\n", e, N[e], NS[e], NP[e], NH[e], NB[e], top(e, PC, NP), top(e, BC, NP), BX[e]
      }
    }'
}

chk_xray() {
  local -A msg=() kinds=()
  local e n ns np nh nb tp bp bx used last k t mins XR_FROM XR_LEN XR_SKIP
  XR_SKIP=$(xr_skip_list)
  xr_range
  while IFS=$'\t' read -r e n ns np nh nb tp bp bx; do
    [[ -n $e && $n =~ ^[0-9]+$ ]] || continue
    if ((nh >= ${TG_XR_DST:-300} || np >= ${TG_XR_PORTS:-100})) && ! xr_cooling "$e" scan; then
      msg[$e]+="## 🔍 疑似扫描
🔗 $n 个连接 · $nh 个目标 IP · $np 个端口
🎯 常见端口　\`$tp\`
--
"; kinds[$e]+=" scan"
    fi
    if ((nb >= ${TG_XR_BLOCK:-20})) && ! xr_cooling "$e" block; then
      msg[$e]+="## ⛔ 撞到拦截规则 $nb 次
🧱 BT / 邮件端口 / 内网等
🎯 端口　\`$bp\`
📝 例　\`$bx\`
--
"; kinds[$e]+=" block"
    fi
    if ((ns >= ${TG_XR_SRC:-5})) && ! xr_cooling "$e" src; then
      msg[$e]+="## 👥 来源 IP $ns 个
💬 链接可能被分享 / 转卖
--
"; kinds[$e]+=" src"
    fi
  done < <(((XR_LEN > 0)) && tail -c +$((XR_FROM + 1)) "$TG_XR_LOG" 2>/dev/null | head -c "$XR_LEN" | xr_scan)

  # 流量：与上次检查比的增量（3x-ui 重置流量后变小，只更新基准）
  mins=$(((NOW - ${S[xr_tts]:-$((NOW - 300))}) / 60)); ((mins < 1)) && mins=1
  S[xr_tts]=$NOW
  if ((${TG_XR_GB:-0} > 0)) && [[ -r ${XUI_DB:-} ]]; then
    while IFS=$'\t' read -r e used; do
      [[ -n $e && $used =~ ^[0-9]+$ ]] || continue
      xr_skip "$e" && continue
      k="xrt_$(xr_key "$e")"; last=${S[$k]:-}
      S[$k]=$used
      [[ -n $last ]] && ((used >= last && used - last >= TG_XR_GB * 1000000000)) || continue
      xr_cooling "$e" gb && continue
      msg[$e]+="## 📈 流量异常
📦 $mins 分钟内 $(fmt_gb $((used - last)))
--
"; kinds[$e]+=" gb"
    done < <(sqlite3 -readonly -cmd '.timeout 5000' -separator $'\t' "$XUI_DB" \
      'SELECT email, COALESCE(up, 0) + COALESCE(down, 0) FROM client_traffics;' 2>/dev/null)
  fi

  for e in "${!msg[@]}"; do
    send "⚠️ 代理用户异常 · $(host)
--
👤 用户　\`$e\`
--
${msg[$e]}🕐 $(fmt_time "$NOW")" || continue
    for t in ${kinds[$e]}; do S[xra_${t}_$(xr_key "$e")]=$NOW; done
  done
}

# 定时器入口：开了告警就全查；只开每日摘要时只累计流量
check() {
  NOW=$(date +%s)
  st_load
  if [[ ${TG_ALERT:-0} == 1 ]]; then
    chk_services
    chk_disk
    chk_mem
    if ((${TG_QUOTA_GB:-0} > 0)); then chk_traffic; elif tr_on; then tr_update; fi
    chk_certs
  elif tr_on; then
    tr_update
  fi
  [[ ${TG_XR:-0} == 1 ]] && chk_xray
  st_save
}

# ---------- 每日摘要（静音推送） ----------
daily() {
  NOW=$(date +%s)
  st_load
  tr_on && tr_update
  local up l1 l5 l15 mt ma st sf j fails oks nf nfi nok okips cur tot apt upd sec uu nuu svc certs msg
  local f name end left
  up=$(cut -d. -f1 /proc/uptime)
  read -r l1 l5 l15 _ </proc/loadavg
  read -r mt ma st sf < <(awk '/^MemTotal:/ {t = $2} /^MemAvailable:/ {a = $2} /^SwapTotal:/ {s = $2} /^SwapFree:/ {f = $2}
                               END {print t, a, s, f}' /proc/meminfo)
  msg="📋 每日摘要 · $(host)
--
## 🖥 系统
⏱ 运行　$(fmt_dur "$up")
📈 负载　$l1 / $l5 / $l15（$(nproc) 核）
🧠 内存　$(((mt - ma) / 1024)) / $((mt / 1024)) MB（$(((mt - ma) * 100 / mt))%）$( ((st > 0)) && echo " · Swap $(((st - sf) / 1024)) / $((st / 1024)) MB")
$(df -P -l -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null |
    awk 'NR > 1 {printf "💽 磁盘　%s %s（剩 %.1f GB）\n", $6, $5, $4 * 1024 / 1e9}')"

  # 流量：两次摘要之间 + 本期累计
  if tr_on && [[ -n ${S[tr_period]:-} ]]; then
    msg+="
--
## 🌐 流量"
    if [[ -n ${S[d_tot_rx]:-} ]]; then
      msg+="
⬇️ 入　$(fmt_gb $((S[tot_rx] - S[d_tot_rx])))　⬆️ 出　$(fmt_gb $((S[tot_tx] - S[d_tot_tx])))（自上次摘要）"
    else
      msg+="
🆕 从本次起统计每日用量"
    fi
    if ((${TG_QUOTA_GB:-0} > 0)); then
      msg+="
📅 本期　$(fmt_gb "$(tr_used)") / ${TG_QUOTA_GB} GB（$(($(tr_used) * 100 / (TG_QUOTA_GB * 1000000000)))%）
🔄 重置　$(tr_reset_date)"
    else
      msg+="
📅 本月　$(fmt_gb "$(tr_used)")"
    fi
  fi

  # SSH：近 24 小时失败 / 成功
  j=$(ssh_log 86400 | cut -d' ' -f2-)
  fails=$(awk '/Invalid user / || /Connection closed by authenticating user / ||
               (/Failed password for / && !/for invalid user/) {
                 for (i = 2; i <= NF; i++) if ($i == "port") {print $(i - 1); break}}' <<<"$j")
  oks=$(awk '/^Accepted / {for (i = 1; i <= NF; i++) if ($i == "from") {print $(i + 1); break}}' <<<"$j")
  nf=$(grep -c . <<<"$fails"); nfi=$(sort -u <<<"$fails" | grep -c .)
  nok=$(grep -c . <<<"$oks")
  okips=$(sort <<<"$oks" | uniq -c | sort -rn | head -n 3 | awk '{printf "　▫️ `%s` × %s\n", $2, $1}')
  msg+="
--
## 🔐 安全（24 小时）
$( ((nf)) && echo "🚫" || echo "✅") SSH 失败　$nf 次（$nfi 个 IP）
🔑 SSH 登录　$nok 次${okips:+
$okips}"

  # Fail2ban：当前封禁，及两次摘要之间新增（Total banned 在 fail2ban 重启后归零）
  if fail2ban-client ping &>/dev/null; then
    read -r cur tot < <(fail2ban-client status sshd 2>/dev/null |
      awk -F: '/Currently banned/ {c = $2 + 0} /Total banned/ {t = $2 + 0} END {print c + 0, t + 0}')
    msg+="
🛡 Fail2ban　封禁 $cur 个$([[ -n ${S[d_f2b]:-} ]] && echo "，新增 $((tot >= S[d_f2b] ? tot - S[d_f2b] : tot)) 个")"
  fi

  # 更新：待装（安全更新）、是否需重启、近 24 小时自动更新装了什么
  if ((IS_ALPINE)); then
    # 待装：本地索引里比已装版本新的包（索引由每天的自动更新刷新）；自动更新日志按 "== 时间" 分段
    upd=$(apk version -l '<' 2>/dev/null | tail -n +2 | grep -c .)
    uu=$(awk -v s="$(date -d "@$((NOW - 86400))" '+%F %T')" '/^== / {t = $2 " " $3; next}
           t >= s && / Upgrading / {for (i = 1; i <= NF; i++) if ($i == "Upgrading") {print $(i + 1); break}}' \
           /var/log/server-harden-apk.log 2>/dev/null | sort -u | grep .)
  else
    apt=$(apt-get -s -o Debug::NoLocking=1 upgrade 2>/dev/null | grep '^Inst ')
    upd=$(grep -c . <<<"$apt"); sec=$(grep -ci 'security' <<<"$apt")
    uu=$(awk -v s="$(date -d "@$((NOW - 86400))" '+%F %T')" 'substr($0, 1, 19) >= s && /Packages that will be upgraded:/ {
           sub(/.*upgraded: /, ""); print}' /var/log/unattended-upgrades/unattended-upgrades.log 2>/dev/null | tr ' ' '\n' | sort -u | grep .)
  fi
  nuu=$(grep -c . <<<"$uu")
  msg+="
--
## 📦 更新
⏳ 待装　$upd 个$( ((IS_ALPINE)) || echo "（安全 $sec 个）")"
  ((nuu)) && msg+="
🤖 已自动安装 $nuu 个
　▫️ $(head -n 6 <<<"$uu" | paste -sd' ')$( ((nuu > 6)) && echo " 等")"
  [[ -f /var/run/reboot-required ]] && msg+="
⚠️ 需要重启生效$( [[ -s /var/run/reboot-required.pkgs ]] && echo "（$(sort -u /var/run/reboot-required.pkgs | head -n 3 | paste -sd' ')）")"

  # 服务与证书
  svc=$(svc_list | awk -F'|' '{printf "%s %s\n", ($2 == "active" ? "✅" : "❌"), $1 ($2 == "active" ? "" : "（" $2 "）")}')
  certs=""
  for f in /etc/letsencrypt/live/*/fullchain.pem; do
    [[ -r $f ]] || continue
    name=${f%/fullchain.pem}; name=${name##*/}
    end=$(openssl x509 -enddate -noout -in "$f" 2>/dev/null | cut -d= -f2)
    left=$((($(date -d "$end" +%s 2>/dev/null || echo "$NOW") - NOW) / 86400))
    certs+="${certs:+$'\n'}$( ((left < 14)) && echo "⚠️" || echo "🔒") \`$name\` 剩 $left 天"
  done
  if [[ -n $svc || -n $certs ]]; then
    msg+="
--"
    [[ -n $svc ]] && msg+="
## ⚙️ 服务
$svc"
    [[ -n $certs ]] && msg+="
## 📜 证书
$certs"
  fi

  msg+="
--
🕐 $(fmt_time "$NOW")"
  local rc=1
  if send "$msg" silent; then
    rc=0 S[d_tot_rx]=${S[tot_rx]:-0} S[d_tot_tx]=${S[tot_tx]:-0}
    [[ -n ${tot:-} ]] && S[d_f2b]=$tot
  fi
  st_save
  return $rc
}

status() {
  st_load
  NOW=$(date +%s)
  echo "监控的服务（已启用的）："
  svc_list | awk -F'|' '{printf "  %-20s %s\n", $1, $2}'
  if tr_on; then
    if [[ -n ${S[tr_period]:-} ]]; then
      echo "本期流量（${S[tr_period]} 起，$(tr_reset_date) 重置，网卡 ${S[tr_dev]:-?}）："
      echo "  计费用量 $(fmt_gb "$(tr_used)")$( ((${TG_QUOTA_GB:-0} > 0)) && echo " / ${TG_QUOTA_GB} GB")（入站 $(fmt_gb "${S[tr_rx]:-0}")，出站 $(fmt_gb "${S[tr_tx]:-0}")）"
    else
      echo "流量：尚未开始统计（定时器首次运行后开始）"
    fi
  fi
  if [[ ${TG_XR:-0} == 1 ]]; then
    echo "代理用户监控：访问日志 ${TG_XR_LOG:-?}（$( [[ -r ${TG_XR_LOG:-} ]] && du -h "$TG_XR_LOG" | cut -f1 || echo 不存在)）"
    echo "  阈值（每次检查之间）：目标 IP ≥${TG_XR_DST:-300} 或端口 ≥${TG_XR_PORTS:-100}、拦截 ≥${TG_XR_BLOCK:-20}、来源 IP ≥${TG_XR_SRC:-5}、流量 ≥${TG_XR_GB:-10} GB"
    local XR_SKIP
    XR_SKIP=$(xr_skip_list)
    echo "  不监控：$(echo $XR_SKIP | sed 's/^$/无/')（名单 + 备注含 #self 的客户端）"
    if [[ -r ${TG_XR_LOG:-} ]]; then
      echo "  访问日志最近 20000 行按用户统计（连接 / 来源 IP / 端口 / 目标 IP / 被拦）："
      tail -n 20000 "$TG_XR_LOG" | xr_scan |
        awk -F'\t' '{printf "    %-20s %6d %4d %5d %6d %5d  %s\n", $1, $2, $3, $4, $5, $6, $7}'
    fi
  fi
}

# ---------- 开机 / 关机 ----------
boot() {
  local up last bootts msg
  [[ -f $STATE/boot-skip ]] && { rm -f "$STATE/boot-skip"; return 0; }
  up=$(cut -d. -f1 /proc/uptime)
  ((up < 600)) || return 0
  bootts=$(($(date +%s) - up))
  if [[ -s $STATE/shutdown ]]; then
    last="✅ 正常关机 / 重启（$(fmt_time "$(<"$STATE/shutdown")" | head -n 1)）"
  else
    last="⚠️ 未记录到正常关机：可能断电、宿主机故障、内核崩溃或被商家强制重启"
  fi
  rm -f "$STATE/shutdown"
  msg="🟢 服务器已启动 · $(host)
--
## 🔁 上次关机
$last
🐧 内核　\`$(uname -r)\`
--
🕐 $(fmt_time "$bootts")"
  # 后台重试发送（网络可能还没完全就绪），不拖慢开机
  (for _ in {1..12}; do send "$msg" && exit 0; sleep 10; done) </dev/null &>/dev/null &
}

main() {
  case ${1:-} in
    login)
      # pam_exec 同步等待：立即转入后台，登录不受影响
      [[ ${PAM_TYPE:-} == open_session ]] || exit 0
      setsid "$0" login-bg </dev/null &>/dev/null &
      exit 0 ;;
    login-rc)
      # /etc/ssh/sshrc 调用（没有 PAM 的 sshd，如 Alpine）：ExposeAuthInfo 给出的认证信息文件
      # 会话结束即删除，先读出来再转后台；换成与 pam_exec 相同的变量
      local c=${SSH_CONNECTION:-}
      PAM_RHOST=${c%% *} PAM_USER=${USER:-$(id -un)} PAM_TTY=${SSH_TTY:-}
      SSH_AUTH_INFO_0=$(cat "${SSH_USER_AUTH:-/dev/null}" 2>/dev/null)
      export PAM_RHOST PAM_USER PAM_TTY SSH_AUTH_INFO_0
      setsid "$0" login-bg </dev/null &>/dev/null &
      exit 0 ;;
  esac
  [[ -r $CONF ]] || exit 0
  # shellcheck disable=SC1090
  . "$CONF"
  mkdir -p "$STATE"
  # check / daily 都读改写状态文件，同一分钟触发时互相覆盖：串行执行
  case ${1:-} in
    check|daily) if command -v flock >/dev/null; then exec 9>"$STATE/.lock"; flock -w 60 9 || exit 0; fi ;;
  esac
  case ${1:-} in
    login-bg) [[ ${TG_LOGIN:-1} == 1 ]] && login_bg ;;
    check) check ;;
    daily) daily ;;
    status) status ;;
    # msg loud|silent 标题 正文：给其它 v 组件（如规则库更新）发通知，统一加主机名、分隔线与时间
    msg) send "${3:-通知} · $(host)
--
${4:-}
--
🕐 $(fmt_time)" "$([[ ${2:-} == silent ]] && echo 1)" ;;
    boot) [[ ${TG_BOOT:-0} == 1 ]] && boot ;;
    shutdown) date +%s >"$STATE/shutdown" ;;
    test) send "🧪 测试消息 · $(host)
--
✅ Telegram 通知工作正常
--
🕐 $(fmt_time)" ;;
    *) echo "用法：$0 {check|daily|status|test}"; exit 1 ;;
  esac
}

[[ ${BASH_SOURCE[0]} == "$0" ]] && main "$@"
__TPL__
}

notify_units() {  # 写定时器、每日摘要与开机单元
  cat >"/etc/systemd/system/$NOTIFY_MON_UNIT.service" <<EOF
# 由 v（server-harden） 生成
[Unit]
Description=server-harden Telegram 异常告警检查

[Service]
Type=oneshot
ExecStart=$NOTIFY_SCRIPT check
Nice=19
IOSchedulingClass=idle
LogLevelMax=warning
EOF
  cat >"/etc/systemd/system/$NOTIFY_MON_UNIT.timer" <<EOF
# 由 v（server-harden） 生成
[Unit]
Description=server-harden Telegram 异常告警（每 5 分钟）

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
AccuracySec=1min

[Install]
WantedBy=timers.target
EOF
  cat >"/etc/systemd/system/$NOTIFY_DAILY_UNIT.service" <<EOF
# 由 v（server-harden） 生成
[Unit]
Description=server-harden Telegram 每日摘要
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$NOTIFY_SCRIPT daily
Nice=19
IOSchedulingClass=idle
LogLevelMax=warning
EOF
  cat >"/etc/systemd/system/$NOTIFY_DAILY_UNIT.timer" <<EOF
# 由 v（server-harden） 生成
[Unit]
Description=server-harden Telegram 每日摘要（$TG_DAILY_AT $(notify_tz1)）

[Timer]
OnCalendar=*-*-* $TG_DAILY_AT:00 $(notify_tz1)
Persistent=true

[Install]
WantedBy=timers.target
EOF
  cat >"/etc/systemd/system/$NOTIFY_BOOT_UNIT.service" <<EOF
# 由 v（server-harden） 生成
[Unit]
Description=server-harden Telegram 开机通知
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$NOTIFY_SCRIPT boot
ExecStop=$NOTIFY_SCRIPT shutdown

[Install]
WantedBy=multi-user.target
EOF
}

# OpenRC 开机通知：start 在开机时发送，stop 在关机时记下正常关机
notify_initd() {
  cat <<EOF
#!/sbin/openrc-run
# 由 v（server-harden） 生成
description="server-harden Telegram 开机通知"

depend() {
  need net
  after firewall
}

start() {
  ebegin "server-harden 开机通知"
  $NOTIFY_SCRIPT boot
  eend 0
}

stop() {
  $NOTIFY_SCRIPT shutdown
  return 0
}
EOF
}

# 没有 PAM 的 sshd：/etc/ssh/sshrc 每次登录执行（以登录用户身份，输出会进会话，必须静默）
notify_sshrc_set() {
  touch "$SSHRC"
  sed -i "/^$SSHRC_BEGIN\$/,/^$SSHRC_END\$/d" "$SSHRC"
  if [[ ${1:-0} == 1 ]]; then
    printf '%s\n[ -x %s ] && %s login-rc </dev/null >/dev/null 2>&1\n%s\n' \
      "$SSHRC_BEGIN" "$NOTIFY_SCRIPT" "$NOTIFY_SCRIPT" "$SSHRC_END" >>"$SSHRC"
  fi
  # 只剩空文件时删掉，恢复 sshd 默认的 xauth 处理
  [[ -s $SSHRC ]] || rm -f "$SSHRC"
  # ExposeAuthInfo 让 sshrc 拿到所用公钥（SSH_USER_AUTH）
  if [[ ${1:-0} == 1 && $(sshd_get exposeauthinfo) != yes ]]; then
    txn_begin; set_opt ExposeAuthInfo yes; txn_apply 0
  fi
}

# sshd 是否经 PAM 认证（Alpine 默认的 openssh 不带 PAM）
sshd_uses_pam() { [[ -f $PAM_SSHD && $(sshd_get usepam) == yes ]]; }

# 按配置写入脚本、PAM / sshrc、systemd 单元 / OpenRC 服务 + cron
notify_apply() {
  mkdir -p "$NOTIFY_STATE" && chmod 700 "$NOTIFY_STATE"
  notify_helper >"$NOTIFY_SCRIPT.new" && chmod 700 "$NOTIFY_SCRIPT.new" && mv -f "$NOTIFY_SCRIPT.new" "$NOTIFY_SCRIPT"
  rm -f "$NOTIFY_SCRIPT_OLD"
  [[ -f $PAM_SSHD ]] && sed -i -e "\|$NOTIFY_SCRIPT_OLD|d" -e "\|$NOTIFY_SCRIPT |d" "$PAM_SSHD"
  if sshd_uses_pam; then
    [[ $TG_LOGIN == 1 ]] && echo "session optional pam_exec.so quiet $NOTIFY_SCRIPT login" >>"$PAM_SSHD"
    [[ -f $SSHRC ]] && notify_sshrc_set 0
  else
    notify_sshrc_set "$TG_LOGIN"
  fi
  if ! has_systemd; then
    has_openrc || return 0
    # 只开每日摘要时，5 分钟任务只负责累计流量
    if [[ $TG_ALERT == 1 || $TG_DAILY == 1 || $TG_XR == 1 ]]; then
      cron_set notify-check "*/5 * * * * nice -n 19 $NOTIFY_SCRIPT check >/dev/null 2>&1"
    else
      cron_set notify-check ""
    fi
    if [[ $TG_DAILY == 1 ]]; then
      cron_set notify-daily "$(cron_daily_at "$TG_DAILY_AT" "$(notify_tz1)" "$NOTIFY_SCRIPT daily") >/dev/null 2>&1"
    else
      cron_set notify-daily ""
    fi
    if [[ $TG_BOOT == 1 ]]; then
      notify_initd >"/etc/init.d/$NOTIFY_BOOT_UNIT" && chmod 755 "/etc/init.d/$NOTIFY_BOOT_UNIT"
      svc_enable "$NOTIFY_BOOT_UNIT"
      if ! svc_active "$NOTIFY_BOOT_UNIT"; then
        touch "$NOTIFY_STATE/boot-skip"   # 现在启动服务不是开机，不发送
        svc_start "$NOTIFY_BOOT_UNIT"
      fi
    else
      svc_disable_now "$NOTIFY_BOOT_UNIT"
      rm -f "/etc/init.d/$NOTIFY_BOOT_UNIT" "$NOTIFY_STATE/shutdown" "$NOTIFY_STATE/boot-skip"
    fi
    return 0
  fi
  notify_units
  systemctl daemon-reload
  # 只开每日摘要时，5 分钟定时器只负责累计流量
  if [[ $TG_ALERT == 1 || $TG_DAILY == 1 || $TG_XR == 1 ]]; then
    systemctl enable --now "$NOTIFY_MON_UNIT.timer" &>/dev/null
  else
    systemctl disable --now "$NOTIFY_MON_UNIT.timer" &>/dev/null
  fi
  if [[ $TG_DAILY == 1 ]]; then
    systemctl enable "$NOTIFY_DAILY_UNIT.timer" &>/dev/null
    systemctl restart "$NOTIFY_DAILY_UNIT.timer" &>/dev/null   # 发送时间 / 时区可能变了
  else
    systemctl disable --now "$NOTIFY_DAILY_UNIT.timer" &>/dev/null
  fi
  if [[ $TG_BOOT == 1 ]]; then
    if ! systemctl is-active --quiet "$NOTIFY_BOOT_UNIT"; then
      touch "$NOTIFY_STATE/boot-skip"   # 现在启动单元不是开机，不发送
      systemctl enable --now "$NOTIFY_BOOT_UNIT" &>/dev/null
    fi
  else
    systemctl disable --now "$NOTIFY_BOOT_UNIT" &>/dev/null
    rm -f "$NOTIFY_STATE/shutdown" "$NOTIFY_STATE/boot-skip"
  fi
}

notify_remove() {
  notify_load
  [[ $TG_XR_LOGSET == 1 ]] && xui_installed && xui_access_log_set none && info "已关闭 Xray 访问日志"
  [[ -f $PAM_SSHD ]] && sed -i -e "\|$NOTIFY_SCRIPT_OLD|d" -e "\|$NOTIFY_SCRIPT |d" "$PAM_SSHD"
  [[ -f $SSHRC ]] && notify_sshrc_set 0
  if ! has_systemd && has_openrc; then
    cron_set notify-check ""; cron_set notify-daily ""
    svc_disable_now "$NOTIFY_BOOT_UNIT"
    rm -f "/etc/init.d/$NOTIFY_BOOT_UNIT"
  fi
  if has_systemd; then
    systemctl disable --now "$NOTIFY_MON_UNIT.timer" "$NOTIFY_DAILY_UNIT.timer" "$NOTIFY_BOOT_UNIT" &>/dev/null
    rm -f "/etc/systemd/system/$NOTIFY_MON_UNIT".{service,timer} "/etc/systemd/system/$NOTIFY_DAILY_UNIT".{service,timer} \
      "/etc/systemd/system/$NOTIFY_BOOT_UNIT.service"
    systemctl daemon-reload
  fi
  rm -rf "$NOTIFY_SCRIPT" "$NOTIFY_SCRIPT_OLD" "$NOTIFY_CONF" "$NOTIFY_STATE"
}

# 时间预览：按 TG_TZ 每个时区一行
notify_time_preview() {
  local z now
  now=$(date +%s)
  for z in ${TG_TZ:-UTC}; do
    echo "      $(TZ=$z date -d "@$now" '+%F %T') ${z##*/} (UTC$(TZ=$z date -d "@$now" +%:z))"
  done
}

notify_ask_tz() {
  local cur=${TG_TZ:-$(sys_tz)} v z out=()
  cat <<'EOF'
  推送里的时间按以下时区显示，可填多个（空格分隔），每个时区一行：
    1) America/Los_Angeles   2) Asia/Shanghai   3) UTC   也可直接填时区名，如 Europe/London
EOF
  read -rp "显示时区 [${cur:-UTC}]: " v
  if [[ -z $v ]]; then TG_TZ=${cur:-UTC}; return 0; fi
  [[ -d /usr/share/zoneinfo ]] || pkg_install tzdata || return 1
  for z in $v; do
    case $z in 1) z=America/Los_Angeles ;; 2) z=Asia/Shanghai ;; 3) z=UTC ;; esac
    [[ $z =~ ^[A-Za-z0-9_+/-]+$ && -f /usr/share/zoneinfo/$z ]] || { err "未知时区：$z"; return 1; }
    out+=("$z")
  done
  TG_TZ="${out[*]}"
}

notify_ask_bot() {
  local token chat
  pkg_install curl || return 1
  cat <<'EOF'
  需要：@BotFather 创建机器人拿到 token；先给机器人发一条消息，
        再访问 https://api.telegram.org/bot<token>/getUpdates 找到 chat.id
EOF
  read -rp "Bot Token${TG_TOKEN:+（回车保留当前）}: " token
  token=${token:-$TG_TOKEN}
  [[ $token =~ ^[0-9]+:[A-Za-z0-9_-]{30,}$ ]] || { err "Token 格式不对"; return 1; }
  read -rp "Chat ID [${TG_CHAT:-}]: " chat
  chat=${chat:-$TG_CHAT}
  [[ $chat =~ ^-?[0-9]+$ || $chat =~ ^@[A-Za-z0-9_]{5,}$ ]] || { err "Chat ID 格式不对"; return 1; }
  TG_TOKEN=$token TG_CHAT=$chat
  tg_send "✅ $(hostname) 已连接 Telegram 通知" || { err "测试消息发送失败，请检查 token / chat id / 网络"; return 1; }
  ok "已发送测试消息"
}

notify_ask_alert() {
  local v units=() u
  cat <<'EOF'
  每 5 分钟检查一次（毫秒级开销），状态变化才推送，恢复时也会推送：
    服务停止：landing（落地机）、x-ui、easytier、nginx、fail2ban、docker 中已启用的，及你额外指定的；
    装了商家 LazyCat 多出口代理（proxy 命令）时也监控它是否在运行
    磁盘使用 ≥ 90%、可用内存 < 5% 持续 10 分钟、证书剩余 < 14 天、月流量达到 80% / 95% / 100%
EOF
  if ! confirm "开启异常告警？" Y; then TG_ALERT=0; return 0; fi
  TG_ALERT=1
  read -rp "额外监控的 systemd 服务（空格分隔，- 清空）[${TG_UNITS:-无}]: " v
  if [[ $v == - ]]; then TG_UNITS=""
  elif [[ -n $v ]]; then
    for u in $v; do [[ $u =~ ^[A-Za-z0-9@._-]+$ ]] && units+=("$u") || err "服务名不对，忽略：$u"; done
    TG_UNITS="${units[*]}"
  fi
  read -rp "月流量上限 GB（按 1 GB = 10^9 字节，0 = 不监控）[$TG_QUOTA_GB]: " v
  v=${v:-$TG_QUOTA_GB}
  [[ $v =~ ^[0-9]+$ ]] || { err "请输入整数"; return 1; }
  TG_QUOTA_GB=$v
  ((TG_QUOTA_GB > 0)) || return 0
  read -rp "每月流量重置日（1-28）[$TG_BILL_DAY]: " v
  v=${v:-$TG_BILL_DAY}
  [[ $v =~ ^[0-9]+$ ]] && ((v >= 1 && v <= 28)) || { err "请输入 1-28"; return 1; }
  TG_BILL_DAY=$v
  echo "  计费方式：1) 入站 + 出站合计  2) 仅出站  3) 入站、出站取较大者（以商家说明为准）"
  read -rp "计费方式 [$(case $TG_QUOTA_MODE in out) echo 2 ;; max) echo 3 ;; *) echo 1 ;; esac)]: " v
  case ${v:-$(case $TG_QUOTA_MODE in out) echo 2 ;; max) echo 3 ;; *) echo 1 ;; esac)} in
    1) TG_QUOTA_MODE=sum ;; 2) TG_QUOTA_MODE=out ;; 3) TG_QUOTA_MODE=max ;; *) err "无效选择"; return 1 ;;
  esac
  read -rp "校准：商家面板显示的本期已用 GB（可带小数，回车跳过）: " v
  if [[ -n $v ]]; then
    [[ $v =~ ^[0-9]+(\.[0-9]+)?$ ]] || { err "格式不对，已跳过校准"; return 0; }
    mkdir -p "$NOTIFY_STATE"
    awk -v g="$v" 'BEGIN{printf "%.0f\n", g * 1e9}' >"$NOTIFY_STATE/traffic-calibrate"
    info "下次检查（5 分钟内）时生效"
  fi
}

notify_ask_daily() {
  local v
  cat <<EOF
  每天固定时间静音推送一条摘要：运行时长、负载、内存、磁盘、流量（两次摘要之间与本期累计）、
  SSH 失败 / 成功登录、Fail2ban 封禁、待装更新与自动更新记录、是否需要重启、服务状态、证书剩余天数
EOF
  if ! confirm "开启每日摘要？" "$([[ $TG_DAILY == 1 ]] && echo Y || echo N)"; then TG_DAILY=0; return 0; fi
  read -rp "每天发送时间（HH:MM，按 $(notify_tz1) 时区）[$TG_DAILY_AT]: " v
  v=${v:-$TG_DAILY_AT}
  [[ $v =~ ^[0-9]:[0-5][0-9]$ ]] && v="0$v"
  [[ $v =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || { err "时间格式不对，如 09:00"; return 1; }
  TG_DAILY=1 TG_DAILY_AT=$v
}

# ---- 3x-ui 代理用户滥用监控 ----
notify_ask_num() {  # 变量名 提示：回车保留当前值
  local v cur=${!1}
  read -rp "$2 [$cur]: " v
  v=${v:-$cur}
  [[ $v =~ ^[0-9]+$ ]] || { err "请输入整数"; return 1; }
  printf -v "$1" '%s' "$v"
}

notify_xray_off() {
  TG_XR=0
  if [[ $TG_XR_LOGSET == 1 ]] && confirm "同时关闭开启监控时打开的 Xray 访问日志（会重启 x-ui）？" Y; then
    xui_access_log_set none && TG_XR_LOGSET=0 && ok "已关闭访问日志"
  fi
  return 0
}

notify_ask_xray() {
  local v cur u users=()
  if ! xui_installed || [[ ! -s $XUI_DB ]]; then err "未检测到 3x-ui"; return 1; fi
  pkg_install sqlite3 || return 1
  cat <<'EOF'
  按用户（3x-ui 客户端）读 Xray 访问日志和流量，每 5 分钟检查一次，发现以下情况推送 Telegram（只告警，不封禁）：
    扫描：两次检查之间连了大量不同 IP / 端口     拦截：频繁撞到屏蔽规则（BT、邮件端口、内网）
    共享：来源 IP 过多（链接可能被分享 / 转卖）  流量：两次检查之间流量过大
  同一用户同一类告警 6 小时内只推一次。自己的客户端在 3x-ui 面板里备注写 #self 即自动排除
EOF
  if ! confirm "开启代理用户监控？" Y; then notify_xray_off; return 0; fi
  info "现有用户：$(xui_sql "SELECT email FROM clients ORDER BY id;" | paste -sd' ' | sed 's/^$/无/')"
  read -rp "另外不监控的用户（空格分隔，- 清空；也可在面板备注写 #self）[${TG_XR_SKIP:-无}]: " v
  if [[ $v == - ]]; then TG_XR_SKIP=""
  elif [[ -n $v ]]; then
    for u in $v; do [[ $u =~ ^[^[:space:]\'\"]+$ ]] && users+=("$u"); done
    TG_XR_SKIP="${users[*]}"
  fi
  if ! confirm "使用默认阈值（每 5 分钟：目标 IP ≥$TG_XR_DST 或端口 ≥$TG_XR_PORTS、拦截 ≥$TG_XR_BLOCK 次、来源 IP ≥$TG_XR_SRC、流量 ≥$TG_XR_GB GB）？" Y; then
    notify_ask_num TG_XR_DST "不同目标 IP 数" || return 1
    notify_ask_num TG_XR_PORTS "不同目标端口数" || return 1
    notify_ask_num TG_XR_BLOCK "撞到拦截规则次数" || return 1
    notify_ask_num TG_XR_SRC "来源 IP 数" || return 1
    notify_ask_num TG_XR_GB "流量 GB（0 = 不查流量）" || return 1
  fi
  cur=$(xui_access_log_get)
  if [[ $cur == /* ]]; then
    TG_XR_LOG=$cur
    info "使用已开启的访问日志：$cur"
  else
    info "需要开启 Xray 访问日志（$XUI_ACCESS_LOG；3x-ui 每天清空、超过 64 MB 时截断）"
    confirm "现在开启？会重启 x-ui，现有连接断开几秒" Y || return 1
    xui_access_log_set "$XUI_ACCESS_LOG" ||
      { err "开启失败：在面板「Xray 设置 → 日志」把访问日志设为 $XUI_ACCESS_LOG 后再来"; return 1; }
    TG_XR_LOG=$XUI_ACCESS_LOG TG_XR_LOGSET=1
    ok "已开启访问日志"
  fi
  TG_XR=1
}

notify_show() {
  notify_load
  if ! notify_enabled; then info "当前状态：未启用"; return; fi
  info "主机备注：${TG_ALIAS:-$(hostname)}，Chat ID：$TG_CHAT"
  info "显示时区：$TG_TZ"
  info "SSH 登录通知：$([[ $TG_LOGIN == 1 ]] && echo "开（常用 IP $([[ $TG_QUIET_KNOWN == 1 ]] && echo 静音推送 || echo 正常推送)）" || echo 关)"
  info "异常告警：$([[ $TG_ALERT == 1 ]] && echo "开$( ((TG_QUOTA_GB > 0)) && echo "，月流量 ${TG_QUOTA_GB} GB（每月 $TG_BILL_DAY 日重置）")" || echo 关)"
  info "开机通知：$([[ $TG_BOOT == 1 ]] && echo 开 || echo 关)"
  info "每日摘要：$([[ $TG_DAILY == 1 ]] && echo "开（每天 $TG_DAILY_AT $(notify_tz1)）" || echo 关)"
  xui_installed && info "代理用户监控（3x-ui）：$([[ $TG_XR == 1 ]] && echo "开${TG_XR_SKIP:+，不监控 $TG_XR_SKIP}" || echo 关)"
}

notify_menu() {
  title "Telegram 通知"
  notify_load
  # 旧版只有登录通知：进菜单时顺带升级到新脚本
  if [[ -x $NOTIFY_SCRIPT_OLD && -s $NOTIFY_CONF ]]; then
    notify_apply && ok "已升级登录通知脚本"
  fi
  notify_show
  local c v
  if ! notify_enabled; then
    confirm "现在配置 Telegram 通知？" Y || return
    notify_ask_bot || return 1
    read -rp "主机备注名（推送里显示，如「洛杉矶落地-NTT」）[$(hostname)]: " v
    TG_ALIAS=${v:-$(hostname)}
    notify_ask_tz || return 1
    TG_LOGIN=1
    notify_ask_alert || return 1
    confirm "开启开机通知（并报告上次是否正常关机）？" Y && TG_BOOT=1
    notify_ask_daily || return 1
    if xui_installed; then notify_ask_xray || return 1; fi
    notify_save
    notify_apply
    ok "已启用"
    notify_show
    return
  fi
  echo
  ui_item 1 "修改 Bot（Token / Chat ID）"
  ui_item 2 "主机备注名 / 显示时区"
  ui_item 3 "SSH 登录通知（开关、常用 IP 是否静音）"
  ui_item 4 "异常告警（服务、磁盘、内存、证书、月流量）"
  ui_item 5 "开机通知（开关）"
  ui_item 6 "每日摘要（开关、发送时间）"
  ui_item 7 "发送测试消息"
  ui_item 8 "立即发送一次每日摘要"
  ui_item 9 "查看监控状态（服务、本期流量）"
  ui_item 10 "全部停用并删除"
  ui_item 11 "代理用户滥用监控（3x-ui：扫描、BT / 邮件、共享、流量）"
  ui_prompt c
  case $c in
    1) notify_ask_bot || return 1 ;;
    2)
      read -rp "主机备注名 [${TG_ALIAS:-$(hostname)}]: " v
      TG_ALIAS=${v:-${TG_ALIAS:-$(hostname)}}
      notify_ask_tz || return 1
      info "时间预览："; notify_time_preview ;;
    3)
      if confirm "开启 SSH 登录通知？" Y; then
        TG_LOGIN=1
        if confirm "常用 IP（最近 50 个登录来源）登录时静音推送？新 IP 与密码登录始终响铃" Y; then
          TG_QUIET_KNOWN=1; else TG_QUIET_KNOWN=0; fi
        sshd_uses_pam || info "sshd 未用 PAM，登录通知改由 $SSHRC 触发（注意：root 的 ~/.ssh/rc 存在时 sshd 不执行它）"
      else
        TG_LOGIN=0
      fi ;;
    4) notify_ask_alert || return 1 ;;
    5) confirm "开启开机通知？" Y && TG_BOOT=1 || TG_BOOT=0 ;;
    6) notify_ask_daily || return 1 ;;
    7) "$NOTIFY_SCRIPT" test && ok "已发送" || err "发送失败"; return ;;
    8) "$NOTIFY_SCRIPT" daily && ok "已发送（静音推送，在 Telegram 里查看）" || err "发送失败"; return ;;
    9) "$NOTIFY_SCRIPT" status; return ;;
    10) confirm "停用全部 Telegram 通知并删除配置？" N && { notify_remove; ok "已停用"; }; return ;;
    11) notify_ask_xray || return 1 ;;
    *) return ;;
  esac
  notify_save
  notify_apply && ok "已保存"
}

# ---------- 16. BBR ----------
# 方案写在 $BBR_FILE 里，第二行「# profile: 名称」标记当前方案。
# 首次应用前把要改的参数原值存到 $BBR_ORIG，「恢复默认」和切换方案时先还原，避免旧方案的参数残留。
# 缓冲区上限按内存定（tcp_mem 由内核按内存自动限制总量，这里只放开单连接上限）：
#   均衡 / 低延迟：<512M 16MB，其余 32MB；跨境 / 定制上限：<512M 16MB，<2G 32MB，≥2G 64MB
#   （实测干净线路单连接速度≈缓冲区 / RTT：8MB 在 135ms 下只能跑约 500Mbps，所以均衡档不再给 8MB）
# rmem_max ≥ 8MB 同时满足 Hysteria2（quic-go 需要约 7MB 的 UDP 接收缓冲）。
readonly BBR_ORIG=$STATE_DIR/bbr.orig
readonly BBR_KEYS="net.core.default_qdisc net.ipv4.tcp_congestion_control net.core.rmem_max net.core.wmem_max
net.ipv4.tcp_rmem net.ipv4.tcp_wmem net.ipv4.tcp_notsent_lowat net.ipv4.tcp_slow_start_after_idle
net.ipv4.tcp_mtu_probing net.ipv4.tcp_fastopen net.core.netdev_max_backlog net.core.somaxconn net.ipv4.tcp_max_syn_backlog"
# BBRv3：装 XanMod LTS 内核（自带 BBRv3，名字仍是 bbr）。仓库按系统代号分 suite（旧的 releases suite 已停用）
readonly XM_LIST=/etc/apt/sources.list.d/xanmod-server-harden.list
readonly XM_KEY=/etc/apt/keyrings/xanmod-server-harden.asc
readonly XM_REPO=http://deb.xanmod.org
# 自动调优：到国内的延迟用 TcpQuality 作者维护的三网节点（getNodes），拉不到时用北京三网兜底；
# 本机带宽用 Cloudflare 测速上传（最多 5 秒 / 50MB）。缓冲区 = 2 × 带宽 × 最远节点延迟。
readonly BBR_NODES_URL='https://tcpquality.ibsgss.uk/getNodes?format=tsv&scope=v4'
readonly BBR_PROBE_PROV="北京 上海 广东"
readonly BBR_PROBE_FALLBACK="北京 电信 42.81.80.86 443
北京 联通 221.194.175.109 443
北京 移动 120.255.0.180 443"
readonly BBR_UP_URL=https://speed.cloudflare.com/__up
# 初始拥塞窗口：挂在默认路由上，重启 / 网络重配后会丢，由开机服务重新设置
readonly CWND_SCRIPT=/usr/local/sbin/server-harden-initcwnd
readonly CWND_UNIT=server-harden-initcwnd
readonly CWND_UNIT_FILE=/etc/systemd/system/server-harden-initcwnd.service
readonly CWND_LOCALD=/etc/local.d/server-harden-initcwnd.start

cc_now() { sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null; }

bbr_profile() { sed -n 's/^# profile: //p' "$BBR_FILE" 2>/dev/null | head -n1; }
bbr_profile_name() {
  case $1 in
    basic) echo "标准" ;; balanced) echo "均衡优化" ;; longhaul) echo "跨境高延迟" ;;
    lowlat) echo "低延迟" ;; custom*) echo "定制 ${1#custom }" ;; auto*) echo "自动 ${1#auto }" ;; *) echo "$1" ;;
  esac
}

# 单连接缓冲区上限（字节）：bbr_buf_cap 内存MB [big]
bbr_buf_cap() {
  local mem=$1 mb
  if [[ ${2:-} == big ]]; then
    if ((mem < 512)); then mb=16; elif ((mem < 2048)); then mb=32; else mb=64; fi
  else
    if ((mem < 512)); then mb=16; else mb=32; fi
  fi
  echo $((mb << 20))
}

# 按 BDP 算缓冲区：bbr_bdp_buf 带宽Mbps 延迟ms 内存MB → 2×BDP 向上取 2 的幂（MB），限制在 8MB 到上限之间
bbr_bdp_buf() {
  local bdp=$(($1 * $2 * 125)) cap buf=$((8 << 20))
  cap=$(bbr_buf_cap "$3" big)
  while ((buf < bdp * 2 && buf < cap)); do buf=$((buf * 2)); done
  echo "$buf"
}

# 生成配置：bbr_conf 方案 内存MB [带宽Mbps 延迟ms]
bbr_conf() {
  local p=$1 mem=$2 buf lowat=131072 tag=$1
  case $p in
    basic) ;;
    balanced) buf=$(bbr_buf_cap "$mem") ;;
    lowlat) buf=$(bbr_buf_cap "$mem"); lowat=16384 ;;
    longhaul) buf=$(bbr_buf_cap "$mem" big) ;;
    custom|auto) buf=$(bbr_bdp_buf "$3" "$4" "$mem"); tag="$p ${3}Mbps/${4}ms" ;;
    *) return 1 ;;
  esac
  printf '# 由 v（server-harden） 生成\n# profile: %s\n' "$tag"
  printf 'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n'
  [[ $p == basic ]] && return 0
  cat <<EOF
net.core.rmem_max = $buf
net.core.wmem_max = $buf
net.ipv4.tcp_rmem = 4096 131072 $buf
net.ipv4.tcp_wmem = 4096 16384 $buf
net.ipv4.tcp_notsent_lowat = $lowat
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.core.netdev_max_backlog = 16384
net.core.somaxconn = 4096
net.ipv4.tcp_max_syn_backlog = 8192
EOF
}

bbr_save_orig() {
  [[ -s $BBR_ORIG ]] && return 0
  mkdir -p "$STATE_DIR"
  local k v
  for k in $BBR_KEYS; do
    v=$(sysctl -n "$k" 2>/dev/null) || continue
    # 旧版本已开过 BBR（有 $BBR_FILE 但没存原值）：当前值是我们改的，记为内核默认
    if [[ -f $BBR_FILE ]]; then
      case $k in
        net.ipv4.tcp_congestion_control) v=cubic ;;
        net.core.default_qdisc) v=fq_codel ;;
      esac
    fi
    printf '%s = %s\n' "$k" "${v//$'\t'/ }"
  done >"$BBR_ORIG"
}

bbr_restore_orig() {
  if [[ -s $BBR_ORIG ]]; then
    sysctl -p "$BBR_ORIG" &>/dev/null
  else  # 旧版本开启的 BBR 没有存原值
    sysctl -qw net.ipv4.tcp_congestion_control=cubic net.core.default_qdisc=fq_codel &>/dev/null
  fi
  # 原值里的缓冲可能比 Hysteria2 需要的小：重新套用节点的 UDP 缓冲设置
  [[ -f $LD_SYSCTL ]] && sysctl -p "$LD_SYSCTL" &>/dev/null
  return 0
}

# 其它 sysctl 文件里同名的设置会覆盖本方案（按文件名排序，后加载的生效；/etc/sysctl.conf 最后加载）
bbr_conflicts() {
  local keys f
  keys=$(sed -n 's/^\([a-z0-9._]*\) = .*/\1/p' "$BBR_FILE" | paste -sd'|' | sed 's/\./\\./g')
  [[ -n $keys ]] || return 0
  for f in /etc/sysctl.d/*.conf /usr/lib/sysctl.d/*.conf /run/sysctl.d/*.conf; do
    [[ -f $f && $f != "$BBR_FILE" ]] || continue
    [[ ${f##*/} > ${BBR_FILE##*/} ]] || continue
    grep -EHn "^[[:space:]]*($keys)[[:space:]]*=" "$f" 2>/dev/null
  done
}

bbr_apply() {
  local conf out
  conf=$(bbr_conf "$@") || return 1
  bbr_save_orig
  bbr_restore_orig
  printf '%s\n' "$conf" >"$BBR_FILE"
  # 注释掉 sysctl.conf 里的同名设置，避免覆盖
  local keys
  keys=$(sed -n 's/^\([a-z0-9._]*\) = .*/\1/p' "$BBR_FILE" | paste -sd'|' | sed 's/\./\\./g')
  sed -i -E "/^[[:space:]]*($keys)[[:space:]]*=/s/^/# server-harden: /" /etc/sysctl.conf 2>/dev/null
  modprobe tcp_bbr &>/dev/null
  out=$(sysctl -p "$BBR_FILE" 2>&1 >/dev/null)
  if [[ -n $out ]]; then
    warn "部分参数未生效（OpenVZ/LXC 等容器虚拟化常见）："
    sed 's/^/    /' <<<"$out"
  fi
  sysctl_persist
  out=$(bbr_conflicts)
  if [[ -n $out ]]; then
    warn "以下文件在本方案之后加载，同名参数会在重启后覆盖本方案："
    sed 's/^/    /' <<<"$out"
  fi
  [[ $(cc_now) == bbr ]]
}


bbr_show() {
  local p avail ver
  p=$(bbr_profile)
  avail=$(cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null)
  ver=$(modinfo tcp_bbr 2>/dev/null | awk '/^version:/ {print $2}')
  info "内核 $(uname -r)$(bbr_is_xanmod && echo "（XanMod，bbr 即 BBRv3）")，内存 $(mem_mb) MB$([[ -n $ver ]] && echo "，tcp_bbr 版本 $ver")"
  info "拥塞控制 $(cc_now)，队列 $(sysctl -n net.core.default_qdisc 2>/dev/null)，方案：$([[ -n $p ]] && bbr_profile_name "$p" || echo 未设置)"
  info "单连接缓冲上限 读 $(($(sysctl -n net.core.rmem_max 2>/dev/null || echo 0) >> 10)) KB / 写 $(($(sysctl -n net.core.wmem_max 2>/dev/null || echo 0) >> 10)) KB"
  info "初始拥塞窗口：$(bbr_cwnd_now || true)$([[ -z $(bbr_cwnd_now) ]] && echo "内核默认 10")"
  [[ -n $avail ]] && info "可用算法：$avail"
}

# x86-64 psABI 等级（同 XanMod 的 check_x86-64_psabi.sh）：bbr_psabi [CPU flags]，不支持 x86-64 输出 0
bbr_psabi() {
  local f l=0 lv x
  f=" ${1:-$(grep -m1 '^flags' /proc/cpuinfo 2>/dev/null | cut -d: -f2)} "
  for lv in "lm cmov cx8 fpu fxsr mmx syscall sse2" "cx16 lahf_lm popcnt sse4_1 sse4_2 ssse3" \
    "avx avx2 bmi1 bmi2 f16c fma abm movbe xsave" "avx512f avx512bw avx512cd avx512dq avx512vl"; do
    for x in $lv; do [[ $f == *" $x "* ]] || break 2; done
    l=$((l + 1))
  done
  echo "$l"
}

# 内核版本 ≥ 主.次：bbr_kernel_ge 4 13 [版本串，默认 uname -r]
bbr_kernel_ge() {
  local v=${3:-$(uname -r)} maj min
  maj=${v%%.*}; min=${v#*.}; min=${min%%[!0-9]*}
  [[ $maj =~ ^[0-9]+$ && $min =~ ^[0-9]+$ ]] || return 1
  ((maj > $1 || (maj == $1 && min >= $2)))
}

bbr_is_xanmod() { [[ $(uname -r) == *xanmod* ]]; }
bbr_xm_pkgs() { dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' 2>/dev/null | awk '$1 ~ /^i/ && $2 ~ /xanmod/ {print $2}'; }

# 安装后默认启动的内核（GRUB 按版本号取最新）
bbr_boot_kernel() { find /boot -maxdepth 1 -name 'vmlinuz-*' -printf '%f\n' 2>/dev/null | sed 's/^vmlinuz-//' | sort -V | tail -n1; }

bbr_xanmod_install() {
  local lvl code pkg
  if ((IS_ALPINE)) || ! command -v dpkg >/dev/null; then err "BBRv3 内核只支持 Debian / Ubuntu"; return 1; fi
  [[ $(uname -m) == x86_64 ]] || { err "XanMod 只提供 x86_64 内核（当前 $(uname -m)）"; return 1; }
  in_container && { err "容器虚拟化（LXC/OpenVZ）不能更换内核"; return 1; }
  lvl=$(bbr_psabi)
  ((lvl >= 1)) || { err "无法识别 CPU 的 x86-64 等级"; return 1; }
  ((lvl > 3)) && lvl=3   # LTS 分支只有 v1-v3
  # shellcheck disable=SC1091
  code=$(. /etc/os-release && echo "${VERSION_CODENAME:-}")
  [[ -n $code ]] && curl -fsS --max-time 15 "$XM_REPO/dists/$code/Release" -o /dev/null 2>/dev/null ||
    { err "XanMod 仓库没有 ${code:-当前系统} 的软件源，或连不上 deb.xanmod.org"; return 1; }
  pkg=linux-xanmod-lts-x64v$lvl
  cat <<EOF
  安装 XanMod LTS 内核（$pkg），自带 BBRv3，装好后需要重启。
  · BBRv3 丢包超过约 2% 就主动降速：国内三网高峰期等丢包高的跨境线路，实测可能比 BBRv1 慢很多，
    这类线路建议保持系统内核的 BBRv1；适合丢包低的线路（如 CN2 GIA / CMI / 国际互联）
  · 当前内核保留在系统里，可在本菜单卸载切回
  · 云厂商面板「救援模式 / VNC」可用时再操作更稳妥；少数特殊引导的 VPS 可能无法启动新内核
EOF
  confirm "继续？" N || return 1
  mkdir -p "${XM_KEY%/*}"
  curl -fsSL --max-time 30 https://dl.xanmod.org/gpg.key -o "$XM_KEY.tmp" && grep -q 'BEGIN PGP PUBLIC KEY' "$XM_KEY.tmp" ||
    { rm -f "$XM_KEY.tmp"; err "下载 XanMod 签名密钥失败"; return 1; }
  mv "$XM_KEY.tmp" "$XM_KEY"
  echo "deb [signed-by=$XM_KEY] $XM_REPO $code main" >"$XM_LIST"
  APT_UPDATED=0
  if ! pkg_install "$pkg"; then
    rm -f "$XM_LIST" "$XM_KEY"
    return 1
  fi
  [[ -f $BBR_FILE ]] || bbr_apply basic "$(mem_mb)" >/dev/null
  if [[ $(bbr_boot_kernel) != *xanmod* ]]; then
    warn "默认启动的仍是 $(bbr_boot_kernel)（版本号更高），需在 GRUB 里手动选择 XanMod 内核"
  fi
  ok "已安装 $pkg，重启后拥塞控制 bbr 即为 BBRv3"
  confirm "现在重启？" Y && { info "正在重启，稍后重新连接..."; sleep 1; reboot; }
  return 0
}

bbr_xanmod_remove() {
  local pkgs
  pkgs=$(bbr_xm_pkgs)
  [[ -n $pkgs ]] || { info "没有安装 XanMod 内核"; rm -f "$XM_LIST" "$XM_KEY"; return 0; }
  [[ -n $(find /boot -maxdepth 1 -name 'vmlinuz-*' ! -name '*xanmod*' 2>/dev/null) ]] ||
    { err "/boot 里没有其它内核，卸载后将无法启动"; return 1; }
  info "将卸载：$(echo $pkgs)"
  confirm "卸载 XanMod 内核并切回系统内核？" N || return 1
  # 正在运行的内核默认不让删（debconf 询问），这里明确允许，卸载后立即重启
  echo 'linux-base linux-base/removing-running-kernel boolean false' | debconf-set-selections 2>/dev/null
  # shellcheck disable=SC2086
  DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq $pkgs >/dev/null || { err "卸载失败"; return 1; }
  rm -f "$XM_LIST" "$XM_KEY"
  command -v update-grub >/dev/null && update-grub &>/dev/null
  ok "已卸载，下次启动内核：$(bbr_boot_kernel)"
  if bbr_is_xanmod; then
    confirm "当前仍运行 XanMod 内核，现在重启？" Y && { info "正在重启..."; sleep 1; reboot; }
  fi
  return 0
}

# ---- 自动调优
# TCP 握手耗时（ms），连不上返回 1
bbr_tcp_ms() {
  local t0 t1
  t0=$(date +%s%N)
  timeout 2 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null || return 1
  t1=$(date +%s%N)
  echo $(((t1 - t0) / 1000000))
}

# 探测点：每行「省份 运营商 IP 端口」
bbr_probe_targets() {
  local r
  r=$(curl -fsS --max-time 10 "$BBR_NODES_URL" 2>/dev/null) &&
    awk -F'\t' -v want=" $BBR_PROBE_PROV " '$1 == "cdn" && $2 == 4 && $6 != "" && index(want, " " $3 " ") {
      print $3, $4, $6, ($7 ? $7 : 80) }' <<<"$r" | grep . && return 0
  echo "$BBR_PROBE_FALLBACK"
}

# 并行探测，每个点 3 次：stdin 探测点 → stdout「省份 运营商 最小ms 丢包次数」（没有有效样本时最小值为 -）。
# 握手 ≥1 秒说明 SYN 丢了靠重传才连上：记一次丢包，耗时含 1 秒重传等待，不算进延迟
bbr_probe_all() {
  local prov isp ip port d i=0
  d=$(mktemp -d)
  while read -r prov isp ip port; do
    i=$((i + 1))
    (
      local min="" lost=0 v _
      for _ in 1 2 3; do
        if v=$(bbr_tcp_ms "$ip" "$port"); then
          if ((v >= 1000)); then lost=$((lost + 1)); continue; fi
          [[ -z $min ]] || ((v < min)) && min=$v
        else
          lost=$((lost + 1))
        fi
      done
      echo "$prov $isp ${min:--} $lost" >"$d/$i"
    ) &
  done
  wait
  cat "$d"/* 2>/dev/null
  rm -rf "$d"
}

# 汇总：stdin 为 bbr_probe_all 的输出 → 「延迟ms 丢包% 成功点数」，延迟取各点最小值里最大的（最远的也要跑满）
bbr_rtt_summary() {
  awk '{ n++; lost += $4; if ($3 != "-") { ok++; if ($3 > rtt) rtt = $3 } }
    END { printf "%d %d %d\n", rtt, n ? lost * 100 / (n * 3) : 0, ok }'
}

# 本机上传带宽（Mbps），失败输出空
bbr_upload_mbps() {
  local v
  v=$(head -c 50000000 /dev/zero | curl -s -o /dev/null --max-time 6 -w '%{speed_upload}' -T - -X POST "$BBR_UP_URL" 2>/dev/null)
  awk -v v="${v:-0}" 'BEGIN { m = int(v * 8 / 1000000); if (m >= 1) print m }'
}

# ---- 调优前后对比
# 字节数转成易读形式：整 MB 显示 16MB，其它按 KB
bbr_hbytes() {
  awk -v b="$1" 'BEGIN {
    if (b !~ /^[0-9]+$/) { print (b == "" ? "?" : b); exit }
    if (b >= 1048576 && b % 1048576 == 0) printf "%dMB\n", b / 1048576
    else if (b >= 1048576) printf "%.1fMB\n", b / 1048576
    else printf "%dKB\n", b / 1024 }'
}

# 当前设置快照：每行「项目|值」
bbr_snapshot() {
  local p v
  p=$(bbr_profile)
  echo "方案|$([[ -n $p ]] && bbr_profile_name "$p" || echo 未设置)"
  echo "拥塞控制|$(cc_now)"
  echo "队列|$(sysctl -n net.core.default_qdisc 2>/dev/null)"
  echo "单连接读缓冲上限|$(bbr_hbytes "$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null | awk '{print $3}')")"
  echo "单连接写缓冲上限|$(bbr_hbytes "$(sysctl -n net.ipv4.tcp_wmem 2>/dev/null | awk '{print $3}')")"
  echo "rmem_max / wmem_max|$(bbr_hbytes "$(sysctl -n net.core.rmem_max 2>/dev/null)") / $(bbr_hbytes "$(sysctl -n net.core.wmem_max 2>/dev/null)")"
  v=$(sysctl -n net.ipv4.tcp_notsent_lowat 2>/dev/null)
  echo "发送队列阈值|$([[ $v == 4294967295 ]] && echo 不限 || bbr_hbytes "$v")"
  v=$(sysctl -n net.ipv4.tcp_slow_start_after_idle 2>/dev/null)
  echo "空闲后重新慢启动|$(case $v in 0) echo 关 ;; 1) echo 开 ;; *) echo "${v:-?}" ;; esac)"
  v=$(sysctl -n net.ipv4.tcp_mtu_probing 2>/dev/null)
  echo "MTU 探测|$(case $v in 0) echo 关 ;; 1) echo 遇到黑洞时 ;; 2) echo 始终 ;; *) echo "${v:-?}" ;; esac)"
  v=$(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null)
  echo "TCP Fast Open|$(case $v in 0) echo 关 ;; 1) echo 仅客户端 ;; 2) echo 仅服务端 ;; 3) echo 双向 ;; *) echo "${v:-?}" ;; esac)"
  echo "连接队列 somaxconn|$(sysctl -n net.core.somaxconn 2>/dev/null)"
  v=$(bbr_cwnd_now)
  echo "初始拥塞窗口|${v:-10（默认）}"
}

# 对比表：bbr_diff_show 前快照 后快照（同顺序）。变了的项高亮，没变的暗色
bbr_diff_show() {
  local -a a b
  local i name va vb pad1 pad2 n=0
  mapfile -t a <<<"$1"; mapfile -t b <<<"$2"
  title "调优前后对比"
  for i in "${!a[@]}"; do
    name=${a[$i]%%|*} va=${a[$i]#*|} vb=${b[$i]#*|}
    str_width "$name"; printf -v pad1 '%*s' $((REPLY < 20 ? 20 - REPLY : 1)) ''
    str_width "$va"; printf -v pad2 '%*s' $((REPLY < 16 ? 16 - REPLY : 1)) ''
    if [[ $va == "$vb" ]]; then
      echo "   ${C_D}${name}${pad1}${va}${pad2}  （不变）${C_0}"
    else
      echo "   ${name}${pad1}${C_D}${va}${C_0}${pad2}→ ${C_G}${C_W}${vb}${C_0}"
      n=$((n + 1))
    fi
  done
  echo "   ${C_D}共 $n 项有变化${C_0}"
}

bbr_auto() {  # bbr_auto v1|v3
  local mem res rtt loss ok bw line before
  if [[ $1 == v3 ]]; then
    if ! bbr_is_xanmod; then
      if [[ -n $(bbr_xm_pkgs) ]]; then warn "XanMod 内核已安装但还没启用，重启后再选此项"; return 1; fi
      info "BBRv3 需要先安装 XanMod 内核"
      bbr_xanmod_install || return 1
      info "重启后再次运行 v → 16 → 2 完成自动调优"
      return 0
    fi
  elif bbr_is_xanmod; then
    err "当前运行的是 XanMod 内核（bbr 即 BBRv3）；要用 BBRv1，请先在本菜单卸载 BBRv3 内核"; return 1
  fi
  mem=$(mem_mb)
  before=$(bbr_snapshot)
  info "测到国内三网的延迟（TcpQuality 节点：${BBR_PROBE_PROV// / / }）..."
  res=$(bbr_probe_targets | bbr_probe_all)
  read -r rtt loss ok <<<"$(bbr_rtt_summary <<<"$res")"
  # 每个运营商取最远的点
  for line in 电信 联通 移动; do
    awk -v isp="$line" '$2 == isp && $3 != "-" { if ($3 > m) m = $3; f = 1 } END { if (f) printf "  %s %dms", isp, m; else printf "  %s 不通", isp }' <<<"$res"
  done
  echo
  if ((ok == 0)); then
    warn "国内节点都连不上，按 150ms 计算"; rtt=150
  fi
  ((loss >= 5)) && warn "握手丢包约 ${loss}%，线路丢包明显$([[ $1 == v3 ]] && echo "：BBRv3 遇丢包会主动降速，这类线路实测不如 BBRv1")"
  info "测本机上传带宽（最多 5 秒）..."
  bw=$(bbr_upload_mbps)
  if [[ -z $bw ]]; then
    warn "带宽测速失败，按 1000Mbps 计算"; bw=1000
  fi
  ((bw > 100000)) && bw=100000
  info "带宽约 ${bw}Mbps，最远延迟 ${rtt}ms → 单连接缓冲 $(($(bbr_bdp_buf "$bw" "$rtt" "$mem") >> 20)) MB（上限按内存 ${mem}MB）"
  bbr_apply auto "$mem" "$bw" "$rtt" || return 1
  info "握手丢包 ${loss}% → 初始拥塞窗口取 $(bbr_cwnd_pick "$loss")"
  bbr_cwnd_set "$(bbr_cwnd_pick "$loss")" || warn "初始拥塞窗口没设上，不影响 BBR 方案"
  bbr_diff_show "$before" "$(bbr_snapshot)"
  return 0
}

# ---- 初始拥塞窗口（initcwnd / initrwnd）
tpl_initcwnd_sh() {
  cat <<'__TPL__'
#!/bin/sh
# 由 v（server-harden） 生成：给默认路由设置初始拥塞窗口 / 初始接收窗口（initcwnd / initrwnd）
# 用法：server-harden-initcwnd [窗口]；窗口为 0 时去掉设置（恢复内核默认 10）。开机由服务调用。
W=${1:-@@WIN@@}
# 开机时网络可能还没拿到默认路由：最多等 30 秒
i=0
while [ -z "$(ip route show default 2>/dev/null)$(ip -6 route show default 2>/dev/null)" ] && [ $i -lt 30 ]; do
  sleep 1; i=$((i + 1))
done
for f in 4 6; do
  routes=$(ip -$f route show default 2>/dev/null)
  [ -n "$routes" ] || continue
  # 多路径默认路由（nexthop 分多行）照原样改会丢掉路径，跳过
  case $routes in *nexthop*) echo "IPv$f 默认路由是多路径，跳过" >&2; continue ;; esac
  printf '%s\n' "$routes" | while read -r r; do
    # 路由通告（RA）学到的、用下一跳对象（nhid）的路由由内核管理：改不了原路由，只会多建一条不过期的，跳过
    case " $r " in *" proto ra "*|*" nhid "*) continue ;; esac
    # 去掉不能原样传回 ip route change 的字段
    r=$(printf '%s\n' "$r" | sed -E 's/ (initcwnd|initrwnd|expires) [^ ]+//g; s/ (linkdown|dead|offload|trap|rt_offload|rt_trap)//g')
    if [ "$W" -gt 0 ]; then
      # shellcheck disable=SC2086
      ip -$f route change $r initcwnd "$W" initrwnd "$W" || echo "IPv$f 默认路由设置失败：$r" >&2
    else
      # shellcheck disable=SC2086
      ip -$f route change $r || echo "IPv$f 默认路由还原失败：$r" >&2
    fi
  done
done
exit 0
__TPL__
}
tpl_initcwnd_service() {
  cat <<'__TPL__'
# 由 v（server-harden） 生成
[Unit]
Description=Set initcwnd / initrwnd on default routes (server-harden)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=@@SCRIPT@@
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
__TPL__
}
bbr_cwnd_unit() { tpl_render initcwnd_service SCRIPT="$CWND_SCRIPT"; }

# 当前默认路由上的 initcwnd，没设置时为空（内核默认 10）
bbr_cwnd_now() { { ip -4 route show default; ip -6 route show default; } 2>/dev/null | grep -o 'initcwnd [0-9]*' | awk 'NR == 1 {print $2}'; }

# 自动调优用的窗口：握手丢包严重时取小一点，免得新连接一开始的突发加重丢包
bbr_cwnd_pick() { if (($1 >= 20)); then echo 16; else echo 32; fi; }

bbr_cwnd_set() {  # 窗口
  local n=$1 before after
  before=$({ ip -4 route show default; ip -6 route show default; } 2>/dev/null | grep -c .)
  tpl_write "$CWND_SCRIPT" tpl_render initcwnd_sh WIN="$n" || return 1
  chmod 755 "$CWND_SCRIPT"
  "$CWND_SCRIPT" "$n" 2>&1 | sed 's/^/    /'
  after=$({ ip -4 route show default; ip -6 route show default; } 2>/dev/null | grep -c .)
  ((after == before)) || warn "默认路由数量变化（$before → $after），请检查：ip route show default; ip -6 route show default"
  # 能改的默认路由都要设上（RA / nhid 路由由内核管理，脚本跳过）：一条都没设上就撤销，部分成功时提示
  local total set
  total=$({ ip -4 route show default; ip -6 route show default; } 2>/dev/null | grep -v '^[[:space:]]' | grep -vcE ' proto ra | nhid ')
  set=$({ ip -4 route show default; ip -6 route show default; } 2>/dev/null | grep -c "initcwnd $n ")
  if ((total == 0)); then
    err "默认路由都由路由通告（RA）管理，无法设置"; bbr_cwnd_off quiet; return 1
  fi
  if ((set == 0)); then
    err "设置失败（容器虚拟化或网络由其它程序管理时常见），已撤销"
    bbr_cwnd_off quiet; return 1
  fi
  ((set < total)) && warn "只有 $set / $total 条默认路由设置成功"
  { ip -4 route show default; ip -6 route show default; } 2>/dev/null | grep -qE ' proto ra | nhid ' &&
    info "路由通告（RA）学到的 IPv6 默认路由由内核管理，不设置（只影响 IPv6 出站的新连接）"
  if has_systemd; then
    tpl_write "$CWND_UNIT_FILE" bbr_cwnd_unit || return 1
    svc_daemon_reload; svc_enable "$CWND_UNIT"
  else
    mkdir -p "${CWND_LOCALD%/*}"
    printf '#!/bin/sh
# 由 v（server-harden） 生成
%s >/dev/null 2>&1 &
' "$CWND_SCRIPT" >"$CWND_LOCALD"
    chmod 755 "$CWND_LOCALD"
    svc_enable local default
  fi
  ok "初始拥塞窗口 initcwnd / initrwnd = $n（开机自动设置）"
}

bbr_cwnd_off() {  # [quiet]
  [[ -x $CWND_SCRIPT ]] && "$CWND_SCRIPT" 0 &>/dev/null
  if [[ -f $CWND_UNIT_FILE ]]; then
    svc_disable_now "$CWND_UNIT"; rm -f "$CWND_UNIT_FILE"; svc_daemon_reload
  fi
  rm -f "$CWND_LOCALD" "$CWND_SCRIPT"
  [[ ${1:-} == quiet ]] || ok "初始拥塞窗口已恢复内核默认（10）"
}

bbr_cwnd_menu() {
  title "初始拥塞窗口（initcwnd）"
  cat <<'EOF'
  新连接一开始能连发的包数（内核默认 10 个，约 14KB）。调大后网页、API 这类短连接起步更快；
  对代理的大流量下载影响很小。丢包严重的线路不宜过大。同时设置 initrwnd（初始接收窗口）。
EOF
  info "当前：$(bbr_cwnd_now || true)$([[ -z $(bbr_cwnd_now) ]] && echo "内核默认 10")"
  echo
  ui_item 1 "16（保守，丢包较多的线路）"
  ui_item 2 "32（推荐）"
  ui_item 3 "64（激进，干净的大带宽线路）"
  ui_item 4 "恢复内核默认（10）"
  local c
  ui_prompt c
  case $c in
    1) bbr_cwnd_set 16 ;; 2) bbr_cwnd_set 32 ;; 3) bbr_cwnd_set 64 ;;
    4) bbr_cwnd_off ;;
  esac
}

bbr_read_num() {  # bbr_read_num 变量 提示 最小 最大
  local v
  read -rp "$2: " v || return 1
  [[ $v =~ ^[0-9]+$ ]] && ((10#$v >= $3 && 10#$v <= $4)) || { err "请输入 $3-$4 的整数"; return 1; }
  printf -v "$1" '%d' "$((10#$v))"
}

bbr_menu() {
  title "BBR 拥塞控制"
  bbr_show
  echo
  ui_item 1 "自动调优 BBR（推荐：测国内三网延迟和本机带宽，约 10 秒）"
  ui_item 2 "自动调优 BBRv3（需 XanMod 内核；丢包高的线路不如 v1）"
  ui_item 3 "标准 BBR（只开 fq + bbr）"
  ui_item 4 "均衡优化（按内存放大缓冲区）"
  ui_item 5 "跨境高延迟（大窗口，RTT 150ms+ 的落地 / 中转机）"
  ui_item 6 "低延迟（游戏 / SSH / 网页，压低发送队列）"
  ui_item 7 "按带宽定制（输入带宽和延迟，按 BDP 算缓冲区）"
  ui_item 8 "恢复默认（还原修改前的参数）"
  if [[ -n $(bbr_xm_pkgs) ]]; then
    ui_item 9 "卸载 BBRv3 内核（删除 XanMod，切回系统内核）"
  else
    ui_item 9 "安装 BBRv3 内核（XanMod，需重启）"
  fi
  ui_item 10 "初始拥塞窗口（initcwnd，新连接起步更快）"
  local c mem bw rtt
  ui_prompt c
  mem=$(mem_mb)
  case $c in
    [1-7])
      grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || modprobe tcp_bbr &>/dev/null
      if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
        if in_container; then err "容器虚拟化（LXC/OpenVZ）共用宿主机内核，无法开启 BBR，需要服务商在宿主机开启"
        else err "内核没有 BBR 模块（需要 4.9+），当前 $(uname -r)"; fi
        return
      fi
      in_container && warn "容器虚拟化可能无法修改部分参数"
      ;;&
    1) bbr_auto v1 || return ;;
    2) bbr_auto v3 || return; bbr_is_xanmod || return ;;
    3) bbr_apply basic "$mem" ;;
    4) bbr_apply balanced "$mem" ;;
    5) bbr_apply longhaul "$mem" ;;
    6) bbr_apply lowlat "$mem" ;;
    7)
      info "带宽取本机端口和对端的较小值；延迟为客户端到本机的 ping 值（如国内到美西约 150-200ms）"
      bbr_read_num bw "带宽（Mbps）" 1 100000 || return
      bbr_read_num rtt "往返延迟（ms）" 1 1000 || return
      local buf cap
      buf=$(bbr_bdp_buf "$bw" "$rtt" "$mem") cap=$(bbr_buf_cap "$mem" big)
      info "BDP $((bw * rtt * 125 >> 10)) KB，缓冲区上限取 $((buf >> 20)) MB"
      ((buf >= cap && bw * rtt * 250 > cap)) && warn "已按内存（${mem} MB）限制在 $((cap >> 20)) MB，单连接跑不满该带宽"
      bbr_apply custom "$mem" "$bw" "$rtt" ;;
    8)
      bbr_restore_orig
      rm -f "$BBR_FILE" "$BBR_ORIG"
      bbr_cwnd_off quiet
      # 应用方案时注释掉的 sysctl.conf 同名设置，恢复回来（重启后生效）
      sed -i -E 's/^# server-harden: (net\.(core|ipv4)\.)/\1/' /etc/sysctl.conf 2>/dev/null
      ok "已恢复为 $(cc_now)，队列 $(sysctl -n net.core.default_qdisc 2>/dev/null)"
      return ;;
    9)
      if [[ -n $(bbr_xm_pkgs) ]]; then bbr_xanmod_remove; else bbr_xanmod_install; fi
      return ;;
    10) bbr_cwnd_menu; return ;;
    *) return ;;
  esac
  if [[ $(cc_now) == bbr ]]; then
    ok "已应用：$(bbr_profile_name "$(bbr_profile)")（写入 $BBR_FILE）"
    # 4.13 起 BBR 自带 pacing，不依赖 fq，已存在网卡的队列要等重启才换也没关系；更老的内核才需要提示
    bbr_kernel_ge 4 13 || info "队列 fq 对已存在的网卡在重启后生效；BBR 在 4.13 以下内核依赖 fq，重启前效果可能打折"
  else
    err "开启失败，当前为 $(cc_now)"
  fi
}
# ---------- 17. IPv4 优先 / IPv6 管理 ----------
# IPv4 优先：在 /etc/gai.conf 写入 glibc 默认优先级表并把 ::ffff:0:0/96 提到 100
#   （出现任意 precedence 行时 glibc 不再使用内置表，所以整张表都要写全）。
#   只影响走 getaddrinfo 的程序（curl、apt、大多数服务），不影响已有连接。
# IPv6 开关：sysctl 的 disable_ipv6，写入 $IPV6_FILE 持久化；lo 保持开启，避免监听 ::1 的服务出错。
v6_stack() { [[ -e /proc/sys/net/ipv6 ]]; }
v6_disabled() { [[ $(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null) == 1 ]]; }
v6_global_addrs() { ip -6 -o addr show scope global 2>/dev/null | awk '{print $2": "$4}'; }
gai_v4_first() { ((!IS_ALPINE)) && grep -qF "$GAI_BEGIN" /etc/gai.conf 2>/dev/null; }

# 实际解析顺序：getaddrinfo 排序后的第一个地址族
gai_first_family() {
  local a
  a=$(getent ahosts www.cloudflare.com 2>/dev/null | awk 'NR==1{print $1}')
  # musl 的 getent 没有 ahosts
  [[ -n $a ]] || a=$(getent hosts www.cloudflare.com 2>/dev/null | awk 'NR==1{print $1}')
  [[ -z $a ]] && echo "解析失败" || { [[ $a == *:* ]] && echo IPv6 || echo IPv4; }
}

# net_probe <4|6>：出口连通性，输出出口 IP
net_probe() {
  curl -"$1" -fsS --max-time 6 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | awk -F= '$1=="ip"{print $2}'
}

gai_set_v4_first() {
  touch /etc/gai.conf
  sed -i "/^$GAI_BEGIN\$/,/^$GAI_END\$/d" /etc/gai.conf
  # 注释掉其它未注释的 precedence 行，避免与我们的表冲突
  sed -i -E 's/^([[:space:]]*precedence[[:space:]])/# server-harden: \1/' /etc/gai.conf
  cat >>/etc/gai.conf <<EOT
$GAI_BEGIN
precedence ::1/128       50
precedence ::/0          40
precedence 2002::/16     30
precedence ::/96         20
precedence ::ffff:0:0/96 100
$GAI_END
EOT
}

gai_unset_v4_first() {
  [[ -f /etc/gai.conf ]] || return 0
  sed -i "/^$GAI_BEGIN\$/,/^$GAI_END\$/d" /etc/gai.conf
  sed -i -E 's/^# server-harden: //' /etc/gai.conf
}

v6_disable() {
  printf '# 由 v（server-harden） 生成\nnet.ipv6.conf.all.disable_ipv6 = 1\nnet.ipv6.conf.default.disable_ipv6 = 1\nnet.ipv6.conf.lo.disable_ipv6 = 0\n' >"$IPV6_FILE"
  sysctl -p "$IPV6_FILE" &>/dev/null
  sysctl_persist
}

v6_enable() {
  rm -f "$IPV6_FILE"
  # 其它地方的 disable_ipv6 = 1 也会在开机时重新关掉 IPv6，一并注释
  sed -i -E '/^[[:space:]]*net\.ipv6\.conf\.[^.]+\.disable_ipv6[[:space:]]*=[[:space:]]*1/s/^/# server-harden: /' \
    /etc/sysctl.conf /etc/sysctl.d/*.conf 2>/dev/null
  local d
  sysctl -qw net.ipv6.conf.all.disable_ipv6=0 net.ipv6.conf.default.disable_ipv6=0 &>/dev/null
  for d in /proc/sys/net/ipv6/conf/*/disable_ipv6; do echo 0 >"$d" 2>/dev/null; done
}

ipv6_status() {
  local p4 p6 addrs
  if ! v6_stack; then
    warn "IPv6 协议栈不存在（内核启动参数 ipv6.disable=1 或内核未编译），sysctl 无法开启"
  elif v6_disabled; then
    info "IPv6：已禁用（sysctl disable_ipv6）"
  else
    addrs=$(v6_global_addrs)
    [[ -n $addrs ]] && { ok "IPv6：已启用，公网地址："; sed 's/^/      /' <<<"$addrs"; } ||
      info "IPv6：已启用，但没有公网 IPv6 地址"
  fi
  if ((IS_ALPINE)); then info "地址优先级：musl 内置规则（不支持 /etc/gai.conf，无法调整）"
  else gai_v4_first && ok "地址优先级：IPv4 优先（/etc/gai.conf）" || info "地址优先级：系统默认（有 IPv6 时优先 IPv6）"; fi
  info "实际解析首选：$(gai_first_family)"
  if command -v curl >/dev/null; then
    p4=$(net_probe 4); p6=$(v6_stack && ! v6_disabled && net_probe 6)
    printf "    %-12s %s\n" "IPv4 出口" "${p4:-${C_R}不通${C_0}}" "IPv6 出口" "${p6:-${C_Y}不通${C_0}}"
  fi
}

ipv6_menu() {
  title "IPv4 优先 / IPv6 管理"
  ipv6_status
  echo
  ui_item 1 "开启 IPv4 优先（保留 IPv6，仅调整出站首选）"
  ui_item 2 "恢复默认优先级"
  ui_item 3 "禁用 IPv6"
  ui_item 4 "启用 IPv6"
  local c cip
  ui_prompt c
  if [[ $c == [12] ]] && ((IS_ALPINE)); then
    err "Alpine 的 musl libc 不读 /etc/gai.conf，系统级 IPv4 优先无法设置"
    info "可选：只需要 IPv4 出站时用 3) 禁用 IPv6；或在各程序里单独设置（如 sing-box 的 domain_strategy）"
    return 1
  fi
  case $c in
    1)
      gai_set_v4_first
      ok "已开启 IPv4 优先，新发起的连接立即生效，实际解析首选：$(gai_first_family)"
      info "不经 glibc 解析的程序（如 Go 静态编译的 Xray、部分 Node 程序）需在其自身配置里设置" ;;
    2)
      gai_unset_v4_first
      ok "已恢复默认优先级，实际解析首选：$(gai_first_family)" ;;
    3)
      v6_stack || { err "IPv6 协议栈不存在，无需禁用"; return 1; }
      v6_disabled && [[ -f $IPV6_FILE ]] && { ok "IPv6 已是禁用状态"; return; }
      cip=$(client_ip)
      if [[ $cip == *:* && $cip != ::ffff:* ]]; then
        err "你当前通过 IPv6 ($cip) 登录，禁用会立即断开且无法再连回，已取消"; return 1
      fi
      cat <<'EOT'
  影响：本机所有网卡的 IPv6 地址立即被移除（lo 的 ::1 保留）；只能通过 IPv6 访问的
        服务、域名的 AAAA 记录、EasyTier / 节点的 IPv6 入口都会失效。
EOT
      confirm "确认禁用 IPv6？" N || return
      v6_disable
      v6_disabled && ok "已禁用 IPv6（持久化：$IPV6_FILE）" || err "禁用失败（容器虚拟化可能不允许修改）" ;;
    4)
      v6_stack || { err "IPv6 协议栈不存在：需去掉内核启动参数 ipv6.disable=1（$( ((IS_ALPINE)) && echo "/etc/update-extlinux.conf 或 /etc/default/grub" || echo "/etc/default/grub 后 update-grub")）并重启"; return 1; }
      v6_enable
      if v6_disabled; then
        err "启用失败（容器虚拟化可能不允许修改）"; return 1
      fi
      ok "已启用 IPv6"
      info "等待路由通告分配地址（最多 10 秒）..."
      local i
      for i in {1..10}; do [[ -n $(v6_global_addrs) ]] && break; sleep 1; done
      if [[ -n $(v6_global_addrs) ]]; then
        ok "已获得公网 IPv6 地址："; v6_global_addrs | sed 's/^/      /'
      else
        warn "暂未获得公网 IPv6 地址：静态配置的 IPv6 在禁用时已被移除，需重启网络服务或重启服务器才会恢复"
      fi ;;
  esac
}

# ---------- 18. EasyTier 私有组网 / 中继 ----------
# 二进制取自 GitHub Release，按 API 给出的 sha256 校验。菜单参数存 $ET_CONF，每次修改后
# 重新生成 $ET_TOML（easytier-core --check-config 校验）并重启服务。始终开启 private_mode：
# 只有网络名和密钥都相同的节点能连接，本机不会被其它网络当作公共中继。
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
et_installed() { [[ -x $ET_CORE && -x $ET_CLI ]]; }
et_version() { "$ET_CORE" --version 2>/dev/null | awk '{print $2}'; }
et_active() { svc_active "$ET_UNIT"; }
et_ipv6_ok() { [[ -e /proc/net/if_inet6 && $(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null) == 0 ]]; }
et_cli() { "$ET_CLI" -p "$ET_RPC" "$@"; }

et_arch() {
  case $(uname -m) in
    x86_64|aarch64|riscv64|loongarch64) uname -m ;;
    armv7l) echo armv7hf ;;
    *) return 1 ;;
  esac
}

et_load() {
  ET_NAME="" ET_SECRET="" ET_ROLE=node ET_IP=dhcp ET_PORT=11010 ET_PEERS="" ET_PROXY=""
  # shellcheck disable=SC1090
  [[ -s $ET_CONF ]] && . "$ET_CONF"
}

et_save() {
  (umask 077; printf 'ET_NAME=%q\nET_SECRET=%q\nET_ROLE=%q\nET_IP=%q\nET_PORT=%q\nET_PEERS=%q\nET_PROXY=%q\n' \
    "$ET_NAME" "$ET_SECRET" "$ET_ROLE" "$ET_IP" "$ET_PORT" "$ET_PEERS" "$ET_PROXY" >"$ET_CONF")
}

et_ready() {
  et_installed || { err "EasyTier 未安装，请先选 1"; return 1; }
  [[ -s $ET_CONF ]] || { err "尚未配置，请先选 2"; return 1; }
}

valid_cidr4() { [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]]; }

# 对等节点地址：省略协议时补 tcp://；不允许空白、引号、反斜杠（直接写进 TOML 字符串）
et_norm_peer() {
  local p=$1
  [[ $p == *://* ]] || p="tcp://$p"
  [[ $p =~ ^(tcp|udp|ws|wss|wg|quic|faketcp)://[^[:space:]\"\\]+:[0-9]+(/[^[:space:]\"\\]*)?$ ]] ||
    { err "地址格式不对，忽略：$1"; return 1; }
  echo "$p"
}

et_toml() {
  local p l
  echo "# 由 v（server-harden） 生成，请用菜单修改（手改会被覆盖）"
  printf 'hostname = "%s"\ninstance_name = "default"\n' "$(hostname -s)"
  if [[ $ET_ROLE == relay ]]; then echo 'dhcp = false'
  elif [[ $ET_IP == dhcp ]]; then echo 'dhcp = true'
  else printf 'dhcp = false\nipv4 = "%s"\n' "$ET_IP"; fi
  l="\"tcp://0.0.0.0:$ET_PORT\", \"udp://0.0.0.0:$ET_PORT\""
  et_ipv6_ok && l+=", \"tcp://[::]:$ET_PORT\", \"udp://[::]:$ET_PORT\""
  echo "listeners = [$l]"
  printf '\n[network_identity]\nnetwork_name = "%s"\nnetwork_secret = "%s"\n' "$ET_NAME" "$ET_SECRET"
  for p in $ET_PEERS; do printf '\n[[peer]]\nuri = "%s"\n' "$p"; done
  [[ $ET_ROLE == node ]] && for p in $ET_PROXY; do printf '\n[[proxy_network]]\ncidr = "%s"\n' "$p"; done
  printf '\n[flags]\nprivate_mode = true\ndev_name = "%s"\n' "$ET_DEV"
  [[ $ET_ROLE == relay ]] && echo 'no_tun = true'
  return 0
}

tpl_easytier_service() {
  cat <<'__TPL__'
# 由 v（server-harden） 生成
[Unit]
Description=EasyTier (server-harden)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=@@CORE@@ -c @@TOML@@ --rpc-portal @@RPC@@
WorkingDirectory=@@DIR@@
Restart=always
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
__TPL__
}
tpl_easytier_openrc() {
  cat <<'__TPL__'
#!/sbin/openrc-run
# 由 v（server-harden） 生成
name="easytier"
description="EasyTier (server-harden)"
command="@@CORE@@"
command_args="-c @@TOML@@ --rpc-portal @@RPC@@"
directory="@@DIR@@"
supervisor=supervise-daemon
respawn_delay=5
respawn_max=0
rc_ulimit="-n 1048576"
output_log="/var/log/@@UNIT@@.log"
error_log="/var/log/@@UNIT@@.log"

depend() {
  need net
  after firewall
}

start_pre() {
  modprobe tun 2>/dev/null
  checkpath -f -m 0600 "/var/log/@@UNIT@@.log"
  # 日志超过 5M 时清空（只在启动时检查）
  [ $(wc -c <"/var/log/@@UNIT@@.log") -lt 5242880 ] || : >"/var/log/@@UNIT@@.log"
}
__TPL__
}
et_unit() {
  local t=easytier_service
  ((IS_ALPINE)) && t=easytier_openrc
  tpl_render "$t" CORE="$ET_CORE" TOML="$ET_TOML" RPC="$ET_RPC" DIR="$ET_DIR" UNIT="$ET_UNIT"
}

# 生成配置 → 校验 → 写 unit → 重启
et_apply() {
  mkdir -p "$ET_DIR" && chmod 700 "$ET_DIR"
  (umask 077; et_toml >"$ET_TOML.new")
  # 校验失败时 easytier 会在当前目录写 panic 日志，放进 $ET_DIR
  if ! (cd "$ET_DIR" && "$ET_CORE" -c "$ET_TOML.new" --check-config &>/dev/null); then
    err "配置校验失败，未应用"; rm -f "$ET_TOML.new"; return 1
  fi
  mv -f "$ET_TOML.new" "$ET_TOML"
  tpl_write "$ET_UNIT_FILE" et_unit || return 1
  ((IS_ALPINE)) && chmod 755 "$ET_UNIT_FILE"
  svc_enable_restart "$ET_UNIT"
  sleep 2
  if et_active; then
    ok "EasyTier 已启动"
  else
    err "启动失败，最近日志："
    svc_logs "$ET_UNIT" 20 | sed 's/^/    /'
    return 1
  fi
}

et_fw_open() {
  local p=$1
  if ufw_active; then
    ufw allow "$p/tcp" comment 'EasyTier (server-harden)' >/dev/null &&
      ufw allow "$p/udp" comment 'EasyTier (server-harden)' >/dev/null && ok "UFW 已放行 $p/tcp、$p/udp"
  elif firewalld_active; then
    firewall-cmd -q --permanent --add-port="$p/tcp" --add-port="$p/udp" && firewall-cmd -q --reload &&
      ok "firewalld 已放行 $p/tcp、$p/udp"
  elif command -v nft >/dev/null && nft list ruleset 2>/dev/null | grep 'hook input.*policy drop' >/dev/null; then
    warn "检测到自定义 nftables 默认丢弃策略，请自行放行 TCP/UDP $p"
  fi
  warn "如有云厂商安全组，请放行 TCP + UDP $p"
}

et_fw_close() {
  local p=$1
  if ufw_active; then
    ufw delete allow "$p/tcp" &>/dev/null; ufw delete allow "$p/udp" &>/dev/null
  elif firewalld_active; then
    firewall-cmd -q --permanent --remove-port="$p/tcp" --remove-port="$p/udp" &>/dev/null; firewall-cmd -q --reload
  fi
}

# 信任虚拟网卡：同网络节点可访问本机所有端口（UFW 默认拒绝入站，否则虚拟 IP 上也不通）
et_fw_trusted() {
  if ufw_active; then ufw status 2>/dev/null | grep -F " on $ET_DEV" >/dev/null
  elif firewalld_active; then [[ $(firewall-cmd --get-zone-of-interface="$ET_DEV" 2>/dev/null) == trusted ]]
  else return 0; fi
}

et_fw_trust() {
  if ufw_active; then
    ufw allow in on "$ET_DEV" comment 'EasyTier (server-harden)' >/dev/null && ok "UFW 已信任网卡 $ET_DEV"
  elif firewalld_active; then
    firewall-cmd -q --permanent --zone=trusted --add-interface="$ET_DEV" && firewall-cmd -q --reload &&
      ok "firewalld 已将 $ET_DEV 加入 trusted 区域"
  fi
}

et_fw_untrust() {
  if ufw_active; then
    ufw delete allow in on "$ET_DEV" &>/dev/null
  elif firewalld_active; then
    firewall-cmd -q --permanent --zone=trusted --remove-interface="$ET_DEV" &>/dev/null; firewall-cmd -q --reload
  fi
}

et_install() {
  title "安装 / 升级 EasyTier"
  has_init || { err "需要 systemd 或 OpenRC"; return 1; }
  local arch rel tag asset url sha tmp dir
  arch=$(et_arch) || { err "不支持的架构：$(uname -m)"; return 1; }
  pkg_install curl unzip jq || return 1
  rel=$(curl -fsSL --max-time 20 "https://api.github.com/repos/$ET_REPO/releases/latest") ||
    { err "获取最新版本失败（GitHub API）"; return 1; }
  tag=$(jq -r .tag_name <<<"$rel")
  asset="easytier-linux-$arch-$tag.zip"
  url=$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .browser_download_url' <<<"$rel")
  sha=$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .digest // empty' <<<"$rel")
  [[ -n $url ]] || { err "$tag 中没有 $asset"; return 1; }
  if ((IS_ALPINE)) && [[ ! -c /dev/net/tun ]]; then
    modprobe tun 2>/dev/null
    grep -qx tun /etc/modules 2>/dev/null || echo tun >>/etc/modules   # 开机加载
  fi
  if et_installed; then
    info "当前版本 $(et_version)，最新 $tag"
    [[ $(et_version) == "${tag#v}-"* ]] && { confirm "已是最新版，仍要重新安装？" N || return 0; }
  fi

  tmp=$(mktemp -d -p /var/tmp 2>/dev/null || mktemp -d)   # /tmp 可能是小内存盘
  dir=$tmp/easytier-linux-$arch
  info "下载 $asset ..."
  if ! curl -fsSL --retry 3 --max-time 300 -o "$tmp/et.zip" "$url"; then
    err "下载失败"; rm -rf "$tmp"; return 1
  fi
  if [[ $sha == sha256:* ]]; then
    if ! sha256sum -c --quiet - <<<"${sha#sha256:}  $tmp/et.zip"; then
      err "SHA256 校验失败"; rm -rf "$tmp"; return 1
    fi
    ok "SHA256 校验通过"
  else
    warn "GitHub 未提供该文件的校验值"
    confirm "仍然安装？" N || { rm -rf "$tmp"; return 1; }
  fi
  if ! unzip -q -o "$tmp/et.zip" -d "$tmp" || ! "$dir/easytier-core" --version &>/dev/null; then
    err "解压失败或二进制无法运行"; rm -rf "$tmp"; return 1
  fi
  # 先写临时文件再 rename，替换运行中的二进制不会 Text file busy
  install -m 755 "$dir/easytier-core" "$ET_CORE.new" && mv -f "$ET_CORE.new" "$ET_CORE"
  install -m 755 "$dir/easytier-cli" "$ET_CLI.new" && mv -f "$ET_CLI.new" "$ET_CLI"
  rm -rf "$tmp"
  ok "已安装 EasyTier $(et_version)（仅 easytier-core / easytier-cli，无 GUI / Web）"

  if [[ -s $ET_CONF ]]; then
    et_load; et_apply
  else
    confirm "现在配置网络？" Y && et_configure
  fi
}

et_configure() {
  title "EasyTier 配置"
  et_installed || { err "EasyTier 未安装，请先选 1"; return 1; }
  if [[ -f $ET_UNIT_FILE ]] && ! grep -F 'server-harden' "$ET_UNIT_FILE" >/dev/null; then
    err "$ET_UNIT_FILE 不是本脚本创建的，请先移除原有的 EasyTier 服务"; return 1
  fi
  et_load
  local old_port="" v p peers=() proxy=()
  [[ -s $ET_CONF ]] && old_port=$ET_PORT
  cat <<'EOF'
  角色：
    1) 组网节点：分配虚拟 IP，与同网络节点互通，可把本机所在内网共享出去
    2) 纯中继：不建虚拟网卡，只为同网络节点转发流量 / 协助打洞
  始终开启 private_mode：网络名和密钥都相同的节点才能连接或借用本机中继。
  以下各项回车保留 [] 中的当前值。
EOF
  read -rp "角色 [$([[ $ET_ROLE == relay ]] && echo 2 || echo 1)]: " v
  case ${v:-$([[ $ET_ROLE == relay ]] && echo 2 || echo 1)} in
    1) ET_ROLE=node ;; 2) ET_ROLE=relay ;; *) err "无效选择"; return 1 ;;
  esac

  [[ -n $ET_NAME ]] || ET_NAME="net-$(LC_ALL=C tr -dc 'a-z0-9' </dev/urandom | head -c 8)"
  read -rp "网络名（所有节点相同）[$ET_NAME]: " v
  ET_NAME=${v:-$ET_NAME}
  [[ $ET_NAME =~ ^[A-Za-z0-9._-]{1,64}$ ]] || { err "网络名只能用字母数字 . _ -，最长 64"; return 1; }

  [[ -n $ET_SECRET ]] || ET_SECRET=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 32)
  read -rp "网络密钥（所有节点相同，首个节点可直接回车用随机值）[$ET_SECRET]: " v
  ET_SECRET=${v:-$ET_SECRET}
  [[ $ET_SECRET =~ ^[[:graph:]]{8,128}$ && $ET_SECRET != *[\"\'\\]* ]] ||
    { err "密钥需 8-128 位可见字符，不含引号和反斜杠"; return 1; }

  if [[ $ET_ROLE == node ]]; then
    [[ -c /dev/net/tun ]] || warn "没有 /dev/net/tun（容器虚拟化需在面板开启 TUN），组网节点可能无法启动"
    read -rp "本机虚拟 IPv4（如 10.126.126.1/24，dhcp=自动分配）[$ET_IP]: " v
    v=${v:-$ET_IP}
    [[ $v == dhcp || $v == */* ]] || v="$v/24"
    [[ $v == dhcp ]] || valid_cidr4 "$v" || { err "IP 格式不对"; return 1; }
    ET_IP=$v
  fi

  read -rp "监听端口（TCP + UDP）[$ET_PORT]: " v
  v=${v:-$ET_PORT}
  [[ $v =~ ^[0-9]+$ ]] && ((v >= 1 && v <= 65535)) || { err "端口无效"; return 1; }
  if [[ $v != "$old_port" ]] && [[ -n $(ss -Htuln "sport = :$v" 2>/dev/null) ]]; then
    err "端口 $v 已被占用"; return 1
  fi
  ET_PORT=$v

  echo "对等节点：本机启动后主动连接的其它节点，如 tcp://1.2.3.4:11010（省略协议默认 tcp）"
  echo "         网络里的第一个节点留空即可，其它节点填它的地址"
  read -rp "对等节点，空格分隔（- 清空）[${ET_PEERS:-无}]: " v
  if [[ $v == - ]]; then ET_PEERS=""
  elif [[ -n $v ]]; then
    for p in $v; do p=$(et_norm_peer "$p") && peers+=("$p"); done
    ET_PEERS="${peers[*]}"
  fi

  if [[ $ET_ROLE == node ]]; then
    read -rp "共享本机所在内网（子网代理，如 192.168.1.0/24，空格分隔，- 清空）[${ET_PROXY:-无}]: " v
    if [[ $v == - ]]; then ET_PROXY=""
    elif [[ -n $v ]]; then
      for p in $v; do valid_cidr4 "$p" && proxy+=("$p") || err "网段格式不对，忽略：$p"; done
      ET_PROXY="${proxy[*]}"
    fi
  fi

  echo
  info "角色 $([[ $ET_ROLE == relay ]] && echo 纯中继 || echo 组网节点)，网络 $ET_NAME，端口 $ET_PORT"
  [[ $ET_ROLE == node ]] && info "虚拟 IP $ET_IP，子网代理 ${ET_PROXY:-无}"
  info "对等节点 ${ET_PEERS:-无}"
  confirm "应用？" Y || return

  et_save
  et_apply || return 1
  if [[ $old_port != "$ET_PORT" ]]; then
    [[ -n $old_port ]] && et_fw_close "$old_port"
    et_fw_open "$ET_PORT"
  fi
  if [[ $ET_ROLE == relay ]]; then
    et_fw_untrust
  elif ! et_fw_trusted && confirm "信任虚拟网卡 $ET_DEV（同网络节点可访问本机所有端口）？" Y; then
    et_fw_trust
  fi
  et_join_info
}

et_peers() {
  title "EasyTier 对等节点"
  et_ready || return 1
  et_load
  local -a peers
  local v i p
  read -ra peers <<<"$ET_PEERS"
  if ((${#peers[@]})); then
    for i in "${!peers[@]}"; do ui_item $((i + 1)) "${peers[i]}"; done
  else
    info "当前没有对等节点"
  fi
  read -rp "输入地址添加（空格分隔），或输入编号删除（回车返回）: " v
  [[ -n $v ]] || return
  if [[ $v =~ ^[0-9]+$ ]]; then
    ((v >= 1 && v <= ${#peers[@]})) || { err "编号无效"; return 1; }
    unset 'peers[v-1]'
  else
    for p in $v; do p=$(et_norm_peer "$p") && peers+=("$p"); done
  fi
  ET_PEERS="${peers[*]}"
  et_save
  et_apply
}

et_status() {
  title "EasyTier 状态"
  et_ready || return 1
  et_active || { err "服务未运行，请查看日志"; return 1; }
  et_cli node info
  echo "${C_W}节点${C_0}"
  et_cli peer
  echo "${C_W}路由${C_0}"
  et_cli route
}

et_join_info() {
  et_load
  local ip4 ip6
  ip4=$(local_ip4)
  et_ipv6_ok && ip6=$(ip -6 route get 2606:4700:4700::1111 2>/dev/null |
    awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}')
  title "接入信息"
  echo "  网络名：$ET_NAME"
  echo "  密钥：  $ET_SECRET"
  [[ -n $ip4 ]] && echo "  地址：  tcp://$ip4:$ET_PORT   udp://$ip4:$ET_PORT"
  [[ -n ${ip6:-} ]] && echo "          tcp://[$ip6]:$ET_PORT"
  [[ $ip4 =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]] &&
    warn "出口地址是内网地址（NAT 机器），请换成公网 IP 和映射后的端口"
  cat <<EOF
  其它服务器：运行本脚本 → EasyTier → 配置，填同样的网络名和密钥，对等节点填上面的地址
  其它设备（命令行）：
    easytier-core --network-name $ET_NAME --network-secret '$ET_SECRET' -d \\
      -p tcp://${ip4:-<本机IP>}:$ET_PORT --private-mode true
EOF
}

et_uninstall() {
  title "卸载 EasyTier"
  et_installed || [[ -f $ET_UNIT_FILE ]] || { info "未安装"; return 0; }
  confirm "停止服务并删除 EasyTier 程序、配置与防火墙规则？" N || return
  et_load
  if [[ -f $ET_UNIT_FILE ]] && grep -F 'server-harden' "$ET_UNIT_FILE" >/dev/null; then
    svc_disable_now "$ET_UNIT"
    rm -f "$ET_UNIT_FILE" "/var/log/$ET_UNIT.log"
    svc_daemon_reload
  fi
  [[ -s $ET_CONF ]] && et_fw_close "$ET_PORT"
  et_fw_untrust
  rm -rf "$ET_CORE" "$ET_CLI" "$ET_DIR" "$ET_CONF"
  ok "已卸载"
}

easytier_menu() {
  title "EasyTier 私有组网 / 中继"
  et_load
  if et_installed; then
    info "版本 $(et_version)，服务$(et_active && echo 运行中 || echo 未运行)"
    if [[ -s $ET_CONF ]]; then
      info "网络 $ET_NAME，$([[ $ET_ROLE == relay ]] && echo 纯中继 || echo "组网节点 $ET_IP")，监听 TCP/UDP $ET_PORT，对等节点 $(wc -w <<<"$ET_PEERS") 个"
    fi
  else
    info "未安装"
  fi
  echo
  ui_item 1 "安装 / 升级到最新版"
  ui_item 2 "配置（角色、网络名、密钥、虚拟 IP、端口、对等节点）"
  ui_item 3 "添加 / 删除对等节点"
  ui_item 4 "查看节点与路由"
  ui_item 5 "显示接入信息（给其它节点用）"
  ui_item 6 "重启服务"
  ui_item 7 "最近日志"
  ui_item 8 "卸载"
  local c
  ui_prompt c
  case $c in
    1) et_install ;;
    2) et_configure ;;
    3) et_peers ;;
    4) et_status ;;
    5) et_ready && et_join_info ;;
    6) et_ready && svc_restart "$ET_UNIT" && sleep 2 && et_active && ok "已重启" ;;
    7) svc_logs "$ET_UNIT" 50 ;;
    8) et_uninstall ;;
  esac
}

# ---------- 19. 3x-ui（可选 Nginx 伪装站） ----------
# 两种模式（XUI_SITE）：
#   1 = 带伪装站：需要自己的域名，下面说的 nginx / certbot / 订阅都只在这个模式
#   0 = 不要伪装站：只填 Reality 目标域名（借用别人的网站，如 www.sony.jp），Target 直接是 域名:443，
#       不装 nginx、不申请证书、不开 80；订阅服务关闭，部署完直接给 vless:// 分享链接
# 443 留给 Xray（脚本经面板 API 自动建 VLESS + Reality 入站和客户端），nginx 只听 127.0.0.1:$XUI_TLS_PORT 作为 Reality
# 的回落目标：未通过 Reality 认证的连接被原样转给 nginx，看到的是一个普通静态站。
# 证书由 certbot webroot 签发（80 端口 /.well-known/acme-challenge/），不用 3x-ui 自带的申请。
# 面板与订阅服务都只听 127.0.0.1，面板走 ssh -L。订阅经 nginx 挂在伪装站域名的随机路径下，并且走单独的公网
# TLS 端口（XUI_SUB_PUB），不经过 443：443 入站的 Target / SNI 改成别的网站、或手动加别的入站，订阅都不受影响。
# 旧部署（没有 XUI_SUB_PUB）在升级 / 重新部署时自动补上；Target 仍指向本机时，经 443 的旧订阅地址也继续可用。
# nginx 不认识的 SNI 直接拒绝握手、不认识的 Host 返回 444，避免暴露面板/订阅等多余信息。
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
readonly XUI_ACCESS_LOG=/var/log/x-ui/access.log
readonly XUI_GEO_UNIT=server-harden-geo-update
readonly XUI_GEO_UPDATER=/usr/local/sbin/$XUI_GEO_UNIT
readonly XUI_GEO_STAMP=$STATE_DIR/geo-updated
readonly XUI_GEO_AT=04:30 XUI_GEO_TZ=Asia/Shanghai   # 国内凌晨，重启 x-ui 影响最小

xui_installed() { [[ -x $XUI_BIN ]]; }
xui_version() { "$XUI_BIN" -v 2>/dev/null; }
xui_active() { svc_active "$XUI_UNIT"; }
xui_ours() { [[ ! -f $XUI_UNIT_FILE ]] || grep -F 'server-harden' "$XUI_UNIT_FILE" >/dev/null; }
xui_cert() { echo "/etc/letsencrypt/live/$XUI_DOMAIN"; }
xui_site() { echo "/var/www/$XUI_DOMAIN"; }
# 订阅地址前缀（不含路径）：走公网订阅端口，不经过 443
xui_sub_base() { echo "https://$XUI_DOMAIN${XUI_SUB_PUB:+:$XUI_SUB_PUB}"; }
# Reality 回落目标：带伪装站时是本机 nginx，否则是目标网站本身
xui_target() { if ((XUI_SITE)); then echo "127.0.0.1:$XUI_TLS_PORT"; else echo "$XUI_DOMAIN:443"; fi; }

xui_arch() {
  case $(uname -m) in
    x86_64) echo amd64 ;;
    aarch64) echo arm64 ;;
    armv7l) echo armv7 ;;
    armv6l) echo armv6 ;;
    i?86) echo 386 ;;
    s390x) echo s390x ;;
    *) return 1 ;;
  esac
}

xui_load() {
  XUI_SITE=1 XUI_DOMAIN="" XUI_TLS_PORT=8443 XUI_PANEL_PORT="" XUI_SUB_PORT="" XUI_SUB_PATH=""
  XUI_REMARK="" XUI_CLIENT="" XUI_TRAFFIC_GB=0 XUI_RESET_DAY=0 XUI_CLASH_PATH="" XUI_SUB_PUB=""
  # shellcheck disable=SC1090
  [[ -s $XUI_CONF ]] && . "$XUI_CONF"
}

xui_save() {
  (umask 077; printf 'XUI_SITE=%q\nXUI_DOMAIN=%q\nXUI_TLS_PORT=%q\nXUI_PANEL_PORT=%q\nXUI_SUB_PORT=%q\nXUI_SUB_PATH=%q\nXUI_REMARK=%q\nXUI_CLIENT=%q\nXUI_TRAFFIC_GB=%q\nXUI_RESET_DAY=%q\nXUI_CLASH_PATH=%q\nXUI_SUB_PUB=%q\n' \
    "$XUI_SITE" "$XUI_DOMAIN" "$XUI_TLS_PORT" "$XUI_PANEL_PORT" "$XUI_SUB_PORT" "$XUI_SUB_PATH" \
    "$XUI_REMARK" "$XUI_CLIENT" "$XUI_TRAFFIC_GB" "$XUI_RESET_DAY" "$XUI_CLASH_PATH" "$XUI_SUB_PUB" >"$XUI_CONF")
}

xui_ready() {
  xui_installed || { err "3x-ui 未安装，请先选 1"; return 1; }
  [[ -s $XUI_CONF ]] || { err "尚未部署，请先选 1"; return 1; }
}

rand_str() { LC_ALL=C tr -dc "${2:-a-z0-9}" </dev/urandom | head -c "$1"; }

# 20000-59999 中一个未占用的 TCP 端口
rand_free_port() {
  local p
  while :; do
    p=$((20000 + RANDOM % 40000))
    [[ -z $(ss -Htln "sport = :$p" 2>/dev/null) ]] && { echo "$p"; return; }
  done
}

# 域名的全部 A / AAAA 地址；musl 的 getent 没有 ahosts，退回 busybox nslookup
resolve_addrs() {
  local out
  out=$(getent ahosts "$1" 2>/dev/null | awk '{print $1}' | sort -u)
  [[ -n $out ]] || out=$(nslookup "$1" 2>/dev/null |
    awk '/^Name:/ {f = 1; next} f && /^Address/ {sub(/^Address( [0-9]+)?: */, ""); sub(/ .*/, ""); print}' | sort -u)
  [[ -n $out ]] && echo "$out"
}

valid_domain() { [[ $1 =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]; }

# 域名应解析到本机：网卡地址或公网出口 IP 之一（AWS / GCP / 阿里云等公网 IP 是 1:1 NAT，不在网卡上）；
# 都对不上时（端口转发的 NAT 机器、在别处转发）可以确认后继续
xui_check_dns() {
  local addrs mine a
  addrs=$(resolve_addrs "$1")
  [[ -n $addrs ]] || { err "$1 没有解析记录，请先添加 A / AAAA 记录指向本机"; return 1; }
  mine=$(ip -o addr show scope global 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}')
  for a in $addrs; do grep -qxF "$a" <<<"$mine" && return 0; done
  mine=$(net_probe 4; net_probe 6)
  for a in $addrs; do grep -qxiF "$a" <<<"$mine" && { ok "$1 解析到本机公网 IP $a"; return 0; }; done
  warn "$1 解析到 $(paste -sd' ' <<<"$addrs")，与本机网卡和公网出口 IP${mine:+（$(paste -sd' ' <<<"$mine")）}都对不上"
  warn "若开了 Cloudflare 代理（橙色云朵）必须关掉，Reality 和证书签发都需要直连；端口转发的 NAT 机器可继续"
  confirm "继续？" N
}

# ---- 伪装站：随机站名 + 从文章池里抽几篇，每台机器内容不同，避免被批量关联 ----
xui_post() {
  case $1 in
    0) XP_TITLE="给 systemd 服务加上资源限制"
       XP_BODY='<p>家里那台小主机跑着十几个服务，某天一个同步脚本内存泄漏把整机拖死了。之后给所有自建服务都加了 cgroup 限制，写在 drop-in 里，升级软件包也不会被覆盖。</p>
<pre><code># systemctl edit sync-job.service
[Service]
MemoryMax=512M
CPUQuota=50%
TasksMax=64</code></pre>
<p>改完用 <code>systemctl show sync-job -p MemoryMax</code> 确认生效。<code>systemd-cgtop</code> 能实时看到每个服务的占用，比 top 里一堆进程名好认得多。</p>' ;;
    1) XP_TITLE="用 rsync 做增量备份的几个参数"
       XP_BODY='<p>一直用 rsync 把文档目录同步到另一块盘，后来发现误删的文件第二天就跟着没了。改成按日期保留快照，未改动的文件用硬链接，几乎不占额外空间。</p>
<pre><code>today=$(date +%F)
rsync -aH --delete --link-dest=/backup/latest \
  /home/me/docs/ /backup/$today/
ln -sfn /backup/$today /backup/latest</code></pre>
<p><code>--link-dest</code> 指向上一次的快照，内容没变的文件直接硬链接过去。清理旧快照只要删目录，不影响其它日期。</p>' ;;
    2) XP_TITLE="PostgreSQL 慢查询排查记录"
       XP_BODY='<p>一个列表页突然要三秒多才出来。先打开 <code>pg_stat_statements</code>，按总耗时排序，排第一的是一条带 <code>ORDER BY created_at</code> 的分页查询。</p>
<pre><code>EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM orders WHERE user_id = 42
ORDER BY created_at DESC LIMIT 20;</code></pre>
<p>执行计划里是 Seq Scan 加排序。建一个 <code>(user_id, created_at DESC)</code> 的联合索引后变成 Index Scan，耗时降到 2ms。教训：只给 user_id 建单列索引不够，排序字段也要放进去。</p>' ;;
    3) XP_TITLE="Git 里找回误删的分支"
       XP_BODY='<p>清理本地分支时手快删掉了一个还没推送的分支。分支只是指向提交的指针，提交本身还在，用 reflog 就能找回来。</p>
<pre><code>git reflog | grep feature-x
git branch feature-x a1b2c3d</code></pre>
<p>reflog 默认保留 90 天，过期的会被 gc 清掉。以后删分支前先 <code>git log main..feature-x</code> 看看有没有没合并的提交。</p>' ;;
    4) XP_TITLE="SQLite 开启 WAL 之后"
       XP_BODY='<p>一个小工具用 SQLite 存数据，后台任务写入时前台读取经常报 database is locked。打开 WAL 模式后读写互不阻塞，问题消失。</p>
<pre><code>PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA busy_timeout = 5000;</code></pre>
<p>注意 WAL 会多出 <code>-wal</code> 和 <code>-shm</code> 两个文件，备份时要一起拷，或者直接用 <code>sqlite3 db ".backup out.db"</code>。</p>' ;;
    5) XP_TITLE="Bash 脚本的开头三行"
       XP_BODY='<p>写运维脚本这些年踩过最多的坑是：中间一步失败了，脚本还接着往下跑。现在所有脚本都从这几行开始。</p>
<pre><code>#!/usr/bin/env bash
set -euo pipefail
trap '"'"'echo "失败于第 $LINENO 行" >&2'"'"' ERR</code></pre>
<p><code>-u</code> 能抓住变量名拼错，<code>pipefail</code> 让管道中间的失败不被吞掉。需要容忍失败的命令显式写 <code>|| true</code>，读脚本的人也一眼能看出来。</p>' ;;
    6) XP_TITLE="硬盘 SMART 监控"
       XP_BODY='<p>NAS 里的两块盘已经通电三万多小时了，装了 smartmontools 做定期自检，有异常发邮件。</p>
<pre><code># /etc/smartd.conf
/dev/sda -a -o on -S on -s (S/../.././02|L/../../6/03) -m root
/dev/sdb -a -o on -S on -s (S/../.././02|L/../../6/03) -m root</code></pre>
<p>每天凌晨两点短测，每周六三点长测。重点看 Reallocated_Sector_Ct 和 Current_Pending_Sector，这两个开始涨就该准备换盘了。</p>' ;;
    7) XP_TITLE="用 journalctl 过滤日志"
       XP_BODY='<p>以前看日志习惯 <code>grep /var/log/syslog</code>，换到 journald 后发现过滤方便很多。</p>
<pre><code>journalctl -u nginx --since "1 hour ago" -p warning
journalctl -b -1 -e          # 上一次启动的日志
journalctl --disk-usage
journalctl --vacuum-time=30d</code></pre>
<p>默认日志可能只存在内存里，重启就没了。建 <code>/var/log/journal</code> 目录后会自动持久化，记得配合 vacuum 控制体积。</p>' ;;
    8) XP_TITLE="Python 项目换用 uv 管理依赖"
       XP_BODY='<p>几个小项目原来用 venv + pip + requirements.txt，换机器时版本总对不上。迁到 uv 之后锁文件和虚拟环境都由它管，装依赖也快得多。</p>
<pre><code>uv init
uv add httpx rich
uv run python main.py
uv lock --upgrade</code></pre>
<p><code>uv.lock</code> 提交进仓库，另一台机器上 <code>uv sync</code> 就能得到一模一样的环境。连 Python 版本都能用 <code>.python-version</code> 固定。</p>' ;;
  esac
}

xui_page() {  # 标题 正文 站名
  cat <<EOF
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>$1</title>
<link rel="stylesheet" href="/style.css">
</head>
<body>
<header><a class="brand" href="/">$3</a><nav><a href="/">文章</a><a href="/about/">关于</a></nav></header>
<main>
$2
</main>
<footer>© $(date +%Y) $3</footer>
</body>
</html>
EOF
}

xui_gen_site() {
  local dir=$1 owner name i n d list="" tmp
  local -a owners=(阿哲 老周 小林 明远 一舟 青山 子墨 南风 北辰 远川)
  local -a suffix=(的笔记 的折腾记录 的博客 的备忘录 的技术笔记)
  owner=${owners[RANDOM % ${#owners[@]}]}
  name="$owner${suffix[RANDOM % ${#suffix[@]}]}"
  tmp=$(mktemp -d)
  mkdir -p "$tmp/posts" "$tmp/about"
  cat >"$tmp/style.css" <<'EOF'
body{max-width:720px;margin:0 auto;padding:0 16px;font:16px/1.75 -apple-system,"PingFang SC","Noto Sans CJK SC",sans-serif;color:#24292f;background:#fff}
header{display:flex;justify-content:space-between;align-items:center;padding:24px 0;border-bottom:1px solid #eee}
header a{color:inherit;text-decoration:none}.brand{font-weight:600;font-size:18px}nav a{margin-left:16px;color:#57606a}
main{padding:24px 0;min-height:60vh}h1{font-size:24px}a{color:#0969da}
ul.posts{list-style:none;padding:0}ul.posts li{margin:12px 0;display:flex;gap:16px}ul.posts time{color:#8c959f;flex:none}
pre{background:#f6f8fa;padding:12px 16px;overflow-x:auto;border-radius:6px;font-size:14px}code{font-family:ui-monospace,Menlo,monospace}
.meta{color:#8c959f;font-size:14px}footer{padding:24px 0;border-top:1px solid #eee;color:#8c959f;font-size:14px}
@media(prefers-color-scheme:dark){body{background:#0d1117;color:#c9d1d9}pre{background:#161b22}header,footer{border-color:#30363d}a{color:#58a6ff}}
EOF
  # 9 篇里随机抽 5~7 篇，日期分散在过去一年，越新越靠前
  n=$((5 + RANDOM % 3))
  d=$((3 + RANDOM % 20))
  for i in $(shuf -i 0-8 -n "$n"); do
    xui_post "$i"
    local day
    day=$(date -d "-$d days" +%F)
    mkdir -p "$tmp/posts/$day"
    xui_page "$XP_TITLE - $name" "<article><h1>$XP_TITLE</h1><p class=\"meta\">$day</p>
$XP_BODY</article>" "$name" >"$tmp/posts/$day/index.html"
    list+="<li><time>$day</time><a href=\"/posts/$day/\">$XP_TITLE</a></li>"$'\n'
    d=$((d + 20 + RANDOM % 50))
  done
  xui_page "$name" "<ul class=\"posts\">
$list</ul>" "$name" >"$tmp/index.html"
  xui_page "关于 - $name" "<h1>关于</h1>
<p>写后端的，业余折腾家里的小服务器。这里记一些工作和折腾中踩过的坑，主要写给以后的自己。</p>
<p>博客是纯静态页面，没有评论和统计。</p>" "$name" >"$tmp/about/index.html"
  xui_page "页面不存在 - $name" "<h1>404</h1><p>页面不存在，<a href=\"/\">回到首页</a>。</p>" "$name" >"$tmp/404.html"
  printf 'User-agent: *\nAllow: /\n' >"$tmp/robots.txt"
  chmod -R a+rX "$tmp"
  rm -rf "$dir"
  mkdir -p "${dir%/*}"
  mv "$tmp" "$dir"
  ok "已生成伪装站「$name」：$dir（可整个换成自己的静态站）"
}

# ---- nginx ----
xui_nginx_conf() {
  local cert http2_listen="" http2_on="" v6
  cert=$(xui_cert)
  et_ipv6_ok && v6=1
  echo "# 由 v（server-harden） 生成，请用菜单修改（重新部署会覆盖）"
  cat <<EOF
server {
    listen 80 default_server;
${v6:+    listen [::]:80 default_server;
}    server_name _;
    server_tokens off;
    return 444;
}

server {
    listen 80;
${v6:+    listen [::]:80;
}    server_name $XUI_DOMAIN;
    server_tokens off;
    location ^~ /.well-known/acme-challenge/ { root $XUI_ACME; }
    location / { return 301 https://\$host\$request_uri; }
}
EOF
  [[ -s $cert/fullchain.pem ]] || return 0
  # nginx 1.25.1 起 http2 改为独立指令
  if [[ $(printf '%s\n' 1.25.1 "$(nginx -v 2>&1 | grep -o 'nginx/[0-9.]*' | cut -d/ -f2)" | sort -V | head -1) == 1.25.1 ]]; then
    http2_on="    http2 on;"
  else
    http2_listen=" http2"
  fi
  cat <<EOF

# 127.0.0.1:$XUI_TLS_PORT 是 Reality 回落目标${XUI_SUB_PUB:+；$XUI_SUB_PUB 是公网订阅端口（同一个站，不经过 443）}
# SNI 不是本站域名的握手直接拒绝
server {
    listen 127.0.0.1:$XUI_TLS_PORT ssl$http2_listen default_server;
${XUI_SUB_PUB:+    listen $XUI_SUB_PUB ssl$http2_listen default_server;
}${XUI_SUB_PUB:+${v6:+    listen [::]:$XUI_SUB_PUB ssl$http2_listen default_server;
}}    server_tokens off;
    ssl_reject_handshake on;
}

server {
    listen 127.0.0.1:$XUI_TLS_PORT ssl$http2_listen;
${XUI_SUB_PUB:+    listen $XUI_SUB_PUB ssl$http2_listen;
}${XUI_SUB_PUB:+${v6:+    listen [::]:$XUI_SUB_PUB ssl$http2_listen;
}}$http2_on
    server_name $XUI_DOMAIN;
    server_tokens off;

    ssl_certificate     $cert/fullchain.pem;
    ssl_certificate_key $cert/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:xui_ssl:10m;
    ssl_session_timeout 1d;

    root $(xui_site);
    index index.html;
    error_page 404 /404.html;

    # 3x-ui 订阅（通用；Clash / Mihomo 客户端按 User-Agent 自动拿到 YAML）
    location ^~ $XUI_SUB_PATH {
        proxy_pass http://127.0.0.1:$XUI_SUB_PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-Proto https;
    }
EOF
  [[ -n $XUI_CLASH_PATH ]] && cat <<EOF

    # 3x-ui Clash / Mihomo 订阅
    location ^~ $XUI_CLASH_PATH {
        proxy_pass http://127.0.0.1:$XUI_SUB_PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-Proto https;
    }
EOF
  cat <<EOF

    # 手动追加的 location（如 Sub-Store 分享），本脚本不覆盖
    include /etc/nginx/server-harden.d/*.conf;

    location = /favicon.ico { access_log off; log_not_found off; }
    location = /style.css { expires 7d; }
    location / { try_files \$uri \$uri/ =404; }
}
EOF
}

# 写配置 → nginx -t → reload，失败还原
xui_nginx_apply() {
  local old=""
  [[ -f $XUI_NGINX ]] && old=$(cat "$XUI_NGINX")
  # Debian 自带的 default 站点也占 80 default_server，删掉（只删符号链接，原文件保留）
  [[ -L /etc/nginx/sites-enabled/default ]] && rm -f /etc/nginx/sites-enabled/default
  # Alpine 自带的 http.d/default.conf 同理，改名停用
  if [[ -f /etc/nginx/http.d/default.conf ]] && grep -q 'default_server' /etc/nginx/http.d/default.conf; then
    mv -f /etc/nginx/http.d/default.conf /etc/nginx/http.d/default.conf.server-harden-off
  fi
  mkdir -p "$XUI_ACME" /etc/nginx/server-harden.d
  xui_nginx_conf >"$XUI_NGINX"
  if ! nginx -t &>/dev/null; then
    err "nginx 配置校验失败："
    nginx -t 2>&1 | sed 's/^/    /'
    if [[ -n $old ]]; then printf '%s\n' "$old" >"$XUI_NGINX"; else rm -f "$XUI_NGINX"; fi
    return 1
  fi
  svc_enable nginx
  if svc_active nginx; then svc_reload nginx; else svc_restart nginx; fi ||
    { err "nginx 启动失败"; return 1; }
}

# certbot 在 Debian 上自带 certbot.timer；Alpine 没有，用 cron 每天两次 renew
xui_certbot_renew_cron() {
  ((IS_ALPINE)) || return 0
  cron_set certbot-renew "$((RANDOM % 60)) 3,15 * * * certbot renew -q >/dev/null 2>&1"
}

xui_issue_cert() {
  [[ -s $(xui_cert)/fullchain.pem ]] && { xui_certbot_renew_cron; ok "已有 $XUI_DOMAIN 的证书，certbot 会自动续期"; return 0; }
  info "用 certbot 申请 $XUI_DOMAIN 的证书（HTTP-01，需公网 80 端口可达）..."
  # Let's Encrypt 已停发到期提醒邮件，不注册邮箱；续期由 certbot.timer（Alpine 为 cron）完成，续期后 reload nginx
  certbot certonly --webroot -w "$XUI_ACME" -d "$XUI_DOMAIN" --cert-name "$XUI_DOMAIN" \
    --non-interactive --agree-tos --register-unsafely-without-email \
    --deploy-hook "$(has_systemd && echo "systemctl reload nginx" || echo "rc-service nginx reload")" 2>&1 | sed 's/^/    /'
  [[ -s $(xui_cert)/fullchain.pem ]] ||
    { err "证书申请失败：检查域名解析、云厂商安全组是否放行 80，以及上面的 certbot 输出"; return 1; }
  xui_certbot_renew_cron
  ok "证书已签发"
}

# ---- 3x-ui ----
xui_install_bin() {
  local arch rel tag asset url sha tmp
  arch=$(xui_arch) || { err "不支持的架构：$(uname -m)"; return 1; }
  rel=$(curl -fsSL --max-time 20 "https://api.github.com/repos/$XUI_REPO/releases/latest") ||
    { err "获取最新版本失败（GitHub API）"; return 1; }
  tag=$(jq -r .tag_name <<<"$rel")
  asset="x-ui-linux-$arch.tar.gz"
  url=$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .browser_download_url' <<<"$rel")
  sha=$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .digest // empty' <<<"$rel")
  [[ -n $url ]] || { err "$tag 中没有 $asset"; return 1; }
  if xui_installed; then
    info "当前版本 $(xui_version)，最新 $tag"
    [[ $(xui_version) == "${tag#v}" ]] && { confirm "已是最新版，仍要重新安装？" N || return 0; }
  fi

  tmp=$(mktemp -d -p /var/tmp 2>/dev/null || mktemp -d)   # /tmp 可能是小内存盘
  info "下载 3x-ui $tag ..."
  if ! curl -fsSL --retry 3 --max-time 300 -o "$tmp/x.tgz" "$url"; then
    err "下载失败"; rm -rf "$tmp"; return 1
  fi
  if [[ $sha == sha256:* ]]; then
    if ! sha256sum -c --quiet - <<<"${sha#sha256:}  $tmp/x.tgz"; then
      err "SHA256 校验失败"; rm -rf "$tmp"; return 1
    fi
    ok "SHA256 校验通过"
  else
    warn "GitHub 未提供该文件的校验值"
    confirm "仍然安装？" N || { rm -rf "$tmp"; return 1; }
  fi
  if ! tar -xzf "$tmp/x.tgz" -C "$tmp"; then
    err "解压失败"; rm -rf "$tmp"; return 1
  fi
  chmod +x "$tmp/x-ui/x-ui" "$tmp/x-ui/bin/"xray-* 2>/dev/null
  # Alpine：二进制若动态链接 glibc，装 gcompat 兼容层再试
  if ! "$tmp/x-ui/x-ui" -v &>/dev/null && ((IS_ALPINE)); then
    info "x-ui 无法直接在 musl 上运行，安装 gcompat 兼容层后重试"
    pkg_install gcompat
  fi
  if ! "$tmp/x-ui/x-ui" -v &>/dev/null; then
    err "二进制无法运行"; rm -rf "$tmp"; return 1
  fi

  # 数据在 /etc/x-ui，程序目录整体替换即可（bin/config.json 启动时重新生成）
  xui_active && svc_stop "$XUI_UNIT"
  rm -rf "$XUI_DIR.old"
  [[ -d $XUI_DIR ]] && mv "$XUI_DIR" "$XUI_DIR.old"
  if ! mv "$tmp/x-ui" "$XUI_DIR"; then
    rm -rf "$XUI_DIR" "$tmp"
    [[ -d $XUI_DIR.old ]] && mv "$XUI_DIR.old" "$XUI_DIR" && svc_start "$XUI_UNIT"
    err "安装失败（磁盘空间不足？），已恢复原版本"; return 1
  fi
  rm -rf "$tmp" "$XUI_DIR.old"
  if ((IS_ALPINE)); then
    tpl_write "$XUI_UNIT_FILE" xui_initd || return 1
    chmod 755 "$XUI_UNIT_FILE"
  else
    # 沿用上游 unit（带 systemd 沙箱），加标记以便识别
    { echo "# 由 v（server-harden） 安装（3x-ui 上游 x-ui.service.debian）"; cat "$XUI_DIR/x-ui.service.debian"; } >"$XUI_UNIT_FILE"
  fi
  svc_daemon_reload
  svc_enable "$XUI_UNIT"
  mkdir -p /etc/x-ui /var/log/x-ui
  [[ -s $XUI_DB ]] && "$XUI_BIN" migrate &>/dev/null
  ok "已安装 3x-ui $(xui_version)"
}

# Alpine：OpenRC 服务（对应上游 x-ui.service 的启动方式）
tpl_xui_openrc() {
  cat <<'__TPL__'
#!/sbin/openrc-run
# 由 v（server-harden） 安装（3x-ui）
name="x-ui"
description="3x-ui panel (server-harden)"
command="@@BIN@@"
directory="@@DIR@@"
supervisor=supervise-daemon
supervise_daemon_args="--env XRAY_VMESS_AEAD_FORCED=false"
respawn_delay=5
respawn_max=0
rc_ulimit="-n 1048576"
output_log="/var/log/x-ui/x-ui.log"
error_log="/var/log/x-ui/x-ui.log"

depend() {
  need net
  after firewall nginx
}

start_pre() {
  checkpath -d -m 0755 /var/log/x-ui
  checkpath -f -m 0600 /var/log/x-ui/x-ui.log
  [ $(wc -c </var/log/x-ui/x-ui.log) -lt 5242880 ] || : >/var/log/x-ui/x-ui.log
}
__TPL__
}
xui_initd() { tpl_render xui_openrc BIN="$XUI_BIN" DIR="$XUI_DIR"; }

xui_db_set() {  # key value
  sqlite3 "$XUI_DB" "DELETE FROM settings WHERE key='$1'; INSERT INTO settings(key, value) VALUES('$1', '$2');"
}

xui_sql() { sqlite3 -cmd '.timeout 5000' -separator $'\t' "$XUI_DB" "$1" 2>/dev/null; }

# Xray 访问日志路径（模板里的 log.access；none / 空 = 未开启）。面板从没保存过 Xray 设置时库里没有模板，返回空
xui_access_log_get() {
  xui_sql "SELECT json_extract(value, '\$.log.access') FROM settings WHERE key='xrayTemplateConfig' AND json_valid(value);"
}
xui_access_log_set() {  # 路径 | none：写进模板后重启 x-ui 生效
  local n
  [[ $1 == none ]] || mkdir -p "$(dirname "$1")"
  n=$(xui_sql "UPDATE settings SET value = json_set(value, '\$.log.access', '$1')
    WHERE key='xrayTemplateConfig' AND json_valid(value); SELECT changes();")
  ((${n:-0} > 0)) || return 1
  svc_restart "$XUI_UNIT"
  sleep 2
  xui_active
}

# 订阅里节点显示的名字：入站备注 + 剩余流量
readonly XUI_REMARK_TPL='{{INBOUND}}|🫠{{TRAFFIC_LEFT}}'

# 面板 / 订阅只听本机，订阅地址用伪装站域名 + 公网订阅端口 + 随机路径（不要伪装站时订阅关闭）
xui_apply_settings() {
  # 旧版部署没有 Clash 路径 / 公网订阅端口：补上并让 nginx 反代、监听
  local mig=0
  [[ -z $XUI_CLASH_PATH ]] && { XUI_CLASH_PATH="/$(rand_str 24 'A-Za-z0-9')/"; mig=1; }
  if ((XUI_SITE)) && [[ -z $XUI_SUB_PUB ]]; then
    XUI_SUB_PUB=$(rand_free_port)
    while [[ $XUI_SUB_PUB == "$XUI_TLS_PORT" || $XUI_SUB_PUB == "$XUI_PANEL_PORT" || $XUI_SUB_PUB == "$XUI_SUB_PORT" ]]; do
      XUI_SUB_PUB=$(rand_free_port)
    done
    mig=1
    fw_allow_port "$XUI_SUB_PUB" 3x-ui-sub
    info "订阅改走单独的端口 $XUI_SUB_PUB（不经过 443）；如有云厂商安全组请放行 TCP $XUI_SUB_PUB"
    info "Reality Target 仍指向本机时，旧的 443 订阅地址也继续可用"
  fi
  if ((mig)); then
    xui_save
    ((XUI_SITE)) && [[ -s $(xui_cert)/fullchain.pem ]] && { xui_nginx_apply || return 1; }
  fi
  xui_active && svc_stop "$XUI_UNIT"
  "$XUI_BIN" setting -port "$XUI_PANEL_PORT" -webBasePath / -listenIP 127.0.0.1 >/dev/null ||
    { err "写入面板设置失败"; return 1; }
  if ((XUI_SITE)); then
    xui_db_set subEnable true
  else
    xui_db_set subEnable false   # 没有伪装站就没有对外的 HTTPS，订阅不开（用分享链接）
  fi
  xui_db_set subListen 127.0.0.1
  xui_db_set subPort "$XUI_SUB_PORT"
  xui_db_set subPath "$XUI_SUB_PATH"
  xui_db_set subURI "$(xui_sub_base)$XUI_SUB_PATH"
  xui_db_set subDomain ""
  xui_db_set remarkTemplate "$XUI_REMARK_TPL"
  # Clash / Mihomo：开启专用订阅，并在通用订阅地址上按 User-Agent 自动识别（正则留空 = 默认 (?i)(clash|mihomo)）
  xui_db_set subClashEnable true
  xui_db_set subClashPath "$XUI_CLASH_PATH"
  xui_db_set subClashURI "$(xui_sub_base)$XUI_CLASH_PATH"
  xui_db_set subClashAutoDetect true
  xui_db_set subClashUserAgentRegex ""
  xui_sync_inbound
  svc_restart "$XUI_UNIT"
  sleep 2
  if xui_active; then
    ok "3x-ui 已启动"
  else
    err "3x-ui 启动失败，最近日志："
    svc_logs "$XUI_UNIT" 20 | sed 's/^/    /'
    return 1
  fi
}

xui_reset_login() {
  local u p
  u=$(rand_str 10 'a-z')
  p=$(rand_str 20 'A-Za-z0-9')
  "$XUI_BIN" setting -username "$u" -password "$p" -resetTwoFactor >/dev/null ||
    { err "设置用户名密码失败"; return 1; }
  xui_active && svc_restart "$XUI_UNIT"
  title "面板登录"
  warn "只显示这一次，请保存"
  echo "  用户名：$u"
  echo "  密码：  $p"
}

# ---- 拦截规则与规则库自动更新 ----
# 在 Xray 模板的路由里加几条 → blocked 的规则（ruleTag 以 server-harden- 开头，便于识别和删除），放在 api 规则之后，
# 对所有用户生效；已有内容相同的 blocked 规则（面板里手工加的）不重复添加。恶意 / 钓鱼 / 挖矿列表来自 chocolate4u 的
# geosite_IR.dat / geoip_IR.dat（3x-ui 自带），规则库由定时任务每周更新，校验通过才替换。
xui_block_rules() {
  cat <<'EOF'
[{"type":"field","ruleTag":"server-harden-private","outboundTag":"blocked","ip":["geoip:private"]},
 {"type":"field","ruleTag":"server-harden-bt","outboundTag":"blocked","protocol":["bittorrent"]},
 {"type":"field","ruleTag":"server-harden-smtp","outboundTag":"blocked","port":"25,465,587"},
 {"type":"field","ruleTag":"server-harden-threat-domain","outboundTag":"blocked",
  "domain":["ext:geosite_IR.dat:malware","ext:geosite_IR.dat:phishing","ext:geosite_IR.dat:cryptominers"]},
 {"type":"field","ruleTag":"server-harden-threat-ip","outboundTag":"blocked",
  "ip":["ext:geoip_IR.dat:malware","ext:geoip_IR.dat:phishing"]}]
EOF
}

# jq：去掉旧的 server-harden- 规则，再把 $new 中还没有等价规则的插到 api 规则之后；没有 blocked 出站时补一个
readonly XUI_RULES_JQ='
  def core: del(.ruleTag, .type, .enabled);
  [(.routing.rules // [])[] | select((.ruleTag // "") | startswith("server-harden-") | not)] as $rest
  | [$new[] | . as $n
      | select(any($rest[]; .outboundTag == "blocked" and .enabled != false and core == ($n | core)) | not)] as $add
  | .routing.rules = [$rest[] | select(.outboundTag == "api")] + $add + [$rest[] | select(.outboundTag != "api")]
  | if ($add | length) == 0 or any(.outbounds[]?; .tag == "blocked") then .
    else .outbounds += [{"tag": "blocked", "protocol": "blackhole", "settings": {}}] end'

xui_xray() { echo "$XUI_DIR/bin/xray-linux-$(xui_arch)"; }

xui_rules_count() {
  xui_sql "SELECT value FROM settings WHERE key='xrayTemplateConfig';" |
    jq '[.routing.rules[]? | select((.ruleTag // "") | startswith("server-harden-"))] | length' 2>/dev/null || echo 0
}

# xui_rules_apply on|off：改模板前先把同样的改动套到当前运行配置上，用 xray -test 试加载，通过才写库并重启
xui_rules_apply() {
  local new tpl cfg out
  [[ $1 == on ]] && new=$(xui_block_rules) || new='[]'
  tpl=$(xui_sql "SELECT value FROM settings WHERE key='xrayTemplateConfig';")
  [[ -n $tpl ]] || { err "库里没有 Xray 模板：先在面板「Xray 配置」里保存一次"; return 1; }
  tpl=$(jq -c --argjson new "$new" "$XUI_RULES_JQ" <<<"$tpl") || { err "处理 Xray 模板失败"; return 1; }
  if [[ -s $XUI_DIR/bin/config.json ]]; then
    cfg=$(mktemp --suffix=.json)   # xray 按扩展名判断配置格式
    if ! jq --argjson new "$new" "$XUI_RULES_JQ" "$XUI_DIR/bin/config.json" >"$cfg" ||
      ! out=$(XRAY_LOCATION_ASSET=$XUI_DIR/bin "$(xui_xray)" run -test -c "$cfg" 2>&1); then
      rm -f "$cfg"
      err "新规则校验未通过，未修改："; tail -n 3 <<<"${out:-}" | sed 's/^/    /'
      return 1
    fi
    rm -f "$cfg"
  fi
  xui_sql "UPDATE settings SET value='${tpl//\'/\'\'}' WHERE key='xrayTemplateConfig';" >/dev/null
  svc_restart "$XUI_UNIT"
  sleep 2
  xui_active || { err "x-ui 重启失败"; svc_logs "$XUI_UNIT" 10 | sed 's/^/    /'; return 1; }
}

tpl_xui_geo_update() {
  cat <<'__TPL__'
#!/bin/sh
# 由 v（server-harden） 生成：更新 3x-ui 的规则库（geoip / geosite 及 chocolate4u 的 _IR 版，含恶意 / 钓鱼 / 挖矿列表）
# 定时器每天触发，距上次成功更新不足 6 天就跳过（即每周一次，错过了第二天补上）；手动更新加 --force。
# 新文件先和现有规则库一起用 xray -test 校验当前配置，通过才替换并重启 x-ui；下载或校验失败保留旧文件。
set -u
dir=@@DIR@@
xray=@@XRAY@@
notify=@@NOTIFY@@
stamp=@@STAMP@@

if [ "${1:-}" != --force ] && [ -f "$stamp" ] &&
  [ $(($(date +%s) - $(stat -c %Y "$stamp"))) -lt 518400 ]; then
  exit 0
fi

say() {  # loud|silent 标题 正文
  [ -x "$notify" ] && "$notify" msg "$1" "$2" "$3" >/dev/null 2>&1
  echo "$2：$3"
}

tmp=$(mktemp -d) || exit 1
trap 'rm -r -f "$tmp"' EXIT
mkdir "$tmp/assets"
for f in "$dir"/*.dat; do [ -e "$f" ] && ln -s "$f" "$tmp/assets/"; done

changed="" failed=""
for item in geoip:Loyalsoldier/v2ray-rules-dat:geoip geosite:Loyalsoldier/v2ray-rules-dat:geosite \
  geoip_IR:chocolate4u/Iran-v2ray-rules:geoip geosite_IR:chocolate4u/Iran-v2ray-rules:geosite; do
  name=${item%%:*}; rest=${item#*:}; repo=${rest%:*}; remote=${rest##*:}
  url="https://github.com/$repo/releases/latest/download/$remote.dat"
  if ! curl -fsSL --retry 2 --max-time 300 -o "$tmp/$name.dat" "$url" ||
    [ "$(wc -c <"$tmp/$name.dat")" -lt 100000 ]; then
    failed="$failed $name"; rm -f "$tmp/$name.dat"; continue
  fi
  if cmp -s "$tmp/$name.dat" "$dir/$name.dat"; then rm -f "$tmp/$name.dat"; continue; fi
  rm -f "$tmp/assets/$name.dat"
  cp "$tmp/$name.dat" "$tmp/assets/$name.dat"
  changed="$changed $name"
done

if [ -n "$failed" ] && [ -z "$changed" ]; then
  say loud "🟠 规则库更新失败" "❌ 下载失败：$failed
💡 GitHub 不通或限流，下次定时会重试，也可手动：$0 --force"
  exit 1
fi

if [ -n "$changed" ]; then
  if ! out=$(XRAY_LOCATION_ASSET="$tmp/assets" "$xray" run -test -c "$dir/config.json" 2>&1); then
    say loud "🟠 规则库更新失败" "⚠️ 新规则库校验未通过，未替换：$changed
📝 $(echo "$out" | tail -n 2 | cut -c1-200 | tr -d '`')"
    exit 1
  fi
  for name in $changed; do
    cp "$tmp/$name.dat" "$dir/.$name.dat.new" && mv -f "$dir/.$name.dat.new" "$dir/$name.dat"
  done
  @@RESTART@@
fi
touch "$stamp"
if [ -n "$changed" ]; then
  say silent "🌐 规则库已更新" "📦 已更新：$changed$([ -n "$failed" ] && echo "
❌ 下载失败：$failed")
🔄 x-ui 已重启"
else
  echo "规则库已是最新$([ -n "$failed" ] && echo "（下载失败：$failed）")"
fi
__TPL__
}

# xui_geo_timer on|off：每天 04:30（北京时间）触发，更新脚本自己按「距上次成功 6 天」限成每周一次
xui_geo_timer() {
  local sd=/etc/systemd/system/$XUI_GEO_UNIT
  if [[ $1 == off ]]; then
    if ((IS_ALPINE)); then cron_set "$XUI_GEO_UNIT" ""
    elif [[ -f $sd.timer ]]; then systemctl disable --now "$XUI_GEO_UNIT.timer" &>/dev/null; rm -f "$sd.timer" "$sd.service"; svc_daemon_reload
    fi
    rm -f "$XUI_GEO_UPDATER" "$XUI_GEO_STAMP"
    return 0
  fi
  tpl_write "$XUI_GEO_UPDATER" tpl_render xui_geo_update DIR="$XUI_DIR/bin" XRAY="$(xui_xray)" NOTIFY="$NOTIFY_SCRIPT" \
    STAMP="$XUI_GEO_STAMP" RESTART="$( ((IS_ALPINE)) && echo "rc-service $XUI_UNIT restart" || echo "systemctl restart $XUI_UNIT")" || return 1
  chmod 700 "$XUI_GEO_UPDATER"
  if ((IS_ALPINE)); then
    cron_set "$XUI_GEO_UNIT" "$(cron_daily_at "$XUI_GEO_AT" "$XUI_GEO_TZ" "$XUI_GEO_UPDATER") >/dev/null 2>&1"
    return 0
  fi
  cat >"$sd.service" <<EOF
# 由 v（server-harden） 生成：更新 3x-ui 规则库
[Unit]
Description=server-harden 3x-ui geo rule update
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$XUI_GEO_UPDATER
Nice=19
IOSchedulingClass=idle
EOF
  cat >"$sd.timer" <<EOF
# 由 v（server-harden） 生成：每天 $XUI_GEO_AT（$XUI_GEO_TZ）检查，距上次更新满 6 天才更新
[Unit]
Description=server-harden 3x-ui geo rule update (weekly)

[Timer]
OnCalendar=*-*-* $XUI_GEO_AT:00 $XUI_GEO_TZ
RandomizedDelaySec=20min
Persistent=true

[Install]
WantedBy=timers.target
EOF
  svc_daemon_reload
  systemctl enable --now "$XUI_GEO_UNIT.timer" &>/dev/null
}

xui_rules_status() {
  local n f
  n=$(xui_rules_count)
  info "拦截规则：$( ((n > 0)) && echo "已加 $n 条（与面板里已有的相同规则不重复）" || echo 未开启)"
  info "规则库自动更新：$([[ -x $XUI_GEO_UPDATER ]] && echo "开（每周，北京时间凌晨 $XUI_GEO_AT 前后）" || echo 关)$(
    [[ -f $XUI_GEO_STAMP ]] && echo "，上次 $(date -r "$XUI_GEO_STAMP" '+%F %H:%M')")"
  for f in geoip geosite geoip_IR geosite_IR; do
    [[ -f $XUI_DIR/bin/$f.dat ]] && echo "    $f.dat  $(date -r "$XUI_DIR/bin/$f.dat" +%F)  $(du -h "$XUI_DIR/bin/$f.dat" | cut -f1)"
  done
  return 0
}

xui_rules_enable() {
  pkg_install curl jq sqlite3 || return 1
  xui_geo_timer on || return 1
  info "先更新一次规则库（约 50 MB，有变化会重启 x-ui）…"
  "$XUI_GEO_UPDATER" --force | sed 's/^/    /'
  xui_rules_apply on || return 1
  ok "已开启：拦截规则 $(xui_rules_count) 条，规则库每周自动更新"
}

xui_rules_menu() {
  title "拦截规则与规则库自动更新"
  cat <<'EOF'
  对所有用户拦截：内网地址、BT、邮件端口（25 / 465 / 587）、恶意软件 / 钓鱼 / 挖矿的域名与 IP，
  后两项列表来自 chocolate4u/Iran-v2ray-rules（3x-ui 自带的 _IR 规则库）。规则库（含 Loyalsoldier 的
  geoip / geosite）每周自动更新，新文件经 xray 校验通过才替换并重启 x-ui，结果推送到 Telegram 通知。
EOF
  xui_rules_status
  echo
  ui_item 1 "开启 / 重新应用"
  ui_item 2 "立即更新规则库"
  ui_item 3 "关闭（删除本脚本加的规则，停止自动更新）"
  local c
  ui_prompt c
  case $c in
    1) xui_rules_enable ;;
    2)
      [[ -x $XUI_GEO_UPDATER ]] || { err "未开启自动更新，请先选 1"; return 1; }
      "$XUI_GEO_UPDATER" --force ;;
    3)
      confirm "删除本脚本加的拦截规则并停止自动更新（会重启 x-ui）？" N || return
      xui_rules_apply off && xui_geo_timer off && ok "已关闭" ;;
  esac
}

# ---- 经面板 API 自动建入站与客户端 ----
# 用 x-ui CLI 签一个临时 admin API token（Bearer 免 CSRF），建完立即删除
readonly XUI_TOKEN_NAME=server-harden-setup
XUI_TOKEN=""

xui_api() {  # 方法 路径 [JSON]；token 经 stdin 传给 curl，不出现在进程参数里
  local args=(-fsS --max-time 30 -K - -X "$1")
  [[ -n ${3:-} ]] && args+=(-H 'Content-Type: application/json' --data-binary "$3")
  printf 'header = "Authorization: Bearer %s"\n' "$XUI_TOKEN" |
    curl "${args[@]}" "http://127.0.0.1:$XUI_PANEL_PORT/panel/api$2"
}

xui_token_drop() {
  XUI_TOKEN=""
  [[ -s $XUI_DB ]] && xui_sql "DELETE FROM api_tokens WHERE name='$XUI_TOKEN_NAME';"
  return 0
}

xui_token_get() {
  local out i
  xui_active && svc_stop "$XUI_UNIT"
  out=$("$XUI_BIN" setting -getApiToken -tokenName "$XUI_TOKEN_NAME" -tokenScope admin 2>&1)
  XUI_TOKEN=$(sed -n 's/^apiToken: *//p' <<<"$out" | tail -1)
  svc_start "$XUI_UNIT"
  [[ -n $XUI_TOKEN ]] || { err "生成临时 API token 失败：$out"; return 1; }
  for ((i = 0; i < 30; i++)); do
    xui_api GET /server/status &>/dev/null && return 0
    sleep 1
  done
  err "面板 API 无响应（127.0.0.1:$XUI_PANEL_PORT）"
  xui_token_drop
  return 1
}

# 已有监听 443 的入站时不重复创建
xui_inbound_443() { xui_sql "SELECT id FROM inbounds WHERE port=443 LIMIT 1;"; }

# 改了域名 / nginx 端口 / 模式后，同步已有 443 入站的 Reality Target 与 SNI（服务停止时调用）。
# 只改本脚本创建形式的入站：Target 指向本机，或等于上次部署的目标（XUI_OLD_TARGET）；手工改成别的目标的不动。
XUI_OLD_TARGET=""
xui_sync_inbound() {
  local t n
  t=$(xui_target)
  n=$(xui_sql "UPDATE inbounds SET stream_settings = json_set(stream_settings,
      '\$.realitySettings.target', '$t', '\$.realitySettings.serverNames', json_array('$XUI_DOMAIN'))
    WHERE port=443 AND json_valid(stream_settings)
      AND (json_extract(stream_settings, '\$.realitySettings.target') LIKE '127.0.0.1:%'
        OR json_extract(stream_settings, '\$.realitySettings.target') = '$XUI_OLD_TARGET')
      AND (json_extract(stream_settings, '\$.realitySettings.target') != '$t'
        OR json_extract(stream_settings, '\$.realitySettings.serverNames') != json_array('$XUI_DOMAIN'));
    SELECT changes();")
  ((${n:-0} > 0)) && warn "已把 443 入站的 Reality Target / SNI 改为 $t / $XUI_DOMAIN，客户端需重新$( ((XUI_SITE)) && echo 拉取订阅 || echo 导入分享链接)"
  return 0
}

xui_provision() {
  if [[ -n $(xui_inbound_443) ]]; then
    info "面板里已有 443 入站，跳过自动创建（节点名、流量请在面板里改）"
    return 0
  fi
  info "创建 VLESS + Reality 入站与客户端 ..."
  xui_token_get || return 1
  local resp keys priv pub sid1 sid2 sid3 uuid subid total body
  resp=$(xui_api GET /server/getNewX25519Cert)
  priv=$(jq -r '.obj.privateKey // empty' <<<"$resp" 2>/dev/null)
  pub=$(jq -r '.obj.publicKey // empty' <<<"$resp" 2>/dev/null)
  if [[ -z $priv || -z $pub ]]; then
    err "生成 Reality 密钥失败：${resp:-无响应}"; xui_token_drop; return 1
  fi
  sid1=$(openssl rand -hex 4) sid2=$(openssl rand -hex 6) sid3=$(openssl rand -hex 8)
  uuid=$(cat /proc/sys/kernel/random/uuid)
  subid=$(rand_str 16 'a-z0-9')
  total=$((XUI_TRAFFIC_GB * 1024 * 1024 * 1024))
  body=$(jq -n --arg remark "$XUI_REMARK" --arg email "$XUI_CLIENT" --arg uuid "$uuid" --arg subid "$subid" \
    --argjson total "$total" --argjson day "$XUI_RESET_DAY" \
    --arg target "$(xui_target)" --arg sni "$XUI_DOMAIN" --arg priv "$priv" --arg pub "$pub" \
    --arg s1 "$sid1" --arg s2 "$sid2" --arg s3 "$sid3" '{
      remark: $remark, enable: true, listen: "", port: 443, protocol: "vless",
      up: 0, down: 0, total: 0, expiryTime: 0,
      trafficReset: (if $day > 0 then "monthly" else "never" end),
      trafficResetDay: (if $day > 0 then $day else 1 end),
      settings: {
        clients: [{ id: $uuid, flow: "xtls-rprx-vision", email: $email, limitIp: 0,
                    totalGB: $total, expiryTime: 0, enable: true, tgId: 0, subId: $subid,
                    comment: "", reset: 0 }],
        decryption: "none", encryption: "none"
      },
      streamSettings: {
        network: "tcp", security: "reality", externalProxy: [],
        realitySettings: {
          show: false, xver: 0, target: $target, serverNames: [$sni],
          privateKey: $priv, minClientVer: "", maxClientVer: "", maxTimediff: 0,
          shortIds: [$s1, $s2, $s3], mldsa65Seed: "",
          settings: { publicKey: $pub, fingerprint: "chrome", serverName: "", spiderX: "/", mldsa65Verify: "" }
        },
        tcpSettings: { acceptProxyProtocol: false, header: { type: "none" } }
      },
      sniffing: { enabled: true, destOverride: ["http", "tls", "quic"], metadataOnly: false, routeOnly: true }
    }')
  resp=$(xui_api POST /inbounds/add "$body")
  xui_token_drop
  if ! jq -e '.success == true' <<<"$resp" &>/dev/null; then
    err "创建入站失败：$(jq -r '.msg // empty' <<<"$resp" 2>/dev/null || echo "$resp")"
    return 1
  fi
  sleep 2
  ok "已创建入站「$XUI_REMARK」（443，Reality → $(xui_target)）与客户端 $XUI_CLIENT"
}

# 打印所有客户端的订阅地址（订阅 ID 取自 clients 表）
xui_sub_links() {
  local rows email sid
  rows=$(xui_sql "SELECT email, sub_id FROM clients WHERE sub_id != '' ORDER BY id;")
  if [[ -z $rows ]]; then
    echo "  （面板里还没有带订阅 ID 的客户端）"
    return 0
  fi
  while IFS=$'\t' read -r email sid; do
    echo "  $email"
    echo "    通用（Clash / Mihomo 自动识别）：$(xui_sub_base)$XUI_SUB_PATH$sid"
    [[ -n $XUI_CLASH_PATH ]] && echo "    Clash / Mihomo 专用：          $(xui_sub_base)$XUI_CLASH_PATH$sid"
  done <<<"$rows"
}

# 不要伪装站时没有订阅：直接从数据库拼 443 Reality 入站里每个客户端的 vless:// 链接
xui_share_links() {
  local ip h rows
  ip=$(net_probe 4); ip=${ip:-$(local_ip4)}
  h=$ip; [[ $h == *:* ]] && h="[$h]"
  rows=$(xui_sql "SELECT json_object('remark', i.remark, 'id', json_extract(c.value, '\$.id'),
      'flow', json_extract(c.value, '\$.flow'), 'email', json_extract(c.value, '\$.email'),
      'enable', json_extract(c.value, '\$.enable'), 'r', json_extract(i.stream_settings, '\$.realitySettings'))
    FROM inbounds i, json_each(i.settings, '\$.clients') c
    WHERE i.port=443 AND i.protocol='vless' AND json_valid(i.settings) AND json_valid(i.stream_settings)
      AND json_extract(i.stream_settings, '\$.security')='reality' ORDER BY i.id, c.key;")
  if [[ -z $rows ]]; then
    echo "  （443 上没有 VLESS + Reality 入站或客户端）"
    return 0
  fi
  jq -r --arg h "$h" '
    "  " + .email + (if .enable == false or .enable == 0 then "（已停用）" else "" end) + "\n    vless://" + .id + "@" + $h + ":443?encryption=none"
    + (if (.flow // "") != "" then "&flow=" + .flow else "" end)
    + "&security=reality&sni=" + (.r.serverNames[0] // "") + "&fp=" + (.r.settings.fingerprint // "chrome")
    + "&pbk=" + (.r.settings.publicKey // "") + "&sid=" + (.r.shortIds[0] // "")
    + "&spx=" + ((.r.settings.spiderX // "/") | @uri) + "&type=tcp#" + ((.remark + "-" + .email) | @uri)' <<<"$rows"
  [[ $ip =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.) ]] &&
    warn "地址是内网地址：链接里请换成公网 IP / 映射后的端口"
  return 0
}

xui_traffic_desc() {
  if ((XUI_TRAFFIC_GB > 0)); then
    echo "${XUI_TRAFFIC_GB} GB$( ((XUI_RESET_DAY > 0)) && echo "，每月 $XUI_RESET_DAY 日重置" || echo "，不自动重置")"
  else
    echo "不限"
  fi
}

xui_deploy() {
  title "部署 3x-ui"
  has_init || { err "需要 systemd 或 OpenRC"; return 1; }
  xui_ours || { err "$XUI_UNIT_FILE 不是本脚本创建的，请先卸载原有的 3x-ui"; return 1; }
  if [[ -f /etc/nginx/sites-enabled/default && ! -L /etc/nginx/sites-enabled/default ]]; then
    warn "/etc/nginx/sites-enabled/default 是手工文件，若它占用 80 default_server，nginx 校验会失败"
  fi
  xui_load
  local first=1 old_domain=$XUI_DOMAIN old_site=$XUI_SITE old_pub=$XUI_SUB_PUB v
  [[ -s $XUI_CONF ]] && { first=0; XUI_OLD_TARGET=$(xui_target); }
  cat <<'EOF'
  443 留给 Xray（自动建 VLESS + Reality 入站与客户端）
  面板只听 127.0.0.1，经 SSH 隧道访问
    1) 带伪装站：需要自己的域名（已解析到本机）
       nginx 作 Reality 回落，提供伪装站与订阅
       订阅走单独的公网端口，不经过 443（改 Target / 加入站不影响订阅）
       certbot 申请证书（需公网 80 端口）
    2) 不要伪装站：只填 Reality 目标域名（借用别人的网站）
       不装 nginx / certbot、不开 80
       没有订阅，部署完给 vless:// 分享链接
EOF
  local cur_mode=2
  ((XUI_SITE)) && cur_mode=1
  read -rp "选择 [$cur_mode]: " v
  case ${v:-$cur_mode} in
    1) XUI_SITE=1 ;;
    2) XUI_SITE=0 ;;
    *) err "无效选择"; return 1 ;;
  esac
  # 换了模式就不沿用旧域名（自己的域名 ≠ 别人的网站）
  local def_domain=$XUI_DOMAIN
  [[ $first == 0 && $old_site != "$XUI_SITE" ]] && def_domain=""

  if ((XUI_SITE)); then
    read -rp "伪装站域名（需已解析到本机，如 www.example.com）[${def_domain:-无}]: " v
    v=${v:-$def_domain}
    v=${v,,}
    valid_domain "$v" || { err "域名格式不对"; return 1; }
    XUI_DOMAIN=$v
    xui_check_dns "$XUI_DOMAIN" || return 1
  else
    xui_ask_target "${def_domain:-$LD_SNI_DEFAULT}" || return 1
  fi

  if ((XUI_SITE)); then
  read -rp "nginx 本机 TLS 端口（Reality 的 Target 填 127.0.0.1:此端口）[$XUI_TLS_PORT]: " v
  v=${v:-$XUI_TLS_PORT}
  [[ $v =~ ^[0-9]+$ ]] && ((v >= 1024 && v <= 65535 && v != 443)) || { err "端口无效（1024-65535，且不能是 443）"; return 1; }
  if [[ $v != "$XUI_TLS_PORT" || $first == 1 ]] && [[ -n $(ss -Htln "sport = :$v" 2>/dev/null) ]] &&
     ! ss -Htlnp "sport = :$v" 2>/dev/null | grep -F '"nginx"' >/dev/null; then
    err "端口 $v 已被占用"; return 1
  fi
  XUI_TLS_PORT=$v
  fi

  [[ -n $XUI_PANEL_PORT ]] || XUI_PANEL_PORT=$(rand_free_port)
  read -rp "面板端口（只听 127.0.0.1）[$XUI_PANEL_PORT]: " v
  v=${v:-$XUI_PANEL_PORT}
  [[ $v =~ ^[0-9]+$ ]] && ((v >= 1024 && v <= 65535 && v != 443 && v != XUI_TLS_PORT)) || { err "端口无效"; return 1; }
  if ss -Htlnp "sport = :$v" 2>/dev/null | grep -v '"x-ui"' | grep . >/dev/null; then
    err "端口 $v 已被占用"; return 1
  fi
  XUI_PANEL_PORT=$v
  [[ -n $XUI_SUB_PORT && $XUI_SUB_PORT != "$XUI_PANEL_PORT" ]] || XUI_SUB_PORT=$(rand_free_port)
  [[ -n $XUI_SUB_PATH ]] || XUI_SUB_PATH="/$(rand_str 24 'A-Za-z0-9')/"
  [[ -n $XUI_CLASH_PATH && $XUI_CLASH_PATH != "$XUI_SUB_PATH" ]] || XUI_CLASH_PATH="/$(rand_str 24 'A-Za-z0-9')/"
  if ((XUI_SITE)); then
    [[ -n $XUI_SUB_PUB ]] || XUI_SUB_PUB=$(rand_free_port)
    read -rp "订阅端口（公网，nginx TLS，不走 443）[$XUI_SUB_PUB]: " v
    v=${v:-$XUI_SUB_PUB}
    [[ $v =~ ^[0-9]+$ ]] && ((v >= 1024 && v <= 65535 && v != 443 && v != XUI_TLS_PORT && v != XUI_PANEL_PORT)) ||
      { err "端口无效（1024-65535，且不能与 443 / nginx 本机端口 / 面板端口相同）"; return 1; }
    if [[ $v != "$old_pub" ]] && [[ -n $(ss -Htln "sport = :$v" 2>/dev/null) ]] &&
       ! ss -Htlnp "sport = :$v" 2>/dev/null | grep -F '"nginx"' >/dev/null; then
      err "端口 $v 已被占用"; return 1
    fi
    XUI_SUB_PUB=$v
    while [[ $XUI_SUB_PORT == "$XUI_SUB_PUB" ]]; do XUI_SUB_PORT=$(rand_free_port); done
  fi

  local has_inbound=""
  [[ -s $XUI_DB ]] && command -v sqlite3 &>/dev/null && has_inbound=$(xui_inbound_443)
  if [[ -n $has_inbound ]]; then
    info "面板里已有 443 入站，节点与客户端保持不变（域名 / TLS 端口有变化时自动同步）"
  else
    echo
    echo "  节点信息（自动创建 VLESS + Reality 入站和一个客户端）"
    [[ -n $XUI_REMARK ]] || XUI_REMARK=$(hostname -s 2>/dev/null)
    read -rp "节点名称（订阅里显示为「节点名称|🫠剩余流量」）[${XUI_REMARK:-node}]: " v
    v=${v:-${XUI_REMARK:-node}}
    [[ $v != *[\|\"\\]* && ${#v} -le 40 ]] || { err "节点名称不能含 | \" \\，且不超过 40 个字符"; return 1; }
    XUI_REMARK=$v
    read -rp "客户端名称（面板里的 email，字母数字 . _ - @）[${XUI_CLIENT:-user1}]: " v
    v=${v:-${XUI_CLIENT:-user1}}
    [[ $v =~ ^[A-Za-z0-9._@-]{1,32}$ ]] || { err "客户端名称不合法"; return 1; }
    XUI_CLIENT=$v
    read -rp "流量上限 GB（0 = 不限）[$XUI_TRAFFIC_GB]: " v
    v=${v:-$XUI_TRAFFIC_GB}
    [[ $v =~ ^[0-9]{1,6}$ ]] || { err "请输入整数 GB"; return 1; }
    XUI_TRAFFIC_GB=$((10#$v))
    if ((XUI_TRAFFIC_GB > 0)); then
      # 默认沿用 Telegram 通知里设的账单日
      if ((XUI_RESET_DAY == 0)) && [[ -s $NOTIFY_CONF ]]; then
        XUI_RESET_DAY=$( # shellcheck disable=SC1090
          . "$NOTIFY_CONF" 2>/dev/null; echo "${TG_BILL_DAY:-1}")
      fi
      ((XUI_RESET_DAY > 0)) || XUI_RESET_DAY=1
      read -rp "每月流量重置日（1-28，0 = 不自动重置）[$XUI_RESET_DAY]: " v
      v=${v:-$XUI_RESET_DAY}
      [[ $v =~ ^[0-9]{1,2}$ ]] && ((10#$v <= 28)) || { err "重置日应为 0-28"; return 1; }
      XUI_RESET_DAY=$((10#$v))
    else
      XUI_RESET_DAY=0
    fi
  fi

  echo
  if ((XUI_SITE)); then
    info "伪装站域名 $XUI_DOMAIN，nginx 127.0.0.1:$XUI_TLS_PORT，面板 127.0.0.1:$XUI_PANEL_PORT"
    info "订阅地址前缀 $(xui_sub_base)$XUI_SUB_PATH（端口 $XUI_SUB_PUB，不经过 443）"
  else
    info "Reality 目标 $XUI_DOMAIN:443（不要伪装站），面板 127.0.0.1:$XUI_PANEL_PORT"
  fi
  [[ -z $has_inbound ]] && info "节点「$XUI_REMARK」，客户端 $XUI_CLIENT，流量 $(xui_traffic_desc)"
  confirm "开始部署？" Y || return

  if ((XUI_SITE)); then
    pkg_install nginx certbot sqlite3 curl jq tar openssl ca-certificates || return 1
    fw_allow_port 80 HTTP
    fw_allow_port 443 Xray
    fw_allow_port "$XUI_SUB_PUB" 3x-ui-sub
    [[ -n $old_pub && $old_pub != "$XUI_SUB_PUB" ]] && fw_remove_port "$old_pub"
    warn "如有云厂商安全组，请放行 TCP 80、443、$XUI_SUB_PUB"

    if [[ ! -d $(xui_site) ]] || confirm "$(xui_site) 已存在，重新生成伪装站（覆盖）？" N; then
      xui_gen_site "$(xui_site)"
    fi
    xui_save
    xui_nginx_apply || return 1      # 先只有 80，供 certbot 验证
    xui_issue_cert || return 1
    xui_nginx_apply || return 1      # 有证书后加上本机 TLS 站点
    ok "nginx 已就绪"
    [[ -n $old_domain && $old_domain != "$XUI_DOMAIN" && $old_site == 1 ]] &&
      info "旧域名 $old_domain 的证书与站点目录未删除，不需要可执行：certbot delete --cert-name $old_domain"
  else
    pkg_install sqlite3 curl jq tar openssl ca-certificates || return 1
    fw_allow_port 443 Xray
    warn "如有云厂商安全组，请放行 TCP 443"
    xui_save
    if [[ -n $old_pub ]]; then
      fw_remove_port "$old_pub"
      XUI_SUB_PUB=""
      xui_save
    fi
    if [[ $first == 0 && $old_site == 1 && -f $XUI_NGINX ]]; then
      rm -f "$XUI_NGINX"
      svc_active nginx && svc_reload nginx
      info "已删除本脚本的 nginx 配置；nginx、旧域名 $old_domain 的证书与站点目录保留，80 端口放行未撤销"
      info "不需要可执行：certbot delete --cert-name $old_domain，并删掉 /var/www/$old_domain"
    fi
  fi

  xui_installed || xui_install_bin || return 1
  local fresh=0
  [[ -s $XUI_DB ]] || fresh=1
  xui_apply_settings || return 1
  if ((fresh)); then
    xui_reset_login
  else
    info "沿用已有面板数据库与登录账号（忘记密码可在菜单中重置）"
  fi
  xui_provision || return 1
  confirm "加拦截规则（内网、BT、邮件端口、恶意 / 钓鱼 / 挖矿）并每周自动更新规则库？" Y && xui_rules_enable
  xui_info
}

# 不要伪装站时的 Reality 目标网站：TLS1.3 + H2 检查与候选测速沿用节点模块的 ld_sni_*
xui_ask_target() {
  local v d=$1
  ld_sni_banned "$d" && d=$LD_SNI_DEFAULT
  command -v curl &>/dev/null || pkg_install curl || return 1
  echo "  Reality 目标网站：需支持 TLS1.3 + H2；最好选本机附近、不走 Cloudflare 等 CDN 的网站（如当地大学官网）"
  while :; do
    read -rp "Reality 目标域名 [$d]: " v || return 1
    v=${v:-$d}
    v=${v,,}
    valid_domain "$v" || { err "域名格式不对：$v"; continue; }
    ld_sni_banned "$v" && { err "不允许使用微软系域名（$v）：用的人太多，特征明显"; continue; }
    if ld_sni_check "$v"; then
      confirm "使用 $v？" Y && break
      continue
    fi
    ld_sni_suggest
    confirm "仍然使用 $v？" N && break
  done
  XUI_DOMAIN=$v
}

xui_info() {
  xui_load
  local ssh_port ip4
  ssh_port=$(ssh_ports | head -1)
  ip4=$(local_ip4)
  title "访问方式"
  cat <<EOF
  面板（只听 127.0.0.1:$XUI_PANEL_PORT，不对公网开放）：
    在本地电脑执行（保持窗口不关）：
      ssh -N -L $XUI_PANEL_PORT:127.0.0.1:$XUI_PANEL_PORT -p ${ssh_port:-22} root@${ip4:-<服务器IP>}
    然后浏览器打开 http://127.0.0.1:$XUI_PANEL_PORT/
    本地端口被占用时把第一个 $XUI_PANEL_PORT 换成别的端口，浏览器地址同步改

EOF
  if ((XUI_SITE)); then
    cat <<EOF
  伪装站：$(xui_sub_base)/   站点目录 $(xui_site)

  节点：VLESS + Reality，端口 443，Target $(xui_target)，SNI $XUI_DOMAIN
    订阅节点名模板 $XUI_REMARK_TPL，流量 $(xui_traffic_desc)
    Clash / Mihomo 订阅已开启，通用链接会按 User-Agent 自动返回 Clash YAML
    之后在面板里加的客户端，订阅链接同样使用 $(xui_sub_base)$XUI_SUB_PATH<订阅 ID>
    订阅走端口 ${XUI_SUB_PUB:-443}，不经过 443 入站：在面板里改 443 入站的 Target / SNI、另加入站都不影响订阅
EOF
    title "订阅链接（导入客户端即可使用）"
    xui_sub_links
  else
    cat <<EOF
  节点：VLESS + Reality，端口 443，Target / SNI $XUI_DOMAIN（不要伪装站，无订阅），流量 $(xui_traffic_desc)
    之后在面板里加的客户端，回到这里（菜单 2）即可看到它的链接
EOF
    title "分享链接（导入客户端即可使用）"
    xui_share_links
  fi
  [[ $ip4 =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]] &&
    warn "出口地址是内网地址（NAT 机器），ssh 命令里请换成公网 IP 和映射后的 SSH 端口"
  return 0
}

xui_status() {
  title "3x-ui 状态"
  xui_ready || return 1
  xui_load
  ((XUI_SITE)) && printf "  %-10s %s\n" nginx "$(svc_state nginx)"
  printf "  %-10s %s\n" 3x-ui "$(svc_state "$XUI_UNIT")（$(xui_version)）"
  if ((XUI_SITE)); then
    local end
    end=$(openssl x509 -enddate -noout -in "$(xui_cert)/fullchain.pem" 2>/dev/null | cut -d= -f2)
    printf "  %-10s %s\n" 证书到期 "${end:-无}"
  else
    printf "  %-10s %s\n" 目标网站 "$XUI_DOMAIN:443（不要伪装站）"
  fi
  echo "${C_W}监听端口${C_0}"
  ss -Htlnp 2>/dev/null | awk -v p=":(80|443|$XUI_TLS_PORT|$XUI_PANEL_PORT|$XUI_SUB_PORT${XUI_SUB_PUB:+|$XUI_SUB_PUB})\$" '$4 ~ p {print "    " $4, $6}'
  echo "${C_W}3x-ui 最近日志${C_0}"
  svc_logs "$XUI_UNIT" 15 | sed 's/^/    /'
}

xui_uninstall() {
  title "卸载 3x-ui"
  xui_installed || [[ -f $XUI_NGINX ]] || { info "未部署"; return 0; }
  xui_ours || { err "$XUI_UNIT_FILE 不是本脚本创建的，未处理"; return 1; }
  confirm "停止并删除 3x-ui 程序与本脚本的 nginx 配置（如有）？" N || return
  xui_load
  svc_disable_now "$XUI_UNIT"
  xui_geo_timer off
  rm -f "$XUI_UNIT_FILE"
  svc_daemon_reload
  rm -rf "$XUI_DIR"
  if [[ -f $XUI_DB ]] && confirm "同时删除面板数据库 /etc/x-ui（入站、客户端全部丢失）？" N; then
    rm -rf /etc/x-ui /var/log/x-ui
  fi
  if [[ -f $XUI_NGINX ]]; then
    rm -f "$XUI_NGINX"
    svc_active nginx && svc_reload nginx
  fi
  if ((XUI_SITE)) && [[ -n $XUI_DOMAIN ]] && confirm "删除证书与伪装站目录 $(xui_site)？" N; then
    certbot delete --non-interactive --cert-name "$XUI_DOMAIN" &>/dev/null
    rm -rf "$(xui_site)"
    ((IS_ALPINE)) && [[ -z $(ls /etc/letsencrypt/live 2>/dev/null | grep -v README) ]] && cron_set certbot-renew ""
  fi
  if ((XUI_SITE)); then
    confirm "从防火墙删除 80、443${XUI_SUB_PUB:+、$XUI_SUB_PUB} 端口放行？" N &&
      { fw_remove_port 80; fw_remove_port 443; [[ -n $XUI_SUB_PUB ]] && fw_remove_port "$XUI_SUB_PUB"; }
  else
    confirm "从防火墙删除 443 端口放行？" N && fw_remove_port 443
  fi
  rm -f "$XUI_CONF"
  ok "已卸载（nginx / certbot 软件包保留）"
}

xui_menu() {
  title "3x-ui（Reality，可选 Nginx 伪装站 + 订阅）"
  xui_load
  if xui_installed; then
    info "3x-ui $(xui_version)，服务$(xui_active && echo 运行中 || echo 未运行)$( ((XUI_SITE)) && echo "；nginx $(svc_state nginx)")"
    if [[ -n $XUI_DOMAIN ]] && ((XUI_SITE)); then
      info "伪装站域名 $XUI_DOMAIN，面板 127.0.0.1:$XUI_PANEL_PORT"
    elif [[ -n $XUI_DOMAIN ]]; then
      info "Reality 目标 $XUI_DOMAIN（不要伪装站），面板 127.0.0.1:$XUI_PANEL_PORT"
    fi
  else
    info "未部署"
  fi
  echo
  ui_item 1 "部署 / 重新部署（可带伪装站，也可只填 Reality 目标域名）"
  ui_item 2 "显示访问方式（ssh -L 命令、订阅 / 分享链接）"
  ui_item 3 "升级 3x-ui 到最新版"
  ui_item 4 "重置面板用户名密码（同时关闭两步验证）"
  ui_item 5 "重新生成伪装站（仅带伪装站模式）"
  ui_item 6 "状态与日志"
  ui_item 7 "卸载"
  ui_item 8 "代理用户滥用监控（Telegram 告警）"
  ui_item 9 "拦截规则与规则库自动更新（恶意 / 钓鱼 / 挖矿 / BT / 邮件）"
  local c
  ui_prompt c
  case $c in
    1) xui_deploy ;;
    2) xui_ready && xui_info ;;
    3) xui_ready && pkg_install curl jq tar && xui_install_bin && xui_apply_settings ;;
    4) xui_ready && xui_reset_login ;;
    5)
      xui_ready || return 1
      ((XUI_SITE)) || { err "当前是不要伪装站模式，没有伪装站"; return 1; }
      xui_gen_site "$(xui_site)" ;;
    6) xui_status ;;
    7) xui_uninstall ;;
    8)
      xui_installed || { err "3x-ui 未安装"; return 1; }
      notify_load
      notify_enabled || { err "先在菜单 15 配置 Telegram 通知"; return 1; }
      notify_ask_xray && notify_save && notify_apply && ok "已保存" ;;
    9) if xui_installed; then xui_rules_menu; else err "3x-ui 未安装"; fi ;;
  esac
}
# ---------- 20. 落地机 / 直连节点（sing-box） ----------
# 一个 sing-box 进程，四种入站可任选：
#   SS-2022：给中转机（3x-ui）的 Shadowsocks 出站连接，本机防火墙只放行中转机 IP；
#   VLESS-Reality / AnyTLS / Hysteria2：客户端直连，端口可填「内网端口:公网端口」适配 NAT 端口映射，
#   Hysteria2 走 UDP，可与 VLESS 共用端口号，可开端口跳跃（nftables 把一段 UDP 端口重定向过来，随服务加载 / 删除）；
#   AnyTLS 可选自签证书或 Reality（与 VLESS 共用密钥，mihomo 不支持），Hysteria2 用自签证书并给出指纹。
# WARP 出站：sing-box WireGuard 端点直连 Cloudflare WARP，节点流量（route.final）从 WARP 出去，不装 wireproxy。
# 本机作中转：粘贴上游落地机的 ss:// 链接，客户端入站的流量经 SS-2022 出站转给它（route.final = upstream）。
# 输出分享链接、mihomo、sing-box 客户端出站（内嵌自签证书）、base64 订阅，终端可看二维码。
# 二进制取自 SagerNet/sing-box Release（sha256 校验），可装指定版本回退；替换前先用新二进制
# 校验当前配置，不兼容则保留旧版（配置格式需 1.12+）。
# 配置由 $LD_CONF 生成，自签证书内嵌进配置；以固定系统用户 $LD_USER 运行，配置对它只读
# 传入（文件保持 root 600）。内存 ≤1G 的机器用 GOMEMLIMIT 限制 Go 堆。
# 出站默认只走 IPv4（IPv6 段与 IPv4 地区常不一致），屏蔽 BT、SMTP 与内网地址，不记访问日志。
# SS-2022 校验时间戳（误差 30 秒内），启用时顺带确认 NTP 同步。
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
readonly LD_CERT=$LD_DIR/cert.pem
readonly LD_CERT_KEY=$LD_DIR/key.pem
readonly LD_LINKS=$LD_DIR/links.txt
# 排在 BBR（91-）之前加载：BBR 方案设了更大的缓冲时以 BBR 为准
readonly LD_SYSCTL=/etc/sysctl.d/89-server-harden-landing.conf
readonly LD_SYSCTL_OLD=/etc/sysctl.d/93-server-harden-landing.conf
# Hysteria2 端口跳跃：nftables 把一段 UDP 端口重定向到 Hy2 端口，随服务启停加载 / 删除
readonly LD_HOP_NFT=$LD_DIR/hop.nft
readonly LD_HOP_TABLE=landing_hop
# 旧 nat-node.sh 的部署（已并入本菜单，可一键迁移）
readonly NN_DIR=/etc/nat-node
readonly NN_INITD=/etc/init.d/nat-node
LD_OLD_PORTS=""
readonly LD_VARS=(LD_SS LD_PORT LD_SS_PUB LD_KEY LD_ALLOW LD_V6
  LD_VL LD_VL_PORT LD_VL_PUB LD_VL_UUID LD_VL_SNI LD_VL_PRIV LD_VL_PBK LD_VL_SID
  LD_AT LD_AT_PORT LD_AT_PUB LD_AT_PASS LD_AT_REALITY
  LD_HY LD_HY_PORT LD_HY_PUB LD_HY_PASS LD_HY_HOP
  LD_ADDR LD_CN LD_NAME
  LD_UP_ADDR LD_UP_PORT LD_UP_METHOD LD_UP_KEY LD_UP_NAME
  LD_WARP LD_WARP_PRIV LD_WARP_PEER LD_WARP_EP LD_WARP_PORT LD_WARP_V4 LD_WARP_V6 LD_WARP_RES LD_WARP_ID LD_WARP_TOKEN)

ld_installed() { [[ -x $LD_BIN ]]; }
ld_version() { "${1:-$LD_BIN}" version 2>/dev/null | awk 'NR==1{print $3}'; }
ld_active() { svc_active "$LD_UNIT"; }
ld_test() { "$1" check -c "$2" &>/dev/null; }
ld_any() { ((LD_SS + LD_VL + LD_AT + LD_HY > 0)); }
# SS 不限来源时也给客户端直连用（NAT 小鸡）；限了中转机 IP 就只作落地出口
ld_ss_client() { ((LD_SS)) && [[ -z $LD_ALLOW ]]; }
ld_direct() { ((LD_VL + LD_AT + LD_HY > 0)) || ld_ss_client; }
# 自签证书：自签模式的 AnyTLS 与 Hysteria2；Reality：VLESS 与 Reality 模式的 AnyTLS（共用一套密钥与目标网站）
ld_tls() { (((LD_AT && !LD_AT_REALITY) || LD_HY)); }
ld_reality() { ((LD_VL || (LD_AT && LD_AT_REALITY))); }
# 本机作中转：客户端入站的流量经 SS-2022 转给上游落地机
ld_upstream() { [[ -n $LD_UP_ADDR ]]; }

ld_arch() {
  case $(uname -m) in
    x86_64) echo amd64 ;;
    aarch64) echo arm64 ;;
    armv7l) echo armv7 ;;
    riscv64) echo riscv64 ;;
    loongarch64) echo loong64 ;;
    *) return 1 ;;
  esac
}

# ld_load [文件]：默认 $LD_CONF
ld_load() {
  local v f=${1:-$LD_CONF}
  for v in "${LD_VARS[@]}"; do printf -v "$v" '%s' ''; done
  # shellcheck disable=SC1090
  [[ -r $f ]] && . "$f"
  # 旧版配置只有 SS-2022
  [[ -n $LD_SS ]] || { [[ -n $LD_PORT && -n $LD_KEY ]] && LD_SS=1 || LD_SS=0; }
  : "${LD_V6:=0}" "${LD_VL:=0}" "${LD_AT:=0}" "${LD_HY:=0}" "${LD_AT_REALITY:=0}" "${LD_WARP:=0}"
}

ld_save() {
  local v
  (umask 077; for v in "${LD_VARS[@]}"; do printf '%s=%q\n' "$v" "${!v}"; done >"$LD_CONF")
}

ld_ready() {
  ld_installed && [[ -s $LD_CONF ]] && ld_load && ld_any || { err "尚未部署，请先选 1"; return 1; }
}

ld_gen_key() { head -c 16 /dev/urandom | base64; }
ld_rand() { "$LD_BIN" generate rand --hex "$1"; }
ld_gen_reality() {
  local kp
  kp=$("$LD_BIN" generate reality-keypair) || return 1
  LD_VL_PRIV=$(awk '/PrivateKey/{print $2}' <<<"$kp")
  LD_VL_PBK=$(awk '/PublicKey/{print $2}' <<<"$kp")
}

ld_valid_port() { [[ $1 =~ ^[0-9]+$ ]] && (($1 >= 1 && $1 <= 65535)); }
# 内网端口 / 公网端口不同时显示 内→公
ld_pp() { if [[ -n $2 && $2 != "$1" ]]; then echo "$1→$2"; else echo "$1"; fi; }
# 本机实际监听的端口，形如 tcp:443 udp:443
ld_ports_list() {
  ((LD_SS)) && printf 'tcp:%s udp:%s ' "$LD_PORT" "$LD_PORT"
  ((LD_VL)) && printf 'tcp:%s ' "$LD_VL_PORT"
  ((LD_AT)) && printf 'tcp:%s ' "$LD_AT_PORT"
  ((LD_HY)) && printf 'udp:%s ' "$LD_HY_PORT"
  return 0
}
ld_summary() {
  local s=() out
  ((LD_SS)) && s+=("SS-2022 $(ld_pp "$LD_PORT" "$LD_SS_PUB")")
  ((LD_VL)) && s+=("VLESS-Reality $(ld_pp "$LD_VL_PORT" "$LD_VL_PUB")")
  ((LD_AT)) && s+=("AnyTLS$( ((LD_AT_REALITY)) && echo -Reality) $(ld_pp "$LD_AT_PORT" "$LD_AT_PUB")")
  ((LD_HY)) && s+=("Hysteria2 $(ld_pp "$LD_HY_PORT" "$LD_HY_PUB")/udp${LD_HY_HOP:+（跳跃 $LD_HY_HOP）}")
  out=$(printf '%s，' "${s[@]}")
  echo "${out%，}"
}

# ld_install_bin [tag]：不给 tag 装最新正式版
ld_install_bin() {
  local want=${1:-} arch rel tag asset url sha tmp new cur=""
  arch=$(ld_arch) || { err "sing-box 不支持该架构：$(uname -m)"; return 1; }
  pkg_install curl jq || return 1
  rel=$(curl -fsSL --max-time 20 "https://api.github.com/repos/$LD_REPO/releases/${want:+tags/}${want:-latest}")
  [[ -n $rel ]] || { err "获取版本信息失败（GitHub API）"; return 1; }
  tag=$(jq -r .tag_name <<<"$rel")
  # Alpine 用 musl 静态版（1.14 起普通版依赖 glibc）；旧版本没有 musl 包时退回普通版
  local cand=("sing-box-${tag#v}-linux-$arch.tar.gz")
  ((IS_ALPINE)) && cand=("sing-box-${tag#v}-linux-$arch-musl.tar.gz" "${cand[@]}")
  for asset in "${cand[@]}"; do
    url=$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .browser_download_url' <<<"$rel")
    [[ -n $url ]] && break
  done
  sha=$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .digest // empty' <<<"$rel")
  [[ -n $url ]] || { err "$tag 中没有 $asset"; return 1; }
  if ld_installed; then
    cur=$(ld_version)
    info "当前 sing-box $cur，目标 $tag"
    [[ $cur == "${tag#v}" ]] && { confirm "已是该版本，仍要重新安装？" N || return 0; }
  fi
  # 安装包约 32M、二进制约 90M：临时目录放 /var/tmp（小内存机器的 /tmp 可能在内存里），只解出 sing-box
  tmp=$(mktemp -d -p /var/tmp 2>/dev/null || mktemp -d)
  if (($(df -Pm "$tmp" | awk 'NR==2{print $4}') < 160)); then
    err "临时目录所在分区剩余空间不足 160M"; rm -rf "$tmp"; return 1
  fi
  info "下载 sing-box $tag ..."
  if ! curl -fsSL --retry 3 --max-time 300 -o "$tmp/pkg" "$url"; then
    err "下载失败"; rm -rf "$tmp"; return 1
  fi
  if [[ $sha == sha256:* ]]; then
    if ! sha256sum -c --quiet - <<<"${sha#sha256:}  $tmp/pkg"; then
      err "SHA256 校验失败"; rm -rf "$tmp"; return 1
    fi
    ok "SHA256 校验通过"
  else
    warn "GitHub 未提供该文件的校验值（较早的版本常见）"
    confirm "仍然安装？" N || { rm -rf "$tmp"; return 1; }
  fi
  new=$tmp/sing-box
  tar -xzOf "$tmp/pkg" "${asset%.tar.gz}/sing-box" >"$new" 2>/dev/null
  rm -f "$tmp/pkg"
  chmod 755 "$new"
  "$new" version &>/dev/null || { err "解压失败或二进制无法运行"; rm -rf "$tmp"; return 1; }

  # 已有配置时先用新二进制校验，不兼容就不替换
  if [[ -s $LD_JSON ]] && ! ld_test "$new" "$LD_JSON"; then
    err "sing-box $tag 无法加载当前配置（版本过旧或配置格式已变），未替换，仍为 ${cur:-旧版}"
    rm -rf "$tmp"; return 1
  fi
  # 同一分区内 mv 是原子替换，不多占一份空间；替换运行中的二进制也不会 Text file busy
  mv -f "$new" "$LD_BIN" || { err "安装失败"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
  ok "已安装 sing-box $(ld_version)"
}

# 列出最近的正式版供选择，装指定版本（回退）
ld_pick_version() {
  ld_ready || return 1
  local tags v
  pkg_install curl jq || return 1
  mapfile -t tags < <(curl -fsSL --max-time 20 "https://api.github.com/repos/$LD_REPO/releases?per_page=40" |
    jq -r '.[] | select(.prerelease | not) | .tag_name' | head -n 10)
  ((${#tags[@]})) || { err "获取版本列表失败（GitHub API）"; return 1; }
  title "sing-box 版本（当前 $(ld_version)）"
  for v in "${!tags[@]}"; do ui_item $((v + 1)) "${tags[v]}"; done
  ui_prompt v "选择编号或直接输入 tag（回车返回）"
  [[ -n $v ]] || return
  if [[ $v =~ ^[0-9]+$ ]]; then
    ((v >= 1 && v <= ${#tags[@]})) || { err "编号无效"; return 1; }
    v=${tags[v-1]}
  fi
  [[ $v =~ ^v?[0-9][0-9A-Za-z.+-]*$ ]] || { err "tag 格式不对"; return 1; }
  [[ $v == v* ]] || v="v$v"
  ld_install_bin "$v" && ld_apply
}

# AnyTLS / Hysteria2 的自签证书（有效期 1200 天）
ld_ensure_cert() {
  ld_tls || return 0
  [[ -s $LD_CERT && -s $LD_CERT_KEY ]] && return 0
  local out
  out=$("$LD_BIN" generate tls-keypair "$LD_CN" -m 1200) || { err "生成自签证书失败"; return 1; }
  (umask 077
   sed -n '/BEGIN PRIVATE KEY/,/END PRIVATE KEY/p' <<<"$out" >"$LD_CERT_KEY"
   sed -n '/BEGIN CERTIFICATE/,/END CERTIFICATE/p' <<<"$out" >"$LD_CERT")
  [[ -s $LD_CERT && -s $LD_CERT_KEY ]] || { err "证书输出格式无法识别"; return 1; }
}

# 证书 DER 的 SHA256（Hysteria2 pinSHA256 / mihomo fingerprint）
ld_cert_sha256() { sed '/-----/d' "$LD_CERT" | base64 -d 2>/dev/null | sha256sum | awk '{print $1}'; }

# 本机有 IPv6 才监听 ::（IPv6 整个关掉时绑定 :: 会失败）
ld_listen() { if [[ -s /proc/net/if_inet6 ]]; then echo "::"; else echo "0.0.0.0"; fi; }

ld_config() {
  local cert="" key="" warp=null wfinal=0 routes
  if ld_tls; then cert=$(<"$LD_CERT") && key=$(<"$LD_CERT_KEY") || return 1; fi
  # WARP 端点：作默认出站，或有分流规则组用到它
  ld_warp && wfinal=1
  if [[ -n $LD_WARP_PRIV ]] && { ((wfinal)) || ld_routes_use_warp; }; then warp=$(ld_warp_json) || return 1; fi
  routes=$(ld_route_json "$( ((LD_V6)) && echo prefer_ipv4 || echo ipv4_only)") || return 1
  jq -n --argjson warp "$warp" --argjson wfinal "$wfinal" --argjson routes "$routes" --argjson v6 "$LD_V6" --arg l "$(ld_listen)" --arg loglevel "$(ld_loglevel)" \
    --argjson ss "$LD_SS" --arg port "$LD_PORT" --arg key "$LD_KEY" --arg method "$LD_METHOD" \
    --argjson vl "$LD_VL" --arg vlp "$LD_VL_PORT" --arg uuid "$LD_VL_UUID" --arg sni "$LD_VL_SNI" \
    --arg priv "$LD_VL_PRIV" --arg sid "$LD_VL_SID" \
    --argjson at "$LD_AT" --arg atp "$LD_AT_PORT" --arg atpass "$LD_AT_PASS" --argjson atr "$LD_AT_REALITY" \
    --argjson hy "$LD_HY" --arg hyp "$LD_HY_PORT" --arg hypass "$LD_HY_PASS" \
    --arg cn "$LD_CN" --arg cert "$cert" --arg ckey "$key" \
    --arg up "$LD_UP_ADDR" --arg upp "$LD_UP_PORT" --arg upm "$LD_UP_METHOD" --arg upk "$LD_UP_KEY" '
    (if $v6 == 1 then "prefer_ipv4" else "ipv4_only" end) as $strategy |
    {enabled: true, server_name: $cn, certificate: $cert, key: $ckey} as $tls |
    {enabled: true, server_name: $sni,
     reality: {enabled: true, handshake: {server: $sni, server_port: 443}, private_key: $priv, short_id: [$sid]}} as $reality | {
    log: {level: $loglevel},
    dns: {servers: [{type: "local", tag: "local"}], strategy: $strategy},
    inbounds: (
      (if $ss == 1 then [{type: "shadowsocks", tag: "ss-in", listen: $l, listen_port: ($port | tonumber),
                          method: $method, password: $key}] else [] end) +
      (if $vl == 1 then [{type: "vless", tag: "vless-in", listen: $l, listen_port: ($vlp | tonumber),
                          users: [{uuid: $uuid, flow: "xtls-rprx-vision"}], tls: $reality}] else [] end) +
      (if $at == 1 then [{type: "anytls", tag: "anytls-in", listen: $l, listen_port: ($atp | tonumber),
                          users: [{name: "user", password: $atpass}],
                          tls: (if $atr == 1 then $reality else $tls end)}] else [] end) +
      (if $hy == 1 then [{type: "hysteria2", tag: "hy2-in", listen: $l, listen_port: ($hyp | tonumber),
                          users: [{name: "user", password: $hypass}], tls: ($tls + {alpn: ["h3"]})}] else [] end)),
    endpoints: (if $warp != null then [$warp] else [] end),
    outbounds: ([{type: "direct", tag: "direct"}] +
      (if $up != "" then [{type: "shadowsocks", tag: "upstream", server: $up, server_port: ($upp | tonumber),
                           method: $upm, password: $upk}] else [] end) + $routes.outbounds),
    route: {
      default_domain_resolver: {server: "local", strategy: $strategy},
      rules: ([
        {action: "sniff"},
        {protocol: ["bittorrent"], action: "reject"},
        {port: [25, 465, 587], action: "reject"},
        {ip_is_private: true, action: "reject"}
      ] + (if $v6 == 1 then [] else [{ip_cidr: ["::/0"], action: "reject"}] end) + $routes.rules),
      rule_set: $routes.rule_set,
      final: (if $up != "" then "upstream" elif $wfinal == 1 then "warp" else "direct" end)
    }
  }'
}

# 按内存调优（128M 的 NAT 小鸡也能跑，实测四个入站全开空载约 58M）：
#   GOMEMLIMIT 软限制 Go 堆（超过只是更频繁 GC）；≤512M 再用 GOGC=50 压低堆峰值
#   ≤256M 日志只记致命错误（扫描流量多，小硬盘也不怕写满），其它记 warn
#   Hysteria2 开启且内存 ≥256M 时调大 UDP 收发缓冲（quic-go 建议 7.5M），否则用系统默认
ld_memlimit() {
  local m
  m=$(mem_mb)
  if ((m <= 256)); then echo 48MiB
  elif ((m <= 512)); then echo 64MiB
  elif ((m <= 1024)); then echo 128MiB
  fi
}
ld_gogc() { (($(mem_mb) <= 512)) && echo 50; }
ld_loglevel() { if (($(mem_mb) <= 256)); then echo fatal; else echo warn; fi; }
ld_tune_desc() {
  local lim gc
  lim=$(ld_memlimit) gc=$(ld_gogc)
  [[ -n $lim ]] || return 0
  echo "内存 $(mem_mb)M：Go 堆上限 $lim${gc:+，GOGC=$gc}，日志 $(ld_loglevel)"
}
ld_udp_buf() {
  rm -f "$LD_SYSCTL_OLD"
  if ((LD_HY)) && (($(mem_mb) >= 256)); then
    printf '# 由 v（server-harden） 生成：Hysteria2（QUIC）UDP 缓冲\nnet.core.rmem_max = 7500000\nnet.core.wmem_max = 7500000\n' >"$LD_SYSCTL"
    sysctl -p "$LD_SYSCTL" &>/dev/null
    sysctl_persist
  elif [[ -f $LD_SYSCTL ]]; then
    rm -f "$LD_SYSCTL"
    sysctl -qw net.core.rmem_max=212992 net.core.wmem_max=212992 &>/dev/null
  else
    return 0
  fi
  # 再套一遍 BBR 方案，它设的缓冲更大时以它为准
  [[ -f $BBR_FILE ]] && sysctl -p "$BBR_FILE" &>/dev/null
  return 0
}

# Hysteria2 端口跳跃的 nft 规则：先建再删再建，重复加载不报错；重定向发生在 prerouting，
# 之后 UFW / firewalld 看到的已是 Hy2 端口本身，不用另外放行整段
ld_hop_on() { ((LD_HY)) && [[ -n $LD_HY_HOP ]]; }
ld_hop_rules() {
  cat <<EOF
# 由 v（server-harden） 生成：Hysteria2 端口跳跃 udp $LD_HY_HOP → $LD_HY_PORT
table inet $LD_HOP_TABLE
delete table inet $LD_HOP_TABLE
table inet $LD_HOP_TABLE {
  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;
    udp dport $LD_HY_HOP redirect to :$LD_HY_PORT
  }
}
EOF
}
ld_hop_off() {
  command -v nft >/dev/null && nft delete table inet "$LD_HOP_TABLE" &>/dev/null
  rm -f "$LD_HOP_NFT"
  return 0
}
# ld_valid_hop 范围：格式、不含其它 UDP 服务（重定向后它们收不到包）
ld_valid_hop() {
  local a=${1%%-*} b=${1#*-} busy
  [[ $1 =~ ^[0-9]+-[0-9]+$ ]] && ((a >= 1024 && b <= 65535 && a < b)) ||
    { err "范围格式：起始-结束，如 20000-30000（1024 以上）"; return 1; }
  busy=$(ss -Hlnu 2>/dev/null | awk '{n = split($4, x, ":"); print x[n]}' | sort -un |
    awk -v a="$a" -v b="$b" -v h="$LD_HY_PORT" -v own="$LD_OLD_PORTS" \
      '$1 >= a && $1 <= b && $1 != h && index(own, " udp:" $1 " ") == 0' | paste -sd' ')
  ((LD_SS && LD_PORT >= a && LD_PORT <= b)) && busy+=" $LD_PORT(SS)"
  [[ -z ${busy// /} ]] || { err "范围内有其它 UDP 服务在用：$busy"; return 1; }
}

tpl_landing_service() {
  cat <<'__TPL__'
# 由 v（server-harden） 生成
[Unit]
Description=Landing / direct proxy sing-box (server-harden)
After=network-online.target
Wants=network-online.target

[Service]
User=@@USER@@
Group=@@USER@@
@@HOP_SYSTEMD@@
ExecStart=@@BIN@@ run -c @@JSON@@
@@ENV_SYSTEMD@@
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
Restart=always
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
__TPL__
}
tpl_landing_openrc() {
  cat <<'__TPL__'
#!/sbin/openrc-run
# 由 v（server-harden） 生成
name="@@UNIT@@"
description="Landing / direct proxy sing-box (server-harden)"
command="@@BIN@@"
command_args="run -c @@JSON@@"
command_user="@@USER@@:@@USER@@"
supervisor=supervise-daemon
@@ENV_OPENRC@@
respawn_delay=5
respawn_max=0
capabilities="^cap_net_bind_service"
rc_ulimit="-n 1048576"
output_log="/var/log/@@UNIT@@.log"
error_log="/var/log/@@UNIT@@.log"

depend() {
  need net
  after firewall
}

start_pre() {
  checkpath -f -m 0640 -o @@USER@@:@@USER@@ "/var/log/@@UNIT@@.log"
  # 日志级别 warn，仍防止无限增长
  [ $(wc -c <"/var/log/@@UNIT@@.log") -lt 1048576 ] || : >"/var/log/@@UNIT@@.log"
@@HOP_START@@
  "@@BIN@@" check -c "@@JSON@@"
}
@@HOP_STOP@@
__TPL__
}

# 服务文件（systemd unit / OpenRC init 脚本）：内存调优的环境变量、端口跳跃规则的加载 / 删除按需出现
ld_unit() {
  local lim gc nft="" env_sd="" env_rc="" hop_sd="" hop_start="" hop_stop=""
  lim=$(ld_memlimit) gc=$(ld_gogc)
  if ld_hop_on; then
    nft=$(command -v nft)
    # systemd：+ 让这两条以 root 运行（服务本身是 $LD_USER），- 表示删不掉（表不存在）不算失败
    hop_sd="ExecStartPre=+$nft -f $LD_HOP_NFT"$'\n'"ExecStopPost=-+$nft delete table inet $LD_HOP_TABLE"
    hop_start="  $nft -f $LD_HOP_NFT || return 1"
    hop_stop=$'\n'"stop_post() {"$'\n'"  $nft delete table inet $LD_HOP_TABLE 2>/dev/null || true"$'\n'"}"
  fi
  env_sd="${lim:+Environment=GOMEMLIMIT=$lim}${lim:+${gc:+$'\n'}}${gc:+Environment=GOGC=$gc}"
  env_rc="${lim:+--env GOMEMLIMIT=$lim}${lim:+${gc:+ }}${gc:+--env GOGC=$gc}"
  [[ -n $env_rc ]] && env_rc="supervise_daemon_args=\"$env_rc\""
  if ((IS_ALPINE)); then
    tpl_render landing_openrc UNIT="$LD_UNIT" BIN="$LD_BIN" JSON="$LD_JSON" USER="$LD_USER" \
      ENV_OPENRC="$env_rc" HOP_START="$hop_start" HOP_STOP="$hop_stop"
  else
    tpl_render landing_service BIN="$LD_BIN" JSON="$LD_JSON" USER="$LD_USER" \
      ENV_SYSTEMD="$env_sd" HOP_SYSTEMD="$hop_sd"
  fi
}

# 生成配置 → 校验 → 写 unit → 重启
ld_apply() {
  ld_load
  [[ -n $LD_CN ]] || LD_CN=www.bing.com
  mkdir -p "$LD_DIR" && chmod 700 "$LD_DIR"
  ld_ensure_cert || return 1
  (umask 077; ld_config >"$LD_JSON.new") || { err "生成配置失败"; rm -f "$LD_JSON.new"; return 1; }
  if ! ld_test "$LD_BIN" "$LD_JSON.new"; then
    err "配置校验失败，未应用："
    "$LD_BIN" check -c "$LD_JSON.new" 2>&1 | head -n 5 | sed 's/^/    /'
    rm -f "$LD_JSON.new"; return 1
  fi
  mv -f "$LD_JSON.new" "$LD_JSON"
  # 固定系统用户运行，配置对它只读（不用 DynamicUser + LoadCredential：LXC/OpenVZ 等容器里
  # CREDENTIALS_DIRECTORY 可能为空，sing-box 会去读 /config.json）
  if ! id "$LD_USER" &>/dev/null; then
    if ((IS_ALPINE)); then
      addgroup -S "$LD_USER" 2>/dev/null
      adduser -S -D -H -h /var/empty -s /sbin/nologin -G "$LD_USER" "$LD_USER" 2>/dev/null
    else
      useradd --system --user-group --no-create-home --home-dir /nonexistent \
        --shell "$(command -v nologin || echo /usr/sbin/nologin)" "$LD_USER" 2>/dev/null
    fi
    id "$LD_USER" &>/dev/null || { err "创建系统用户 $LD_USER 失败"; return 1; }
  fi
  chown "root:$LD_USER" "$LD_DIR" "$LD_JSON" && chmod 750 "$LD_DIR" && chmod 640 "$LD_JSON"
  if ld_hop_on; then
    (umask 077; ld_hop_rules >"$LD_HOP_NFT")
  else
    ld_hop_off
  fi
  tpl_write "$LD_UNIT_FILE" ld_unit || return 1
  ((IS_ALPINE)) && chmod 755 "$LD_UNIT_FILE"
  ld_udp_buf
  svc_enable_restart "$LD_UNIT"
  sleep 2
  if ld_active; then
    ok "sing-box $(ld_version) 已启动：$(ld_summary)"
    ensure_sb
  else
    err "启动失败，最近日志："
    svc_logs "$LD_UNIT" 20 | sed 's/^/    /'
    return 1
  fi
}

# ld_fw <allow|delete> <端口> <来源列表> [协议，默认 "tcp udp"]：来源为空则对所有来源开放；
# 无 UFW / firewalld 时返回 1
ld_fw() {
  local act=$1 port=$2 protos=${4:-tcp udp} src proto fam
  if ufw_active; then
    for proto in $protos; do
      if [[ -z $3 ]]; then
        if [[ $act == allow ]]; then ufw allow "$port/$proto" comment 'Landing proxy (server-harden)' >/dev/null
        else ufw delete allow "$port/$proto" &>/dev/null; fi
      else
        for src in $3; do
          if [[ $act == allow ]]; then
            ufw allow from "$src" to any port "$port" proto "$proto" comment 'Landing proxy (server-harden)' >/dev/null
          else ufw delete allow from "$src" to any port "$port" proto "$proto" &>/dev/null; fi
        done
      fi
    done
  elif firewalld_active; then
    local op=--add; [[ $act == delete ]] && op=--remove
    if [[ -z $3 ]]; then
      for proto in $protos; do firewall-cmd -q --permanent "$op-port=$port/$proto" &>/dev/null; done
    else
      for src in $3; do
        [[ $src == *:* ]] && fam=ipv6 || fam=ipv4
        for proto in $protos; do
          firewall-cmd -q --permanent "$op-rich-rule=rule family=$fam source address=$src port port=$port protocol=$proto accept" &>/dev/null
        done
      done
    fi
    firewall-cmd -q --reload
  else
    return 1
  fi
}

# 按当前 LD_* 放行 / 删除全部入站端口
ld_fw_all() {
  local rc=0
  ((LD_SS)) && { ld_fw "$1" "$LD_PORT" "$LD_ALLOW" || rc=1; }
  ((LD_VL)) && { ld_fw "$1" "$LD_VL_PORT" "" tcp || rc=1; }
  ((LD_AT)) && { ld_fw "$1" "$LD_AT_PORT" "" tcp || rc=1; }
  ((LD_HY)) && { ld_fw "$1" "$LD_HY_PORT" "" udp || rc=1; }
  return $rc
}

ld_ensure_ntp() {
  [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null) == yes ]] && { ok "系统时间已同步"; return 0; }
  if in_container; then
    warn "容器虚拟化无法自行校时，请确认宿主机时间准确（SS-2022 要求误差 30 秒内）"; return 0
  fi
  if ((IS_ALPINE)); then
    pidof chronyd ntpd &>/dev/null && { ok "NTP 时间同步服务运行中"; return 0; }
    pkg_install chrony || return 1
    svc_enable chronyd
    svc_start chronyd
    ok "已开启 chrony 时间同步（SS-2022 要求两端时间误差在 30 秒内）"
    return 0
  fi
  if ! systemctl is-active --quiet chrony 2>/dev/null; then
    pkg_install systemd-timesyncd || return 1
    timedatectl set-ntp true 2>/dev/null
  fi
  ok "已开启 NTP 时间同步（SS-2022 要求两端时间误差在 30 秒内）"
}

# ld_ask_port 名称 tcp|udp 当前内网 当前公网 → P_IN P_PUB；$LD_OLD_PORTS 中的端口是本服务自己的，不算占用
ld_ask_port() {
  local def=$3 v
  [[ -n $4 && $4 != "$3" ]] && def="$3:$4"
  read -rp "$1 端口（NAT 映射填 内网端口:公网端口，相同只写一个）[$def]: " v
  v=${v:-$def}
  P_IN=${v%%:*} P_PUB=${v#*:}
  ld_valid_port "$P_IN" && ld_valid_port "$P_PUB" || { err "端口无效：$v"; return 1; }
  ld_port_busy "$2" "$P_IN" && { err "$2 端口 $P_IN 已被占用"; return 1; }
  return 0
}
ld_port_busy() { [[ $LD_OLD_PORTS != *" $1:$2 "* && -n $(ss -Hln "--$1" "sport = :$2" 2>/dev/null) ]]; }

# 同一协议（TCP / UDP）内端口不能重复
ld_port_conflict() {
  local d
  d=$(ld_ports_list | tr ' ' '\n' | grep . | sort | uniq -d)
  # SS 自己的 tcp/udp 同端口是正常的，上面已各计一次；只有真重复才会出现
  [[ -n $d ]] && { err "端口冲突：$(echo $d)（同为 TCP 或同为 UDP 的入站不能共用端口）"; return 0; }
  return 1
}

# Reality 目标网站检查：TLS1.3（+ HTTP/2，curl 支持时），顺带测本机到它的 TCP 连接耗时
# 默认 Sony 日本官网（相机）；微软系域名用的人太多、特征明显，不允许用；走 Cloudflare 的网站不推荐
# （Reality 握手转发到 CF 节点，与本机 IP 段对不上）。最好挑本机附近、不走 CDN 的网站（如当地大学官网）。
readonly LD_SNI_DEFAULT=www.sony.jp
readonly LD_SNI_CANDS=(www.sony.jp www.apple.com addons.mozilla.org www.amazon.com dl.google.com www.nvidia.com)
# 微软系域名：含 microsoft 的，以及 msn / bing / live / office / azure / windows / xbox 等的 .com / .net
ld_sni_banned() {
  local d=${1,,}
  [[ $d == *microsoft* ]] ||
    [[ $d =~ (^|\.)(msn|bing|live|office|office365|azure|azureedge|windows|windowsupdate|xbox|skype|msedge)\.(com|net)$ ]]
}
# 响应头带 cf-ray / server: cloudflare 即走 Cloudflare
ld_sni_cf() {
  curl -sI --max-time 5 "https://$1/" 2>/dev/null | grep -qiE '^(cf-ray:|server: *cloudflare)'
}
ld_curl_h2() { curl -V 2>/dev/null | grep -qw HTTP2; }
# ld_sni_probe 域名 h2(0/1) → "HTTP版本 毫秒"
ld_sni_probe() {
  local out
  local h2=()
  (($2)) && h2=(--http2)
  # 只要握手结果：HEAD 不下正文；curl 失败（超时等）时再试一次（不用 --retry：遇到 503 会复用连接，耗时变 0）
  out=$(curl -sI -o /dev/null --tlsv1.3 "${h2[@]}" --max-time 5 \
    -w '%{http_version} %{time_connect}' "https://$1/" 2>/dev/null) ||
    out=$(curl -sI -o /dev/null --tlsv1.3 "${h2[@]}" --max-time 5 \
      -w '%{http_version} %{time_connect}' "https://$1/" 2>/dev/null) || return 1
  awk '{printf "%s %d\n", $1, $2 * 1000}' <<<"$out"
}
ld_sni_check() {
  local h2=0 r
  ld_curl_h2 && h2=1
  r=$(ld_sni_probe "$1" "$h2") || { warn "$1 连不上或不支持 TLS1.3"; return 1; }
  if ((h2)) && [[ ${r%% *} != 2 ]]; then warn "$1 不支持 HTTP/2（协商到 HTTP/${r%% *}）"; return 1; fi
  ld_sni_cf "$1" && { warn "$1 走 Cloudflare CDN，不适合作 Reality 目标"; return 1; }
  ok "$1 支持 TLS1.3$( ((h2)) && echo " + H2")，本机连接耗时 ${r#* }ms"
}
ld_sni_suggest() {
  local h2=0 d r
  ld_curl_h2 && h2=1
  info "常用目标网站实测（耗时越低越好）："
  for d in "${LD_SNI_CANDS[@]}"; do
    if r=$(ld_sni_probe "$d" "$h2") && { ((!h2)) || [[ ${r%% *} == 2 ]]; }; then
      echo "    $d  ${r#* }ms"
    else
      echo "    $d  不可用"
    fi
  done
}
# Reality 目标网站与密钥（VLESS 和 Reality 模式的 AnyTLS 共用）
ld_ask_reality() {
  local v d=${LD_VL_SNI:-$LD_SNI_DEFAULT}
  ld_sni_banned "$d" && { warn "当前目标 $d 是微软系域名，已不允许使用，请换一个"; d=$LD_SNI_DEFAULT; }
  echo "Reality 目标网站：需支持 TLS1.3 + H2；最好选本机附近、不走 Cloudflare 等 CDN 的网站（如当地大学官网）"
  while :; do
    read -rp "Reality 目标网站 [$d]: " v || return 1
    v=${v:-$d}
    valid_domain "$v" || { err "域名格式不对：$v"; continue; }
    ld_sni_banned "$v" && { err "不允许使用微软系域名（$v）：用的人太多，特征明显"; continue; }
    if ld_sni_check "$v"; then
      confirm "使用 $v？" Y && break
      continue
    fi
    ld_sni_suggest
    confirm "仍然使用 $v？" N && break
  done
  LD_VL_SNI=$v
  [[ -n $LD_VL_PRIV ]] || ld_gen_reality || { err "生成 Reality 密钥失败"; return 1; }
  [[ -n $LD_VL_SID ]] || LD_VL_SID=$(ld_rand 8)
}

# ld_deploy [keep_up]：keep_up 时沿用调用方刚设好的上游（本机作中转），否则沿用已保存的
ld_deploy() {
  title "部署 / 重新配置（落地 / 直连 / 中转节点）"
  local -A keep=()
  local k
  if [[ ${1:-} == keep_up ]]; then
    for k in LD_UP_ADDR LD_UP_PORT LD_UP_METHOD LD_UP_KEY LD_UP_NAME; do keep[$k]=${!k}; done
  fi
  has_init || { err "需要 systemd 或 OpenRC"; return 1; }
  if nn_detected && ! [[ -s $LD_CONF ]]; then
    warn "检测到旧 nat-node.sh 的节点（端口可能冲突）"
    confirm "直接迁移它（密钥不变）而不是新建？" Y && { ld_import_natnode; return; }
  fi
  if [[ -f $LD_UNIT_FILE ]] && ! grep -F 'server-harden' "$LD_UNIT_FILE" >/dev/null; then
    err "$LD_UNIT_FILE 不是本脚本创建的"; return 1
  fi
  ld_load
  for k in "${!keep[@]}"; do printf -v "$k" '%s' "${keep[$k]}"; done
  local old_conf v p sel allow=()
  old_conf=$(cat "$LD_CONF" 2>/dev/null)
  LD_OLD_PORTS=" $(ld_ports_list)"
  cat <<'EOF'
  一个 sing-box 进程，入站可任选：
    1) SS-2022（TCP + UDP）：落地出口给中转机 3x-ui 出站连接（可只放行中转机 IP），或不限来源直连
    2) VLESS-Reality（TCP） 3) AnyTLS（TCP，自签证书或 Reality） 4) Hysteria2（UDP，可开端口跳跃）：客户端直连
  NAT 机请先在商家面板确认端口转发（内网端口 → 公网端口）；Hysteria2 走 UDP，可与 VLESS 共用端口号。
  以下各项回车保留 [] 中的当前值。
EOF
  ld_upstream && info "本机作中转：客户端入站的流量经 SS-2022 转给上游 $LD_UP_ADDR:$LD_UP_PORT（一般只开 2 / 4）"
  sel="" p=1
  ld_upstream && p=2
  ((LD_SS)) && sel+=1; ((LD_VL)) && sel+=2; ((LD_AT)) && sel+=3; ((LD_HY)) && sel+=4
  read -rp "启用哪些（可多选，如 24）[${sel:-$p}]: " v
  v=${v:-${sel:-$p}}
  [[ $v =~ ^[1-4]+$ ]] || { err "只能填 1-4 的组合"; return 1; }
  LD_SS=0 LD_VL=0 LD_AT=0 LD_HY=0
  [[ $v == *1* ]] && LD_SS=1
  [[ $v == *2* ]] && LD_VL=1
  [[ $v == *3* ]] && LD_AT=1
  [[ $v == *4* ]] && LD_HY=1
  # 生成 UUID / Reality 密钥要用 sing-box，先装好
  ld_installed || ld_install_bin || return 1

  if ((LD_SS)); then
    echo; info "SS-2022（$LD_METHOD）"
    ld_ask_port "SS-2022（TCP + UDP）" tcp "${LD_PORT:-$(rand_free_port)}" "$LD_SS_PUB" || return 1
    ld_port_busy udp "$P_IN" && { err "udp 端口 $P_IN 已被占用"; return 1; }
    LD_PORT=$P_IN LD_SS_PUB=$P_PUB
    echo "中转机 IP：本机防火墙只对这些来源放行该端口（安全组之外再加一层，可写网段）"
    echo "         不限来源时 SS 也可给客户端直连（会输出 ss:// 链接）"
    read -rp "中转机 IP，空格分隔（- 清空=不限来源）[${LD_ALLOW:-不限}]: " v
    if [[ $v == - ]]; then LD_ALLOW=""
    elif [[ -n $v ]]; then
      for p in $v; do valid_ip "$p" && allow+=("$p") || err "IP 格式不对，忽略：$p"; done
      LD_ALLOW="${allow[*]}"
    fi
    [[ -n $LD_KEY ]] || LD_KEY=$(ld_gen_key)
  fi
  if ((LD_VL)); then
    echo; info "VLESS-Reality"
    ld_ask_port "VLESS（TCP）" tcp "${LD_VL_PORT:-$(rand_free_port)}" "$LD_VL_PUB" || return 1
    LD_VL_PORT=$P_IN LD_VL_PUB=$P_PUB
    [[ -n $LD_VL_UUID ]] || LD_VL_UUID=$("$LD_BIN" generate uuid)
  fi
  if ((LD_AT)); then
    echo; info "AnyTLS"
    ld_ask_port "AnyTLS（TCP）" tcp "${LD_AT_PORT:-$(rand_free_port)}" "$LD_AT_PUB" || return 1
    LD_AT_PORT=$P_IN LD_AT_PUB=$P_PUB
    echo
    ui_item 1 "自签证书：通用，mihomo / Clash 也能用，客户端需跳过验证或固定指纹"
    ui_item 2 "Reality：免证书、无需跳过验证，但 mihomo / Clash 不支持，只能用 sing-box 核心的客户端"
    echo "     （SFA / SFI / NekoBox / v2rayN 选 sing-box 核心），与 VLESS 共用 Reality 目标网站与密钥"
    read -rp "AnyTLS 用哪种 [$((LD_AT_REALITY + 1))]: " v
    case ${v:-$((LD_AT_REALITY + 1))} in
      1) LD_AT_REALITY=0 ;;
      2) LD_AT_REALITY=1 ;;
      *) err "只能填 1 或 2"; return 1 ;;
    esac
    [[ -n $LD_AT_PASS ]] || LD_AT_PASS=$(ld_rand 16)
  fi
  if ld_reality; then
    echo; info "Reality（$( ((LD_VL)) && echo VLESS)$( ((LD_VL && LD_AT && LD_AT_REALITY)) && echo " / ")$( ((LD_AT && LD_AT_REALITY)) && echo AnyTLS)）"
    ld_ask_reality || return 1
  fi
  if ((LD_HY)); then
    echo; info "Hysteria2"
    ld_ask_port "Hysteria2（UDP）" udp "${LD_HY_PORT:-${LD_VL_PORT:-${LD_AT_PORT:-$(rand_free_port)}}}" \
      "${LD_HY_PUB:-${LD_VL_PUB:-$LD_AT_PUB}}" || return 1
    LD_HY_PORT=$P_IN LD_HY_PUB=$P_PUB
    [[ -n $LD_HY_PASS ]] || LD_HY_PASS=$(ld_rand 16)
    echo "端口跳跃：客户端在一段 UDP 端口间轮换（每 30 秒），躲开运营商对单个 UDP 端口的限速 / 阻断"
    echo "         本机用 nftables 把这段端口转到 Hy2 端口；NAT 机需商家把同一段公网端口也映射过来"
    read -rp "跳跃端口范围（如 20000-30000，- 关闭）[${LD_HY_HOP:-不开}]: " v
    if [[ $v == - ]]; then LD_HY_HOP=""
    elif [[ -n $v ]]; then LD_HY_HOP=$v
    fi
  fi
  ld_port_conflict && return 1
  if ld_hop_on; then
    ld_valid_hop "$LD_HY_HOP" || return 1
    pkg_install nftables || return 1
    ld_hop_rules | nft -c -f - &>/dev/null ||
      { err "nftables 无法加载规则（容器虚拟化常见，没有权限），不能开端口跳跃"; return 1; }
    [[ -n $LD_HY_PUB && $LD_HY_PUB != "$LD_HY_PORT" ]] &&
      warn "Hy2 用了 NAT 端口映射：跳跃范围 $LD_HY_HOP 需商家原样映射（公网与内网同号），否则只有主端口能用"
  fi

  # 节点地址：直连客户端和中转机（SS 出站 / ss:// 链接）都用它，NAT 机常要换成商家给的域名
  if ((LD_SS)) || ld_direct; then
    echo
    [[ -n $LD_ADDR ]] || { info "探测公网地址 ..."; LD_ADDR=$(net_probe 4); LD_ADDR=${LD_ADDR:-$(local_ip4)}; }
    read -rp "节点地址（客户端 / 中转机连接用：公网 IP，NAT 机可填商家给的域名）[$LD_ADDR]: " v
    v=${v:-$LD_ADDR}
    valid_ip "$v" || valid_domain "$v" || { err "地址格式不对：$v"; return 1; }
    LD_ADDR=${v%/*}
  fi
  if ld_direct; then
    read -rp "节点名称前缀 [${LD_NAME:-$(hostname -s)}]: " v
    v=${v:-${LD_NAME:-$(hostname -s)}}
    LD_NAME=$(tr -d "'\"\\\\ #" <<<"$v")
    ld_tls && [[ -z $LD_CN ]] && LD_CN=www.bing.com
  fi

  local v6def=n
  [[ $LD_V6 == 1 ]] && v6def=y
  if [[ -z $(ip -4 route show default 2>/dev/null) ]] && ! ld_warp; then
    v6def=y; warn "本机没有 IPv4 出口：出站必须允许 IPv6（或开启 WARP），否则节点不通"
  fi
  read -rp "出站允许 IPv6（默认只走 IPv4，避免 IPv6 地区不一致影响纯净度）？[$v6def]: " v
  case ${v:-$v6def} in
    [Yy]*) LD_V6=1 ;; *) LD_V6=0 ;;
  esac

  echo
  info "入站：$(ld_summary)"
  ((LD_SS)) && info "SS-2022 来源：${LD_ALLOW:-不限}"
  ld_upstream && info "出站经上游落地机 $LD_UP_ADDR:$LD_UP_PORT（$LD_UP_METHOD）"
  ld_warp && info "出站经 Cloudflare WARP（菜单 11 管理）"
  { ((LD_SS)) || ld_direct; } && info "节点地址 $LD_ADDR"
  info "出站 $([[ $LD_V6 == 1 ]] && echo "IPv4 优先，允许 IPv6" || echo "仅 IPv4")$([[ -n $(ld_memlimit) ]] && echo "；$(ld_tune_desc)")"
  confirm "应用？" Y || return

  ld_save
  if ! ld_apply; then
    if [[ -n $old_conf ]]; then
      (umask 077; printf '%s\n' "$old_conf" >"$LD_CONF")
      ld_load; ld_apply &>/dev/null
      err "应用失败，已恢复原配置"
    fi
    return 1
  fi
  rm -f "$LD_LEGACY_XRAY"
  # 终端二维码用，装不上不影响
  ld_direct && ! command -v qrencode >/dev/null && { pkg_install qrencode &>/dev/null || true; }
  # 先删旧配置的防火墙规则，再按新配置放行
  [[ -n $old_conf ]] && ( ld_load <(printf '%s\n' "$old_conf"); ld_fw_all delete )
  if ld_fw_all allow; then
    ok "本机防火墙已放行：$(ld_ports_list)"
  elif command -v nft >/dev/null && nft list ruleset 2>/dev/null | grep 'hook input.*policy drop' >/dev/null; then
    warn "检测到自定义 nftables 默认丢弃策略，请自行放行：$(ld_ports_list)"
  elif ((LD_SS)) && [[ -n $LD_ALLOW ]]; then
    warn "未启用 UFW / firewalld，SS-2022 的来源限制只能依靠云厂商安全组"
  fi
  ((LD_SS)) && warn "云厂商安全组需放行 TCP + UDP $LD_PORT$([[ -n $LD_ALLOW ]] && echo "（只对中转机 IP）")"
  ld_direct && warn "NAT 机需在商家面板把公网端口转发到上面的内网端口；普通 VPS 在安全组放行：$(ld_ports_list)"
  ld_hop_on && warn "端口跳跃：云厂商安全组还需放行 UDP $LD_HY_HOP（本机防火墙不用，转发后按 Hy2 端口放行）"
  ((LD_SS)) && ld_ensure_ntp
  ld_show_info
  if v6_stack && ! v6_disabled && ! ld_direct; then
    info "本机 IPv6 仍开启，纯落地机可在菜单 17 禁用"
  fi
  [[ $(cc_now) == bbr ]] || info "建议在菜单 16 开启 BBR"
}

ld_show_info() {
  ld_load
  ((LD_SS)) && ld_relay_info
  ld_direct && ld_client_info
  return 0
}

ld_relay_info() {
  local ip name link port=${LD_SS_PUB:-$LD_PORT}
  ip=${LD_ADDR:-$(net_probe 4)}; ip=${ip:-$(local_ip4)}
  name="landing-$(hostname -s)"
  local h=$ip; [[ $h == *:* ]] && h="[$h]"
  link="ss://$(printf '%s' "$LD_METHOD:$LD_KEY" | base64 -w0 | tr '+/' '-_' | tr -d '=')@$h:$port#$name"
  title "中转机（3x-ui）配置"
  echo "  地址 $ip  端口 $port  加密 $LD_METHOD"
  echo "  密钥 $LD_KEY"
  echo
  echo "  ${C_W}1. 添加出站${C_0}：面板 → Xray 设置 → 出站 → 添加出站 → JSON，粘贴："
  jq -n --arg tag "$name" --arg ip "$ip" --argjson port "$port" --arg m "$LD_METHOD" --arg k "$LD_KEY" \
    '{tag: $tag, protocol: "shadowsocks", settings: {servers: [{address: $ip, port: $port, method: $m, password: $k}]}}' |
    sed 's/^/    /'
  echo "     （也可以在同一处用链接导入：$link）"
  echo "  ${C_W}2. 添加路由规则${C_0}：Xray 设置 → 路由规则 → 添加：入站标签选你的入站（如 inbound-443），"
  echo "     出站标签选 $name；保存后重启 Xray"
  echo "  中转机 Xray 不要把域名提前解析成 IP（路由 domainStrategy 保持 AsIs / IPIfNonMatch 即可），"
  echo "  让落地机自己解析，DNS 与出口地区才一致"
  echo "  中转机 3x-ui 依赖 Xray 的 Shadowsocks（新版已标记弃用）：升级前看更新说明，出问题可在面板首页切回旧版 Xray"
  echo
  echo "  ${C_W}不用 3x-ui 也行${C_0}：中转机直接运行下面这行，粘贴上面的 ss:// 链接，"
  echo "  自动部署 sing-box 中转（VLESS-Reality / Hy2 等入站 → 本落地机）："
  echo "    bash <(curl -fsSL https://sh.vauntlek.cc/v-core.sh) --relay"
  [[ -n $LD_ALLOW ]] && echo "  本机 SS 只放行 $LD_ALLOW，中转机 IP 不在其中时到菜单 1 里加上"
}

ld_urlenc() { printf '%s' "$1" | jq -sRr @uri; }
ld_urldec() { printf '%b' "${1//%/\\x}"; }
# 客户端直连：分享链接、mihomo 配置、sing-box 出站、base64 订阅，同时存到 $LD_LINKS；终端里可再看二维码
ld_client_info() {
  local h=$LD_ADDR fp="" cert="" rq links=()
  [[ $h == *:* ]] && h="[$h]"
  if ld_tls && [[ -s $LD_CERT ]]; then fp=$(ld_cert_sha256); cert=$(<"$LD_CERT"); fi
  rq="security=reality&sni=$LD_VL_SNI&fp=chrome&pbk=$LD_VL_PBK&sid=$LD_VL_SID&type=tcp"
  ((LD_VL)) && links+=("vless://$LD_VL_UUID@$h:${LD_VL_PUB:-$LD_VL_PORT}?encryption=none&flow=xtls-rprx-vision&$rq#$(ld_urlenc "$LD_NAME-vless")")
  if ((LD_AT && LD_AT_REALITY)); then
    links+=("anytls://$LD_AT_PASS@$h:${LD_AT_PUB:-$LD_AT_PORT}/?$rq#$(ld_urlenc "$LD_NAME-anytls")")
  elif ((LD_AT)); then
    links+=("anytls://$LD_AT_PASS@$h:${LD_AT_PUB:-$LD_AT_PORT}/?sni=$LD_CN&insecure=1#$(ld_urlenc "$LD_NAME-anytls")")
  fi
  ((LD_HY)) && links+=("hysteria2://$LD_HY_PASS@$h:${LD_HY_PUB:-$LD_HY_PORT}/?sni=$LD_CN&alpn=h3&insecure=1&pinSHA256=$fp${LD_HY_HOP:+&mport=$LD_HY_HOP}#$(ld_urlenc "$LD_NAME-hy2")")
  # SIP002：2022 系列的 userinfo 用 URL 编码明文（不用 base64）
  ld_ss_client && links+=("ss://$LD_METHOD:$(ld_urlenc "$LD_KEY")@$h:${LD_SS_PUB:-$LD_PORT}#$(ld_urlenc "$LD_NAME-ss")")
  {
    title "客户端节点链接（v2rayN / NekoBox / Shadowrocket / Karing 等可直接导入）"
    printf '%s\n\n' "${links[@]}"
    title "mihomo / Clash Meta（proxies 段）"
    ((LD_VL)) && cat <<EOF
  - name: $LD_NAME-vless
    type: vless
    server: $LD_ADDR
    port: ${LD_VL_PUB:-$LD_VL_PORT}
    uuid: $LD_VL_UUID
    network: tcp
    udp: true
    tls: true
    flow: xtls-rprx-vision
    servername: $LD_VL_SNI
    client-fingerprint: chrome
    reality-opts:
      public-key: $LD_VL_PBK
      short-id: $LD_VL_SID
EOF
    ((LD_AT && !LD_AT_REALITY)) && cat <<EOF
  - name: $LD_NAME-anytls
    type: anytls
    server: $LD_ADDR
    port: ${LD_AT_PUB:-$LD_AT_PORT}
    password: $LD_AT_PASS
    udp: true
    sni: $LD_CN
    skip-cert-verify: true
    fingerprint: $fp
EOF
    ((LD_AT && LD_AT_REALITY)) && echo "  # AnyTLS-Reality：mihomo 不支持，未列出（用下面的 sing-box 配置或分享链接）"
    ((LD_HY)) && cat <<EOF
  - name: $LD_NAME-hy2
    type: hysteria2
    server: $LD_ADDR
    port: ${LD_HY_PUB:-$LD_HY_PORT}
${LD_HY_HOP:+    ports: $LD_HY_HOP
    hop-interval: 30
}    password: $LD_HY_PASS
    sni: $LD_CN
    alpn: [h3]
    skip-cert-verify: true
    fingerprint: $fp
EOF
    ld_ss_client && cat <<EOF
  - name: $LD_NAME-ss
    type: ss
    server: $LD_ADDR
    port: ${LD_SS_PUB:-$LD_PORT}
    cipher: $LD_METHOD
    password: "$LD_KEY"
    udp: true
EOF
    title "sing-box 客户端（outbounds 段，SFA / SFI / SFM 等；自签证书已内嵌，无需跳过验证）"
    ld_singbox_out "$cert"
    title "订阅（base64：存成文件放到任意静态地址，即可当订阅链接导入 v2rayN / Shadowrocket 等）"
    printf '%s\n' "${links[@]}" | base64 -w0
    echo; echo
    [[ -n $fp ]] && echo "自签证书 SHA256：$fp（客户端支持固定证书时填上，比单纯跳过验证安全）"
  } | (umask 077; tee "$LD_LINKS")
  echo "以上内容已保存到 $LD_LINKS"
  ld_qr "${links[@]}"
}

# sing-box 客户端出站 JSON；自签证书直接内嵌（certificate），不用 insecure
ld_singbox_out() {
  jq -n --arg name "$LD_NAME" --arg addr "$LD_ADDR" --arg cert "$1" --arg cn "$LD_CN" \
    --argjson vl "$LD_VL" --arg vlp "${LD_VL_PUB:-$LD_VL_PORT}" --arg uuid "$LD_VL_UUID" \
    --arg sni "$LD_VL_SNI" --arg pbk "$LD_VL_PBK" --arg sid "$LD_VL_SID" \
    --argjson at "$LD_AT" --argjson atr "$LD_AT_REALITY" --arg atp "${LD_AT_PUB:-$LD_AT_PORT}" --arg atpass "$LD_AT_PASS" \
    --argjson hy "$LD_HY" --arg hyp "${LD_HY_PUB:-$LD_HY_PORT}" --arg hypass "$LD_HY_PASS" --arg hop "$LD_HY_HOP" \
    --argjson ss "$(ld_ss_client && echo 1 || echo 0)" --arg ssp "${LD_SS_PUB:-$LD_PORT}" \
    --arg method "$LD_METHOD" --arg key "$LD_KEY" '
    {enabled: true, server_name: $sni, utls: {enabled: true, fingerprint: "chrome"},
     reality: {enabled: true, public_key: $pbk, short_id: $sid}} as $reality |
    ({enabled: true, server_name: $cn} +
     (if $cert != "" then {certificate: $cert} else {insecure: true} end)) as $tls |
    {outbounds: (
      (if $vl == 1 then [{type: "vless", tag: ($name + "-vless"), server: $addr, server_port: ($vlp | tonumber),
                          uuid: $uuid, flow: "xtls-rprx-vision", tls: $reality}] else [] end) +
      (if $at == 1 then [{type: "anytls", tag: ($name + "-anytls"), server: $addr, server_port: ($atp | tonumber),
                          password: $atpass, tls: (if $atr == 1 then $reality else $tls end)}] else [] end) +
      (if $hy == 1 then [{type: "hysteria2", tag: ($name + "-hy2"), server: $addr, server_port: ($hyp | tonumber),
                          password: $hypass, tls: ($tls + {alpn: ["h3"]})} +
                         (if $hop != "" then {server_ports: [$hop | sub("-"; ":")], hop_interval: "30s"} else {} end)]
       else [] end) +
      (if $ss == 1 then [{type: "shadowsocks", tag: ($name + "-ss"), server: $addr, server_port: ($ssp | tonumber),
                          method: $method, password: $key}] else [] end))}'
}

# 终端二维码（手机扫码导入）：只在交互终端、装了 qrencode 时问
ld_qr() {
  [[ -t 0 && -t 1 ]] && command -v qrencode >/dev/null && (($#)) || return 0
  confirm "显示二维码（手机扫码导入）？" N || return 0
  local l
  for l; do
    echo; info "$(ld_urldec "${l##*#}")"
    qrencode -t ANSIUTF8 -m 1 "$l"
  done
}

# ---- 本机作中转：上游落地机的 ss:// 链接解析与部署 ----
# base64 / base64url，补齐 =
ld_b64d() {
  local s=${1//-/+}
  s=${s//_//}
  while ((${#s} % 4)); do s+="="; done
  base64 -d <<<"$s" 2>/dev/null
}

# ld_parse_ss 链接 → LD_UP_*：SIP002（userinfo 为 URL 编码明文或 base64url）与整段 base64 的旧格式都认
ld_parse_ss() {
  local s=${1#ss://} name="" ui hp
  [[ $1 == ss://* ]] || return 1
  if [[ $s == *'#'* ]]; then name=${s#*#}; s=${s%%#*}; fi
  s=${s%%\?*}; s=${s%/}
  [[ $s == *@* ]] || s=$(ld_b64d "$s") || return 1
  ui=${s%@*} hp=${s##*@}
  ui=$(ld_urldec "$ui")
  [[ $ui == *:* ]] || ui=$(ld_b64d "$ui") || return 1
  LD_UP_METHOD=${ui%%:*} LD_UP_KEY=${ui#*:}
  if [[ $hp == \[* ]]; then
    LD_UP_ADDR=${hp%%]*} LD_UP_PORT=${hp##*]:}; LD_UP_ADDR=${LD_UP_ADDR#[}
  else
    LD_UP_ADDR=${hp%:*} LD_UP_PORT=${hp##*:}
  fi
  LD_UP_NAME=$(ld_urldec "$name")
  [[ -n $LD_UP_METHOD && -n $LD_UP_KEY && $LD_UP_KEY != *[[:space:]]* ]] && ld_valid_port "$LD_UP_PORT" &&
    { valid_ip "$LD_UP_ADDR" || valid_domain "$LD_UP_ADDR"; }
}

# 本机作中转：客户端 → 本机（VLESS-Reality / Hy2 等）→ SS-2022 → 上游落地机
ld_relay_setup() {
  title "本机作中转（上游落地机）"
  local link=${1:-} c
  ld_load
  if ld_upstream && [[ -z $link ]]; then
    info "当前上游 $LD_UP_ADDR:$LD_UP_PORT（$LD_UP_METHOD）${LD_UP_NAME:+，$LD_UP_NAME}"
    echo
    ui_item 1 "更换上游"
    ui_item 2 "取消中转（恢复本机直连出站）"
    ui_prompt c
    case $c in
      1) ;;
      2) ld_relay_off; return ;;
      *) return 0 ;;
    esac
  fi
  if [[ -z $link ]]; then
    cat <<'EOF'
  客户端连本机，本机把流量经 SS-2022 转给上游落地机，出口 IP 是落地机的。
  在落地机上运行 v nat --info，复制「中转机配置」里的 ss:// 链接（落地机需先开 SS-2022）。
EOF
    read -rp "粘贴上游落地机的 ss:// 链接: " link || return 1
  fi
  ld_parse_ss "$link" || { err "链接无法识别（要 ss://...@地址:端口 格式，不支持插件）"; return 1; }
  info "上游 $LD_UP_ADDR:$LD_UP_PORT（$LD_UP_METHOD）${LD_UP_NAME:+，$LD_UP_NAME}"
  [[ $LD_UP_METHOD == 2022-* ]] || warn "上游不是 SS-2022 加密（$LD_UP_METHOD），能用但不推荐"
  if timeout 5 bash -c ">/dev/tcp/$LD_UP_ADDR/$LD_UP_PORT" 2>/dev/null; then
    ok "上游 TCP 端口可达"
  else
    warn "连不上上游 TCP $LD_UP_PORT：落地机若限制了 SS 来源，需在落地机 v nat → 1 里加入本机 IP（$(net_probe 4)）"
    confirm "仍然继续？" N || return 1
  fi
  ld_deploy keep_up
}

ld_relay_off() {
  ld_ready || return 1
  confirm "取消中转，客户端流量改从本机直接出去？" Y || return 0
  LD_UP_ADDR="" LD_UP_PORT="" LD_UP_METHOD="" LD_UP_KEY="" LD_UP_NAME=""
  ld_save
  ld_apply && ok "已恢复本机直连出站"
}

# ---- WARP 出站：sing-box 自带 WireGuard 端点连 Cloudflare WARP，节点流量从 WARP 出去 ----
# 不装 wgcf / wireproxy / warp-cli：本脚本直接向 Cloudflare 注册免费账号，密钥存在 $LD_CONF（root 600）。
# 只影响节点流量（route.final = warp），SSH 等本机流量仍走原网卡；关闭时保留账号，再开出口不变。
# 本机作中转时出口是上游落地机，WARP 不生效。
readonly LD_WARP_API=https://api.cloudflareclient.com/v0a2158
readonly LD_WARP_TRACE=https://www.cloudflare.com/cdn-cgi/trace

ld_warp() { ((LD_WARP)) && [[ -n $LD_WARP_PRIV ]] && ! ld_upstream; }

# ld_warp_api 方法 路径 [JSON]：Authorization 头经 stdin 传给 curl，不出现在进程列表里
ld_warp_api() {
  local data=()
  [[ -n ${3:-} ]] && data=(--data "$3")
  # 用 if 而不是 &&：脚本开了 pipefail，没 token 时左侧返回 1 会让整条管道算失败
  { if [[ -n $LD_WARP_TOKEN ]]; then printf 'header = "Authorization: Bearer %s"\n' "$LD_WARP_TOKEN"; fi; } |
    curl -fsS --tlsv1.3 --max-time 15 -K - -X "$1" -H 'User-Agent: okhttp/3.12.1' -H 'CF-Client-Version: a-6.10-2158' \
      -H 'Content-Type: application/json' "${data[@]}" "$LD_WARP_API$2"
}

# curl 报错 → 原因
ld_warp_why() {
  case $(cat "$1" 2>/dev/null) in
    *" 429"*) echo "Cloudflare 限流（本机 IP 注册太频繁）" ;;
    *" 4"[0-9][0-9]*) echo "接口拒绝（$(grep -o 'error: [0-9]*' "$1" | head -1)）" ;;
    "") echo "返回内容无法识别" ;;
    *) echo "连不上 api.cloudflareclient.com" ;;
  esac
}

# 注册新账号 → LD_WARP_*（不改 LD_WARP 开关）
ld_warp_register() {
  local kp pub r v4 v6 ep res body i errf iid
  info "注册 Cloudflare WARP 账号 ..."
  errf=$(mktemp) || return 1
  # 注册接口按来源 IP 限流（429 / error 1015），隔一会儿就能恢复：最多试 8 次，每次间隔 15 秒；
  # 每次都换新密钥（同一公钥重复注册会 401）
  for i in 1 2 3 4 5 6 7 8; do
    kp=$("$LD_BIN" generate wg-keypair) || { err "生成 WireGuard 密钥失败"; rm -f "$errf"; return 1; }
    pub=$(awk '/PublicKey/{print $2}' <<<"$kp")
    # 与官方客户端一样带随机 install_id / fcm_token
    iid=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 22)
    body=$(jq -nc --arg k "$pub" --arg t "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" --arg iid "$iid" \
      --arg fcm "$iid:APA91b$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 134)" \
      '{key: $k, install_id: $iid, fcm_token: $fcm, tos: $t, model: "PC", serial_number: $iid, locale: "en-US"}')
    r=$(ld_warp_api POST /reg "$body" 2>"$errf") && jq -e '.config.peers[0]' <<<"$r" &>/dev/null && break
    r=""
    ((i < 8)) || break
    warn "注册未成功（$(ld_warp_why "$errf")），15 秒后重试（$i/7）..."
    sleep 15
  done
  if [[ -z $r ]]; then
    err "WARP 注册失败：$(ld_warp_why "$errf")"; rm -f "$errf"; return 1
  fi
  rm -f "$errf"
  v4=$(jq -r '.config.interface.addresses.v4 // empty' <<<"$r")
  v6=$(jq -r '.config.interface.addresses.v6 // empty' <<<"$r")
  res=$(jq -r '.config.client_id // empty' <<<"$r" | base64 -d 2>/dev/null | od -An -tu1 | xargs | tr ' ' ',')
  # 本机有 IPv4 出口就用 v4 端点，纯 IPv6 机器用 v6 端点
  if [[ -n $(ip -4 route show default 2>/dev/null) ]]; then
    ep=$(jq -r '.config.peers[0].endpoint.v4 // empty' <<<"$r"); ep=${ep%:*}
  else
    ep=$(jq -r '.config.peers[0].endpoint.v6 // empty' <<<"$r"); ep=${ep%:*}; ep=${ep#[}; ep=${ep%]}
  fi
  LD_WARP_PRIV=$(awk '/PrivateKey/{print $2}' <<<"$kp")
  LD_WARP_PEER=$(jq -r '.config.peers[0].public_key // empty' <<<"$r")
  LD_WARP_PORT=$(jq -r '.config.peers[0].endpoint.host // empty' <<<"$r"); LD_WARP_PORT=${LD_WARP_PORT##*:}
  LD_WARP_EP=$ep LD_WARP_V4=$v4 LD_WARP_V6=$v6 LD_WARP_RES=$res
  LD_WARP_ID=$(jq -r '.id // empty' <<<"$r") LD_WARP_TOKEN=$(jq -r '.token // empty' <<<"$r")
  ld_valid_port "$LD_WARP_PORT" || LD_WARP_PORT=2408
  if [[ -z $LD_WARP_PRIV || -z $LD_WARP_PEER || -z $LD_WARP_EP || -z $LD_WARP_V4 || ! $LD_WARP_RES =~ ^[0-9]+,[0-9]+,[0-9]+$ ]]; then
    err "WARP 注册返回的格式无法识别"; ld_warp_clear; return 1
  fi
  ok "WARP 账号已注册"
}

ld_warp_clear() {
  LD_WARP=0 LD_WARP_PRIV="" LD_WARP_PEER="" LD_WARP_EP="" LD_WARP_PORT="" LD_WARP_V4="" LD_WARP_V6=""
  LD_WARP_RES="" LD_WARP_ID="" LD_WARP_TOKEN=""
}

# 注销账号（尽力而为，失败不影响本地清理）
ld_warp_unregister() {
  [[ -n $LD_WARP_ID && -n $LD_WARP_TOKEN ]] && ld_warp_api DELETE "/reg/$LD_WARP_ID" &>/dev/null
  ld_warp_clear
}

# sing-box WireGuard 端点（1.12+ endpoints 格式）
ld_warp_json() {
  jq -n --arg priv "$LD_WARP_PRIV" --arg peer "$LD_WARP_PEER" --arg ep "$LD_WARP_EP" --arg port "$LD_WARP_PORT" \
    --arg v4 "$LD_WARP_V4" --arg v6 "$LD_WARP_V6" --arg res "$LD_WARP_RES" '{
    type: "wireguard", tag: "warp", mtu: 1280,
    address: ([$v4 + "/32"] + (if $v6 != "" then [$v6 + "/128"] else [] end)),
    private_key: $priv,
    peers: [{address: $ep, port: ($port | tonumber), public_key: $peer,
             allowed_ips: ["0.0.0.0/0", "::/0"], reserved: ($res | split(",") | map(tonumber)),
             persistent_keepalive_interval: 25}]
  }'
}

# 经 WARP 访问 Cloudflare trace（临时 sing-box，见 ld_sb_probe）
ld_warp_test() {
  local out
  if out=$(ld_sb_probe "$(ld_warp_json)" endpoint) && grep -qx 'warp=on' <<<"$out"; then
    ok "WARP 出口正常：$(awk -F= '$1=="loc"{l=$2} $1=="colo"{c=$2} END{print "地区 " l "，Cloudflare 节点 " c}' <<<"$out")"
  else
    err "经 WARP 访问失败（UDP $LD_WARP_PORT 可能被云厂商或运营商拦截，可在本菜单重新注册再试）"
    return 1
  fi
}

ld_warp_menu() {
  title "WARP 出站（Cloudflare WARP 作节点出口）"
  ld_ready || return 1
  if ld_upstream; then
    warn "本机作中转时出口是上游落地机，WARP 不生效；先在 4) 取消中转"
    return 0
  fi
  local c
  if ((LD_WARP)); then
    info "WARP 出站已开启：节点流量从 Cloudflare WARP 出去"
    echo
    ui_item 1 "检测出口"
    ui_item 2 "重新注册（换 WARP 账号与出口 IP）"
    ui_item 3 "关闭（恢复本机直连出站，保留账号）"
    ui_prompt c
    case $c in
      1) ld_warp_test ;;
      2) ld_warp_reregister ;;
      3) LD_WARP=0; ld_save; ld_apply && ok "已关闭 WARP 出站" ;;
    esac
    return
  fi
  cat <<'EOF'
  本机 IP 被风控（验证码、AI / 流媒体拒绝访问）时，让节点流量改从 Cloudflare WARP 出去。
  只影响节点流量，SSH 等本机流量不变；WARP 走 UDP（默认 2408），云厂商需允许出站 UDP。
  WARP 出口是共享 IP，速度与稳定性不如直连，部分网站也会识别 WARP。
EOF
  confirm "开启 WARP 出站？" Y || return 0
  if [[ -z $LD_WARP_PRIV ]]; then ld_warp_register || return 1; fi
  # 先单独测通再切换，测不通不动正在运行的节点
  ld_warp_test || { ld_save; warn "未开启 WARP 出站（账号已保存，可稍后重试）"; return 1; }
  LD_WARP=1
  ld_save
  ld_apply || { LD_WARP=0; ld_save; ld_apply; return 1; }
  ok "已开启 WARP 出站"
}

# 换账号：新账号测通后才切换并注销旧账号；失败则保持原样
ld_warp_reregister() {
  local old_id=$LD_WARP_ID old_token=$LD_WARP_TOKEN v saved=()
  for v in LD_WARP_PRIV LD_WARP_PEER LD_WARP_EP LD_WARP_PORT LD_WARP_V4 LD_WARP_V6 LD_WARP_RES LD_WARP_ID LD_WARP_TOKEN; do
    saved+=("$v=${!v}")
  done
  LD_WARP_TOKEN=""
  if ! ld_warp_register || ! ld_warp_test; then
    # 新账号已注册但测不通：注销它，别留下孤儿账号
    [[ -n $LD_WARP_ID && $LD_WARP_ID != "$old_id" && -n $LD_WARP_TOKEN ]] && ld_warp_api DELETE "/reg/$LD_WARP_ID" &>/dev/null
    for v in "${saved[@]}"; do printf -v "${v%%=*}" '%s' "${v#*=}"; done
    LD_WARP=1; warn "已保留原 WARP 账号"; return 1
  fi
  LD_WARP=1
  ld_save
  ld_apply || return 1
  # 注销旧账号
  [[ -n $old_id && -n $old_token ]] && ( LD_WARP_TOKEN=$old_token; ld_warp_api DELETE "/reg/$old_id" &>/dev/null )
  ok "已换用新的 WARP 账号"
}
# ---- 分流规则：按域名 / 关键词 / geosite / geoip / IP 段，把部分流量分到指定出口 ----
# 没命中的流量仍走默认出站（直连 / WARP / 上游落地机）。规则组可有多组：域名类规则先于 IP 类规则匹配（避免每个连接都解析 DNS），同类规则按添加顺序。
# 规则组存 $LD_ROUTES（JSON 数组，root 600）：[{name, match: {domain, domain_suffix, domain_keyword,
#   geosite, geoip, ip_cidr}, exit}]，exit 是 sing-box 出站对象（不含 tag），或 "direct" / "warp" / "block"。
# geosite / geoip 规则集（.srs）由本脚本下载到 $LD_RULES，配置里作本地 rule_set，sing-box 运行时不联网拉规则。
# template:名称 引用站点上的域名模板（$LD_TPL_URL/名称.txt，每行一个域名后缀），下载后转成本地 source 规则集；
#   「更新规则集」时重新下载，模板改了不用重新添加。
# 命令：v --route '<规则>'，规则可在 $LD_ROUTE_WEB 勾选生成；v --route 不带规则打开管理菜单。
readonly LD_ROUTES=$STATE_DIR/landing-routes.json
readonly LD_RULES=$LD_DIR/rules
readonly LD_GEOSITE_URL=https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set
readonly LD_GEOIP_URL=https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set
readonly LD_ROUTE_WEB=https://sh.vauntlek.cc/route
readonly LD_TPL_URL=https://sh.vauntlek.cc/rules
# 每天日本时间 05:00 自动更新规则集（有分流规则组时才装定时任务）；systemd 定时器错过时开机补跑
readonly LD_RULES_AT=05:00 LD_RULES_TZ=Asia/Tokyo
readonly LD_RULES_UNIT=landing-rules-update
readonly LD_RULES_UPDATER=/usr/local/sbin/$LD_RULES_UNIT

ld_routes() { if [[ -s $LD_ROUTES ]]; then cat "$LD_ROUTES"; else echo '[]'; fi; }
ld_routes_use_warp() { ld_routes | jq -e 'any(.[]; .exit == "warp")' >/dev/null; }

# ld_route_parse '规则'：类型:值1,值2 …，空格分隔 → R_MATCH（JSON）、R_NAME、R_EXIT
#   domain 完整域名 / suffix 域名后缀 / keyword 关键词 / geosite / geoip 国家代码 / ip 网段 / template 站点模板，
#   另有 name:组名、exit:direct|warp|block（不写则运行时询问出口）
ld_route_parse() {
  local tok key k re v toks=() vs=()
  local -A m=()
  R_MATCH="" R_NAME="" R_EXIT=""
  read -ra toks <<<"$1"
  for tok in "${toks[@]}"; do
    [[ $tok == *:* ]] || { err "无法识别：$tok（格式 类型:值，如 geosite:netflix）"; return 1; }
    key=${tok%%:*} key=${key,,}
    case $key in
      name) R_NAME=$(tr -d "'\"\\\\" <<<"${tok#*:}"); continue ;;
      exit) R_EXIT=${tok#*:} R_EXIT=${R_EXIT,,}
            [[ $R_EXIT =~ ^(direct|warp|block)$ ]] || { err "exit 只能是 direct / warp / block（节点链接在运行时粘贴）"; return 1; }
            continue ;;
      domain|full) k=domain re='^[A-Za-z0-9.-]+$' ;;
      suffix|domain_suffix|domain-suffix) k=domain_suffix re='^\.?[A-Za-z0-9.-]+$' ;;
      keyword|domain_keyword|domain-keyword) k=domain_keyword re='^[A-Za-z0-9.-]+$' ;;
      geosite) k=geosite re='^[a-z0-9@!._-]+$' ;;
      geoip) k=geoip re='^[a-z]{2}$' ;;
      template|tpl) k=template re='^[a-z0-9-]+$' ;;
      ip|cidr|ip_cidr|ip-cidr) k=ip_cidr re='^[0-9A-Fa-f:.]+(/[0-9]{1,3})?$' ;;
      *) err "未知类型：$key（可用 domain / suffix / keyword / geosite / geoip / ip / template）"; return 1 ;;
    esac
    IFS=, read -ra vs <<<"${tok#*:}"
    for v in "${vs[@]}"; do
      [[ -n $v ]] || continue
      [[ $k == geosite || $k == geoip || $k == template ]] && v=${v,,}
      [[ $v =~ $re ]] || { err "$key 的值格式不对：$v"; return 1; }
      m[$k]+="$v"$'\n'
    done
  done
  R_MATCH=$(jq -n --arg d "${m[domain]:-}" --arg s "${m[domain_suffix]:-}" --arg k "${m[domain_keyword]:-}" \
    --arg g "${m[geosite]:-}" --arg i "${m[geoip]:-}" --arg c "${m[ip_cidr]:-}" --arg t "${m[template]:-}" '
    def l: split("\n") | map(select(. != "")) | unique;
    {template: ($t | l), domain: ($d | l), domain_suffix: ($s | l), domain_keyword: ($k | l), geosite: ($g | l), geoip: ($i | l), ip_cidr: ($c | l)}
    | with_entries(select(.value | length > 0))')
  [[ $R_MATCH != "{}" ]] || { err "没有任何规则"; return 1; }
}

# 规则 / 出口的一行说明
ld_route_desc() {
  jq -r '[(.template // [] | if length > 0 then "模板 " + join(",") else empty end),
          (.domain // [] | if length > 0 then "域名 " + join(",") else empty end),
          (.domain_suffix // [] | if length > 0 then "后缀 " + join(",") else empty end),
          (.domain_keyword // [] | if length > 0 then "关键词 " + join(",") else empty end),
          (.geosite // [] | if length > 0 then "geosite " + join(",") else empty end),
          (.geoip // [] | if length > 0 then "geoip " + join(",") else empty end),
          (.ip_cidr // [] | if length > 0 then "IP " + join(",") else empty end)] | join("；")' <<<"$1"
}
ld_exit_desc() {
  jq -r 'if . == "direct" then "本机直连" elif . == "warp" then "Cloudflare WARP" elif . == "block" then "拦截"
         else "\(.type) \(.server):\(.server_port)" end' <<<"$1"
}

# 查询串取参数：ld_qp 查询串 键
ld_qp() {
  local kv x
  IFS='&' read -ra kv <<<"$1"
  for x in "${kv[@]}"; do [[ ${x%%=*} == "$2" ]] && { ld_urldec "${x#*=}"; return 0; }; done
  return 1
}

# ld_parse_exit 链接 → sing-box 出站 JSON（不含 tag）
#   ss:// socks5:// http(s):// vless://（TCP，none / tls / reality） trojan:// hysteria2:// hy2:// anytls://
ld_parse_exit() {
  local l=$1 scheme rest q="" ui="" hp host port user="" pass="" sec sni fp ins
  [[ $l == *://* ]] || return 1
  scheme=${l%%://*} scheme=${scheme,,}
  if [[ $scheme == ss ]]; then
    # 子 shell：ld_parse_ss 会改 LD_UP_*（中转配置），这里只借用解析
    ( ld_parse_ss "$l" || exit 1
      jq -n --arg s "$LD_UP_ADDR" --arg p "$LD_UP_PORT" --arg m "$LD_UP_METHOD" --arg k "$LD_UP_KEY" \
        '{type: "shadowsocks", server: $s, server_port: ($p | tonumber), method: $m, password: $k}' )
    return
  fi
  rest=${l#*://} rest=${rest%%#*}
  [[ $rest == *'?'* ]] && q=${rest#*\?}
  rest=${rest%%\?*} rest=${rest%/}
  if [[ $rest == *@* ]]; then ui=${rest%@*} hp=${rest##*@}; else hp=$rest; fi
  if [[ $hp == \[* ]]; then host=${hp%%]*} host=${host#[} port=${hp##*]:}
  else host=${hp%:*} port=${hp##*:}; fi
  ld_valid_port "$port" && { valid_ip "$host" || valid_domain "$host"; } || return 1
  sni=$(ld_qp "$q" sni || ld_qp "$q" peer || echo "$host")
  fp=$(ld_qp "$q" fp || echo chrome)
  ins=false
  [[ $(ld_qp "$q" insecure || ld_qp "$q" allowInsecure) =~ ^(1|true)$ ]] && ins=true
  local base
  base=$(jq -n --arg s "$host" --argjson p "$port" '{server: $s, server_port: $p}')
  case $scheme in
    socks|socks5|socks5h|http|https)
      if [[ -n $ui ]]; then
        [[ $ui == *:* ]] || ui=$(ld_b64d "$ui")
        user=$(ld_urldec "${ui%%:*}") pass=$(ld_urldec "${ui#*:}")
      fi
      jq -n --argjson b "$base" --arg t "$scheme" --arg u "$user" --arg pw "$pass" --arg sni "$sni" '
        $b + (if ($t | startswith("socks")) then {type: "socks", version: "5"} else {type: "http"} end)
        + (if $u != "" then {username: $u, password: $pw} else {} end)
        + (if $t == "https" then {tls: {enabled: true, server_name: $sni}} else {} end)' ;;
    vless)
      [[ $(ld_qp "$q" type || echo tcp) =~ ^(tcp|raw)$ ]] || { err "VLESS 出口暂只支持 TCP 传输"; return 1; }
      sec=$(ld_qp "$q" security || echo none)
      jq -n --argjson b "$base" --arg uuid "$ui" --arg flow "$(ld_qp "$q" flow)" --arg sec "$sec" --arg sni "$sni" \
        --arg fp "$fp" --argjson ins "$ins" --arg pbk "$(ld_qp "$q" pbk)" --arg sid "$(ld_qp "$q" sid)" '
        $b + {type: "vless", uuid: $uuid} + (if $flow != "" then {flow: $flow} else {} end)
        + (if $sec == "reality" then {tls: {enabled: true, server_name: $sni, utls: {enabled: true, fingerprint: $fp},
                                             reality: {enabled: true, public_key: $pbk, short_id: $sid}}}
           elif $sec == "tls" then {tls: {enabled: true, server_name: $sni, insecure: $ins, utls: {enabled: true, fingerprint: $fp}}}
           else {} end)' ;;
    trojan)
      [[ $(ld_qp "$q" type || echo tcp) =~ ^(tcp|raw)$ ]] || { err "Trojan 出口暂只支持 TCP 传输"; return 1; }
      jq -n --argjson b "$base" --arg pw "$(ld_urldec "$ui")" --arg sni "$sni" --argjson ins "$ins" \
        '$b + {type: "trojan", password: $pw, tls: {enabled: true, server_name: $sni, insecure: $ins}}' ;;
    hysteria2|hy2)
      jq -n --argjson b "$base" --arg pw "$(ld_urldec "$ui")" --arg sni "$sni" --argjson ins "$ins" \
        --arg obfs "$(ld_qp "$q" obfs)" --arg op "$(ld_qp "$q" obfs-password)" --arg mport "$(ld_qp "$q" mport)" '
        $b + {type: "hysteria2", password: $pw, tls: {enabled: true, server_name: $sni, insecure: $ins, alpn: ["h3"]}}
        + (if $obfs == "salamander" then {obfs: {type: "salamander", password: $op}} else {} end)
        + (if $mport != "" then {server_ports: ($mport | split(",") | map(gsub("-"; ":")))} else {} end)' ;;
    anytls)
      sec=$(ld_qp "$q" security || echo tls)
      jq -n --argjson b "$base" --arg pw "$(ld_urldec "$ui")" --arg sec "$sec" --arg sni "$sni" --arg fp "$fp" \
        --argjson ins "$ins" --arg pbk "$(ld_qp "$q" pbk)" --arg sid "$(ld_qp "$q" sid)" '
        $b + {type: "anytls", password: $pw}
        + (if $sec == "reality" then {tls: {enabled: true, server_name: $sni, utls: {enabled: true, fingerprint: $fp},
                                             reality: {enabled: true, public_key: $pbk, short_id: $sid}}}
           else {tls: {enabled: true, server_name: $sni, insecure: $ins}} end)' ;;
    *) return 1 ;;
  esac
}

# ld_sb_probe 出站JSON（带 tag） outbound|endpoint：临时 sing-box（本机回环 SOCKS 入站 → 该出站）访问
# Cloudflare trace，输出 trace 内容；不碰正在运行的服务。握手需要一两秒，最多等 15 秒
ld_sb_probe() {
  local tmp log port pid out="" i
  tmp=$(mktemp) && log=$(mktemp) || return 1
  port=$(rand_free_port)
  (umask 077; jq -n --argjson o "$1" --arg kind "$2" --argjson p "$port" '{
    log: {level: "error"},
    dns: {servers: [{type: "local", tag: "local"}]},
    inbounds: [{type: "socks", tag: "probe-in", listen: "127.0.0.1", listen_port: $p}],
    outbounds: ([{type: "direct", tag: "direct"}] + (if $kind == "outbound" then [$o] else [] end)),
    route: {final: $o.tag, default_domain_resolver: "local"}}
    + (if $kind == "endpoint" then {endpoints: [$o]} else {} end)' >"$tmp")
  "$LD_BIN" run -c "$tmp" >"$log" 2>&1 &
  pid=$!
  for i in {1..15}; do
    sleep 1
    kill -0 "$pid" 2>/dev/null || break
    out=$(curl -s --max-time 5 --socks5-hostname "127.0.0.1:$port" "$LD_WARP_TRACE" 2>/dev/null)
    grep -q '^ip=' <<<"$out" && break
  done
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  rm -f "$tmp"
  if grep -q '^ip=' <<<"$out"; then
    rm -f "$log"; echo "$out"
  else
    head -n 3 "$log" | sed 's/^/    /' >&2
    rm -f "$log"; return 1
  fi
}

# 规则集：ld_rules_fetch geosite|geoip|template 名称 [force]
ld_rules_fetch() {
  local f url tmp
  case $1 in
    geosite) f=$LD_RULES/geosite-$2.srs url=$LD_GEOSITE_URL/geosite-$2.srs ;;
    geoip) f=$LD_RULES/geoip-$2.srs url=$LD_GEOIP_URL/geoip-$2.srs ;;
    template) f=$LD_RULES/template-$2.json url=$LD_TPL_URL/$2.txt ;;
  esac
  [[ -s $f && ${3:-} != force ]] && return 0
  mkdir -p "$LD_RULES"
  tmp=$(mktemp) || return 1
  if ! curl -fsSL --retry 2 --max-time 60 -o "$tmp" "$url" || ! [[ -s $tmp ]]; then
    rm -f "$tmp"; err "下载 $1:$2 失败（名称不存在，或网络不通）"; return 1
  fi
  if [[ $1 == template ]]; then
    # 每行一个域名后缀 → sing-box source 规则集；格式不对的行跳过
    if ! tr -d '\r' <"$tmp" | grep -E '^\.?[A-Za-z0-9.-]+$' |
        jq -Rn '{version: 2, rules: [{domain_suffix: [inputs | ltrimstr(".")] | unique}]}' >"$tmp.json" ||
        [[ $(jq '.rules[0].domain_suffix | length' "$tmp.json") == 0 ]]; then
      rm -f "$tmp" "$tmp.json"; err "模板 $2 内容无法识别"; return 1
    fi
    mv -f "$tmp.json" "$tmp"
  fi
  mv -f "$tmp" "$f"
  # 服务以 $LD_USER 运行，需要能读
  chown "root:$LD_USER" "$LD_RULES" "$f" 2>/dev/null
  chmod 750 "$LD_RULES"; chmod 640 "$f"
}
# 规则组用到的规则集：缺的下载（force 时全部重下），不再用到的删除
ld_rules_sync() {
  local kind name want=" " f
  while read -r kind name; do
    [[ -n $name ]] || continue
    ld_rules_fetch "$kind" "$name" "${1:-}" || return 1
    if [[ $kind == template ]]; then want+="$kind-$name.json "; else want+="$kind-$name.srs "; fi
  done < <(ld_routes | jq -r '.[].match | ((.geosite // [])[] | "geosite " + .), ((.geoip // [])[] | "geoip " + .),
                                         ((.template // [])[] | "template " + .)')
  for f in "$LD_RULES"/*; do
    [[ -e $f && $want != *" ${f##*/} "* ]] && rm -f "$f"
  done
  return 0
}

# sing-box 配置片段：分流用到的出站、规则、规则集（ld_config 调用）
ld_route_json() {
  ld_routes | jq --arg dir "$LD_RULES" --arg strategy "$1" '
    to_entries as $g |
    def act($i; $e): if ($e | type) == "object" then {outbound: ("route-" + ($i | tostring))}
                     elif $e == "block" then {action: "reject"}
                     elif $e == "warp" then {outbound: "warp"} else {outbound: "direct"} end;
    def nonempty: with_entries(select(.value != null and (.value | length) > 0));
    ([$g[] | .value.match.geosite // [] | .[]] | unique) as $gs |
    ([$g[] | .value.match.geoip // [] | .[]] | unique) as $gi |
    ([$g[] | .value.match.template // [] | .[]] | unique) as $tp |
    ([$g[] | act(.key; .value.exit) as $a | .value.match |
      ({domain, domain_suffix, domain_keyword} | nonempty | if length > 0 then . + $a else empty end),
      (((.template // []) | map("template-" + .)) + ((.geosite // []) | map("geosite-" + .))
        | if length > 0 then {rule_set: .} + $a else empty end)]) as $dom |
    ([$g[] | act(.key; .value.exit) as $a | .value.match |
      ((.ip_cidr // []) | if length > 0 then {ip_cidr: .} + $a else empty end),
      ((.geoip // []) | map("geoip-" + .) | if length > 0 then {rule_set: .} + $a else empty end)]) as $ip |
    {
      outbounds: [$g[] | select(.value.exit | type == "object") | .value.exit + {tag: ("route-" + (.key | tostring))}],
      # IP 规则要先把域名解析成 IP 才能匹配；只在有 IP 规则时解析
      rules: ($dom + (if ($ip | length) > 0 then [{action: "resolve", strategy: $strategy}] + $ip else [] end)),
      rule_set: ([$tp[] | {type: "local", tag: ("template-" + .), format: "source", path: ($dir + "/template-" + . + ".json")}] +
                 [$gs[] | {type: "local", tag: ("geosite-" + .), format: "binary", path: ($dir + "/geosite-" + . + ".srs")}] +
                 [$gi[] | {type: "local", tag: ("geoip-" + .), format: "binary", path: ($dir + "/geoip-" + . + ".srs")}])
    }'
}

ld_route_list() {
  local n
  n=$(ld_routes | jq length)
  if ((n == 0)); then info "还没有分流规则：全部流量走默认出站"; return; fi
  info "分流规则（域名规则优先于 IP 规则，同类按顺序；没命中的走默认出站；规则集每天 $LD_RULES_AT（$LD_RULES_TZ）自动更新）："
  ld_routes | jq -c '.[]' | {
    local i=0 g
    while IFS= read -r g; do
      i=$((i + 1))
      printf '  %s) %s → %s\n     %s\n' "$i" "$(jq -r .name <<<"$g")" "$(ld_exit_desc "$(jq -c .exit <<<"$g")")" \
        "$(ld_route_desc "$(jq -c .match <<<"$g")")"
    done
  }
}

tpl_landing_rules_update() {
  cat <<'__TPL__'
#!/bin/sh
# 由 v（server-harden） 生成：每天更新分流规则集（geosite / geoip / 站点模板），有变化才校验并重启 sing-box
# 只更新 @@RULES@@ 里已有的文件；下载失败的保留旧文件；新配置校验不过则全部恢复
set -u
rules=@@RULES@@
json=@@JSON@@
bin=@@BIN@@
tmp=$(mktemp -d) || exit 1
trap 'rm -r -f "$tmp"' EXIT
changed=""
for f in "$rules"/*; do
  [ -e "$f" ] || continue
  name=${f##*/}
  case $name in
    geosite-*.srs) url=@@GEOSITE_URL@@/$name ;;
    geoip-*.srs) url=@@GEOIP_URL@@/$name ;;
    template-*.json) url=@@TPL_URL@@/${name#template-}; url=${url%.json}.txt ;;
    *) continue ;;
  esac
  curl -fsSL --retry 2 --max-time 60 -o "$tmp/dl" "$url" && [ -s "$tmp/dl" ] || { echo "下载失败：$url" >&2; continue; }
  case $name in
    template-*.json)
      tr -d '\r' <"$tmp/dl" | grep -E '^\.?[A-Za-z0-9.-]+$' |
        jq -Rn '{version: 2, rules: [{domain_suffix: [inputs | ltrimstr(".")] | unique}]}' >"$tmp/new" || continue
      [ "$(jq '.rules[0].domain_suffix | length' "$tmp/new")" -gt 0 ] || continue ;;
    *) mv -f "$tmp/dl" "$tmp/new" ;;
  esac
  cmp -s "$tmp/new" "$f" && continue
  cp -p "$f" "$tmp/$name.bak"
  mv -f "$tmp/new" "$f"
  chown root:@@USER@@ "$f"; chmod 640 "$f"
  changed="$changed $name"
done
[ -n "$changed" ] || exit 0
if "$bin" check -c "$json" >/dev/null 2>&1; then
  @@RESTART@@
  echo "已更新：$changed"
else
  for name in $changed; do cp -p "$tmp/$name.bak" "$rules/$name"; done
  echo "新规则集校验失败，已恢复：$changed" >&2
  exit 1
fi
__TPL__
}

# 有规则组就装每日更新任务，没有就删
ld_rules_timer() {
  local sd=/etc/systemd/system/$LD_RULES_UNIT
  if [[ $(ld_routes | jq length) == 0 ]]; then
    if ((IS_ALPINE)); then cron_set "$LD_RULES_UNIT" ""
    elif [[ -f $sd.timer ]]; then systemctl disable --now "$LD_RULES_UNIT.timer" &>/dev/null; rm -f "$sd.timer" "$sd.service"; svc_daemon_reload
    fi
    rm -f "$LD_RULES_UPDATER"
    return 0
  fi
  tpl_write "$LD_RULES_UPDATER" tpl_render landing_rules_update RULES="$LD_RULES" JSON="$LD_JSON" BIN="$LD_BIN" \
    USER="$LD_USER" GEOSITE_URL="$LD_GEOSITE_URL" GEOIP_URL="$LD_GEOIP_URL" TPL_URL="$LD_TPL_URL" \
    RESTART="$( ((IS_ALPINE)) && echo "rc-service $LD_UNIT restart" || echo "systemctl restart $LD_UNIT")" || return 1
  chmod 700 "$LD_RULES_UPDATER"
  if ((IS_ALPINE)); then
    cron_set "$LD_RULES_UNIT" "$(cron_daily_at "$LD_RULES_AT" "$LD_RULES_TZ" "$LD_RULES_UPDATER") >/dev/null 2>&1"
    return 0
  fi
  cat >"$sd.service" <<EOF
# 由 v（server-harden） 生成：更新分流规则集
[Unit]
Description=Update landing route rule-sets
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$LD_RULES_UPDATER
EOF
  cat >"$sd.timer" <<EOF
# 由 v（server-harden） 生成：每天 $LD_RULES_AT（$LD_RULES_TZ）更新分流规则集
[Unit]
Description=Daily landing route rule-set update

[Timer]
OnCalendar=*-*-* $LD_RULES_AT:00 $LD_RULES_TZ
Persistent=true

[Install]
WantedBy=timers.target
EOF
  svc_daemon_reload
  systemctl enable --now "$LD_RULES_UNIT.timer" &>/dev/null
}

# 写入新规则组列表并应用；失败回滚
ld_routes_commit() {
  local old
  old=$(ld_routes)
  (umask 077; printf '%s\n' "$1" >"$LD_ROUTES")
  if ld_rules_sync && ld_apply; then ld_rules_timer; return 0; fi
  err "应用失败，已恢复原分流规则"
  (umask 077; printf '%s\n' "$old" >"$LD_ROUTES")
  ld_rules_sync; ld_apply; ld_rules_timer
  return 1
}

# ld_route_add '规则'：解析 → 询问 / 校验出口 → 下载规则集 → 写入并应用
ld_route_add() {
  ld_ready || return 1
  ld_route_parse "$1" || return 1
  local ex out n
  n=$(ld_routes | jq length)
  info "规则：$(ld_route_desc "$R_MATCH")"
  if [[ -z $R_EXIT ]]; then
    cat <<'EOF'
  出口：粘贴节点链接（ss:// vless:// trojan:// hysteria2:// anytls:// socks5:// http://），
        或输入 direct（本机直连）/ warp（Cloudflare WARP）/ block（拦截）
EOF
    read -rp "出口: " R_EXIT || return 1
    R_EXIT=${R_EXIT//[[:space:]]/}
  fi
  case ${R_EXIT,,} in
    direct|block) ex=$(jq -n --arg e "${R_EXIT,,}" '$e') ;;
    warp)
      ex='"warp"'
      if [[ -z $LD_WARP_PRIV ]]; then ld_warp_register || return 1; ld_save; fi
      ld_warp_test || { confirm "WARP 不通，仍然保存？" N || return 1; } ;;
    *)
      ex=$(ld_parse_exit "$R_EXIT") ||
        { err "出口链接无法识别（支持 ss / socks5 / http(s) / vless / trojan / hysteria2 / anytls，VLESS 与 Trojan 只支持 TCP）"; return 1; }
      info "测试出口 $(ld_exit_desc "$ex") ..."
      if out=$(ld_sb_probe "$(jq '. + {tag: "probe"}' <<<"$ex")" outbound); then
        ok "出口可用：IP $(awk -F= '$1=="ip"{print $2}' <<<"$out")，地区 $(awk -F= '$1=="loc"{print $2}' <<<"$out")"
      else
        warn "经该出口访问失败"
        confirm "仍然保存？" N || return 1
      fi ;;
  esac
  [[ -n $R_NAME ]] || R_NAME="规则组 $((n + 1))"
  ld_routes_commit "$(ld_routes | jq --arg name "$R_NAME" --argjson m "$R_MATCH" --argjson e "$ex" \
    '. + [{name: $name, match: $m, exit: $e}]')" || return 1
  ok "已添加分流：$R_NAME → $(ld_exit_desc "$ex")"
}

ld_route_menu() {
  title "分流规则（按域名 / geosite / IP 把部分流量分到其它出口）"
  ld_ready || return 1
  ld_route_list
  echo
  echo "  规则命令可在 $LD_ROUTE_WEB 勾选生成，在本机运行即可添加"
  echo
  ui_item 1 "添加规则组（手动输入规则）"
  ui_item 2 "删除规则组"
  ui_item 3 "更新规则集（geosite / geoip / 站点模板）"
  ui_item 4 "清空全部分流规则"
  local c v n
  ui_prompt c
  case $c in
    1) echo "  格式：类型:值1,值2 …，空格分隔；类型 domain / suffix / keyword / geosite / geoip / ip / template，可加 name:组名"
       read -rp "规则（如 geosite:netflix,disney suffix:example.com）: " v || return 1
       ld_route_add "$v" ;;
    2) n=$(ld_routes | jq length)
       ((n > 0)) || return 0
       read -rp "删除第几组 [1-$n]: " v || return 1
       [[ $v =~ ^[0-9]+$ ]] && ((v >= 1 && v <= n)) || { err "序号不对"; return 1; }
       ld_routes_commit "$(ld_routes | jq --argjson i "$((v - 1))" 'del(.[$i])')" && ok "已删除" ;;
    3) ld_rules_sync force && ld_apply && ok "规则集与模板已更新" ;;
    4) confirm "清空全部分流规则？" N || return 0
       ld_routes_commit '[]' && ok "已清空，全部流量走默认出站" ;;
  esac
}
ld_rotate_key() {
  ld_ready || return 1
  warn "将重新生成已启用入站的全部密钥（SS 密钥、UUID、Reality 密钥、密码、自签证书），旧链接 / 中转机出站立即失效"
  confirm "继续？" N || return
  local old_conf
  old_conf=$(cat "$LD_CONF")
  ((LD_SS)) && LD_KEY=$(ld_gen_key)
  ((LD_VL)) && LD_VL_UUID=$("$LD_BIN" generate uuid)
  if ld_reality; then ld_gen_reality || return 1; LD_VL_SID=$(ld_rand 8); fi
  ((LD_AT)) && LD_AT_PASS=$(ld_rand 16)
  ((LD_HY)) && LD_HY_PASS=$(ld_rand 16)
  rm -f "$LD_CERT" "$LD_CERT_KEY"
  ld_save
  if ! ld_apply; then
    (umask 077; printf '%s\n' "$old_conf" >"$LD_CONF")
    ld_load; ld_apply &>/dev/null
    err "应用失败，已恢复原密钥（自签证书已重新生成）"; return 1
  fi
  ld_show_info
}

# ld_status：菜单顶部的状态表（未部署时返回 1）
#   ● 运行中  sing-box 1.12.4 · 内存 38M
#   入站  SS-2022        20000      2 连接
#         Hysteria2      8443/udp   跳跃 20000-30000
#   出站  WARP · 分流 2 组 · 仅 IPv4
ld_status() {
  ld_load
  if ! { ld_installed && [[ -s $LD_CONF ]] && ld_any; }; then
    echo "   ${C_D}●${C_0} 未部署"
    nn_detected && warn "检测到旧 nat-node.sh 的节点，可选 10 迁移（密钥与证书不变，客户端无需改动）"
    return 1
  fi
  local pid rss="" out=() lbl="入站" n
  pid=$(svc_pid "$LD_UNIT" "${LD_BIN##*/}")
  [[ -n $pid && $pid != 0 ]] && rss=$(awk '/^VmRSS/{printf "%dM", $2 / 1024}' "/proc/$pid/status" 2>/dev/null)
  if ld_active; then
    echo "   ${C_G}● 运行中${C_0}  ${C_D}sing-box $(ld_version)${rss:+ · 内存 $rss}${C_0}"
  else
    echo "   ${C_R}● 未运行${C_0}  ${C_D}sing-box $(ld_version) · 选 8 看日志${C_0}"
  fi
  # 一行一个入站：协议、端口、备注
  _ld_row() {
    local r
    printf -v r '   %s%s%s  %-14s %-12s %s' "$C_D" "${lbl:-    }" "$C_0" "$1" "$2" "${3:+$C_D$3$C_0}"
    echo "${r%"${r##*[! ]}"}"; lbl=""
  }
  ((LD_SS)) && _ld_row SS-2022 "$(ld_pp "$LD_PORT" "$LD_SS_PUB")" \
    "${LD_ALLOW:+仅 $LD_ALLOW · }$(ss -Htn state established "sport = :$LD_PORT" 2>/dev/null | wc -l) 连接"
  ((LD_VL)) && _ld_row VLESS-Reality "$(ld_pp "$LD_VL_PORT" "$LD_VL_PUB")"
  ((LD_AT)) && _ld_row "AnyTLS$( ((LD_AT_REALITY)) && echo -Reality)" "$(ld_pp "$LD_AT_PORT" "$LD_AT_PUB")"
  ((LD_HY)) && _ld_row Hysteria2 "$(ld_pp "$LD_HY_PORT" "$LD_HY_PUB")/udp" "${LD_HY_HOP:+跳跃 $LD_HY_HOP}"
  unset -f _ld_row
  # 出站：经哪里出去 · 分流 · IP 版本
  if ld_upstream; then out+=("中转 → ${LD_UP_NAME:-$LD_UP_ADDR:$LD_UP_PORT}")
  elif ld_warp; then out+=("Cloudflare WARP")
  else out+=("直连"); fi
  n=$(ld_routes | jq length)
  [[ $n == 0 ]] || out+=("分流 $n 组")
  [[ $LD_V6 == 1 ]] && out+=("允许 IPv6") || out+=("仅 IPv4")
  n=$(printf '%s · ' "${out[@]}")
  printf '   %s出站%s  %s\n' "$C_D" "$C_0" "${n% · }"
}

ld_uninstall() {
  title "卸载落地机 / 直连节点"
  ld_installed || [[ -f $LD_UNIT_FILE || -e $LD_LEGACY_XRAY ]] || { info "未安装"; return 0; }
  confirm "停止服务并删除 sing-box 程序、配置、证书与防火墙规则？" N || return
  ld_load
  ld_warp_unregister
  printf '[]\n' >"$LD_ROUTES" 2>/dev/null && ld_rules_timer
  if [[ -f $LD_UNIT_FILE ]] && grep -F 'server-harden' "$LD_UNIT_FILE" >/dev/null; then
    svc_disable_now "$LD_UNIT"
    rm -f "$LD_UNIT_FILE" "/var/log/$LD_UNIT.log"
    svc_daemon_reload
  fi
  ld_fw_all delete
  ld_hop_off
  rm -rf "$LD_BIN" "$LD_LEGACY_XRAY" "$LD_DIR" "$LD_CONF" "$LD_ROUTES"
  sb_remove
  if id "$LD_USER" &>/dev/null; then
    if ((IS_ALPINE)); then deluser "$LD_USER" &>/dev/null; delgroup "$LD_USER" &>/dev/null
    else userdel "$LD_USER" &>/dev/null; groupdel "$LD_USER" &>/dev/null; fi
  fi
  LD_HY=0 ld_udp_buf
  ok "已卸载"
}

# ---- 从旧 nat-node.sh 迁移 ----
nn_detected() { [[ -s $NN_DIR/node.conf ]] && grep -q 'nat-node.sh' "$NN_INITD" 2>/dev/null; }

ld_import_natnode() {
  title "从 nat-node.sh 迁移"
  nn_detected || { info "没有检测到 nat-node.sh 的部署"; return 0; }
  if ld_installed && [[ -s $LD_CONF ]] && ld_load && ld_any; then
    err "本机已部署落地机 / 直连节点，为避免覆盖，请先卸载其中一个"; return 1
  fi
  local conv
  # 在子 shell 里读旧配置（POSIX sh 语法），转成本菜单的变量；SS 方法两边相同
  conv=$( # shellcheck disable=SC1091
    VL_ON=0 AT_ON=0 HY_ON=0 SS_ON=0
    . "$NN_DIR/node.conf" 2>/dev/null || exit 1
    printf 'LD_SS=%q LD_PORT=%q LD_SS_PUB=%q LD_KEY=%q LD_ALLOW="" LD_V6=1\n' "${SS_ON:-0}" "${SS_PORT:-}" "${SS_PUB:-}" "${SS_KEY:-}"
    printf 'LD_VL=%q LD_VL_PORT=%q LD_VL_PUB=%q LD_VL_UUID=%q LD_VL_SNI=%q LD_VL_PRIV=%q LD_VL_PBK=%q LD_VL_SID=%q\n' \
      "${VL_ON:-0}" "${VL_PORT:-}" "${VL_PUB:-}" "${VL_UUID:-}" "${VL_SNI:-}" "${VL_PRIV:-}" "${VL_PBK:-}" "${VL_SID:-}"
    printf 'LD_AT=%q LD_AT_PORT=%q LD_AT_PUB=%q LD_AT_PASS=%q\n' "${AT_ON:-0}" "${AT_PORT:-}" "${AT_PUB:-}" "${AT_PASS:-}"
    printf 'LD_HY=%q LD_HY_PORT=%q LD_HY_PUB=%q LD_HY_PASS=%q\n' "${HY_ON:-0}" "${HY_PORT:-}" "${HY_PUB:-}" "${HY_PASS:-}"
    printf 'LD_ADDR=%q LD_CN=%q LD_NAME=%q\n' "${ADDR:-}" "${CERT_CN:-}" "${NAME:-}"
  ) || { err "读取 $NN_DIR/node.conf 失败"; return 1; }
  ld_load /dev/null
  eval "$conv"
  ld_any || { err "旧配置里没有启用任何协议"; return 1; }
  info "旧节点：$(ld_summary)"
  info "迁移后密钥、端口、证书不变（出站仍允许 IPv6，与旧版一致），客户端无需改动"
  confirm "停止 nat-node 并迁移？" Y || return 0
  ld_installed || ld_install_bin || return 1
  mkdir -p "$LD_DIR" && chmod 700 "$LD_DIR"
  if [[ -s $NN_DIR/cert.pem && -s $NN_DIR/key.pem ]]; then
    (umask 077; cp -f "$NN_DIR/cert.pem" "$LD_CERT"; cp -f "$NN_DIR/key.pem" "$LD_CERT_KEY")
  fi
  ld_save
  svc_stop nat-node
  if ! ld_apply; then
    err "迁移失败，已恢复 nat-node 服务"
    svc_start nat-node
    rm -f "$LD_CONF"
    return 1
  fi
  svc_disable_now nat-node
  rm -rf "$NN_INITD" "$NN_DIR" /var/log/nat-node.log "$STATE_DIR/nat-node.sh" /usr/local/bin/nat-node
  # 旧 sing-box 二进制只有 nat-node 用
  [[ -x /usr/local/bin/sing-box ]] && ! pgrep -x sing-box >/dev/null && rm -f /usr/local/bin/sing-box
  deluser natnode &>/dev/null; delgroup natnode &>/dev/null
  ok "已迁移，nat-node 已移除"
  ld_show_info
}

# landing_menu [cli]：循环显示，操作完按回车回到列表；回车空选返回主菜单（cli：sb / v nat 直达时退出）
landing_menu() {
  local c first=1 back=返回
  [[ ${1:-} == cli ]] && back=退出
  MENU_SUBLOOP=1
  while :; do
    # 第一次不清屏：保留进入前的提示（如刚装好快捷命令）
    ((first)) || { clear 2>/dev/null || true; }
    first=0
    title "sing-box 节点"
    if ld_status; then
      echo
      ui_group 节点
      ui_item 1 "修改配置（协议、端口、端口跳跃、IPv6）"
      ui_item 2 "链接与订阅（二维码、mihomo / sing-box 配置）"
      ui_item 3 "更换密钥（旧链接立即失效）"
      ui_group 出口
      if ld_upstream; then ui_item 4 "中转（更换 / 取消上游）"; else ui_item 4 "本机作中转（粘贴落地机 ss:// 链接）"; fi
      if ld_warp; then ui_item 11 "WARP 出站（已开启）"; else ui_item 11 "WARP 出站（本机 IP 被风控时用）"; fi
      ui_item 12 "分流规则（部分网站走其它出口）"
      ui_group 维护
      ui_item 5 "升级 sing-box"
      ui_item 6 "指定版本 / 回退"
      ui_item 7 "重启"
      ui_item 8 "日志"
      ui_item 9 "卸载"
      nn_detected && ui_item 10 "从 nat-node.sh 迁移"
    else
      echo
      ui_item 1 "部署节点（SS-2022 / VLESS-Reality / AnyTLS / Hysteria2）"
      ui_item 4 "本机作中转（粘贴落地机 ss:// 链接）"
      nn_detected && ui_item 10 "从 nat-node.sh 迁移（密钥不变，客户端无需改）"
      { ld_installed || [[ -f $LD_UNIT_FILE ]]; } && ui_item 9 "卸载残留"
    fi
    ui_prompt c "选择（回车${back}）" || return 0
    case $c in
      "") return 0 ;;
      1) ld_deploy ;;
      2) ld_ready && ld_show_info ;;
      3) ld_rotate_key ;;
      4) ld_relay_setup ;;
      5) ld_ready && ld_install_bin && ld_apply ;;
      6) ld_pick_version ;;
      7) ld_ready && svc_restart "$LD_UNIT" && sleep 2 && ld_active && ok "已重启" ;;
      8) svc_logs "$LD_UNIT" 50 ;;
      9) ld_uninstall ;;
      10) nn_detected && ld_import_natnode ;;
      11) ld_warp_menu ;;
      12) ld_route_menu ;;
      *) continue ;;
    esac
    pause
  done
}
# ---------- 21. 安全状态 ----------
security_status() {
  title "安全状态（$OS_DESC，内核 $(uname -r)）"
  echo "${C_W}SSH${C_0}"
  show_ssh_summary
  if has_systemd && systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
    printf "    %-24s %s\n" "启动方式" "ssh.socket（套接字激活）"
  fi
  printf "    %-24s %s\n" "root 公钥数" "$(key_count)"
  [[ -s $AUTH_KEYS ]] && ssh-keygen -lf "$AUTH_KEYS" 2>/dev/null | sed 's/^/      - /'

  echo "${C_W}账户${C_0}"
  local uid0 empty sudoers g rootpw
  # Alpine 的 wheel 组默认就有 root，只看其它成员
  local others=""
  for g in sudo wheel; do
    sudoers=$(getent group "$g" | cut -d: -f4 | tr ',' '\n' | grep -vx root | paste -sd, -)
    [[ -n $sudoers ]] && { warn "  $g 组成员：$sudoers（本机仅用 root，确认是否预期）"; others=1; }
  done
  [[ -n $others ]] || ok "  sudo / wheel 组无 root 以外的成员"
  uid0=$(awk -F: '$3==0 && $1!="root"{print $1}' /etc/passwd | paste -sd' ')
  empty=$(awk -F: '$2==""{print $1}' /etc/shadow | paste -sd' ')
  [[ -n $uid0 ]] && warn "  除 root 外的 UID 0 账户：$uid0" || ok "  无其它 UID 0 账户"
  [[ -n $empty ]] && warn "  空密码账户：$empty" || ok "  无空密码账户"
  # 直接看 shadow（busybox passwd 没有 -S）：$ 开头为可用的密码哈希
  rootpw=$(awk -F: '$1 == "root" {print $2}' /etc/shadow 2>/dev/null)
  [[ $rootpw == \$* ]] && ok "  root 已设置密码" || warn "  root 未设置密码或已锁定"

  echo "${C_W}防护${C_0}"
  if svc_active fail2ban; then
    ok "  Fail2ban 运行中，sshd 当前封禁 $(fail2ban-client status sshd 2>/dev/null | awk -F: '/Currently banned/{gsub(/[ \t]/,"",$2);print $2}') 个 IP"
  else warn "  Fail2ban 未运行"; fi
  if ufw_active; then ok "  UFW 已启用"
  elif firewalld_active; then ok "  firewalld 已启用"
  else warn "  未检测到 UFW / firewalld"; fi
  if auto_updates_on; then
    local uu_at; uu_at=$(uu_current_at)
    local uu_rb; uu_rb=$(uu_reboot_at)
    ok "  自动$( ((IS_ALPINE)) && echo 更新 || echo 安全更新)已开启（$([[ -n $uu_at ]] && echo "每天 $uu_at" || echo "apt 默认时间")，$([[ -n $uu_rb ]] && echo "需要时 $uu_rb 自动重启" || echo "不自动重启")）"
  else warn "  自动安全更新未开启"; fi
  [[ -f $SYSCTL_FILE ]] && ok "  sysctl 加固已应用" || warn "  sysctl 未加固"
  if command -v docker >/dev/null; then
    docker_ufw_enabled && ok "  Docker 端口已受 UFW 管控" || warn "  Docker 发布的端口绕过 UFW（对公网全开）"
  fi
  if notify_enabled; then
    notify_load
    ok "  Telegram 通知已启用（登录 $([[ $TG_LOGIN == 1 ]] && echo 开 || echo 关)，告警 $([[ $TG_ALERT == 1 ]] && echo 开 || echo 关)，开机 $([[ $TG_BOOT == 1 ]] && echo 开 || echo 关)，每日摘要 $([[ $TG_DAILY == 1 ]] && echo 开 || echo 关)）"
  else info "  Telegram 通知未启用"; fi
  [[ -f /var/run/reboot-required ]] && warn "  有更新需要重启生效"
  info "  拥塞控制：$(cc_now)$([[ -n $(bbr_profile) ]] && echo "（$(bbr_profile_name "$(bbr_profile)")）")，内核 $(uname -r)"
  local sw_mb
  sw_mb=$(awk '/^SwapTotal:/ {print int($2 / 1024)}' /proc/meminfo)
  if ((sw_mb > 0)); then info "  Swap ${sw_mb} MB（内存 $(mem_mb) MB，swappiness $(sysctl -n vm.swappiness 2>/dev/null)）"
  else warn "  未配置 Swap（内存 $(mem_mb) MB，菜单 27 可自动设置）"; fi
  if ! v6_stack || v6_disabled; then info "  IPv6 已禁用"
  else info "  IPv6 已启用，$(gai_v4_first && echo "IPv4 优先" || echo "默认优先级")"; fi
  if ((IS_ALPINE)) && grep -q '# server-harden:' "$CRONTAB" 2>/dev/null && ! pidof crond &>/dev/null; then
    warn "  crond 未运行，Telegram 告警 / 每日摘要 / 自动更新不会执行（rc-service crond start）"
  fi
  if et_installed; then
    et_load
    et_active && ok "  EasyTier 运行中（网络 $ET_NAME，private_mode）" || warn "  EasyTier 已安装但未运行"
  fi
  if ld_installed; then
    ld_load
    ld_active && ok "  落地机 / 直连节点 sing-box 运行中（$(ld_summary)）" || warn "  落地机 / 直连节点已安装但未运行"
  fi

  if ssh_log_ok; then
    local fails
    fails=$(ssh_fail_sources | awk '{s+=$1; n++} END{printf "%d 次，来自 %d 个 IP", s, n}')
    info "  近 24 小时 SSH 失败尝试：$fails"
    echo "${C_W}最近 5 次成功登录（7 天内$(has_systemd || echo "，syslog 轮转后更早的看不到")）${C_0}"
    ssh_log $((7 * 86400)) | grep ' Accepted ' | tail -n 5 |
      awk '{for(i=1;i<=NF;i++){if($i=="Accepted")m=$(i+1); if($i=="for")u=$(i+1); if($i=="from")ip=$(i+1)}
            printf "    %s  %-10s %-10s %s\n", substr($1,1,19), u, m, ip}'
  else
    info "  没有 journald / syslog，无法统计 SSH 登录（Alpine：rc-update add syslog boot && rc-service syslog start）"
  fi
  echo "${C_W}监听端口${C_0}"
  ss -Htulnp 2>/dev/null | awk '{split($5,a,":"); printf "    %-4s %-28s %s\n", $1, $5, $7}' | sort -u
}

# ---------- 22. 一键加固 ----------
wizard() {
  title "一键加固向导"
  cat <<'EOF'
  步骤：添加公钥 → 改 SSH 端口 → 关闭密码登录 → SSH 加固 → (登录确认)
        → Fail2ban → UFW → 自动更新 → sysctl → Swap → 日志上限 → 修改 root 密码 → 登录通知
  每一步都可跳过；SSH 相关修改合并为一次重启 + 一次登录确认。
EOF
  confirm "开始？" Y || return

  if (($(key_count) == 0)); then
    warn "root 还没有公钥"
    add_pubkeys
  elif confirm "root 已有 $(key_count) 个公钥，是否再添加？" N; then
    add_pubkeys
  fi
  local have_key=0
  (($(key_count) > 0)) && have_key=1

  local cur new="" do_pwd=0 do_hard=0 p
  cur=$(ssh_ports | paste -sd' ')
  if confirm "修改 SSH 端口（当前 $cur）？" Y; then
    read -rp "新端口（回车随机）: " new
    if [[ -z $new ]]; then
      new=$(shuf -i 20000-60999 -n1)
      while port_used_by_other "$new"; do new=$(shuf -i 20000-60999 -n1); done
    fi
    if ! [[ $new =~ ^[0-9]+$ ]] || ((new < 1 || new > 65535)) || port_used_by_other "$new"; then
      err "端口无效或被占用，跳过改端口"; new=""
    fi
  fi
  if ((have_key)); then
    confirm "关闭密码登录（仅允许密钥）？" Y && do_pwd=1
  else
    warn "没有公钥，跳过关闭密码登录"
  fi
  confirm "应用 SSH 加固参数？" Y && do_hard=1

  if [[ -n $new || $do_pwd == 1 || $do_hard == 1 ]]; then
    txn_begin
    if [[ -n $new ]]; then
      comment_foreign_ports; set_opt Port "$new"; fw_allow_port "$new"
      warn "如有云厂商安全组，请现在放行 TCP $new"
    fi
    ((do_pwd)) && stage_disable_password
    ((do_hard)) && stage_ssh_hardening
    if ! txn_apply 1; then
      err "SSH 修改未保留，向导终止（其余步骤未执行）"; return 1
    fi
    [[ -n $new ]] && f2b_sync_port
  fi

  confirm "安装 Fail2ban？" Y && setup_fail2ban
  confirm "配置 UFW 防火墙？" Y && setup_ufw
  if [[ -n $new ]] && ufw_active; then
    for p in $cur; do
      [[ $p != "$new" ]] && confirm "从 UFW 删除旧 SSH 端口 $p？" Y && fw_remove_port "$p"
    done
  fi
  confirm "开启自动安全更新？" Y && setup_auto_updates
  confirm "内核网络参数加固？" Y && setup_sysctl
  if ! in_container && ! swapon --show --noheadings 2>/dev/null | grep . >/dev/null; then
    confirm "没有 Swap，按内存与硬盘自动创建？" Y && swap_auto
  fi
  if jd_available && [[ ! -s $JD_DROPIN ]]; then
    confirm "按硬盘大小限制系统日志（journald）占用，约 $(jd_recommend_mb) MB？" Y && jd_auto
  fi
  confirm "修改 root 密码？" Y && change_root_password
  confirm "配置 Telegram 通知（SSH 登录 / 异常告警 / 开机 / 每日摘要）？" N && notify_menu
  security_status
}

# ---------- 24/25. 重装为 Debian 13 ----------
# 用 Debian 官方网络安装器 + preseed 全自动重装（原理见文件头）。全部在子 shell 中运行，
# 变量不污染主脚本，ri_die 只退出重装流程。
readonly RI_SUITE=trixie
readonly RI_WORK=/boot/debian13-reinstall
# 必须排在 10_linux 之后：排在前面会成为 GRUB 默认项（GRUB_DEFAULT=0），安装器失败后每次重启都再进安装器
readonly RI_GRUB=/etc/grub.d/45_debian13_reinstall
readonly RI_GRUB_OLD=/etc/grub.d/09_debian13_reinstall
readonly RI_ENTRY=debian13-reinstall
readonly RI_KEYRING=/usr/share/keyrings/debian-archive-keyring.gpg

ri_die() { err "$*"; exit 1; }

# ri_ask 变量名 "提示" 默认值
ri_ask() {
  local __v
  read -rp "$2${3:+ [$3]}: " __v || true
  printf -v "$1" '%s' "${__v:-${3:-}}"
}

ARCH="" OS_ID=""

ri_preflight() {
  [[ $EUID -eq 0 ]] || ri_die "请以 root 运行"
  # shellcheck disable=SC1091
  OS_ID=$(. /etc/os-release 2>/dev/null && echo "${ID:-}")
  [[ $OS_ID == debian || $OS_ID == ubuntu ]] ||
    ri_die "当前系统需为 Debian / Ubuntu（依赖 update-grub / grub-reboot 与 debian-archive-keyring）；Alpine 请用商家面板重装"
  ARCH=$(dpkg --print-architecture)
  [[ $ARCH == amd64 || $ARCH == arm64 ]] || ri_die "不支持的架构：$ARCH"
  if systemd-detect-virt -cq 2>/dev/null || [[ -d /proc/vz && ! -d /proc/bc ]]; then
    ri_die "容器虚拟化（OpenVZ / LXC）无法重装系统"
  fi
  command -v update-grub >/dev/null && command -v grub-reboot >/dev/null && [[ -f /boot/grub/grub.cfg ]] ||
    ri_die "未检测到 GRUB（update-grub / grub-reboot / /boot/grub/grub.cfg），无法使用本方式"
  if [[ $OS_ID != debian ]] && command -v mokutil >/dev/null && mokutil --sb-state 2>/dev/null | grep -i enabled >/dev/null; then
    ri_die "已开启 Secure Boot：Ubuntu 的 shim 不信任 Debian 内核签名，请先在面板关闭 Secure Boot"
  fi
  local mem avail
  avail=$(df -BM --output=avail /boot | tail -n1 | tr -dc 0-9)
  ((avail >= 200)) || ri_die "/boot 剩余 ${avail}M，至少需要 200M 存放安装器"
  mem=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)
  ((mem >= 768)) || warn "内存 ${mem}M，安装器可能进入低内存模式；低于 512M 可能失败"

  local need=() p
  command -v curl >/dev/null || need+=(curl)
  command -v cpio >/dev/null || need+=(cpio)
  command -v gpgv >/dev/null || need+=(gpgv)
  command -v openssl >/dev/null || need+=(openssl)
  command -v ssh-keygen >/dev/null || need+=(openssh-client)
  [[ -f $RI_KEYRING ]] || need+=(debian-archive-keyring)
  if ((${#need[@]})); then
    info "安装依赖：${need[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get update -qq &&
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${need[@]}" >/dev/null ||
      ri_die "安装依赖失败"
  fi
  for p in curl cpio gpgv openssl; do command -v $p >/dev/null || ri_die "缺少 $p"; done
  [[ -f $RI_KEYRING ]] || ri_die "缺少 $RI_KEYRING，无法验证安装器签名"
}

IFACE="" MAC="" ADDR4="" GW4="" DYN4=0 ADDR6="" GW6="" NIC_COUNT=0
DISK="" CUR_PORT=22 CUR_TZ=UTC

ri_detect() {
  IFACE=$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
  [[ -n $IFACE ]] || ri_die "没有 IPv4 默认路由（纯 IPv6 机器暂不支持）"
  MAC=$(<"/sys/class/net/$IFACE/address")
  GW4=$(ip -4 route show default dev "$IFACE" | awk '{print $3; exit}')
  ADDR4=$(ip -4 -o addr show dev "$IFACE" scope global | awk '{print $4; exit}')
  ip -4 -o addr show dev "$IFACE" scope global | grep dynamic >/dev/null && DYN4=1
  # 只迁移静态 IPv6；SLAAC / DHCPv6 地址新系统会自动获取
  ADDR6=$(ip -6 -o addr show dev "$IFACE" scope global | grep -vE 'dynamic|temporary|mngtmpaddr' | awk '{print $4; exit}')
  GW6=$(ip -6 route show default dev "$IFACE" 2>/dev/null | awk '{print $3; exit}')
  local n
  for n in /sys/class/net/*; do [[ -e $n/device ]] && NIC_COUNT=$((NIC_COUNT + 1)); done

  local src
  src=$(findmnt -nvo SOURCE /)
  # -l 列表格式，避免 -s 反向树输出带 "└─" 前缀
  DISK=$(lsblk -lnpso NAME,TYPE "$src" 2>/dev/null | awk '$2=="disk"{d=$1} END{print d}')
  [[ -n $DISK ]] || DISK=$(lsblk -dnpo NAME,TYPE | awk '$2=="disk" && $1!~/zram/{print $1; exit}')
  [[ -b $DISK ]] || ri_die "无法识别系统盘（得到：${DISK:-空}）"

  CUR_PORT=$( (sshd -T 2>/dev/null || /usr/sbin/sshd -T 2>/dev/null) | awk '$1=="port"{print $2; exit}')
  CUR_PORT=${CUR_PORT:-22}
  CUR_TZ=$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null)
  CUR_TZ=${CUR_TZ:-UTC}
}

ri_prefix2mask() {
  local p=$1 m="" i o
  for i in 1 2 3 4; do
    if ((p >= 8)); then o=255 p=$((p - 8)); else o=$(( (256 - (1 << (8 - p))) & 255 )) p=0; fi
    m+=${m:+.}$o
  done
  echo "$m"
}

ri_ip2int() { local IFS=. a b c d; read -r a b c d <<<"$1"; echo $(( (a << 24) | (b << 16) | (c << 8) | d )); }

# ri_gw_in_subnet IP/前缀 网关
ri_gw_in_subnet() {
  local ip=${1%/*} p=${1#*/} mask
  mask=$(( p == 0 ? 0 : (0xFFFFFFFF << (32 - p)) & 0xFFFFFFFF ))
  (( ($(ri_ip2int "$ip") & mask) == ($(ri_ip2int "$2") & mask) ))
}

HOST="" NET_MODE="" DNS="" ROOT_PW="" ROOT_HASH="" KEYS="" SSH_PORT="" PW_AUTH=yes TZ_NEW="" MIRROR="" BBR=1

ri_key_count_text() { keys_count_text "$1"; }

ri_collect() {
  title "当前环境"
  printf "    %-12s %s\n" "系统盘" "$DISK（$(lsblk -dno SIZE "$DISK" | tr -d ' ')）" \
    "网卡" "$IFACE（$MAC）" \
    "IPv4" "$ADDR4 网关 $GW4（$( ((DYN4)) && echo DHCP || echo 静态)）" \
    "IPv6" "${ADDR6:-无静态地址}${ADDR6:+${GW6:+ 网关 $GW6}}" \
    "SSH 端口" "$CUR_PORT"
  local others
  others=$(lsblk -dnpo NAME,TYPE | awk -v d="$DISK" '$2=="disk" && $1!=d && $1!~/zram/{print $1}' | paste -sd' ')
  [[ -n $others ]] && warn "还有其它磁盘：$others（不会被动它们，只重装 $DISK）"

  title "新系统配置"
  ri_ask HOST "主机名" "$(hostname -s)"
  [[ $HOST =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || ri_die "主机名不合法"

  local def=1
  ((DYN4)) || def=2
  echo "  网络：1) DHCP   2) 静态（沿用当前 $ADDR4 / $GW4）"
  ri_ask NET_MODE "选择" "$def"
  if [[ $NET_MODE == 2 ]]; then
    NET_MODE=static
    ri_gw_in_subnet "$ADDR4" "$GW4" ||
      warn "网关 $GW4 不在 $ADDR4 子网内（点对点 /32 配置），安装器静态配置可能失败；商家支持 DHCP 的话建议选 1"
    ri_ask DNS "DNS（空格分隔）" "1.1.1.1 8.8.8.8"
  else
    NET_MODE=dhcp
  fi

  echo "  root 密码：1) 随机生成 20 位（默认）  2) 手动输入"
  local c p2
  ri_ask c "选择" 1
  if [[ $c == 2 ]]; then
    read -rp "root 密码: " ROOT_PW
    read -rp "再次输入: " p2
    [[ $ROOT_PW == "$p2" && ${#ROOT_PW} -ge 8 ]] || ri_die "两次不一致或少于 8 位"
  else
    ROOT_PW=$(LC_ALL=C tr -dc 'A-Za-z0-9@#%+=_' </dev/urandom | head -c 20)
  fi
  ROOT_HASH=$(openssl passwd -6 -stdin <<<"$ROOT_PW") || ri_die "生成密码哈希失败"

  if [[ -s /root/.ssh/authorized_keys ]] && (($(ri_key_count_text "$(cat /root/.ssh/authorized_keys)") > 0)); then
    ssh-keygen -lf /root/.ssh/authorized_keys | sed 's/^/      - /'
    # 去掉选项：cloud-init 的 command= 受限公钥在新系统里要能直接登录 root
    confirm "沿用当前 root 的这些公钥？" Y && KEYS=$(grep -vE '^[[:space:]]*(#|$)' /root/.ssh/authorized_keys | key_strip_opts)
  fi
  if [[ -z $KEYS ]] || confirm "再添加公钥？" N; then
    local line gh
    ui_item 1 "粘贴公钥"
    ui_item 2 "从 GitHub 导入"
    ri_ask c "选择（回车跳过）" ""
    if [[ $c == 1 ]]; then
      info "每行一个，空行结束："
      while IFS= read -r line && [[ -n $line ]]; do KEYS+=${KEYS:+$'\n'}$line; done
    elif [[ $c == 2 ]]; then
      ri_ask gh "GitHub 用户名" ""
      [[ $gh =~ ^[A-Za-z0-9-]{1,39}$ ]] && KEYS+=${KEYS:+$'\n'}$(curl -fsSL --max-time 15 "https://github.com/$gh.keys")
    fi
  fi
  KEYS=$(grep -v 'PRIVATE KEY' <<<"$KEYS" | sed '/^[[:space:]]*$/d')
  local nkeys
  nkeys=$(ri_key_count_text "$KEYS")
  [[ -n $KEYS ]] && ((nkeys == 0)) && ri_die "公钥无效"

  ri_ask SSH_PORT "新系统 SSH 端口" "$CUR_PORT"
  [[ $SSH_PORT =~ ^[0-9]+$ ]] && ((SSH_PORT >= 1 && SSH_PORT <= 65535)) || ri_die "端口无效"
  if ((nkeys > 0)); then
    confirm "关闭 SSH 密码登录（仅密钥）？" Y && PW_AUTH=no
  else
    warn "没有公钥，新系统保留 root 密码登录"
  fi

  ri_ask TZ_NEW "时区" "$CUR_TZ"
  [[ -f /usr/share/zoneinfo/$TZ_NEW ]] || ri_die "时区不存在：$TZ_NEW"
  ri_ask MIRROR "Debian 镜像" "deb.debian.org"
  [[ $MIRROR =~ ^[A-Za-z0-9.-]+$ ]] || ri_die "镜像主机名不合法"
  confirm "开启 BBR（fq + bbr）？" Y || BBR=0

  title "确认"
  printf "    %-14s %s\n" "安装" "Debian 13 ($RI_SUITE) $ARCH，最小系统 + SSH" \
    "清空磁盘" "${C_R}$DISK${C_0}（整盘重新分区：EFI(如需) + / + swap）" \
    "主机名" "$HOST" \
    "网络" "$([[ $NET_MODE == static ]] && echo "静态 $ADDR4 网关 $GW4 DNS $DNS" || echo DHCP)${ADDR6:+；IPv6 $ADDR6}" \
    "SSH" "端口 $SSH_PORT，公钥 $nkeys 个，密码登录 $PW_AUTH" \
    "时区 / 镜像" "$TZ_NEW / $MIRROR" \
    "BBR" "$( ((BBR)) && echo 开启 || echo 不变)"
  echo
  echo "    root 密码：${C_W}$ROOT_PW${C_0}    ← 先存入密码管理器（VNC 救援也用它）"
  [[ $SSH_PORT != "$CUR_PORT" ]] && warn "SSH 端口变化：请先在云厂商安全组放行 TCP $SSH_PORT"
  echo
  local yes
  read -rp "确认清空 $DISK 并重装，请输入大写 YES: " yes
  [[ $yes == YES ]] || ri_die "已取消"
}

ri_fetch() { curl -fsSL --retry 3 --max-time 300 -o "$2" "$1" || ri_die "下载失败：$1"; }

ri_download_installer() {
  local base="https://$MIRROR/debian/dists/$RI_SUITE" img="main/installer-$ARCH/current/images"
  local nb="./netboot/debian-installer/$ARCH" d=$RI_WORK/dl sums_sha f want got
  rm -rf "$RI_WORK" && install -d -m 700 "$RI_WORK" "$d"
  info "下载并验证 $RI_SUITE 安装器（$MIRROR）..."
  ri_fetch "$base/InRelease" "$d/InRelease"
  gpgv --status-fd 3 --keyring "$RI_KEYRING" --output "$d/Release" "$d/InRelease" 3>"$d/gpg.status" 2>/dev/null
  grep '^\[GNUPG:\] VALIDSIG' "$d/gpg.status" >/dev/null && ! grep '^\[GNUPG:\] BADSIG' "$d/gpg.status" >/dev/null ||
    ri_die "InRelease 签名验证失败（镜像被篡改，或本机 debian-archive-keyring 太旧）"
  sums_sha=$(awk -v p="$img/SHA256SUMS" '/^SHA256:/{f=1;next} /^[^ ]/{f=0} f && $3==p{print $1}' "$d/Release")
  [[ -n $sums_sha ]] || ri_die "Release 中找不到 $img/SHA256SUMS"
  ri_fetch "$base/$img/SHA256SUMS" "$d/SHA256SUMS"
  [[ $(sha256sum "$d/SHA256SUMS" | awk '{print $1}') == "$sums_sha" ]] || ri_die "SHA256SUMS 校验失败"
  for f in linux initrd.gz; do
    ri_fetch "$base/$img/${nb#./}/$f" "$d/$f"
    want=$(awk -v p="$nb/$f" '$2==p{print $1}' "$d/SHA256SUMS")
    got=$(sha256sum "$d/$f" | awk '{print $1}')
    [[ -n $want && $want == "$got" ]] || ri_die "$f 校验失败"
  done
  ok "签名与哈希校验通过"
}

ri_write_preseed() {
  local x=$1 mask iface_q
  # 单网卡用 auto，多网卡按当前名称指定（安装器与已装系统的网卡命名规则一致）
  ((NIC_COUNT > 1)) && iface_q=$IFACE || iface_q=auto
  {
    cat <<EOF
# 由 reinstall-debian13.sh 生成
d-i debian-installer/locale string en_US.UTF-8
d-i debian-installer/language string en
d-i debian-installer/country string US
d-i keyboard-configuration/xkb-keymap select us
d-i hw-detect/load_firmware boolean true

d-i netcfg/choose_interface select $iface_q
d-i netcfg/get_hostname string $HOST
d-i netcfg/get_domain string
d-i netcfg/hostname string $HOST
d-i netcfg/dhcp_timeout string 60
EOF
    if [[ $NET_MODE == static ]]; then
      mask=$(ri_prefix2mask "${ADDR4#*/}")
      cat <<EOF
d-i netcfg/disable_autoconfig boolean true
d-i netcfg/get_ipaddress string ${ADDR4%/*}
d-i netcfg/get_netmask string $mask
d-i netcfg/get_gateway string $GW4
d-i netcfg/get_nameservers string $DNS
d-i netcfg/confirm_static boolean true
EOF
    fi
    cat <<EOF

d-i mirror/country string manual
d-i mirror/protocol string http
d-i mirror/http/hostname string $MIRROR
d-i mirror/http/directory string /debian
d-i mirror/http/proxy string
d-i mirror/suite string $RI_SUITE

d-i passwd/root-login boolean true
d-i passwd/make-user boolean false
d-i passwd/root-password-crypted password $ROOT_HASH

d-i clock-setup/utc boolean true
d-i time/zone string $TZ_NEW
d-i clock-setup/ntp boolean true

# 系统盘名称在安装器中不存在时退回第一块磁盘
d-i partman/early_command string d=$DISK; [ -b "\$d" ] || d=\$(list-devices disk | head -n1); debconf-set partman-auto/disk "\$d"; debconf-set grub-installer/bootdev "\$d"
d-i partman-auto/disk string $DISK
d-i partman-auto/method string regular
d-i partman-auto/choose_recipe select atomic
d-i partman-auto/purge_lvm_from_device boolean true
d-i partman-lvm/device_remove_lvm boolean true
d-i partman-md/device_remove_md boolean true
d-i partman-lvm/confirm boolean true
d-i partman-lvm/confirm_nooverwrite boolean true
d-i partman-partitioning/confirm_write_new_label boolean true
d-i partman/choose_partition select finish
d-i partman/confirm boolean true
d-i partman/confirm_nooverwrite boolean true
d-i partman-efi/non_efi_system boolean true
d-i partman/mount_style select uuid

d-i base-installer/kernel/image string linux-image-$ARCH
d-i apt-setup/cdrom/set-first boolean false
d-i apt-setup/non-free-firmware boolean true
d-i apt-setup/contrib boolean false
d-i apt-setup/services-select multiselect security, updates
EOF
    if [[ $MIRROR != deb.debian.org ]]; then
      echo "d-i apt-setup/security_host string $MIRROR"
      echo "d-i apt-setup/security_path string /debian-security"
    fi
    cat <<EOF
tasksel tasksel/first multiselect ssh-server, standard
d-i pkgsel/include string curl wget ca-certificates
d-i pkgsel/upgrade select full-upgrade
d-i pkgsel/update-policy select none
popularity-contest popularity-contest/participate boolean false

d-i grub-installer/only_debian boolean true
d-i grub-installer/with_other_os boolean false
d-i grub-installer/bootdev string $DISK
# 部分 VPS 的 UEFI 变量不持久，额外写一份到默认路径 EFI/BOOT
d-i grub-installer/force-efi-extra-removable boolean true

d-i preseed/late_command string sh /server-reinstall/late.sh
d-i finish-install/reboot_in_progress note
EOF
  } >"$x/preseed.cfg"
}

ri_write_extra_files() {
  local s=$1/server-reinstall
  mkdir -p "$s"
  [[ -n $KEYS ]] && printf '%s\n' "$KEYS" >"$s/authorized_keys"
  {
    echo "# 由 reinstall-debian13.sh 生成，与 v（server-harden）共用此文件"
    echo "Port $SSH_PORT"
    if [[ $PW_AUTH == no ]]; then
      echo "PermitRootLogin prohibit-password"
      echo "PasswordAuthentication no"
    else
      echo "PermitRootLogin yes"
      echo "PasswordAuthentication yes"
    fi
    echo "KbdInteractiveAuthentication no"
  } >"$s/sshd.conf"
  ((BBR)) && printf '# 由 v（server-harden） 生成\n# profile: basic\nnet.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n' >"$s/bbr.conf"
  if [[ -n $ADDR6 ]]; then
    {
      printf '\niface @IFACE@ inet6 static\n    address %s\n' "$ADDR6"
      [[ -n $GW6 ]] && printf '    gateway %s\n' "$GW6"
    } >"$s/ipv6"
  fi
  # 新系统直接可用快捷命令 v：下载启动器（下载失败就不装，新系统里再运行一键脚本即可）
  curl -fsSL --max-time 15 "$LAUNCHER_URL" -o "$s/v" 2>/dev/null && launcher_ok "$s/v" || rm -f "$s/v"
  cat >"$s/late.sh" <<EOF
#!/bin/sh
# 在 debian-installer 的 preseed/late_command 中执行（busybox sh）
S=/server-reinstall
T=/target
mkdir -p \$T/root/.ssh && chmod 700 \$T/root/.ssh
if [ -s \$S/authorized_keys ]; then
  cp \$S/authorized_keys \$T/root/.ssh/authorized_keys && chmod 600 \$T/root/.ssh/authorized_keys
fi
mkdir -p \$T/etc/ssh/sshd_config.d
cp \$S/sshd.conf \$T/etc/ssh/sshd_config.d/00-server-harden.conf
chmod 644 \$T/etc/ssh/sshd_config.d/00-server-harden.conf
[ -s \$S/bbr.conf ] && cp \$S/bbr.conf \$T/etc/sysctl.d/91-server-harden-bbr.conf
# 新系统直接可用快捷命令 v（pkgsel 已装 curl）
[ -s \$S/v ] && mkdir -p \$T/usr/local/bin && cp \$S/v \$T/usr/local/bin/v && chmod 755 \$T/usr/local/bin/v
if [ -s \$S/ipv6 ] && [ -f \$T/etc/network/interfaces ]; then
  for d in /sys/class/net/*; do
    if [ "\$(cat \$d/address 2>/dev/null)" = "$MAC" ]; then
      sed "s/@IFACE@/\${d##*/}/" \$S/ipv6 >>\$T/etc/network/interfaces
    fi
  done
fi
exit 0
EOF
}

ri_build_initrd() {
  local x=$RI_WORK/extra
  install -d -m 700 "$x"
  ri_write_preseed "$x"
  ri_write_extra_files "$x"
  (cd "$x" && find . | cpio -o -H newc -R 0:0 --quiet | gzip -9) >"$RI_WORK/extra.cpio.gz" || ri_die "打包 preseed 失败"
  # 内核支持多个 cpio 归档首尾相接，后者的文件叠加到 initrd 根目录
  cat "$RI_WORK/dl/initrd.gz" "$RI_WORK/extra.cpio.gz" >"$RI_WORK/initrd.gz"
  cp "$RI_WORK/dl/linux" "$RI_WORK/linux"
  rm -rf "$x" "$RI_WORK/extra.cpio.gz" "$RI_WORK/dl"
  chmod 600 "$RI_WORK/linux" "$RI_WORK/initrd.gz"
}

ri_add_grub_entry() {
  local rel uuid fs pm abs m mods=""
  rel=$(grub-mkrelpath "$RI_WORK") || ri_die "grub-mkrelpath 失败"
  uuid=$(grub-probe --target=fs_uuid "$RI_WORK") || ri_die "grub-probe 失败"
  fs=$(grub-probe --target=fs "$RI_WORK")
  pm=$(grub-probe --target=partmap "$RI_WORK" 2>/dev/null | head -n1)
  abs=$(grub-probe --target=abstraction "$RI_WORK" 2>/dev/null)
  for m in gzio ${pm:+part_$pm} $abs $fs; do mods+="  insmod $m"$'\n'; done
  rm -f "$RI_GRUB_OLD"
  cat >"$RI_GRUB" <<EOF
#!/bin/sh
exec tail -n +3 \$0
menuentry 'Debian 13 Installer (reinstall-debian13.sh)' --id $RI_ENTRY {
${mods}  search --no-floppy --fs-uuid --set=root $uuid
  echo 'Loading Debian 13 installer ...'
  linux $rel/linux auto=true priority=critical
  initrd $rel/initrd.gz
}
EOF
  chmod 755 "$RI_GRUB"
  update-grub &>/dev/null || { rm -f "$RI_GRUB"; ri_die "update-grub 失败"; }
  grep -F -- "--id $RI_ENTRY" /boot/grub/grub.cfg >/dev/null || { rm -f "$RI_GRUB"; update-grub &>/dev/null; ri_die "GRUB 启动项未生成"; }
  grub-reboot "$RI_ENTRY" || ri_die "grub-reboot 失败"
  grub-editenv list 2>/dev/null | grep "next_entry=$RI_ENTRY" >/dev/null || ri_die "设置下次启动项失败"
  ok "已添加 GRUB 启动项，仅下一次启动进入安装器"
}

ri_cancel() {
  title "撤销重装"
  [[ -e $RI_GRUB || -e $RI_GRUB_OLD || -d $RI_WORK ]] || { info "没有待执行的重装"; return; }
  rm -f "$RI_GRUB" "$RI_GRUB_OLD"
  rm -rf "$RI_WORK"
  grub-editenv - unset next_entry 2>/dev/null
  update-grub &>/dev/null
  ok "已撤销重装准备，下次启动仍是当前系统"
}

reinstall_debian13() (
  title "重装为 Debian 13（清空系统盘）"
  ri_preflight
  ri_detect
  ri_collect
  ri_download_installer
  ri_build_initrd
  ri_add_grub_entry
  cat <<EOF

  重启后将自动安装，通常 10～20 分钟（取决于镜像速度），完成后会自动再重启进入新系统。
  过程可在云厂商 VNC 控制台查看；安装器卡在某个问题时也只能在 VNC 里处理。
  新系统登录：ssh -p $SSH_PORT root@<服务器地址>，之后再运行本脚本继续加固。
  若改主意：菜单「撤销重装」或加参数 --reinstall-cancel
EOF
  confirm "现在重启开始重装？" N && { sync; systemctl reboot; }
)

# ---------- 26. 快捷命令 v / sb ----------
# /usr/local/bin/v 是启动器（v.sh，POSIX sh）：每次运行拉取最新版本脚本，网络不通时用本地缓存；
# v nat 直达落地机 / 直连节点。部署节点后另装 sb（= v nat）。
launcher_ok() { grep -Fx "# v-launcher-version: $LAUNCHER_VER" "${1:-$SHORTCUT}" >/dev/null 2>&1; }
launcher_ours() { grep -E 'server-harden.sh 安装|sh.vauntlek.cc 快捷启动器' "$SHORTCUT" >/dev/null 2>&1; }

# sb：本地生成的小启动器，有 v 时等于 v nat，没有 v 时直接跑本地缓存
sb_ours() { grep -F 'sh.vauntlek.cc 快捷命令 sb' "$SB_SHORTCUT" >/dev/null 2>&1; }
sb_script() {
  cat <<EOF
#!/bin/sh
# sb — sh.vauntlek.cc 快捷命令 sb：直达 sing-box 节点管理（= v nat），由 v-core.sh 安装
#   sb          节点管理菜单
#   sb --info   节点链接与客户端配置
[ -x $SHORTCUT ] && exec $SHORTCUT nat "\$@"
case \${1:-} in --info) set -- --landing-info ;; *) set -- --landing ;; esac
[ -s $SCRIPT_CACHE ] || { echo "[✗] 找不到 $SHORTCUT 和 $SCRIPT_CACHE，请重新运行一键脚本" >&2; exit 1; }
exec bash $SCRIPT_CACHE "\$@"
EOF
}
# 已部署 sing-box 节点时安装 / 更新 sb；被其它程序（如别家 sing-box 脚本）占用时不动
ensure_sb() {
  [[ -f $SHORTCUT_DISABLED ]] && return 0
  ld_installed || return 0
  [[ -x $SB_SHORTCUT ]] && sb_ours && [[ $(<"$SB_SHORTCUT") == "$(sb_script)" ]] && return 0
  if [[ -e $SB_SHORTCUT ]] && ! sb_ours; then
    [[ ${1:-} == quiet ]] || warn "$SB_SHORTCUT 已被其它程序占用，未安装快捷命令 sb（可用 v nat）"
    return 0
  fi
  local fresh=1
  [[ -e $SB_SHORTCUT ]] && fresh=0
  if ! (umask 022; sb_script >"$SB_SHORTCUT") || ! chmod 755 "$SB_SHORTCUT"; then
    warn "安装快捷命令 sb 失败"; return 0
  fi
  ((fresh)) && ok "已安装快捷命令：以后在终端输入 ${C_W}sb${C_0} 直达节点管理（sb --info 打印节点链接）"
  return 0
}
sb_remove() { sb_ours && rm -f "$SB_SHORTCUT"; return 0; }

# 首次进入菜单时自动安装；旧版启动器自动升级
ensure_shortcut() {
  [[ -f $SHORTCUT_DISABLED ]] && return 0
  ensure_sb quiet
  launcher_ok && return 0
  if [[ -e $SHORTCUT ]] && ! launcher_ours; then
    warn "$SHORTCUT 已被其它程序占用，未安装快捷命令"; return 1
  fi
  command -v curl >/dev/null || pkg_install curl || return 1
  local tmp fresh=1
  [[ -e $SHORTCUT ]] && fresh=0
  tmp=$(mktemp)
  if curl -fsSL --max-time 10 "$LAUNCHER_URL" -o "$tmp" && launcher_ok "$tmp" && sh -n "$tmp"; then
    install -m 755 "$tmp" "$SHORTCUT"; rm -f "$tmp"
    # 改名前的缓存：新缓存还没有时改名接上（保证升级后断网仍能用），否则直接删
    if [[ -s $SCRIPT_CACHE ]]; then rm -f "$SCRIPT_CACHE_OLD"; else mv -f "$SCRIPT_CACHE_OLD" "$SCRIPT_CACHE" 2>/dev/null; fi
  else
    rm -f "$tmp"; warn "快捷命令下载失败（$LAUNCHER_URL），下次进入菜单再试"; return 1
  fi
  ((fresh)) && ok "已安装快捷命令：以后在终端输入 ${C_W}v${C_0} 即可打开菜单（自动使用最新版；v nat 直达落地机 / 直连节点）"
  return 0
}

shortcut_menu() {
  title "快捷命令 v"
  if [[ -x $SHORTCUT ]] && launcher_ours; then
    ok "已安装：$SHORTCUT（$LAUNCHER_URL）"
    sb_ours && ok "已安装：$SB_SHORTCUT（直达节点管理）"
    confirm "移除快捷命令？" N || return
    sb_remove
    rm -f "$SHORTCUT" "$SCRIPT_CACHE" "$SCRIPT_CACHE_OLD" "$STATE_DIR/nat-node.sh"
    touch "$SHORTCUT_DISABLED"
    ok "已移除（之后不会再自动安装，可在此菜单重新安装）"
  else
    rm -f "$SHORTCUT_DISABLED"
    ensure_shortcut
  fi
}

# ---------- 27. Swap 虚拟内存 ----------
# 只管理本脚本创建的 /swapfile（fstab 行带 server-harden 标记）；分区 swap、云厂商自带的 swap 只计入、不改动。
# 推荐总量按内存定：<2G 为 2 倍（最多 2G），2-8G 与内存相同，>8G 为一半（4-8G）；
# 再受硬盘限制：不超过根分区可用空间的 25%，且至少给系统留 2G。

swap_ours() { grep -E "^${SWAP_FILE}[[:space:]].*server-harden" /etc/fstab >/dev/null 2>&1; }
swap_ours_mb() { swap_ours && [[ -f $SWAP_FILE ]] && echo $(($(stat -c %s "$SWAP_FILE") / 1048576)) || echo 0; }
mem_mb() { awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo; }

# 其它来源的 swap（MB）：分区、zram、别人建的文件
swap_foreign_mb() {
  swapon --show=NAME,SIZE --bytes --noheadings 2>/dev/null |
    awk -v f="$SWAP_FILE" -v ours="$(swap_ours && echo 1)" '!(ours && $1 == f) {s += $2} END {print int(s / 1048576)}'
}

swap_recommend_mb() {
  local mem=$1 want
  if ((mem < 2048)); then want=$((mem * 2)); ((want > 2048)) && want=2048
  elif ((mem <= 8192)); then want=$mem
  else want=$((mem / 2)); ((want < 4096)) && want=4096; ((want > 8192)) && want=8192
  fi
  ((want < 512)) && want=512
  echo "$want"
}

# 硬盘允许的上限（MB）：可用空间（加回将被替换的旧 swap 文件）的 25%，且至少留 2G
swap_disk_cap_mb() {
  local avail cap
  avail=$(df -Pm / | awk 'NR == 2 {print $4}')
  avail=$((avail + $(swap_ours_mb)))
  cap=$((avail / 4))
  ((avail - cap < 2048)) && cap=$((avail - 2048))
  ((cap < 0)) && cap=0
  echo "$cap"
}

swap_show() {
  local mem foreign ours
  mem=$(mem_mb) foreign=$(swap_foreign_mb) ours=$(swap_ours_mb)
  info "内存 ${mem} MB，根分区可用 $(df -Pm / | awk 'NR == 2 {print $4}') MB，swappiness $(sysctl -n vm.swappiness 2>/dev/null)"
  if swapon --show --noheadings 2>/dev/null | grep . >/dev/null; then
    swapon --show=NAME,TYPE,SIZE,USED 2>/dev/null | sed 's/^/    /'
  else
    info "当前没有 swap"
  fi
  ((ours > 0)) && info "其中 $SWAP_FILE（${ours} MB）由本脚本管理"
  ((foreign > 0)) && info "非本脚本的 swap 共 ${foreign} MB，不会改动"
  return 0
}

swap_remove_ours() {
  swap_ours || [[ ! -f $SWAP_FILE ]] || { err "$SWAP_FILE 不是本脚本创建的，未处理"; return 1; }
  if swapon --show=NAME --noheadings 2>/dev/null | grep -qxF "$SWAP_FILE"; then
    local used avail
    used=$(swapon --show=NAME,USED --bytes --noheadings | awk -v f="$SWAP_FILE" '$1 == f {print int($2 / 1048576)}')
    avail=$(awk '/^MemAvailable:/ {print int($2 / 1024)}' /proc/meminfo)
    if ((used + 256 > avail)); then
      err "swap 已用 ${used} MB，可用内存只有 ${avail} MB，现在关闭会触发 OOM，请先释放内存"
      return 1
    fi
    info "关闭 $SWAP_FILE（已用 ${used} MB，回写内存中）..."
    swapoff "$SWAP_FILE" || { err "swapoff 失败"; return 1; }
  fi
  rm -f "$SWAP_FILE"
  sed -i "\|^${SWAP_FILE}[[:space:]].*server-harden|d" /etc/fstab
}

swap_create() {  # MB
  local mb=$1 fs
  swap_remove_ours || return 1
  fs=$(stat -f -c %T / 2>/dev/null)
  case $fs in
    zfs|tmpfs|overlay*|nfs*) err "根分区文件系统是 $fs，不支持 swap 文件"; return 1 ;;
  esac
  info "创建 ${mb} MB 的 $SWAP_FILE（$fs）..."
  : >"$SWAP_FILE" && chmod 600 "$SWAP_FILE"
  # btrfs 上的 swap 文件必须关闭写时复制，且要在写入数据前设置
  [[ $fs == btrfs ]] && chattr +C "$SWAP_FILE" 2>/dev/null
  if ! fallocate -l "${mb}M" "$SWAP_FILE" 2>/dev/null; then
    dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$mb" status=none ||
      { err "写入 swap 文件失败（硬盘空间不足？）"; rm -f "$SWAP_FILE"; return 1; }
  fi
  if ! mkswap "$SWAP_FILE" >/dev/null || ! swapon "$SWAP_FILE" 2>/dev/null; then
    # 部分文件系统不接受 fallocate 预分配的空洞，退回 dd 再试一次
    rm -f "$SWAP_FILE"; : >"$SWAP_FILE"; chmod 600 "$SWAP_FILE"
    [[ $fs == btrfs ]] && chattr +C "$SWAP_FILE" 2>/dev/null
    if ! dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$mb" status=none || ! mkswap "$SWAP_FILE" >/dev/null ||
       ! swapon "$SWAP_FILE"; then
      err "启用 swap 失败（容器虚拟化或文件系统不支持）"; swapoff "$SWAP_FILE" 2>/dev/null; rm -f "$SWAP_FILE"; return 1
    fi
  fi
  echo "$SWAP_FILE none swap sw 0 0  # server-harden" >>/etc/fstab
  # Alpine：fstab 里的 swap 由 OpenRC 的 swap 服务在开机时挂载
  ((IS_ALPINE)) && rc-service --exists swap 2>/dev/null && ! svc_enabled swap && svc_enable swap boot
  ok "已启用 ${mb} MB swap，开机自动挂载"
}

# 小内存机器更依赖 swap 兜底，但仍尽量让进程留在内存里
swap_set_swappiness() {
  local v=$1
  printf '# 由 v（server-harden） 生成\nvm.swappiness = %s\nvm.vfs_cache_pressure = 50\n' "$v" >"$SWAP_SYSCTL"
  sysctl -p "$SWAP_SYSCTL" &>/dev/null && ok "vm.swappiness = $v"
  sysctl_persist
}

swap_auto() {
  local mem want foreign cap mb
  mem=$(mem_mb) foreign=$(swap_foreign_mb)
  want=$(swap_recommend_mb "$mem")
  cap=$(swap_disk_cap_mb)
  mb=$((want - foreign))
  if ((mb <= 0)); then
    ok "已有 ${foreign} MB 非本脚本的 swap，达到推荐的 ${want} MB，无需再建"
    return 0
  fi
  if ((mb > cap)); then
    warn "推荐 ${mb} MB，但硬盘只允许 ${cap} MB（可用空间的 25%，且留 2G 给系统）"
    mb=$cap
  fi
  mb=$((mb / 128 * 128))
  ((mb >= 256)) || { err "硬盘空间不足，至少要能放下 256 MB 的 swap"; return 1; }
  info "内存 ${mem} MB → 推荐 swap 总量 ${want} MB$( ((foreign > 0)) && echo "（已有 ${foreign} MB）")，本次创建 ${mb} MB"
  [[ $(swap_ours_mb) == "$mb" ]] && swapon --show=NAME --noheadings 2>/dev/null | grep -qxF "$SWAP_FILE" &&
    { ok "$SWAP_FILE 已是 ${mb} MB，无需调整"; swap_set_swappiness "$( ((mem < 2048)) && echo 20 || echo 10)"; return 0; }
  confirm "继续？" Y || return 0
  swap_create "$mb" || return 1
  swap_set_swappiness "$( ((mem < 2048)) && echo 20 || echo 10)"
}

swap_custom() {
  local v cap
  cap=$(swap_disk_cap_mb)
  read -rp "swap 文件大小 MB（硬盘建议上限 ${cap}）: " v
  [[ $v =~ ^[0-9]+$ ]] && ((v >= 128)) || { err "请输入不小于 128 的整数"; return 1; }
  local avail=$(( $(df -Pm / | awk 'NR == 2 {print $4}') + $(swap_ours_mb) ))
  ((v + 1024 <= avail)) || { err "根分区可用 ${avail} MB，放不下 ${v} MB 并留 1G 余量"; return 1; }
  ((v > cap)) && { warn "超过建议上限 ${cap} MB"; confirm "仍然创建？" N || return 0; }
  swap_create "$v" || return 1
  swap_set_swappiness "$( (($(mem_mb) < 2048)) && echo 20 || echo 10)"
}

swap_menu() {
  title "Swap 虚拟内存"
  if in_container; then
    warn "容器虚拟化（$(systemd-detect-virt -c 2>/dev/null || echo LXC / OpenVZ)）通常不能自建 swap，由宿主机决定"
  fi
  swap_show
  echo
  ui_item 1 "自动设置（按内存与硬盘空间计算大小）"
  ui_item 2 "自定义大小"
  ui_item 3 "删除本脚本创建的 swap 文件"
  local c
  ui_prompt c
  case $c in
    1) swap_auto ;;
    2) swap_custom ;;
    3)
      if ! swap_ours && [[ ! -f $SWAP_SYSCTL ]]; then info "没有本脚本创建的 swap"; return 0; fi
      confirm "关闭并删除 $SWAP_FILE？" N || return 0
      swap_remove_ours && rm -f "$SWAP_SYSCTL" && sysctl -qw vm.swappiness=60 vm.vfs_cache_pressure=100 &>/dev/null &&
        ok "已删除，swappiness 恢复为 60" ;;
  esac
}

# ---------- 28. 日志大小上限 ----------
# journald 默认最多占日志所在分区的 10%（上限 4G），小硬盘 VPS 上偏大。按分区总大小自动定上限：
# 2%，取 10 MB 的整数倍，限制在 50 MB 到 1 GB 之间（10G 盘约 200 MB，50G 盘 1 GB）。
# 只写自己的 drop-in，删掉它即恢复系统默认。
readonly JD_DROPIN=/etc/systemd/journald.conf.d/90-server-harden.conf

jd_available() { has_systemd && systemctl cat systemd-journald.service &>/dev/null; }

jd_dir() { [[ -d /var/log/journal ]] && echo /var/log/journal || echo /var/log; }

jd_recommend_mb() {
  local total want
  total=$(df -Pm "$(jd_dir)" | awk 'NR == 2 {print $2}')
  want=$((total * 2 / 100 / 10 * 10))
  ((want < 50)) && want=50
  ((want > 1024)) && want=1024
  echo "$want"
}

jd_current() { sed -n 's/^SystemMaxUse=//p' "$JD_DROPIN" 2>/dev/null; }
jd_usage() { journalctl --disk-usage 2>/dev/null | grep -oE '[0-9.]+[BKMGT]' | tail -1; }

jd_show() {
  info "日志分区 $(df -Ph "$(jd_dir)" | awk 'NR == 2 {print $2}')，journald 当前占用 $(jd_usage)"
  if [[ -s $JD_DROPIN ]]; then
    info "上限：$(jd_current)（$JD_DROPIN）"
  else
    info "上限：系统默认（分区的 10%，最多 4G）"
  fi
}

# jd_apply <MB>：写入上限、重启 journald，并立即清理到上限以内
jd_apply() {
  mkdir -p "${JD_DROPIN%/*}"
  cat >"$JD_DROPIN" <<CONF
# 由 v（server-harden） 生成：限制 journald 占用（按硬盘大小自动设定），删除本文件即恢复默认
[Journal]
SystemMaxUse=${1}M
RuntimeMaxUse=$(($1 < 100 ? $1 : 100))M
CONF
  systemctl restart systemd-journald || { err "重启 systemd-journald 失败"; return 1; }
  journalctl --vacuum-size="${1}M" &>/dev/null
  ok "journald 上限 ${1} MB，当前占用 $(jd_usage)"
}

# 向导 / 直接调用：按推荐值设置，不提问
jd_auto() { jd_available || return 0; jd_apply "$(jd_recommend_mb)"; }

jd_menu() {
  title "日志大小上限（journald）"
  if ! jd_available; then
    info "本机没有 systemd-journald（Alpine 等），无需设置"
    return 0
  fi
  jd_show
  local rec c v
  rec=$(jd_recommend_mb)
  echo
  ui_item 1 "按硬盘自动设置（推荐 ${rec} MB）"
  ui_item 2 "自定义上限"
  ui_item 3 "恢复系统默认"
  ui_prompt c
  case $c in
    1) jd_apply "$rec" ;;
    2)
      read -rp "上限 MB（50-4096）[$rec]: " v
      v=${v:-$rec}
      [[ $v =~ ^[0-9]+$ ]] && ((v >= 50 && v <= 4096)) || { err "请输入 50-4096 的整数"; return 1; }
      jd_apply "$v" ;;
    3)
      [[ -f $JD_DROPIN ]] || { info "已经是系统默认"; return 0; }
      rm -f "$JD_DROPIN"
      systemctl restart systemd-journald && ok "已恢复系统默认" ;;
  esac
}
# ---------- 菜单 ----------
# 菜单注册表：主菜单、直达参数、--help 都由它生成，加功能只改这里。
# 每行「编号|直达参数|入口函数|菜单标题|参数说明」，@ 开头的行是分组标题：
#   编号为空 = 只有直达参数；直达参数为空 = 只在菜单里；参数说明为空时用菜单标题
#   菜单编号是对外约定（提示语里会写「菜单 16」），新增项往后排，不要重排
#   菜单标题尽量短（显示宽度 ≤ 22，一个汉字算 2），主菜单要排两列；细节放进子菜单
# 标题里可以写 $(...)：每次显示菜单时现算（如 Alpine 上的附注）
menu_items() {
  cat <<EOF
@SSH
1||change_ssh_port|修改 SSH 端口|
2||add_pubkeys|添加 root 公钥|
3||manage_keys|查看 / 删除公钥|
4||disable_password_login|关闭密码登录|
5||enable_password_login|开启密码登录|
6||ssh_hardening|SSH 加固|
@账户与防护
7||change_root_password|修改 root 密码|
8||setup_fail2ban|Fail2ban 防爆破|
9||f2b_manage|Fail2ban 管理|
10||setup_ufw|UFW 防火墙|
11||ufw_manage|UFW 规则管理|
12||setup_docker_ufw|Docker 与 UFW|
13||setup_auto_updates|自动安全更新|
14||setup_sysctl|内核参数加固|
15||notify_menu|Telegram 通知|
@网络
16||bbr_menu|BBR 拥塞控制|
17|--ipv6|ipv6_menu|IPv4 / IPv6 管理|IPv4 优先 / IPv6 管理
18|--easytier|easytier_menu|EasyTier 组网|EasyTier 私有组网 / 中继管理
19|--xui|xui_menu|3x-ui|3x-ui（Reality，可选 Nginx 伪装站 + 订阅）
20||landing_menu|落地 / 直连 / 中转节点|
|--landing|cli_landing||落地机 / 直连节点（SS-2022 / VLESS-Reality / AnyTLS / Hysteria2），同 v nat
|--landing-info|cli_landing_info||打印节点链接 / 中转机配置，同 v nat --info
|--relay|cli_relay||本机作中转：粘贴上游落地机 ss:// 链接，部署 sing-box 中转
|--route|cli_route||分流：v --route '规则'（在 sh.vauntlek.cc/route 生成），不带规则打开分流管理
@其它
21|--status|security_status|安全状态检查|仅输出安全状态
22||wizard|一键加固向导|
23|--rollback|rollback_menu|回滚 SSH 配置|
@系统
24|--reinstall|reinstall_debian13|重装 Debian 13$( ((IS_ALPINE)) && echo "（不可用）")|重装为 Debian 13（清空系统盘）
25|--reinstall-cancel|ri_cancel|撤销重装|撤销已准备的重装
26||shortcut_menu|快捷命令 v|
27|--swap|swap_menu|Swap 虚拟内存|Swap 虚拟内存（按内存与硬盘自动定大小）
28|--journald|jd_menu|日志大小上限|journald 日志占用上限（按硬盘大小自动设定）
EOF
}

# 主菜单里特别标出的项（新机器从这里开始）
readonly MENU_FEATURED=22

# 直达参数的入口：落地机相关的都顺带装好快捷命令 v
cli_landing() { ensure_shortcut; landing_menu cli; }
cli_landing_info() { ensure_shortcut; ld_ready && ld_show_info; }
cli_relay() { ensure_shortcut; ld_relay_setup; }
cli_route() { ensure_shortcut; if (($#)); then ld_route_add "$*"; else ld_route_menu; fi; }

# menu_rule 宽度：一条暗色分隔线
menu_rule() {
  local line
  printf -v line '%*s' "$1" ''
  echo "${C_D}${line// /─}${C_0}"
}

# menu_render [终端列数]：分组排成两列（放不下时一列），每组标题后接一条分隔线。
# 先算出每行的显示宽度再补空格对齐（中文占 2 列，不能用 printf 的 %-Ns）
menu_render() {
  local cols=${1:-$(term_cols)}
  local num flag fn label help
  local -a g_name=() g_items=() rows=() widths=()
  local g=-1 item_w=0 colw gap=4 two=0 i n w

  # 1. 读注册表，按组收集「编号<TAB>标题」，顺便求最宽的一项
  while IFS='|' read -r num flag fn label help; do
    if [[ $num == @* ]]; then
      g=$((g + 1)); g_name[g]=${num#@}; g_items[g]=""
    elif [[ -n $num ]]; then
      g_items[g]+="$num"$'\t'"$label"$'\n'
      str_width "$label"; ((REPLY + 6 > item_w)) && item_w=$((REPLY + 6))
    fi
  done < <(menu_items)

  # 2. 列宽：两列放得下就两列（左右各留 1 列边距）
  colw=$((item_w + 2))
  # 一列时分组线与头部分隔线同宽（menu 里一列时头部宽 58，窄终端取终端宽）
  if ((2 * colw + gap + 2 <= cols)); then two=1; else colw=$((cols - 2 < 58 ? cols - 2 : 58)); fi

  # 3. 每组渲染成若干行（彩色文本 + 显示宽度），组与组之间空一行
  local -a gl_start=() gl_len=()
  for ((i = 0; i <= g; i++)); do
    gl_start[i]=${#rows[@]}
    str_width "${g_name[i]}"; w=$REPLY
    local rule=""
    ((colw - w - 1 > 0)) && { printf -v rule '%*s' $((colw - w - 1)) ''; rule=${rule// /─}; }
    rows+=("${C_B}${C_W}${g_name[i]}${C_0} ${C_D}${rule}${C_0}"); widths+=("$((w + 1 + ${#rule}))")
    while IFS=$'\t' read -r num label; do
      [[ -n $num ]] || continue
      str_width "$label"; w=$((REPLY + 6))
      if [[ $num == "$MENU_FEATURED" ]]; then
        rows+=("  ${C_Y}$(printf '%2s' "$num")  ${C_W}${label}${C_0}")
      else
        rows+=("  ${C_D}$(printf '%2s' "$num")${C_0}  ${label}")
      fi
      widths+=("$w")
    done <<<"${g_items[i]}"
    gl_len[i]=$((${#rows[@]} - gl_start[i]))
  done

  # 4. 一列：逐组输出
  if ((!two)); then
    for ((i = 0; i <= g; i++)); do
      ((i)) && echo
      for ((n = gl_start[i]; n < gl_start[i] + gl_len[i]; n++)); do echo " ${rows[n]}"; done
    done
    return
  fi

  # 5. 两列：找一个分界组，让左右两列行数（含组间空行）最接近
  local total=0 best=1 bestdiff=999999 left=0 right d
  for ((i = 0; i <= g; i++)); do total=$((total + gl_len[i] + 1)); done
  for ((i = 0; i < g; i++)); do
    left=$((left + gl_len[i] + 1)); right=$((total - left))
    d=$((left - right)); ((d < 0)) && d=$((-d))
    ((d < bestdiff)) && { bestdiff=$d; best=$((i + 1)); }
  done
  # 两列各自的行（空串表示空行）
  local -a L=() LW=() R=() RW=()
  for ((i = 0; i <= g; i++)); do
    for ((n = gl_start[i]; n < gl_start[i] + gl_len[i]; n++)); do
      if ((i < best)); then L+=("${rows[n]}"); LW+=("${widths[n]}"); else R+=("${rows[n]}"); RW+=("${widths[n]}"); fi
    done
    if ((i < best - 1)); then L+=(""); LW+=(0); elif ((i >= best && i < g)); then R+=(""); RW+=(0); fi
  done
  local max=$((${#L[@]} > ${#R[@]} ? ${#L[@]} : ${#R[@]})) pad
  for ((n = 0; n < max; n++)); do
    printf -v pad '%*s' $((colw - ${LW[n]:-0} + gap)) ''
    if [[ -n ${R[n]:-} ]]; then echo " ${L[n]:-}${pad}${R[n]}"; else echo " ${L[n]:-}"; fi
  done
}

# menu_status 变量1 变量2：SSH 状态行（按安全程度上色）；比 $MENU_WIDTH 宽时拆成两行，第二行放变量2
menu_status() {
  local pa pr keys ports p1 p2 w1 w2
  case $(sshd_get passwordauthentication) in
    no) pa="${C_G}关${C_0}" ;; yes) pa="${C_Y}开${C_0}" ;; *) pa="${C_D}未知${C_0}" ;;
  esac
  case $(sshd_get permitrootlogin) in
    no) pr="${C_G}禁止${C_0}" ;;
    prohibit-password|without-password) pr="${C_G}仅密钥${C_0}" ;;
    forced-commands-only) pr="${C_G}仅限命令${C_0}" ;;
    yes) pr="${C_Y}允许密码${C_0}" ;;
    *) pr="${C_D}未知${C_0}" ;;
  esac
  keys=$(key_count)
  ((keys > 0)) && keys="${C_G}${keys}${C_0}" || keys="${C_R}0${C_0}"
  ports=$(ssh_ports | paste -sd' ')
  p1="${C_D}SSH 端口${C_0} ${C_W}${ports}${C_0}   ${C_D}密码登录${C_0} $pa"
  p2="${C_D}root 登录${C_0} $pr   ${C_D}公钥${C_0} $keys"
  str_width "$(menu_strip "$p1")"; w1=$REPLY
  str_width "$(menu_strip "$p2")"; w2=$REPLY
  if ((w1 + 3 + w2 <= ${MENU_WIDTH:-80})); then
    printf -v "$1" '%s' "$p1   $p2"; printf -v "$2" '%s' ""
  else
    printf -v "$1" '%s' "$p1"; printf -v "$2" '%s' "$p2"
  fi
}

# 去掉颜色码（量宽度用）
menu_strip() { sed 's/\x1b\[[0-9;]*m//g' <<<"$1"; }

# 菜单头：标题 + 主机 / 系统，SSH 状态按安全程度上色
menu_header() {
  local cols=${1:-$(term_cols)} width=$2
  local left right lw rw pad host
  host=$(hostname 2>/dev/null || echo "?")
  left="${C_W}v${C_0} ${C_B}服务器工具箱${C_0} ${C_D}${SCRIPT_VERSION}${C_0}"
  str_width "v 服务器工具箱 $SCRIPT_VERSION"; lw=$REPLY
  right="${C_D}${host} · ${OS_DESC}${C_0}"
  str_width "$host · $OS_DESC"; rw=$REPLY
  if ((lw + rw + 3 <= width)); then
    printf -v pad '%*s' $((width - lw - rw)) ''
    echo " ${left}${pad}${right}"
  else
    echo " ${left}"; echo " ${right}"
  fi
  echo " $(menu_rule "$width")"

  local a b
  menu_status a b
  if [[ -n $b ]]; then echo " $a"; echo " $b"; else echo " $a"; fi
  [[ -e $RI_GRUB ]] && echo " ${C_R}已准备重装：下次重启将清空系统盘（菜单 25 撤销）${C_0}"
  return 0
}

# menu_lookup 编号|直达参数 → 入口函数名
menu_lookup() {
  local num flag fn label help
  while IFS='|' read -r num flag fn label help; do
    [[ $num == @* ]] && continue
    if [[ $1 == --* && $flag == "$1" ]] || [[ $1 != --* && -n $num && $num == "$1" ]]; then
      echo "$fn"; return 0
    fi
  done < <(menu_items)
  return 1
}

menu_help() {
  local num flag fn label help
  echo "用法：bash v-core.sh [选项]，或 v [选项]（Debian / Ubuntu / Alpine）"
  echo "  （无参数）           交互菜单"
  while IFS='|' read -r num flag fn label help; do
    [[ -n $flag ]] && printf '  %-20s %s\n' "$flag" "${help:-$label}"
  done < <(menu_items)
  return 0
}

menu() {
  ensure_shortcut && sleep 1
  local c fn cols body width
  while :; do
    clear 2>/dev/null || true
    cols=$(term_cols)
    body=$(menu_render "$cols")
    # 头部、状态行和分隔线与菜单主体同宽（量最宽的一行）；一列时放宽到状态行能排一行的宽度，但不超过终端
    width=$(menu_strip "$body" | while IFS= read -r l; do str_width "$l"; echo "$REPLY"; done | sort -n | tail -1)
    width=$((width - 1))
    ((width < 58)) && width=58
    ((width > cols - 2)) && width=$((cols - 2))
    MENU_WIDTH=$width
    menu_header "$cols" "$width"
    echo
    echo "$body"
    echo
    echo " $(menu_rule "$width")"
    echo "   ${C_D} 0${C_0}  退出      ${C_D}直达参数：v --help${C_0}"
    read -rp " ${C_B}›${C_0} 请选择: " c || exit 0
    case $c in
      0|q) exit 0 ;;
      "") continue ;;
    esac
    # 提示符里只认编号（直达参数走命令行）
    [[ $c =~ ^[0-9]+$ ]] && fn=$(menu_lookup "$c") || continue
    # 自带循环的子菜单（设 MENU_SUBLOOP=1）退出时已经停过，不再多按一次回车
    MENU_SUBLOOP=0
    "$fn"
    ((MENU_SUBLOOP)) || pause
  done
}
main() {
  require_root
  check_os
  local fn
  case ${1:-} in
    "") menu ;;
    -h|--help) menu_help ;;
    --*)
      fn=$(menu_lookup "$1") || { err "未知参数：$1（v --help 查看）"; exit 1; }
      "$fn" "${@:2}"
      ;;
    *) err "未知参数：$1（v --help 查看）"; exit 1 ;;
  esac
}

# 测试时 source 本文件只加载函数，不进入菜单
[[ ${V_CORE_NO_MAIN:-0} == 1 ]] || main "$@"
