# ---------- 10. UFW ----------
# 端口规格：80  443/udp  10000:10100/tcp（范围必须带协议）
valid_port_spec() {
  [[ $1 =~ ^[0-9]+(:[0-9]+)?(/(tcp|udp))?$ ]] || { err "格式无效，已忽略：$1"; return 1; }
  [[ $1 == *:* && $1 != */* ]] && { err "端口范围要写 /tcp 或 /udp：$1"; return 1; }
  return 0
}

ufw_show_status() { ufw status "$@" | sed -E 's/(#.*) \(server-harden\)$/\1 (vkit)/'; }

setup_ufw() {
  title "UFW 防火墙"
  if firewalld_active; then err "firewalld 在运行，不能同时用 UFW"; return 1; fi
  pkg_install ufw || return 1
  local p extra ok_ports=()
  info "拒绝所有入站，自动放行 SSH $(ssh_ports | paste -sd' ')"
  read -rp "额外放行端口（如 80 443/udp，回车跳过）: " extra
  for p in $extra; do valid_port_spec "$p" && ok_ports+=("$p"); done
  confirm "启用 UFW？" Y || return
  [[ -n $(ssh_ports) ]] || { err "读不到 SSH 端口，为防锁死不启用"; return 1; }
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  for p in $(ssh_ports); do ufw allow "$p/tcp" comment 'SSH (vkit)' >/dev/null; done
  for p in "${ok_ports[@]}"; do ufw allow "$p" >/dev/null && ok "放行 $p"; done
  ufw --force enable >/dev/null && ok "UFW 已启用"
  ufw_sync
  # Alpine：ufw.conf 的 ENABLED=yes 只在 ufw 服务开机运行时生效
  ((IS_ALPINE)) && svc_enable ufw boot
  ufw_show_status verbose | sed 's/^/    /'
  if command -v docker >/dev/null && ! docker_ufw_enabled; then
    warn "Docker 端口默认会绕过 UFW"
    confirm "现在修复？" Y && setup_docker_ufw
  fi
}

# ---------- 11. UFW 规则管理 ----------
ufw_manage() {
  title "UFW 规则管理"
  ufw_active || { warn "UFW 未启用"; return 1; }
  ufw_show_status numbered | sed 's/^/    /'
  echo
  ui_item 1 "放行端口"
  ui_item 2 "删除规则"
  ui_item 3 "端口只允许指定 IP"
  ui_item 4 "封禁 IP（所有端口）"
  ui_item 5 "按监听端口同步"
  local c p ip n rule sp
  ui_prompt c
  case $c in
    1)
      local ports
      read -rp "端口（如 80 443/udp）: " ports
      for p in $ports; do valid_port_spec "$p" && ufw allow "$p" >/dev/null && ok "放行 $p"; done ;;
    2)
      read -rp "规则编号: " n
      [[ $n =~ ^[0-9]+$ ]] || return 1
      rule=$(ufw_show_status numbered | grep -E "^\[ *$n\]") || { err "没有编号 $n"; return 1; }
      for sp in $(ssh_ports); do
        if [[ $rule =~ \]\ +$sp(/tcp)?\  && $rule == *ALLOW* ]]; then
          warn "这是 SSH 端口 $sp，删除后可能连不上！"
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
      warn "如有对所有人放行 $p 的旧规则，需删除才生效" ;;
    4)
      read -rp "要封禁的 IP / 网段: " ip
      valid_ip "$ip" || { err "IP 格式不对"; return 1; }
      [[ $ip == "$(client_ip)" ]] && { err "这是你当前的登录 IP"; return 1; }
      ufw prepend deny from "$ip" >/dev/null && ok "已封禁 $ip（规则置顶）" ;;
    5) ufw_sync ;;
  esac
}


# ---------- UFW 按监听端口同步 ----------
# 自动放行时跳过的进程（ss 显示的进程名，最长 15 字符）：系统服务、数据库、Docker（由「Docker 与 UFW」管）。
# x-ui 是面板，只放行它的订阅端口
readonly UFW_SYNC_SKIP=" rpcbind rpc.statd rpc.mountd dhclient dhcpcd udhcpc systemd systemd-network systemd-resolve
 systemd-timesyn avahi-daemon chronyd ntpd cupsd cups-browsed docker-proxy dockerd containerd exim4 master sendmail
 smbd nmbd dnsmasq named unbound snmpd mysqld mariadbd postgres redis-server mongod memcached x-ui "
# 这些网卡上的地址不算对外
readonly UFW_SYNC_VIRT_IF='^(lo|docker|br-|veth|virbr|tailscale|zt|wg|tun|easytier)'

# ufw_parse_ss [跳过的地址]：ss -Htulnp → 「协议<TAB>端口<TAB>进程」
# 去掉回环、链路本地和指定地址上的监听，同协议同端口只留一行
ufw_parse_ss() {
  awk -v skip=" ${1:-} " '
    $1 != "tcp" && $1 != "udp" { next }
    {
      local = $5
      if (!match(local, /:[0-9]+$/)) next
      port = substr(local, RSTART + 1); addr = substr(local, 1, RSTART - 1)
      gsub(/[][]/, "", addr)
      iface = ""
      if (addr ~ /%/) { iface = addr; sub(/^[^%]*%/, "", iface); sub(/%.*/, "", addr) }
      if (iface == "lo" || addr ~ /^127\./ || addr == "::1" || addr ~ /^::ffff:127\./ || addr ~ /^fe80:/) next
      if (index(skip, " " addr " ")) next
      proc = "?"
      if (match($0, /users:\(\("[^"]+"/)) proc = substr($0, RSTART + 9, RLENGTH - 10)
      if (!(($1, port) in seen)) { seen[$1, port] = 1; printf "%s\t%s\t%s\n", $1, port, proc }
    }'
}

# ufw_parse_rules：ufw show added → 「动作<TAB>端口<TAB>协议<TAB>规则<TAB>注释」
# 只要指定了目标端口的入站规则；跳过 route、out、指定网卡、应用配置、指定来源端口的规则
ufw_parse_rules() {
  awk '
    !/^ufw / { next }
    {
      line = substr($0, 5); cmt = ""
      if (match(line, / comment \047.*\047$/)) { cmt = substr(line, RSTART + 10, RLENGTH - 11); line = substr(line, 1, RSTART - 1) }
      n = split(line, t, " ")
      if (t[1] !~ /^(allow|deny|reject|limit)$/) next
      i = 2
      if (t[i] == "in") i++
      if (t[i] ~ /^log(-all)?$/) i++
      ports = ""; proto = "any"
      if (i == n) {
        ports = t[i]
        if (ports ~ /\//) { proto = ports; sub(/.*\//, "", proto); sub(/\/.*/, "", ports) }
      } else {
        ctx = ""
        for (; i <= n; i++) {
          if (t[i] == "from" || t[i] == "to") ctx = t[i]
          else if (t[i] == "port") { ports = (ctx == "to" ? t[i + 1] : "-"); i++ }
          else if (t[i] == "proto") { proto = t[i + 1]; i++ }
          else if (t[i] == "app" || t[i] == "on" || t[i] == "out") { ports = "-"; break }
        }
      }
      if (ports !~ /^[0-9][0-9,:]*$/ || proto !~ /^(any|tcp|udp)$/) next
      printf "%s\t%s\t%s\t%s\t%s\n", t[1], ports, proto, line, cmt
    }'
}

# ufw_sync_plan 监听 规则 保留端口 已知UDP端口 临时端口下限 上限 x-ui订阅端口
#   监听、规则：ufw_parse_ss、ufw_parse_rules 的输出文件
# 输出「add<TAB>端口/协议<TAB>进程」与「del<TAB>规则<TAB>注释」
#   add：监听端口还没有任何规则覆盖（跳过 UFW_SYNC_SKIP 里的进程）。临时端口范围内的 UDP
#        多半是代理的出站套接字，要同进程也监听同号 TCP，或在已知端口里，才算入站
#   del：放行规则覆盖的端口上都没有监听，且不含保留端口
ufw_sync_plan() {
  awk -F'\t' -v keep="$3" -v known=" $4 " -v lo="$5" -v hi="$6" -v xsub="$7" -v skip="$UFW_SYNC_SKIP" '
    function covers(ports, rp, proto, port,   a, b, k, m) {
      if (rp != "any" && rp != proto) return 0
      m = split(ports, a, ",")
      for (k = 1; k <= m; k++)
        if (split(a[k], b, ":") == 2) { if (port + 0 >= b[1] + 0 && port + 0 <= b[2] + 0) return 1 }
        else if (a[k] + 0 == port + 0) return 1
      return 0
    }
    $0 == "" { next }
    FILENAME == ARGV[1] { nl++; lp[nl] = $1; lport[nl] = $2; lproc[nl] = $3; if ($1 == "tcp") tcp[$2, $3] = 1; next }
    { nr++; ract[nr] = $1; rports[nr] = $2; rproto[nr] = $3; rcmd[nr] = $4; rcmt[nr] = $5 }
    END {
      gsub(/[ \t\n]+/, " ", skip)
      nk = split(keep, kp, " ")
      for (i = 1; i <= nr; i++) {
        if (ract[i] != "allow") continue
        used = 0
        for (k = 1; k <= nk && !used; k++) used = covers(rports[i], rproto[i], "tcp", kp[k]) || covers(rports[i], rproto[i], "udp", kp[k])
        for (j = 1; j <= nl && !used; j++) used = covers(rports[i], rproto[i], lp[j], lport[j])
        if (!used) printf "del\t%s\t%s\n", rcmd[i], rcmt[i]
      }
      for (j = 1; j <= nl; j++) {
        p = lproc[j]
        if (index(skip, " " p " ") && !(p == "x-ui" && lport[j] == xsub)) continue
        if (lp[j] == "udp" && lport[j] + 0 >= lo + 0 && lport[j] + 0 <= hi + 0 && !((lport[j], p) in tcp) && !index(known, " " lport[j] " ")) continue
        hit = 0
        for (i = 1; i <= nr && !hit; i++) hit = covers(rports[i], rproto[i], lp[j], lport[j])
        if (!hit) printf "add\t%s/%s\t%s\n", lport[j], lp[j], p
      }
    }' "$1" "$2"
}

# 本机配置里的 UDP 入站端口：3x-ui 已启用的入站、sing-box Hysteria2、WireGuard
ufw_known_udp() {
  command -v wg >/dev/null && wg show all listen-port 2>/dev/null | awk '{print $2}'
  [[ -r $XUI_DB ]] && command -v sqlite3 >/dev/null && xui_sql "SELECT port FROM inbounds WHERE enable=1;"
  [[ -r $LD_CONF ]] && (ld_load; ((LD_HY)) && echo "$LD_HY_PORT")
  return 0
}

ufw_sync() {
  title "按监听端口同步"
  ufw_active || { warn "UFW 未启用"; return 1; }
  [[ -n $(ssh_ports) ]] || { err "读不到 SSH 端口，为防锁死不同步"; return 1; }
  local virt listen rules plan lo=32768 hi=60999 xsub="" kind a b args
  virt=$(ip -o addr show 2>/dev/null |
    awk -v re="$UFW_SYNC_VIRT_IF" '{ i = $2; sub(/@.*/, "", i) } i ~ re { sub(/\/.*/, "", $4); printf "%s ", $4 }')
  listen=$(ss -Htulnp 2>/dev/null | ufw_parse_ss "$virt")
  rules=$(ufw show added 2>/dev/null | ufw_parse_rules)
  read -r lo hi </proc/sys/net/ipv4/ip_local_port_range 2>/dev/null
  [[ -r $XUI_DB ]] && command -v sqlite3 >/dev/null && xsub=$(xui_sql "SELECT value FROM settings WHERE key='subPort';")
  plan=$(ufw_sync_plan <(echo "$listen") <(echo "$rules") "80 443 $(ssh_ports | paste -sd' ')" \
    "$(ufw_known_udp | paste -sd' ')" "$lo" "$hi" "$xsub")
  [[ -n $plan ]] || { ok "规则与监听端口一致"; return 0; }
  if grep -q '^add' <<<"$plan"; then
    echo " 放行："
    while IFS=$'\t' read -r kind a b; do [[ $kind == add ]] && printf '    + %-12s %s\n' "$a" "$b"; done <<<"$plan"
  fi
  if grep -q '^del' <<<"$plan"; then
    echo " 删除（端口无服务）："
    while IFS=$'\t' read -r kind a b; do
      [[ $kind == del ]] || continue
      b=${b/%" (server-harden)"/" (vkit)"}
      printf '    - %s%s\n' "${a#allow }" "${b:+  ($b)}"
    done <<<"$plan"
  fi
  confirm "应用？" Y || return 0
  while IFS=$'\t' read -r kind a b; do
    if [[ $kind == add ]]; then
      b=${b//[^A-Za-z0-9._-]/}
      ufw allow "$a" comment "${b:-auto} (vkit)" >/dev/null && ok "放行 $a"
    else
      read -ra args <<<"$a"
      ufw delete "${args[@]}" >/dev/null && ok "删除 ${a#allow }"
    fi
  done <<<"$plan"
}
