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

