# ---------- 17. IPv4 优先 / IPv6 管理 ----------
# IPv4 优先：在 /etc/gai.conf 写入 glibc 默认优先级表并把 ::ffff:0:0/96 提到 100
#   （出现任意 precedence 行时 glibc 不再使用内置表，所以整张表都要写全）。
#   只影响走 getaddrinfo 的程序（curl、apt、大多数服务），不影响已有连接。
# IPv6 开关：sysctl 的 disable_ipv6，写入 $IPV6_FILE 持久化；lo 保持开启，避免监听 ::1 的服务出错。
v6_stack() { [[ -e /proc/sys/net/ipv6 ]]; }
v6_disabled() { [[ $(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null) == 1 ]]; }
v6_global_addrs() { ip -6 -o addr show scope global 2>/dev/null | awk '{print $2": "$4}'; }
gai_v4_first() { ((!IS_ALPINE)) && grep -qF "$GAI_BEGIN" /etc/gai.conf 2>/dev/null; }

# 实际解析顺序：getaddrinfo 排序后的第一个地址族
gai_first_family() {
  local a
  a=$(getent ahosts www.cloudflare.com 2>/dev/null | awk 'NR==1{print $1}')
  # musl 的 getent 没有 ahosts
  [[ -n $a ]] || a=$(getent hosts www.cloudflare.com 2>/dev/null | awk 'NR==1{print $1}')
  [[ -z $a ]] && echo "解析失败" || { [[ $a == *:* ]] && echo IPv6 || echo IPv4; }
}

# net_probe <4|6>：出口连通性，输出出口 IP
net_probe() {
  curl -"$1" -fsS --max-time 6 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | awk -F= '$1=="ip"{print $2}'
}

gai_set_v4_first() {
  touch /etc/gai.conf
  sed -i "/^$GAI_BEGIN\$/,/^$GAI_END\$/d" /etc/gai.conf
  # 注释掉其它未注释的 precedence 行，避免与我们的表冲突
  sed -i -E 's/^([[:space:]]*precedence[[:space:]])/# server-harden: \1/' /etc/gai.conf
  cat >>/etc/gai.conf <<EOT
$GAI_BEGIN
precedence ::1/128       50
precedence ::/0          40
precedence 2002::/16     30
precedence ::/96         20
precedence ::ffff:0:0/96 100
$GAI_END
EOT
}

gai_unset_v4_first() {
  [[ -f /etc/gai.conf ]] || return 0
  sed -i "/^$GAI_BEGIN\$/,/^$GAI_END\$/d" /etc/gai.conf
  sed -i -E 's/^# server-harden: //' /etc/gai.conf
}

v6_disable() {
  printf '# 由 v（server-harden） 生成\nnet.ipv6.conf.all.disable_ipv6 = 1\nnet.ipv6.conf.default.disable_ipv6 = 1\nnet.ipv6.conf.lo.disable_ipv6 = 0\n' >"$IPV6_FILE"
  sysctl -p "$IPV6_FILE" &>/dev/null
  sysctl_persist
}

v6_enable() {
  rm -f "$IPV6_FILE"
  # 其它地方的 disable_ipv6 = 1 也会在开机时重新关掉 IPv6，一并注释
  sed -i -E '/^[[:space:]]*net\.ipv6\.conf\.[^.]+\.disable_ipv6[[:space:]]*=[[:space:]]*1/s/^/# server-harden: /' \
    /etc/sysctl.conf /etc/sysctl.d/*.conf 2>/dev/null
  local d
  sysctl -qw net.ipv6.conf.all.disable_ipv6=0 net.ipv6.conf.default.disable_ipv6=0 &>/dev/null
  for d in /proc/sys/net/ipv6/conf/*/disable_ipv6; do echo 0 >"$d" 2>/dev/null; done
}

