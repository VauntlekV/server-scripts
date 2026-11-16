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
    [[ -n $sudoers ]] && { warn "  $g 组有成员：$sudoers"; others=1; }
  done
  [[ -n $others ]] || ok "  sudo 组无其他成员"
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
    ok "  自动更新已开启"
  else warn "  自动更新未开启"; fi
  [[ -f $SYSCTL_FILE ]] && ok "  sysctl 加固已应用" || warn "  sysctl 未加固"
  if command -v docker >/dev/null; then
    docker_ufw_enabled && ok "  Docker 端口已受 UFW 管控" || warn "  Docker 端口绕过了 UFW"
  fi
  if notify_enabled; then
    notify_load
    ok "  Telegram 通知已启用"
  else info "  Telegram 通知未启用"; fi
  [[ -f /var/run/reboot-required ]] && warn "  有更新需要重启生效"
  info "  拥塞控制：$(cc_now)$([[ -n $(bbr_profile) ]] && echo "（$(bbr_profile_name "$(bbr_profile)")）")"
  local sw_mb
  sw_mb=$(awk '/^SwapTotal:/ {print int($2 / 1024)}' /proc/meminfo)
  if ((sw_mb > 0)); then info "  Swap ${sw_mb} MB"
  else warn "  没有 Swap（菜单 27）"; fi
  if ! v6_stack || v6_disabled; then info "  IPv6 已禁用"
  else info "  IPv6 已启用"; fi
  if ((IS_ALPINE)) && grep -q '# server-harden:' "$CRONTAB" 2>/dev/null && ! pidof crond &>/dev/null; then
    warn "  crond 未运行，定时任务不会执行"
  fi
  if et_installed; then
    et_load
    et_active && ok "  EasyTier 运行中" || warn "  EasyTier 已安装但未运行"
  fi
  if ld_installed; then
    ld_load
    ld_active && ok "  sing-box 节点运行中" || warn "  sing-box 节点未运行"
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
    info "  没有系统日志，无法统计 SSH 登录"
  fi
  echo "${C_W}监听端口${C_0}"
  ss -Htulnp 2>/dev/null | awk '{split($5,a,":"); printf "    %-4s %-28s %s\n", $1, $5, $7}' | sort -u
}

