landing_menu() {
  title "落地机 / 直连节点（sing-box：SS-2022 / VLESS-Reality / AnyTLS / Hysteria2）"
  ld_status
  echo "  1) 部署 / 重新配置（选协议、端口、中转机 IP、端口跳跃、IPv6 出站）"
  echo "  2) 显示配置（中转机出站 / 客户端链接、mihomo、sing-box、订阅、二维码）"
  echo "  3) 更换密钥"
  echo "  4) 本机作中转（粘贴上游落地机 ss:// 链接）/ 取消中转"
  echo "  5) 升级 sing-box 到最新版（不兼容当前配置则保留旧版）"
  echo "  6) 安装指定版本 / 回退"
  echo "  7) 重启服务"
  echo "  8) 最近日志"
  echo "  9) 卸载"
  nn_detected && echo "  10) 从旧 nat-node.sh 迁移"
  local c
  read -rp "选择（回车返回）: " c
  case $c in
    1) ld_deploy ;;
    2) ld_ready && ld_show_info ;;
    3) ld_rotate_key ;;
    4) ld_relay_setup ;;
    5) ld_ready && ld_install_bin && ld_apply ;;
    6) ld_pick_version ;;
    7) ld_ready && svc_restart "$LD_UNIT" && sleep 2 && ld_active && ok "已重启" ;;
    8) svc_logs "$LD_UNIT" 50 ;;
    9) ld_uninstall ;;
    10) ld_import_natnode ;;
  esac
}

