# landing_menu [cli]：循环显示，操作完按回车回到列表；回车空选返回主菜单（cli：sb / v nat 直达时退出）
landing_menu() {
  local c first=1 back=返回
  [[ ${1:-} == cli ]] && back=退出
  MENU_SUBLOOP=1
  while :; do
    # 第一次不清屏：保留进入前的提示（如刚装好快捷命令）
    ((first)) || { clear 2>/dev/null || true; }
    first=0
    title "sing-box 节点"
    if ld_status; then
      echo
      ui_group 节点
      ui_item 1 "修改配置（协议、端口、端口跳跃、IPv6）"
      ui_item 2 "链接与订阅（二维码、mihomo / sing-box 配置）"
      ui_item 3 "更换密钥（旧链接立即失效）"
      ui_group 出口
      if ld_upstream; then ui_item 4 "中转（更换 / 取消上游）"; else ui_item 4 "本机作中转（粘贴落地机 ss:// 链接）"; fi
      if ld_warp; then ui_item 11 "WARP 出站（已开启）"; else ui_item 11 "WARP 出站（本机 IP 被风控时用）"; fi
      ui_item 12 "分流规则（部分网站走其它出口）"
      ui_group 维护
      ui_item 5 "升级 sing-box"
      ui_item 6 "指定版本 / 回退"
      ui_item 7 "重启"
      ui_item 8 "日志"
      ui_item 9 "卸载"
      nn_detected && ui_item 10 "从 nat-node.sh 迁移"
    else
      echo
      ui_item 1 "部署节点（SS-2022 / VLESS-Reality / AnyTLS / Hysteria2）"
      ui_item 4 "本机作中转（粘贴落地机 ss:// 链接）"
      nn_detected && ui_item 10 "从 nat-node.sh 迁移（密钥不变，客户端无需改）"
      { ld_installed || [[ -f $LD_UNIT_FILE ]]; } && ui_item 9 "卸载残留"
    fi
    ui_prompt c "选择（回车${back}）" || return 0
    case $c in
      "") return 0 ;;
      1) ld_deploy ;;
      2) ld_ready && ld_show_info ;;
      3) ld_rotate_key ;;
      4) ld_relay_setup ;;
      5) ld_ready && ld_install_bin && ld_apply ;;
      6) ld_pick_version ;;
      7) ld_ready && svc_restart "$LD_UNIT" && sleep 2 && ld_active && ok "已重启" ;;
      8) svc_logs "$LD_UNIT" 50 ;;
      9) ld_uninstall ;;
      10) nn_detected && ld_import_natnode ;;
      11) ld_warp_menu ;;
      12) ld_route_menu ;;
      *) continue ;;
    esac
    pause
  done
}
