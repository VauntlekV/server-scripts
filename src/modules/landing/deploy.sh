# Reality 目标网站检查：TLS1.3（+ HTTP/2，curl 支持时），顺带测本机到它的 TCP 连接耗时
# 默认 Sony 日本官网（相机）；微软系域名用的人太多、特征明显，不允许用；走 Cloudflare 的网站不推荐
# （Reality 握手转发到 CF 节点，与本机 IP 段对不上）。最好挑本机附近、不走 CDN 的网站（如当地大学官网）。
readonly LD_SNI_DEFAULT=www.sony.jp
readonly LD_SNI_CANDS=(www.sony.jp www.apple.com addons.mozilla.org www.amazon.com dl.google.com www.nvidia.com)
# 微软系域名：含 microsoft 的，以及 msn / bing / live / office / azure / windows / xbox 等的 .com / .net
ld_sni_banned() {
  local d=${1,,}
  [[ $d == *microsoft* ]] ||
    [[ $d =~ (^|\.)(msn|bing|live|office|office365|azure|azureedge|windows|windowsupdate|xbox|skype|msedge)\.(com|net)$ ]]
}
# 响应头带 cf-ray / server: cloudflare 即走 Cloudflare
ld_sni_cf() {
  curl -sI --max-time 5 "https://$1/" 2>/dev/null | grep -qiE '^(cf-ray:|server: *cloudflare)'
}
ld_curl_h2() { curl -V 2>/dev/null | grep -qw HTTP2; }
# ld_sni_probe 域名 h2(0/1) → "HTTP版本 毫秒"
ld_sni_probe() {
  local out
  local h2=()
  (($2)) && h2=(--http2)
  # 只要握手结果：HEAD 不下正文；curl 失败（超时等）时再试一次（不用 --retry：遇到 503 会复用连接，耗时变 0）
  out=$(curl -sI -o /dev/null --tlsv1.3 "${h2[@]}" --max-time 5 \
    -w '%{http_version} %{time_connect}' "https://$1/" 2>/dev/null) ||
    out=$(curl -sI -o /dev/null --tlsv1.3 "${h2[@]}" --max-time 5 \
      -w '%{http_version} %{time_connect}' "https://$1/" 2>/dev/null) || return 1
  awk '{printf "%s %d\n", $1, $2 * 1000}' <<<"$out"
}
ld_sni_check() {
  local h2=0 r
  ld_curl_h2 && h2=1
  r=$(ld_sni_probe "$1" "$h2") || { warn "$1 连不上或不支持 TLS1.3"; return 1; }
  if ((h2)) && [[ ${r%% *} != 2 ]]; then warn "$1 不支持 HTTP/2（协商到 HTTP/${r%% *}）"; return 1; fi
  ld_sni_cf "$1" && { warn "$1 走 Cloudflare CDN，不适合作 Reality 目标"; return 1; }
  ok "$1 支持 TLS1.3$( ((h2)) && echo " + H2")，本机连接耗时 ${r#* }ms"
}
ld_sni_suggest() {
  local h2=0 d r
  ld_curl_h2 && h2=1
  info "常用目标网站实测（耗时越低越好）："
  for d in "${LD_SNI_CANDS[@]}"; do
    if r=$(ld_sni_probe "$d" "$h2") && { ((!h2)) || [[ ${r%% *} == 2 ]]; }; then
      echo "    $d  ${r#* }ms"
    else
      echo "    $d  不可用"
    fi
  done
}
# Reality 目标网站与密钥（VLESS 和 Reality 模式的 AnyTLS 共用）
ld_ask_reality() {
  local v d=${LD_VL_SNI:-$LD_SNI_DEFAULT}
  ld_sni_banned "$d" && { warn "当前目标 $d 是微软系域名，已不允许使用，请换一个"; d=$LD_SNI_DEFAULT; }
  echo "Reality 目标网站：需支持 TLS1.3 + H2；最好选本机附近、不走 Cloudflare 等 CDN 的网站（如当地大学官网）"
  while :; do
    read -rp "Reality 目标网站 [$d]: " v || return 1
    v=${v:-$d}
    valid_domain "$v" || { err "域名格式不对：$v"; continue; }
    ld_sni_banned "$v" && { err "不允许使用微软系域名（$v）：用的人太多，特征明显"; continue; }
    if ld_sni_check "$v"; then
      confirm "使用 $v？" Y && break
      continue
    fi
    ld_sni_suggest
    confirm "仍然使用 $v？" N && break
  done
  LD_VL_SNI=$v
  [[ -n $LD_VL_PRIV ]] || ld_gen_reality || { err "生成 Reality 密钥失败"; return 1; }
  [[ -n $LD_VL_SID ]] || LD_VL_SID=$(ld_rand 8)
}

