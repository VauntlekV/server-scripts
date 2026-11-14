landing_menu() {
  title "落地 / 直连 / 中转节点（sing-box：SS-2022 / VLESS-Reality / AnyTLS / Hysteria2）"
  ld_status
  echo
  ui_item 1 "部署 / 重新配置（选协议、端口、中转机 IP、端口跳跃、IPv6 出站）"
  ui_item 2 "显示配置（链接、mihomo、sing-box、订阅、二维码）"
  ui_item 3 "更换密钥"
  ui_item 4 "本机作中转 / 取消中转（粘贴上游落地机 ss:// 链接）"
  ui_item 5 "升级 sing-box 到最新版（不兼容当前配置则保留旧版）"
  ui_item 6 "安装指定版本 / 回退"
  ui_item 7 "重启服务"
  ui_item 8 "最近日志"
  ui_item 9 "卸载"
  nn_detected && ui_item 10 "从旧 nat-node.sh 迁移"
  ui_item 11 "WARP 出站（本机 IP 被风控时，节点流量改从 Cloudflare WARP 出去）"
  ui_item 12 "分流规则（部分网站走其它出口；规则可在 sh.vauntlek.cc/route 生成）"
  local c
  ui_prompt c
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
    11) ld_warp_menu ;;
    12) ld_route_menu ;;
  esac
}

