# ---------- 22. 一键加固 ----------
wizard() {
  title "一键加固向导"
  echo "  公钥 → SSH → Fail2ban → UFW → 自动更新 → 内核参数 → Swap → 日志 → 密码 → 通知，每步可跳过"
  confirm "开始？" Y || return

  if (($(key_count) == 0)); then
    warn "root 还没有公钥"
    add_pubkeys
  elif confirm "已有 $(key_count) 个公钥，再添加？" N; then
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
    if ! [[ $new =~ ^[1-9][0-9]*$ ]] || ((new < 1 || new > 65535)) || port_used_by_other "$new"; then
      err "端口无效或被占用，跳过"; new=""
    fi
  fi
  if ((have_key)); then
    confirm "关闭密码登录？" Y && do_pwd=1
  else
    warn "没有公钥，跳过关闭密码登录"
  fi
  confirm "应用 SSH 加固参数？" Y && do_hard=1

  if [[ -n $new || $do_pwd == 1 || $do_hard == 1 ]]; then
    txn_begin
    if [[ -n $new ]]; then
      comment_foreign_ports; set_opt Port "$new"; fw_allow_port "$new"
      warn "安全组记得放行 TCP $new"
    fi
    ((do_pwd)) && stage_disable_password
    ((do_hard)) && stage_ssh_hardening
    if ! txn_apply 1; then
      err "SSH 修改未保留，向导终止"; return 1
    fi
    [[ -n $new ]] && f2b_sync_port
  fi

  confirm "安装 Fail2ban？" Y && setup_fail2ban
  confirm "配置 UFW 防火墙？" Y && setup_ufw
  if [[ -n $new ]] && ufw_active; then
    for p in $cur; do
      [[ $p != "$new" ]] && confirm "关闭旧端口 $p？" Y && fw_remove_port "$p"
    done
  fi
  confirm "开启自动安全更新？" Y && setup_auto_updates
  confirm "加固内核参数？" Y && setup_sysctl
  if ! in_container && ! swapon --show --noheadings 2>/dev/null | grep . >/dev/null; then
    confirm "创建 Swap？" Y && swap_auto
  fi
  if jd_available && [[ ! -s $JD_DROPIN ]]; then
    confirm "限制日志大小为 $(jd_recommend_mb) MB？" Y && jd_auto
  fi
  confirm "修改 root 密码？" Y && change_root_password
  confirm "配置 Telegram 通知？" N && notify_menu
  security_status
}

