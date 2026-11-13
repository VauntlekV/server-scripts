# ---- 从旧 nat-node.sh 迁移 ----
nn_detected() { [[ -s $NN_DIR/node.conf ]] && grep -q 'nat-node.sh' "$NN_INITD" 2>/dev/null; }

ld_import_natnode() {
  title "从 nat-node.sh 迁移"
  nn_detected || { info "没有检测到 nat-node.sh 的部署"; return 0; }
  if ld_installed && [[ -s $LD_CONF ]] && ld_load && ld_any; then
    err "本机已部署落地机 / 直连节点，为避免覆盖，请先卸载其中一个"; return 1
  fi
  local conv
  # 在子 shell 里读旧配置（POSIX sh 语法），转成本菜单的变量；SS 方法两边相同
  conv=$( # shellcheck disable=SC1091
    VL_ON=0 AT_ON=0 HY_ON=0 SS_ON=0
    . "$NN_DIR/node.conf" 2>/dev/null || exit 1
    printf 'LD_SS=%q LD_PORT=%q LD_SS_PUB=%q LD_KEY=%q LD_ALLOW="" LD_V6=1\n' "${SS_ON:-0}" "${SS_PORT:-}" "${SS_PUB:-}" "${SS_KEY:-}"
    printf 'LD_VL=%q LD_VL_PORT=%q LD_VL_PUB=%q LD_VL_UUID=%q LD_VL_SNI=%q LD_VL_PRIV=%q LD_VL_PBK=%q LD_VL_SID=%q\n' \
      "${VL_ON:-0}" "${VL_PORT:-}" "${VL_PUB:-}" "${VL_UUID:-}" "${VL_SNI:-}" "${VL_PRIV:-}" "${VL_PBK:-}" "${VL_SID:-}"
    printf 'LD_AT=%q LD_AT_PORT=%q LD_AT_PUB=%q LD_AT_PASS=%q\n' "${AT_ON:-0}" "${AT_PORT:-}" "${AT_PUB:-}" "${AT_PASS:-}"
    printf 'LD_HY=%q LD_HY_PORT=%q LD_HY_PUB=%q LD_HY_PASS=%q\n' "${HY_ON:-0}" "${HY_PORT:-}" "${HY_PUB:-}" "${HY_PASS:-}"
    printf 'LD_ADDR=%q LD_CN=%q LD_NAME=%q\n' "${ADDR:-}" "${CERT_CN:-}" "${NAME:-}"
  ) || { err "读取 $NN_DIR/node.conf 失败"; return 1; }
  ld_load /dev/null
  eval "$conv"
  ld_any || { err "旧配置里没有启用任何协议"; return 1; }
  info "旧节点：$(ld_summary)"
  info "迁移后密钥、端口、证书不变（出站仍允许 IPv6，与旧版一致），客户端无需改动"
  confirm "停止 nat-node 并迁移？" Y || return 0
  ld_installed || ld_install_bin || return 1
  mkdir -p "$LD_DIR" && chmod 700 "$LD_DIR"
  if [[ -s $NN_DIR/cert.pem && -s $NN_DIR/key.pem ]]; then
    (umask 077; cp -f "$NN_DIR/cert.pem" "$LD_CERT"; cp -f "$NN_DIR/key.pem" "$LD_CERT_KEY")
  fi
  ld_save
  svc_stop nat-node
  if ! ld_apply; then
    err "迁移失败，已恢复 nat-node 服务"
    svc_start nat-node
    rm -f "$LD_CONF"
    return 1
  fi
  svc_disable_now nat-node
  rm -rf "$NN_INITD" "$NN_DIR" /var/log/nat-node.log "$STATE_DIR/nat-node.sh" /usr/local/bin/nat-node
  # 旧 sing-box 二进制只有 nat-node 用
  [[ -x /usr/local/bin/sing-box ]] && ! pgrep -x sing-box >/dev/null && rm -f /usr/local/bin/sing-box
  deluser natnode &>/dev/null; delgroup natnode &>/dev/null
  ok "已迁移，nat-node 已移除"
  ld_show_info
}

