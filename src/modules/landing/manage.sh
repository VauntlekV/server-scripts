ld_rotate_key() {
  ld_ready || return 1
  warn "将重新生成已启用入站的全部密钥（SS 密钥、UUID、Reality 密钥、密码、自签证书），旧链接 / 中转机出站立即失效"
  confirm "继续？" N || return
  local old_conf
  old_conf=$(cat "$LD_CONF")
  ((LD_SS)) && LD_KEY=$(ld_gen_key)
  ((LD_VL)) && LD_VL_UUID=$("$LD_BIN" generate uuid)
  if ld_reality; then ld_gen_reality || return 1; LD_VL_SID=$(ld_rand 8); fi
  ((LD_AT)) && LD_AT_PASS=$(ld_rand 16)
  ((LD_HY)) && LD_HY_PASS=$(ld_rand 16)
  rm -f "$LD_CERT" "$LD_CERT_KEY"
  ld_save
  if ! ld_apply; then
    (umask 077; printf '%s\n' "$old_conf" >"$LD_CONF")
    ld_load; ld_apply &>/dev/null
    err "应用失败，已恢复原密钥（自签证书已重新生成）"; return 1
  fi
  ld_show_info
}

ld_status() {
  ld_load
  if ld_installed && [[ -s $LD_CONF ]] && ld_any; then
    local pid rss=""
    pid=$(svc_pid "$LD_UNIT" "${LD_BIN##*/}")
    [[ -n $pid && $pid != 0 ]] && rss=$(awk '/^VmRSS/{printf "%dM", $2 / 1024}' "/proc/$pid/status" 2>/dev/null)
    info "sing-box $(ld_version)，服务$(ld_active && echo 运行中 || echo 未运行)${rss:+，内存 $rss}"
    info "入站：$(ld_summary)"
    ((LD_SS)) && info "SS-2022 来源 ${LD_ALLOW:-不限}，当前连接 $(ss -Htn state established "sport = :$LD_PORT" 2>/dev/null | wc -l)"
    ld_upstream && info "中转模式：出站经上游 $LD_UP_ADDR:$LD_UP_PORT${LD_UP_NAME:+（$LD_UP_NAME）}"
    ld_warp && info "出站经 Cloudflare WARP"
    [[ $(ld_routes | jq length) == 0 ]] || info "分流规则 $(ld_routes | jq length) 组（12 查看）"
    info "出站$([[ $LD_V6 == 1 ]] && echo "允许 IPv6" || echo "仅 IPv4")$([[ -n $(ld_memlimit) ]] && echo "；$(ld_tune_desc)")"
  else
    info "未部署"
    nn_detected && warn "检测到旧 nat-node.sh 的节点，可用 10) 迁移到本菜单（密钥与证书不变，客户端无需改动）"
  fi
}

ld_uninstall() {
  title "卸载落地机 / 直连节点"
  ld_installed || [[ -f $LD_UNIT_FILE || -e $LD_LEGACY_XRAY ]] || { info "未安装"; return 0; }
  confirm "停止服务并删除 sing-box 程序、配置、证书与防火墙规则？" N || return
  ld_load
  ld_warp_unregister
  printf '[]\n' >"$LD_ROUTES" 2>/dev/null && ld_rules_timer
  if [[ -f $LD_UNIT_FILE ]] && grep -F 'server-harden' "$LD_UNIT_FILE" >/dev/null; then
    svc_disable_now "$LD_UNIT"
    rm -f "$LD_UNIT_FILE" "/var/log/$LD_UNIT.log"
    svc_daemon_reload
  fi
  ld_fw_all delete
  ld_hop_off
  rm -rf "$LD_BIN" "$LD_LEGACY_XRAY" "$LD_DIR" "$LD_CONF" "$LD_ROUTES"
  sb_remove
  if id "$LD_USER" &>/dev/null; then
    if ((IS_ALPINE)); then deluser "$LD_USER" &>/dev/null; delgroup "$LD_USER" &>/dev/null
    else userdel "$LD_USER" &>/dev/null; groupdel "$LD_USER" &>/dev/null; fi
  fi
  LD_HY=0 ld_udp_buf
  ok "已卸载"
}