ipv6_status() {
  local p4 p6 addrs
  if ! v6_stack; then
    warn "IPv6 协议栈不存在（内核启动参数 ipv6.disable=1 或内核未编译），sysctl 无法开启"
  elif v6_disabled; then
    info "IPv6：已禁用（sysctl disable_ipv6）"
  else
    addrs=$(v6_global_addrs)
    [[ -n $addrs ]] && { ok "IPv6：已启用，公网地址："; sed 's/^/      /' <<<"$addrs"; } ||
      info "IPv6：已启用，但没有公网 IPv6 地址"
  fi
  if ((IS_ALPINE)); then info "地址优先级：musl 内置规则（不支持 /etc/gai.conf，无法调整）"
  else gai_v4_first && ok "地址优先级：IPv4 优先（/etc/gai.conf）" || info "地址优先级：系统默认（有 IPv6 时优先 IPv6）"; fi
  info "实际解析首选：$(gai_first_family)"
  if command -v curl >/dev/null; then
    p4=$(net_probe 4); p6=$(v6_stack && ! v6_disabled && net_probe 6)
    printf "    %-12s %s\n" "IPv4 出口" "${p4:-${C_R}不通${C_0}}" "IPv6 出口" "${p6:-${C_Y}不通${C_0}}"
  fi
}

ipv6_menu() {
  title "IPv4 优先 / IPv6 管理"
  ipv6_status
  echo
  echo "  1) 开启 IPv4 优先（保留 IPv6，仅调整出站首选）"
  echo "  2) 恢复默认优先级"
  echo "  3) 禁用 IPv6"
  echo "  4) 启用 IPv6"
  local c cip
  read -rp "选择（回车返回）: " c
  if [[ $c == [12] ]] && ((IS_ALPINE)); then
    err "Alpine 的 musl libc 不读 /etc/gai.conf，系统级 IPv4 优先无法设置"
    info "可选：只需要 IPv4 出站时用 3) 禁用 IPv6；或在各程序里单独设置（如 sing-box 的 domain_strategy）"
    return 1
  fi
  case $c in
    1)
      gai_set_v4_first
      ok "已开启 IPv4 优先，新发起的连接立即生效，实际解析首选：$(gai_first_family)"
      info "不经 glibc 解析的程序（如 Go 静态编译的 Xray、部分 Node 程序）需在其自身配置里设置" ;;
    2)
      gai_unset_v4_first
      ok "已恢复默认优先级，实际解析首选：$(gai_first_family)" ;;
    3)
      v6_stack || { err "IPv6 协议栈不存在，无需禁用"; return 1; }
      v6_disabled && [[ -f $IPV6_FILE ]] && { ok "IPv6 已是禁用状态"; return; }
      cip=$(client_ip)
      if [[ $cip == *:* && $cip != ::ffff:* ]]; then
        err "你当前通过 IPv6 ($cip) 登录，禁用会立即断开且无法再连回，已取消"; return 1
      fi
      cat <<'EOT'
  影响：本机所有网卡的 IPv6 地址立即被移除（lo 的 ::1 保留）；只能通过 IPv6 访问的
        服务、域名的 AAAA 记录、EasyTier / 节点的 IPv6 入口都会失效。
EOT
      confirm "确认禁用 IPv6？" N || return
      v6_disable
      v6_disabled && ok "已禁用 IPv6（持久化：$IPV6_FILE）" || err "禁用失败（容器虚拟化可能不允许修改）" ;;
    4)
      v6_stack || { err "IPv6 协议栈不存在：需去掉内核启动参数 ipv6.disable=1（$( ((IS_ALPINE)) && echo "/etc/update-extlinux.conf 或 /etc/default/grub" || echo "/etc/default/grub 后 update-grub")）并重启"; return 1; }
      v6_enable
      if v6_disabled; then
        err "启用失败（容器虚拟化可能不允许修改）"; return 1
      fi
      ok "已启用 IPv6"
      info "等待路由通告分配地址（最多 10 秒）..."
      local i
      for i in {1..10}; do [[ -n $(v6_global_addrs) ]] && break; sleep 1; done
      if [[ -n $(v6_global_addrs) ]]; then
        ok "已获得公网 IPv6 地址："; v6_global_addrs | sed 's/^/      /'
      else
        warn "暂未获得公网 IPv6 地址：静态配置的 IPv6 在禁用时已被移除，需重启网络服务或重启服务器才会恢复"
      fi ;;
  esac
}

