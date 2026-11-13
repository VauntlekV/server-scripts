# ---------- 菜单 ----------
# 菜单注册表：主菜单、直达参数、--help 都由它生成，加功能只改这里。
# 每行「编号|直达参数|入口函数|菜单标题|参数说明」，@ 开头的行是分组标题：
#   编号为空 = 只有直达参数；直达参数为空 = 只在菜单里；参数说明为空时用菜单标题
#   菜单编号是对外约定（提示语里会写「菜单 16」），新增项往后排，不要重排
# 标题里可以写 $(...)：每次显示菜单时现算（如 Alpine 上的附注）
menu_items() {
  cat <<EOF
@SSH
1||change_ssh_port|修改 SSH 端口|
2||add_pubkeys|添加 root 公钥（粘贴 / GitHub 导入）|
3||manage_keys|查看 / 删除 root 公钥|
4||disable_password_login|关闭密码登录（仅密钥）|
5||enable_password_login|重新开启密码登录|
6||ssh_hardening|SSH 加固（尝试次数、超时、弱算法等）|
@账户与防护
7||change_root_password|修改 root 密码|
8||setup_fail2ban|Fail2ban 防爆破（安装 / 重新配置）|
9||f2b_manage|Fail2ban 管理（封禁列表、解封、失败来源）|
10||setup_ufw|UFW 防火墙（初始化）|
11||ufw_manage|UFW 规则管理（端口、IP 白/黑名单）|
12||setup_docker_ufw|Docker 端口绕过 UFW 修复 / 开放容器端口|
13||setup_auto_updates|自动安全更新$( ((IS_ALPINE)) && echo "（apk upgrade）")|
14||setup_sysctl|内核网络参数加固|
15||notify_menu|Telegram 通知（SSH 登录 / 异常告警 / 开机 / 每日摘要）|
@网络
16||bbr_menu|BBR 拥塞控制|
17|--ipv6|ipv6_menu|IPv4 优先 / IPv6 管理$( ((IS_ALPINE)) && echo "（musl 不支持 IPv4 优先，可禁用 IPv6）")|IPv4 优先 / IPv6 管理
18|--easytier|easytier_menu|EasyTier 私有组网 / 中继|EasyTier 私有组网 / 中继管理
19|--xui|xui_menu|Nginx + 3x-ui（Reality 伪装站 + 订阅）|
20||landing_menu|落地机 / 直连 / 中转节点（SS-2022 / VLESS-Reality / AnyTLS / Hysteria2，NAT 端口映射，端口跳跃）|
|--landing|cli_landing||落地机 / 直连节点（SS-2022 / VLESS-Reality / AnyTLS / Hysteria2），同 v nat
|--landing-info|cli_landing_info||打印节点链接 / 中转机配置，同 v nat --info
|--relay|cli_relay||本机作中转：粘贴上游落地机 ss:// 链接，部署 sing-box 中转
@其它
21|--status|security_status|安全状态检查|仅输出安全状态
22||wizard|一键加固向导|
23|--rollback|rollback_menu|回滚 SSH 配置|
@系统
24|--reinstall|reinstall_debian13|重装为 Debian 13（清空系统盘）$( ((IS_ALPINE)) && echo "（仅 Debian / Ubuntu）")|重装为 Debian 13（清空系统盘）
25|--reinstall-cancel|ri_cancel|撤销已准备的重装|
26||shortcut_menu|快捷命令 v（重新安装 / 移除）|
27|--swap|swap_menu|Swap 虚拟内存（按内存与硬盘自动定大小）|
EOF
}

# 直达参数的入口：落地机相关的都顺带装好快捷命令 v
cli_landing() { ensure_shortcut; landing_menu; }
cli_landing_info() { ensure_shortcut; ld_ready && ld_show_info; }
cli_relay() { ensure_shortcut; ld_relay_setup; }

menu_render() {
  local num flag fn label help
  while IFS='|' read -r num flag fn label help; do
    if [[ $num == @* ]]; then
      echo " ${C_B}${num#@}${C_0}"
    elif [[ -n $num ]]; then
      printf '  %2s) %s\n' "$num" "$label"
    fi
  done < <(menu_items)
  echo "   0) 退出"
}

# menu_lookup 编号|直达参数 → 入口函数名
menu_lookup() {
  local num flag fn label help
  while IFS='|' read -r num flag fn label help; do
    [[ $num == @* ]] && continue
    if [[ $1 == --* && $flag == "$1" ]] || [[ $1 != --* && -n $num && $num == "$1" ]]; then
      echo "$fn"; return 0
    fi
  done < <(menu_items)
  return 1
}

menu_help() {
  local num flag fn label help
  echo "用法：bash v-core.sh [选项]，或 v [选项]（Debian / Ubuntu / Alpine）"
  echo "  （无参数）           交互菜单"
  while IFS='|' read -r num flag fn label help; do
    [[ -n $flag ]] && printf '  %-20s %s\n' "$flag" "${help:-$label}"
  done < <(menu_items)
  return 0
}

menu() {
  ensure_shortcut && sleep 1
  local c fn
  while :; do
    clear 2>/dev/null || true
    cat <<EOF
${C_W}v · 服务器工具箱 $SCRIPT_VERSION${C_0}  $OS_DESC$([[ -e $RI_GRUB ]] && printf '  %s' "${C_R}[已准备重装，下次重启将清空系统盘]${C_0}")
SSH 端口：$(ssh_ports | paste -sd' ')  密码登录：$(sshd_get passwordauthentication)  root 登录：$(sshd_get permitrootlogin)  root 公钥：$(key_count)

EOF
    menu_render
    read -rp "请选择: " c || exit 0
    case $c in
      0|q) exit 0 ;;
      "") continue ;;
    esac
    # 提示符里只认编号（直达参数走命令行）
    [[ $c =~ ^[0-9]+$ ]] && fn=$(menu_lookup "$c") || continue
    "$fn"
    pause
  done
}
