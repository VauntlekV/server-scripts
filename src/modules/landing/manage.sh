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

# ld_status：菜单顶部的状态表（未部署时返回 1）
#   ● 运行中  sing-box 1.12.4 · 内存 38M
#   入站  SS-2022        20000      2 连接
#         Hysteria2      8443/udp   跳跃 20000-30000
#   出站  WARP · 分流 2 组 · 仅 IPv4
ld_status() {
  ld_load
  if ! { ld_installed && [[ -s $LD_CONF ]] && ld_any; }; then
    echo "   ${C_D}●${C_0} 未部署"
    nn_detected && warn "检测到旧 nat-node.sh 的节点，可选 10 迁移（密钥与证书不变，客户端无需改动）"
    return 1
  fi
  local pid rss="" out=() lbl="入站" n
  pid=$(svc_pid "$LD_UNIT" "${LD_BIN##*/}")
  [[ -n $pid && $pid != 0 ]] && rss=$(awk '/^VmRSS/{printf "%dM", $2 / 1024}' "/proc/$pid/status" 2>/dev/null)
  if ld_active; then
    echo "   ${C_G}● 运行中${C_0}  ${C_D}sing-box $(ld_version)${rss:+ · 内存 $rss}${C_0}"
  else
    echo "   ${C_R}● 未运行${C_0}  ${C_D}sing-box $(ld_version) · 选 8 看日志${C_0}"
  fi
  # 一行一个入站：协议、端口、备注
  _ld_row() {
    local r
    printf -v r '   %s%s%s  %-14s %-12s %s' "$C_D" "${lbl:-    }" "$C_0" "$1" "$2" "${3:+$C_D$3$C_0}"
    echo "${r%"${r##*[! ]}"}"; lbl=""
  }
  ((LD_SS)) && _ld_row SS-2022 "$(ld_pp "$LD_PORT" "$LD_SS_PUB")" \
    "${LD_ALLOW:+仅 $LD_ALLOW · }$(ss -Htn state established "sport = :$LD_PORT" 2>/dev/null | wc -l) 连接"
  ((LD_VL)) && _ld_row VLESS-Reality "$(ld_pp "$LD_VL_PORT" "$LD_VL_PUB")"
  ((LD_AT)) && _ld_row "AnyTLS$( ((LD_AT_REALITY)) && echo -Reality)" "$(ld_pp "$LD_AT_PORT" "$LD_AT_PUB")"
  ((LD_HY)) && _ld_row Hysteria2 "$(ld_pp "$LD_HY_PORT" "$LD_HY_PUB")/udp" "${LD_HY_HOP:+跳跃 $LD_HY_HOP}"
  unset -f _ld_row
  # 出站：经哪里出去 · 分流 · IP 版本
  if ld_upstream; then out+=("中转 → ${LD_UP_NAME:-$LD_UP_ADDR:$LD_UP_PORT}")
  elif ld_warp; then out+=("Cloudflare WARP")
  else out+=("直连"); fi
  n=$(ld_routes | jq length)
  [[ $n == 0 ]] || out+=("分流 $n 组")
  [[ $LD_V6 == 1 ]] && out+=("允许 IPv6") || out+=("仅 IPv4")
  n=$(printf '%s · ' "${out[@]}")
  printf '   %s出站%s  %s\n' "$C_D" "$C_0" "${n% · }"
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

