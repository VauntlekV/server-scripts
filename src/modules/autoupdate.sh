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

