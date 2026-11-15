# ---------- 10. UFW ----------
# 端口规格：80  443/udp  10000:10100/tcp（范围必须带协议）
valid_port_spec() {
  [[ $1 =~ ^[0-9]+(:[0-9]+)?(/(tcp|udp))?$ ]] || { err "格式不对，忽略：$1"; return 1; }
  [[ $1 == *:* && $1 != */* ]] && { err "端口范围必须指定 /tcp 或 /udp，忽略：$1"; return 1; }
  return 0
}

setup_ufw() {
  title "UFW 防火墙"
  if firewalld_active; then err "检测到 firewalld 正在运行，请勿同时使用 UFW"; return 1; fi
  pkg_install ufw || return 1
  local p extra ok_ports=()
  info "默认策略：拒绝所有入站，允许所有出站；自动放行 SSH 端口：$(ssh_ports | paste -sd' ')"
  read -rp "额外放行端口（空格分隔，如 80 443 443/udp 10000:10100/tcp，回车跳过）: " extra
  for p in $extra; do valid_port_spec "$p" && ok_ports+=("$p"); done
  confirm "启用 UFW？" Y || return
  [[ -n $(ssh_ports) ]] || { err "读不到 SSH 端口（sshd -T 失败），为防锁死不启用 UFW"; return 1; }
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  for p in $(ssh_ports); do ufw allow "$p/tcp" comment 'SSH (server-harden)' >/dev/null; done
  for p in "${ok_ports[@]}"; do ufw allow "$p" >/dev/null && ok "放行 $p"; done
  ufw --force enable >/dev/null && ok "UFW 已启用"
  # Alpine：ufw.conf 的 ENABLED=yes 只在 ufw 服务开机运行时生效
  ((IS_ALPINE)) && svc_enable ufw boot
  ufw status verbose | sed 's/^/    /'
  if command -v docker >/dev/null && ! docker_ufw_enabled; then
    warn "检测到 Docker：Docker 发布的端口默认绕过 UFW，对公网全开"
    confirm "现在修复？" Y && setup_docker_ufw
  fi
}

# ---------- 11. UFW 规则管理 ----------
ufw_manage() {
  title "UFW 规则管理"
  ufw_active || { warn "UFW 未启用，请先用菜单配置"; return 1; }
  ufw status numbered | sed 's/^/    /'
  echo
  ui_item 1 "放行端口"
  ui_item 2 "删除规则（按编号）"
  ui_item 3 "端口仅允许指定 IP 访问"
  ui_item 4 "封禁 IP（所有端口）"
  local c p ip n rule sp
  ui_prompt c
  case $c in
    1)
      local ports
      read -rp "端口（空格分隔，如 80 443/udp 10000:10100/tcp）: " ports
      for p in $ports; do valid_port_spec "$p" && ufw allow "$p" >/dev/null && ok "放行 $p"; done ;;
    2)
      read -rp "规则编号: " n
      [[ $n =~ ^[0-9]+$ ]] || return 1
      rule=$(ufw status numbered | grep -E "^\[ *$n\]") || { err "没有编号 $n"; return 1; }
      for sp in $(ssh_ports); do
        if [[ $rule =~ \]\ +$sp(/tcp)?\  && $rule == *ALLOW* ]]; then
          warn "这是 SSH 端口 $sp 的放行规则，删除后可能无法连接！"
          confirm "仍然删除？" N || return
        fi
      done
      echo "    $rule"
      confirm "删除该规则？" Y && ufw --force delete "$n" >/dev/null && ok "已删除" ;;
    3)
      read -rp "端口（如 8080 或 8080/tcp）: " p
      valid_port_spec "$p" || return 1
      read -rp "允许的来源 IP / 网段: " ip
      valid_ip "$ip" || { err "IP 格式不对"; return 1; }
      sp=${p%%/*}
      if [[ $p == */* ]]; then
        ufw allow from "$ip" to any port "$sp" proto "${p#*/}" >/dev/null
      else
        ufw allow from "$ip" to any port "$sp" >/dev/null
      fi && ok "已允许 $ip 访问 $p"
      warn "若之前有对所有人放行 $p 的规则，请用「删除规则」去掉，否则限制不生效" ;;
    4)
      read -rp "要封禁的 IP / 网段: " ip
      valid_ip "$ip" || { err "IP 格式不对"; return 1; }
      [[ $ip == "$(client_ip)" ]] && { err "这是你当前的登录 IP"; return 1; }
      ufw prepend deny from "$ip" >/dev/null && ok "已封禁 $ip（规则置顶）" ;;
  esac
}

