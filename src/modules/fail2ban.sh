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