# ld_deploy [keep_up]：keep_up 时沿用调用方刚设好的上游（本机作中转），否则沿用已保存的
ld_deploy() {
  title "部署 / 重新配置（落地 / 直连 / 中转节点）"
  local -A keep=()
  local k
  if [[ ${1:-} == keep_up ]]; then
    for k in LD_UP_ADDR LD_UP_PORT LD_UP_METHOD LD_UP_KEY LD_UP_NAME; do keep[$k]=${!k}; done
  fi
  has_init || { err "需要 systemd 或 OpenRC"; return 1; }
  if nn_detected && ! [[ -s $LD_CONF ]]; then
    warn "检测到旧 nat-node.sh 的节点（端口可能冲突）"
    confirm "直接迁移它（密钥不变）而不是新建？" Y && { ld_import_natnode; return; }
  fi
  if [[ -f $LD_UNIT_FILE ]] && ! grep -F 'server-harden' "$LD_UNIT_FILE" >/dev/null; then
    err "$LD_UNIT_FILE 不是本脚本创建的"; return 1
  fi
  ld_load
  for k in "${!keep[@]}"; do printf -v "$k" '%s' "${keep[$k]}"; done
  local old_conf v p sel allow=()
  old_conf=$(cat "$LD_CONF" 2>/dev/null)
  LD_OLD_PORTS=" $(ld_ports_list)"
  cat <<'EOF'
  一个 sing-box 进程，入站可任选：
    1) SS-2022（TCP + UDP）：落地出口给中转机 3x-ui 出站连接（可只放行中转机 IP），或不限来源直连
    2) VLESS-Reality（TCP） 3) AnyTLS（TCP，自签证书或 Reality） 4) Hysteria2（UDP，可开端口跳跃）：客户端直连
  NAT 机请先在商家面板确认端口转发（内网端口 → 公网端口）；Hysteria2 走 UDP，可与 VLESS 共用端口号。
  以下各项回车保留 [] 中的当前值。
