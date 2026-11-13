# ---------- 菜单 ----------
menu() {
  ensure_shortcut && sleep 1
  while :; do
    clear 2>/dev/null || true
    cat <<EOF
${C_W}v · 服务器工具箱 $SCRIPT_VERSION${C_0}  $OS_DESC$([[ -e $RI_GRUB ]] && printf '  %s' "${C_R}[已准备重装，下次重启将清空系统盘]${C_0}")
SSH 端口：$(ssh_ports | paste -sd' ')  密码登录：$(sshd_get passwordauthentication)  root 登录：$(sshd_get permitrootlogin)  root 公钥：$(key_count)

 ${C_B}SSH${C_0}
   1) 修改 SSH 端口
   2) 添加 root 公钥（粘贴 / GitHub 导入）
   3) 查看 / 删除 root 公钥
   4) 关闭密码登录（仅密钥）
   5) 重新开启密码登录
   6) SSH 加固（尝试次数、超时、弱算法等）
 ${C_B}账户与防护${C_0}
   7) 修改 root 密码
   8) Fail2ban 防爆破（安装 / 重新配置）
   9) Fail2ban 管理（封禁列表、解封、失败来源）
  10) UFW 防火墙（初始化）
  11) UFW 规则管理（端口、IP 白/黑名单）
  12) Docker 端口绕过 UFW 修复 / 开放容器端口
  13) 自动安全更新$( ((IS_ALPINE)) && echo "（apk upgrade）")
  14) 内核网络参数加固
  15) Telegram 通知（SSH 登录 / 异常告警 / 开机 / 每日摘要）
 ${C_B}网络${C_0}
  16) BBR 拥塞控制
  17) IPv4 优先 / IPv6 管理$( ((IS_ALPINE)) && echo "（musl 不支持 IPv4 优先，可禁用 IPv6）")
  18) EasyTier 私有组网 / 中继
  19) Nginx + 3x-ui（Reality 伪装站 + 订阅）
  20) 落地机 / 直连 / 中转节点（SS-2022 / VLESS-Reality / AnyTLS / Hysteria2，NAT 端口映射，端口跳跃）
 ${C_B}其它${C_0}
  21) 安全状态检查
  22) 一键加固向导
  23) 回滚 SSH 配置
 ${C_B}系统${C_0}
  24) 重装为 Debian 13（清空系统盘）$( ((IS_ALPINE)) && echo "（仅 Debian / Ubuntu）")
  25) 撤销已准备的重装
  26) 快捷命令 v（重新安装 / 移除）
  27) Swap 虚拟内存（按内存与硬盘自动定大小）
   0) 退出
EOF
    local c
    read -rp "请选择: " c || exit 0
    case $c in
      1) change_ssh_port ;;
      2) add_pubkeys ;;
      3) manage_keys ;;
      4) disable_password_login ;;
      5) enable_password_login ;;
      6) ssh_hardening ;;
      7) change_root_password ;;
      8) setup_fail2ban ;;
      9) f2b_manage ;;
      10) setup_ufw ;;
      11) ufw_manage ;;
      12) setup_docker_ufw ;;
      13) setup_auto_updates ;;
      14) setup_sysctl ;;
      15) notify_menu ;;
      16) bbr_menu ;;
      17) ipv6_menu ;;
      18) easytier_menu ;;
      19) xui_menu ;;
      20) landing_menu ;;
      21) security_status ;;
      22) wizard ;;
      23) rollback_menu ;;
      24) reinstall_debian13 ;;
      25) ri_cancel ;;
      26) shortcut_menu ;;
      27) swap_menu ;;
      0|q) exit 0 ;;
      *) continue ;;
    esac
    pause
  done
}

