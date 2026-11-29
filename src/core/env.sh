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
          warn "$OS_DESC 未经测试"
          confirm "继续？" N || exit 1
        else
          err "只支持 Debian / Ubuntu / Alpine"; exit 1
        fi ;;
    esac
  fi
  if ! command -v sshd >/dev/null && [[ ! -x /usr/sbin/sshd ]]; then
    if ((IS_ALPINE)); then
      err "需要 OpenSSH（dropbear 不支持），在控制台执行："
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
  info "安装 ${need[*]} ..."
  apk add --no-cache -q "${need[@]}" >/dev/null ||
    { err "apk 安装失败"; return 1; }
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
        libnginx-mod-stream) p=nginx-mod-stream ;;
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

# ---------- 系统时区 ----------
# 服务器统一用新加坡时区：日志、定时任务（自动更新、每日摘要、规则库更新）、推送里的时间都按系统时间，不再单独设时区
readonly SYS_TZ=Asia/Singapore
tz_current() {
  local t
  t=$(timedatectl show -p Timezone --value 2>/dev/null)
  [[ -n $t ]] || { t=$(readlink /etc/localtime 2>/dev/null); [[ $t == *zoneinfo/* ]] && t=${t#*zoneinfo/} || t=""; }
  [[ -n $t ]] || t=$(cat /etc/timezone 2>/dev/null)
  echo "${t:-UTC}"
}
# 每次启动脚本时检查，已是 $SYS_TZ 就跳过；设不上只提示，不中断
tz_ensure() {
  local s
  [[ $(tz_current) == "$SYS_TZ" ]] && return 0
  [[ -f /usr/share/zoneinfo/$SYS_TZ ]] || pkg_install tzdata >/dev/null ||
    { warn "装不上 tzdata，系统时区保持 $(tz_current)"; return 0; }
  # 容器里 timedatectl 常用不了，直接换 /etc/localtime
  if ! { has_systemd && timedatectl set-timezone "$SYS_TZ" 2>/dev/null; }; then
    ln -sf "/usr/share/zoneinfo/$SYS_TZ" /etc/localtime || { warn "设置系统时区失败，保持 $(tz_current)"; return 0; }
  fi
  [[ -f /etc/timezone || $IS_ALPINE == 1 ]] && echo "$SYS_TZ" >/etc/timezone
  ok "系统时区已设为 $SYS_TZ（UTC$(date +%:z)）"
  # 这些服务启动时读一次时区：重启后日志时间、cron 触发时间、fail2ban 解析日志才按新时区
  for s in cron crond rsyslog fail2ban; do svc_active "$s" && svc_restart "$s" &>/dev/null; done
  # Xray 按进程启动时的时区写访问日志、跑规则库更新：不重启的话滥用监控按新时区解析会差几个小时
  if svc_active x-ui; then
    svc_restart x-ui &>/dev/null && info "x-ui 已重启（按新时区记日志，代理连接断开几秒）"
  fi
  return 0
}

# 旧版生成的定时器写了时区（OnCalendar=*-*-* HH:MM:00 Asia/xxx）：去掉，改按系统时区
tz_migrate_timers() {
  has_systemd || return 0
  local f d=/etc/systemd/system changed=0
  for f in "$d/apt-daily-upgrade.timer.d/server-harden.conf" "$d/apt-daily.timer.d/server-harden.conf" \
    "$d/server-harden-reboot.timer" "$d/$NOTIFY_DAILY_UNIT.timer" "$d/landing-rules-update.timer"; do
    [[ -f $f ]] && grep -qE '^OnCalendar=\*-\*-\* [0-9:]+ [^ ]+$' "$f" || continue
    sed -i -E 's/^(OnCalendar=\*-\*-\* [0-9:]+) [^ ]+$/\1/; s/（([0-9:]+) [A-Za-z0-9_\/+-]+）/（\1）/' "$f"
    changed=1
  done
  ((changed)) || return 0
  systemctl daemon-reload
  systemctl try-restart apt-daily.timer apt-daily-upgrade.timer server-harden-reboot.timer \
    "$NOTIFY_DAILY_UNIT.timer" landing-rules-update.timer &>/dev/null
  return 0
}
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

