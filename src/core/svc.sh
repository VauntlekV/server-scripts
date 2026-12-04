# ---------- 服务（systemd / OpenRC 通用） ----------
# 服务名同 systemd 单元名（不带 .service）；OpenRC 的 ssh 服务叫 sshd
ssh_svc() { if ((IS_ALPINE)); then echo sshd; else echo ssh; fi; }
svc_managed_by_vkit() { grep -E '^# 由 vkit (生成|安装)|server-harden' "$1" >/dev/null; }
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
  else
    # 一个 syslog 文件都没有时，无参 cat 会去读 stdin 卡住
    local files
    files=$(syslog_files)
    [[ -n $files ]] && cat $files 2>/dev/null | grep -E "[ /]$1(\[[0-9]+\])?: " | tail -n "$2"
  fi
}
svc_pid() {
  if has_systemd; then systemctl show -p MainPID --value "$1" 2>/dev/null
  else pidof -s "${2:-$1}" 2>/dev/null; fi
}

