# ---------- 备份 / 事务 / 回滚 ----------
snapshot() {
  local f
  f="$BACKUP_DIR/ssh-$(date +%Y%m%d-%H%M%S-%N).tar.gz"
  # 没有 sshd_config.d 时 tar 返回非 0 但包是好的：不看退出码，看包里有没有 sshd_config
  tar -czpf "$f" -C / etc/ssh/sshd_config etc/ssh/sshd_config.d 2>/dev/null
  if ! snapshot_ok "$f"; then
    rm -f "$f"; err "备份 SSH 配置失败（磁盘满？），本次改动无法自动回滚" >&2; return 1
  fi
  echo "$f"
}
snapshot_ok() { tar -tzf "$1" etc/ssh/sshd_config &>/dev/null; }

# 先验包再删 sshd_config.d：包坏了不能把现有配置清空
restore_files() {
  [[ -f $1 ]] || { err "备份不存在：$1"; return 1; }
  snapshot_ok "$1" || { err "备份已损坏，未还原：$1"; return 1; }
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
    info "已从 ssh.socket 切换到 ssh.service"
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
    restore_files "$backup" && warn "已还原配置"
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
        /bin/bash -c "tar -tzf '$backup' >/dev/null && rm -rf '$SSHD_DIR' && tar -xzpf '$backup' -C / && systemctl restart ssh"; then
      timer=1
    fi
  elif command -v setsid >/dev/null; then
    rollback_bg_stop
    setsid sh -c "sleep $ROLLBACK_SECS; rm -f '$ROLLBACK_PID'; tar -tzf '$backup' >/dev/null && rm -rf '$SSHD_DIR' && tar -xzpf '$backup' -C / && $(restart_ssh_cmd)" \
      </dev/null &>/dev/null &
    echo $! >"$ROLLBACK_PID" && timer=2
  fi
  echo
  warn "${C_W}别关当前窗口！${C_0}另开终端测试登录："
  echo "      ssh -p $port root@<服务器地址>"
  if ((timer)); then
    warn "${ROLLBACK_SECS} 秒内不确认将自动回滚"
  else
    warn "超时不确认将自动回滚"
  fi
  read -rt $((ROLLBACK_SECS - 5)) -p "新终端登录成功后输入 yes 保留配置: " ans || ans=""
  if [[ $ans == yes ]]; then
    ((timer == 1)) && systemctl stop "$ROLLBACK_UNIT.timer" &>/dev/null
    ((timer == 2)) && rollback_bg_stop
    ok "已确认"
    return 0
  fi
  echo
  ((timer == 1)) && systemctl stop "$ROLLBACK_UNIT.timer" &>/dev/null
  ((timer == 2)) && rollback_bg_stop
  restore_files "$backup" && restart_ssh
  warn "未确认，已回滚"
  return 1
}

rollback_menu() {
  title "回滚 SSH 配置"
  local list=() i n
  mapfile -t list < <(ls -1t "$BACKUP_DIR"/ssh-*.tar.gz 2>/dev/null)
  ((${#list[@]})) || { warn "没有备份"; return; }
  for i in "${!list[@]}"; do
    ui_item $((i + 1)) "$(basename "${list[$i]}")$([[ $i -eq $((${#list[@]} - 1)) ]] && echo '（最早的原始配置）')"
  done
  ui_prompt n "选择要还原的备份编号（回车取消）"
  [[ $n =~ ^[1-9][0-9]*$ ]] && ((n >= 1 && n <= ${#list[@]})) || return
  TXN_BACKUP=$(snapshot) || return   # 回滚本身也可再回滚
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

