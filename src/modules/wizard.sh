# ---------- 22. 一键加固 ----------
wizard() {
  title "一键加固向导"
  cat <<'EOF'
  步骤：添加公钥 → 改 SSH 端口 → 关闭密码登录 → SSH 加固 → (登录确认)
        → Fail2ban → UFW → 自动更新 → sysctl → Swap → 日志上限 → 修改 root 密码 → 登录通知
  每一步都可跳过；SSH 相关修改合并为一次重启 + 一次登录确认。
EOF
  confirm "开始？" Y || return

  if (($(key_count) == 0)); then
    warn "root 还没有公钥"
    add_pubkeys
  elif confirm "root 已有 $(key_count) 个公钥，是否再添加？" N; then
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
    if ! [[ $new =~ ^[0-9]+$ ]] || ((new < 1 || new > 65535)) || port_used_by_other "$new"; then
      err "端口无效或被占用，跳过改端口"; new=""
    fi
  fi
  if ((have_key)); then
    confirm "关闭密码登录（仅允许密钥）？" Y && do_pwd=1
  else
    warn "没有公钥，跳过关闭密码登录"
  fi
  confirm "应用 SSH 加固参数？" Y && do_hard=1

  if [[ -n $new || $do_pwd == 1 || $do_hard == 1 ]]; then
    txn_begin
    if [[ -n $new ]]; then
      comment_foreign_ports; set_opt Port "$new"; fw_allow_port "$new"
      warn "如有云厂商安全组，请现在放行 TCP $new"
    fi
    ((do_pwd)) && stage_disable_password
    ((do_hard)) && stage_ssh_hardening
    if ! txn_apply 1; then
      err "SSH 修改未保留，向导终止（其余步骤未执行）"; return 1
    fi
    [[ -n $new ]] && f2b_sync_port
  fi

  confirm "安装 Fail2ban？" Y && setup_fail2ban
  confirm "配置 UFW 防火墙？" Y && setup_ufw
  if [[ -n $new ]] && ufw_active; then
    for p in $cur; do
      [[ $p != "$new" ]] && confirm "从 UFW 删除旧 SSH 端口 $p？" Y && fw_remove_port "$p"
    done
  fi
  confirm "开启自动安全更新？" Y && setup_auto_updates
  confirm "内核网络参数加固？" Y && setup_sysctl
  if ! in_container && ! swapon --show --noheadings 2>/dev/null | grep . >/dev/null; then
    confirm "没有 Swap，按内存与硬盘自动创建？" Y && swap_auto
  fi
  if jd_available && [[ ! -s $JD_DROPIN ]]; then
    confirm "按硬盘大小限制系统日志（journald）占用，约 $(jd_recommend_mb) MB？" Y && jd_auto
  fi
  confirm "修改 root 密码？" Y && change_root_password
  confirm "配置 Telegram 通知（SSH 登录 / 异常告警 / 开机 / 每日摘要）？" N && notify_menu
  security_status
}

