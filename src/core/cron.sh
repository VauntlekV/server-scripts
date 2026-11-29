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

# cron_daily_at HH:MM 命令：每天按系统时区（$SYS_TZ）的 HH:MM 执行
cron_daily_at() { echo "$((10#${1#*:})) $((10#${1%%:*})) * * * $2"; }
