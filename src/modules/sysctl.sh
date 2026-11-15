# ---------- 14. sysctl ----------
# Alpine 开机由 OpenRC 的 sysctl 服务加载 /etc/sysctl.d，部分镜像（尤其 LXC）没加进 boot 运行级别
sysctl_persist() {
  ((IS_ALPINE)) || return 0
  rc-service --exists sysctl 2>/dev/null && ! svc_enabled sysctl && svc_enable sysctl boot
  return 0
}

setup_sysctl() {
  title "内核网络参数加固"
  cat <<'EOF'
  SYN Cookies、反向路径过滤(宽松模式)、禁止 ICMP 重定向与源路由、忽略广播 ping、
  记录异常包、限制内核指针/dmesg 访问。不修改 ip_forward，不影响代理 / WireGuard / Docker。
EOF
  confirm "应用？" Y || return
  cat >"$SYSCTL_FILE" <<'__TPL__'
#@embed templates/sysctl-harden.conf
__TPL__
  local out
  out=$(sysctl -p "$SYSCTL_FILE" 2>&1 >/dev/null)
  if [[ -n $out ]]; then
    warn "部分参数未生效（OpenVZ/LXC 等容器虚拟化常见，可忽略）："
    sed 's/^/    /' <<<"$out"
  fi
  sysctl_persist
  ok "已写入 $SYSCTL_FILE"
}

