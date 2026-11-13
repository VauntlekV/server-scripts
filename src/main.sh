main() {
  require_root
  check_os
  case ${1:-} in
    --status) security_status ;;
    --rollback) rollback_menu ;;
    --reinstall) reinstall_debian13 ;;
    --reinstall-cancel) ri_cancel ;;
    --ipv6) ipv6_menu ;;
    --easytier) easytier_menu ;;
    --xui) xui_menu ;;
    --landing) ensure_shortcut; landing_menu ;;
    --landing-info) ensure_shortcut; ld_ready && ld_show_info ;;
    --relay) ensure_shortcut; ld_relay_setup ;;
    --swap) swap_menu ;;
    -h|--help)
      cat <<'EOF'
用法：bash v-core.sh [选项]，或 v [选项]（Debian / Ubuntu / Alpine）
  （无参数）           交互菜单
  --status             仅输出安全状态
  --rollback           回滚 SSH 配置
  --reinstall          重装为 Debian 13（清空系统盘）
  --reinstall-cancel   撤销已准备的重装
  --ipv6               IPv4 优先 / IPv6 管理
  --easytier           EasyTier 私有组网 / 中继管理
  --xui                Nginx + 3x-ui（Reality 伪装站 + 订阅）
  --landing            落地机 / 直连节点（SS-2022 / VLESS-Reality / AnyTLS / Hysteria2）
  --landing-info       打印节点链接 / 中转机配置
  --relay              本机作中转：粘贴上游落地机 ss:// 链接，部署 sing-box 中转
  --swap               Swap 虚拟内存（按内存与硬盘自动定大小）
EOF
      ;;
    "") menu ;;
    *) err "未知参数：$1"; exit 1 ;;
  esac
}

main "$@"
