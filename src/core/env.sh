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
# 日志、定时任务（自动更新、每日摘要、规则库更新）、推送里的时间都按系统时区，不再单独设时区。
# 首次运行时问一次（回车 = 新加坡），答过记在 $TZ_MARK，以后不再询问、也不再改动；
# 之后要换时区用 timedatectl set-timezone，想重新选就删掉 $TZ_MARK
readonly TZ_DEFAULT=Asia/Singapore
readonly TZ_MARK=$STATE_DIR/timezone
# 常用时区：「名称|时区」，第一项是默认值
readonly TZ_CHOICES=("新加坡|Asia/Singapore" "北京时间|Asia/Shanghai" "香港|Asia/Hong_Kong" "东京|Asia/Tokyo"
  "洛杉矶|America/Los_Angeles" "纽约|America/New_York" "法兰克福|Europe/Berlin" "UTC|UTC")
tz_current() {
  local t
  t=$(timedatectl show -p Timezone --value 2>/dev/null)
  [[ -n $t ]] || { t=$(readlink /etc/localtime 2>/dev/null); [[ $t == *zoneinfo/* ]] && t=${t#*zoneinfo/} || t=""; }
  [[ -n $t ]] || t=$(cat /etc/timezone 2>/dev/null)
  echo "${t:-UTC}"
}
# 时区名合法且本机有（只认「区域/城市」这类字符，挡掉 ../ 之类）
tz_valid() { [[ $1 =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ && -f /usr/share/zoneinfo/$1 ]]; }
# 能在终端里问（被别的脚本调用、输入重定向时不问）
tz_interactive() { [[ -t 0 ]]; }
# 本机跑过旧版：状态目录里除了刚建的空 backups 还有别的（旧版每次运行都把时区强制设成新加坡）
tz_legacy() { [[ -n $(find "$STATE_DIR" -mindepth 1 ! -path "$BACKUP_DIR" -print -quit 2>/dev/null) ]]; }

# tz_set 时区：设系统时区，重启只在启动时读时区的服务；设不上返回 1
tz_set() {
  local s
  # 容器里 timedatectl 常用不了，直接换 /etc/localtime
  if ! { has_systemd && timedatectl set-timezone "$1" 2>/dev/null; }; then
    ln -sf "/usr/share/zoneinfo/$1" /etc/localtime || return 1
  fi
  [[ -f /etc/timezone || $IS_ALPINE == 1 ]] && echo "$1" >/etc/timezone
  ok "系统时区已设为 $1（UTC$(date +%:z)）"
  # 这些服务启动时读一次时区：重启后日志时间、cron 触发时间、fail2ban 解析日志才按新时区
  for s in cron crond rsyslog fail2ban; do svc_active "$s" && svc_restart "$s" &>/dev/null; done
  # Xray 按进程启动时的时区写访问日志、跑规则库更新：不重启的话滥用监控按新时区解析会差几个小时
  if svc_active x-ui; then
    svc_restart x-ui &>/dev/null && info "x-ui 已重启（按新时区记日志，代理连接断开几秒）"
  fi
  return 0
}

# 首次运行时选系统时区。已选过直接返回；非交互运行（stdin 不是终端）不问，下次交互运行再问
tz_ensure() {
  [[ -f $TZ_MARK ]] && return 0
  local cur c tz i keep=$((${#TZ_CHOICES[@]} + 1))
  cur=$(tz_current)
  # 旧版已经设好新加坡的机器：直接记下，不再打扰
  if [[ $cur == "$TZ_DEFAULT" ]] && tz_legacy; then echo "$cur" >"$TZ_MARK"; return 0; fi
  tz_interactive || return 0
  [[ -d /usr/share/zoneinfo ]] || pkg_install tzdata >/dev/null   # 装不上时只能保持当前
  title "系统时区（只问这一次）"
  echo "  日志、定时任务（自动更新、每日摘要、规则库更新）和通知里的时间都按它"
  for i in "${!TZ_CHOICES[@]}"; do ui_item $((i + 1)) "${TZ_CHOICES[i]%%|*}（${TZ_CHOICES[i]#*|}）"; done
  ui_item "$keep" "保持当前（$cur）"
  while :; do
    ui_prompt c "选择编号或输入时区名，如 Europe/Paris（回车 = 新加坡）" || return 0
    if [[ -z $c ]]; then tz=$TZ_DEFAULT
    elif [[ $c == "$keep" ]]; then tz=$cur
    elif [[ $c =~ ^[1-9][0-9]*$ ]] && ((c <= ${#TZ_CHOICES[@]})); then tz=${TZ_CHOICES[c - 1]#*|}
    else tz=$c
    fi
    [[ $tz == "$cur" ]] || tz_valid "$tz" && break
    err "没有这个时区：$tz"
  done
  if [[ $tz == "$cur" ]]; then
    ok "系统时区保持 $cur"
  elif ! tz_set "$tz"; then
    warn "设置失败，系统时区保持 $cur（以后可用 timedatectl set-timezone 手动改）"
  fi
  echo "$tz" >"$TZ_MARK"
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

