# ---------- 防火墙 ----------
ufw_active() { command -v ufw >/dev/null && ufw status 2>/dev/null | grep '^Status: active' >/dev/null; }
firewalld_active() { has_systemd && systemctl is-active --quiet firewalld 2>/dev/null; }

# fw_allow_port 端口 [用途]  用途默认 SSH，写进 UFW 规则注释
fw_allow_port() {
  local p=$1
  if ufw_active; then
    ufw allow "$p/tcp" comment "${2:-SSH} (server-harden)" >/dev/null && ok "UFW 已放行 $p/tcp"
  elif firewalld_active; then
    firewall-cmd -q --permanent --add-port="$p/tcp" && firewall-cmd -q --reload && ok "firewalld 已放行 $p/tcp"
  elif command -v nft >/dev/null && nft list ruleset 2>/dev/null | grep 'hook input.*policy drop' >/dev/null; then
    warn "检测到自定义 nftables 默认丢弃策略，请自行放行 $p/tcp"
  fi
}

fw_allow_ssh_ports() { local p; for p in $(ssh_ports); do fw_allow_port "$p"; done; }

fw_remove_port() {
  local p=$1
  if ufw_active; then
    ufw delete allow "$p/tcp" &>/dev/null
    ufw delete allow "$p" &>/dev/null
    [[ $p == 22 ]] && ufw delete allow OpenSSH &>/dev/null
    ok "已从 UFW 删除端口 $p 的放行规则"
  elif firewalld_active; then
    firewall-cmd -q --permanent --remove-port="$p/tcp" &>/dev/null
    [[ $p == 22 ]] && firewall-cmd -q --permanent --remove-service=ssh &>/dev/null
    firewall-cmd -q --reload && ok "已从 firewalld 删除端口 $p"
  fi
}

f2b_sync_port() {
  [[ -f $F2B_JAIL ]] || return 0
  sed -i -E "s|^port[[:space:]]*=.*|port     = $(ssh_ports | paste -sd,)|" "$F2B_JAIL"
  svc_reload fail2ban
  ok "Fail2ban 已同步 SSH 端口"
}

port_used_by_other() {
  local out
  out=$(ss -Htlnp "sport = :$1" 2>/dev/null)
  [[ -n $out && $out != *'"sshd'* && $out != *'"systemd"'* ]]
}