EOF
  ld_upstream && info "本机作中转：客户端入站的流量经 SS-2022 转给上游 $LD_UP_ADDR:$LD_UP_PORT（一般只开 2 / 4）"
  sel="" p=1
  ld_upstream && p=2
  ((LD_SS)) && sel+=1; ((LD_VL)) && sel+=2; ((LD_AT)) && sel+=3; ((LD_HY)) && sel+=4
  read -rp "启用哪些（可多选，如 24）[${sel:-$p}]: " v
  v=${v:-${sel:-$p}}
  [[ $v =~ ^[1-4]+$ ]] || { err "只能填 1-4 的组合"; return 1; }
  LD_SS=0 LD_VL=0 LD_AT=0 LD_HY=0
  [[ $v == *1* ]] && LD_SS=1
  [[ $v == *2* ]] && LD_VL=1
  [[ $v == *3* ]] && LD_AT=1
  [[ $v == *4* ]] && LD_HY=1
  # 生成 UUID / Reality 密钥要用 sing-box，先装好
  ld_installed || ld_install_bin || return 1

  if ((LD_SS)); then
    echo; info "SS-2022（$LD_METHOD）"
    ld_ask_port "SS-2022（TCP + UDP）" tcp "${LD_PORT:-$(rand_free_port)}" "$LD_SS_PUB" || return 1
    ld_port_busy udp "$P_IN" && { err "udp 端口 $P_IN 已被占用"; return 1; }
    LD_PORT=$P_IN LD_SS_PUB=$P_PUB
    echo "中转机 IP：本机防火墙只对这些来源放行该端口（安全组之外再加一层，可写网段）"
    echo "         不限来源时 SS 也可给客户端直连（会输出 ss:// 链接）"
    read -rp "中转机 IP，空格分隔（- 清空=不限来源）[${LD_ALLOW:-不限}]: " v
    if [[ $v == - ]]; then LD_ALLOW=""
    elif [[ -n $v ]]; then
      for p in $v; do valid_ip "$p" && allow+=("$p") || err "IP 格式不对，忽略：$p"; done
      LD_ALLOW="${allow[*]}"
    fi
    [[ -n $LD_KEY ]] || LD_KEY=$(ld_gen_key)
  fi
  if ((LD_VL)); then
    echo; info "VLESS-Reality"
    ld_ask_port "VLESS（TCP）" tcp "${LD_VL_PORT:-$(rand_free_port)}" "$LD_VL_PUB" || return 1
    LD_VL_PORT=$P_IN LD_VL_PUB=$P_PUB
    [[ -n $LD_VL_UUID ]] || LD_VL_UUID=$("$LD_BIN" generate uuid)
  fi
  if ((LD_AT)); then
    echo; info "AnyTLS"
    ld_ask_port "AnyTLS（TCP）" tcp "${LD_AT_PORT:-$(rand_free_port)}" "$LD_AT_PUB" || return 1
    LD_AT_PORT=$P_IN LD_AT_PUB=$P_PUB
    echo
    ui_item 1 "自签证书：通用，mihomo / Clash 也能用，客户端需跳过验证或固定指纹"
    ui_item 2 "Reality：免证书、无需跳过验证，但 mihomo / Clash 不支持，只能用 sing-box 核心的客户端"
    echo "     （SFA / SFI / NekoBox / v2rayN 选 sing-box 核心），与 VLESS 共用 Reality 目标网站与密钥"
    read -rp "AnyTLS 用哪种 [$((LD_AT_REALITY + 1))]: " v
    case ${v:-$((LD_AT_REALITY + 1))} in
      1) LD_AT_REALITY=0 ;;
      2) LD_AT_REALITY=1 ;;
      *) err "只能填 1 或 2"; return 1 ;;
    esac
    [[ -n $LD_AT_PASS ]] || LD_AT_PASS=$(ld_rand 16)
  fi
  if ld_reality; then
    echo; info "Reality（$( ((LD_VL)) && echo VLESS)$( ((LD_VL && LD_AT && LD_AT_REALITY)) && echo " / ")$( ((LD_AT && LD_AT_REALITY)) && echo AnyTLS)）"
    ld_ask_reality || return 1
  fi
  if ((LD_HY)); then
    echo; info "Hysteria2"
    ld_ask_port "Hysteria2（UDP）" udp "${LD_HY_PORT:-${LD_VL_PORT:-${LD_AT_PORT:-$(rand_free_port)}}}" \
      "${LD_HY_PUB:-${LD_VL_PUB:-$LD_AT_PUB}}" || return 1
    LD_HY_PORT=$P_IN LD_HY_PUB=$P_PUB
    [[ -n $LD_HY_PASS ]] || LD_HY_PASS=$(ld_rand 16)
    echo "端口跳跃：客户端在一段 UDP 端口间轮换（每 30 秒），躲开运营商对单个 UDP 端口的限速 / 阻断"
    echo "         本机用 nftables 把这段端口转到 Hy2 端口；NAT 机需商家把同一段公网端口也映射过来"
    read -rp "跳跃端口范围（如 20000-30000，- 关闭）[${LD_HY_HOP:-不开}]: " v
    if [[ $v == - ]]; then LD_HY_HOP=""
    elif [[ -n $v ]]; then LD_HY_HOP=$v
    fi
  fi
  ld_port_conflict && return 1
  if ld_hop_on; then
    ld_valid_hop "$LD_HY_HOP" || return 1
    pkg_install nftables || return 1
    ld_hop_rules | nft -c -f - &>/dev/null ||
      { err "nftables 无法加载规则（容器虚拟化常见，没有权限），不能开端口跳跃"; return 1; }
    [[ -n $LD_HY_PUB && $LD_HY_PUB != "$LD_HY_PORT" ]] &&
      warn "Hy2 用了 NAT 端口映射：跳跃范围 $LD_HY_HOP 需商家原样映射（公网与内网同号），否则只有主端口能用"
  fi

  # 节点地址：直连客户端和中转机（SS 出站 / ss:// 链接）都用它，NAT 机常要换成商家给的域名
  if ((LD_SS)) || ld_direct; then
    echo
    [[ -n $LD_ADDR ]] || { info "探测公网地址 ..."; LD_ADDR=$(net_probe 4); LD_ADDR=${LD_ADDR:-$(local_ip4)}; }
    read -rp "节点地址（客户端 / 中转机连接用：公网 IP，NAT 机可填商家给的域名）[$LD_ADDR]: " v
    v=${v:-$LD_ADDR}
    valid_ip "$v" || valid_domain "$v" || { err "地址格式不对：$v"; return 1; }
    LD_ADDR=${v%/*}
  fi
  if ((LD_SS)) || ld_direct; then
    read -rp "节点名称前缀 [${LD_NAME:-$(hostname -s)}]: " v
    v=${v:-${LD_NAME:-$(hostname -s)}}
    LD_NAME=$(tr -d "'\"\\\\ #" <<<"$v")
  fi
  ld_tls && [[ -z $LD_CN ]] && LD_CN=www.bing.com

  local v6def=n
  [[ $LD_V6 == 1 ]] && v6def=y
  if [[ -z $(ip -4 route show default 2>/dev/null) ]] && ! ld_warp; then
    v6def=y; warn "本机没有 IPv4 出口：出站必须允许 IPv6（或开启 WARP），否则节点不通"
  fi
  read -rp "出站允许 IPv6（默认只走 IPv4，避免 IPv6 地区不一致影响纯净度）？[$v6def]: " v
  case ${v:-$v6def} in
    [Yy]*) LD_V6=1 ;; *) LD_V6=0 ;;
  esac

  echo
  info "入站：$(ld_summary)"
  ((LD_SS)) && info "SS-2022 来源：${LD_ALLOW:-不限}"
  ld_upstream && info "出站经上游落地机 $LD_UP_ADDR:$LD_UP_PORT（$LD_UP_METHOD）"
  ld_warp && info "出站经 Cloudflare WARP（菜单 11 管理）"
  { ((LD_SS)) || ld_direct; } && info "节点地址 $LD_ADDR"
  info "出站 $([[ $LD_V6 == 1 ]] && echo "IPv4 优先，允许 IPv6" || echo "仅 IPv4")$([[ -n $(ld_memlimit) ]] && echo "；$(ld_tune_desc)")"
  confirm "应用？" Y || return

  ld_save
  if ! ld_apply; then
    if [[ -n $old_conf ]]; then
      (umask 077; printf '%s\n' "$old_conf" >"$LD_CONF")
      ld_load; ld_apply &>/dev/null
      err "应用失败，已恢复原配置"
    fi
    return 1
  fi
  rm -f "$LD_LEGACY_XRAY"
  # 终端二维码用，装不上不影响
  ld_direct && ! command -v qrencode >/dev/null && { pkg_install qrencode &>/dev/null || true; }
  # 先删旧配置的防火墙规则，再按新配置放行
  [[ -n $old_conf ]] && ( ld_load <(printf '%s\n' "$old_conf"); ld_fw_all delete )
  if ld_fw_all allow; then
    ok "本机防火墙已放行：$(ld_ports_list)"
  elif command -v nft >/dev/null && nft list ruleset 2>/dev/null | grep 'hook input.*policy drop' >/dev/null; then
    warn "检测到自定义 nftables 默认丢弃策略，请自行放行：$(ld_ports_list)"
  elif ((LD_SS)) && [[ -n $LD_ALLOW ]]; then
    warn "未启用 UFW / firewalld，SS-2022 的来源限制只能依靠云厂商安全组"
  fi
  ((LD_SS)) && warn "云厂商安全组需放行 TCP + UDP $LD_PORT$([[ -n $LD_ALLOW ]] && echo "（只对中转机 IP）")"
  ld_direct && warn "NAT 机需在商家面板把公网端口转发到上面的内网端口；普通 VPS 在安全组放行：$(ld_ports_list)"
  ld_hop_on && warn "端口跳跃：云厂商安全组还需放行 UDP $LD_HY_HOP（本机防火墙不用，转发后按 Hy2 端口放行）"
  ((LD_SS)) && ld_ensure_ntp
  ld_show_info
  if v6_stack && ! v6_disabled && ! ld_direct; then
    info "本机 IPv6 仍开启，纯落地机可在菜单 17 禁用"
  fi
  [[ $(cc_now) == bbr ]] || info "建议在菜单 16 开启 BBR"
}

