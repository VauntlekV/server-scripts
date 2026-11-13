# ---------- 16. BBR ----------
cc_now() { sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null; }

enable_bbr_sysctl() {
  printf '# 由 v（server-harden） 生成\nnet.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n' >"$BBR_FILE"
  # 注释掉 sysctl.conf 里的旧设置，避免覆盖
  sed -i -E '/^[[:space:]]*net\.(ipv4\.tcp_congestion_control|core\.default_qdisc)/s/^/# server-harden: /' \
    /etc/sysctl.conf 2>/dev/null
  modprobe tcp_bbr &>/dev/null
  sysctl -p "$BBR_FILE" &>/dev/null
  sysctl_persist
}

bbr_menu() {
  title "BBR 拥塞控制"
  info "内核 $(uname -r)，拥塞控制 $(cc_now)，队列 $(sysctl -n net.core.default_qdisc 2>/dev/null)"
  echo "  1) 开启 BBR（fq + bbr，立即生效）"
  echo "  2) 恢复默认（cubic）"
  local c
  read -rp "选择（回车返回）: " c
  case $c in
    1)
      in_container && warn "容器虚拟化可能无法修改拥塞控制"
      enable_bbr_sysctl
      [[ $(cc_now) == bbr ]] && ok "已开启 BBR" || err "开启失败，当前为 $(cc_now)" ;;
    2)
      rm -f "$BBR_FILE"
      sysctl -qw net.ipv4.tcp_congestion_control=cubic net.core.default_qdisc=fq_codel &>/dev/null
      ok "已恢复为 $(cc_now)" ;;
  esac
}

