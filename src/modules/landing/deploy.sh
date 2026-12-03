# Reality 目标网站检查：TLS1.3（+ HTTP/2，curl 支持时），顺带测本机到它的 TCP 连接耗时
# 微软系域名用的人太多、特征明显，不允许用；走 Cloudflare 的网站不推荐（Reality 握手转发到 CF 节点，与本机 IP 段对不上）。
# 长流量库（各地都测）+ 本机在美西 / 日本 / 香港 / 新加坡（及周边）时的就近库，一起并发测速，挑延迟最低的作默认值；
# 都连不上时默认 Sony 日本官网。
readonly LD_SNI_DEFAULT=www.sony.jp
# 长流量库：大公司 / 开源项目的下载与更新站，长时间大流量连接是常态；可以走 CDN（Fastly、Akamai、CloudFront 等），
# 但不走 Cloudflare。2026-12 在东京、洛杉矶、香港、新加坡、法兰克福实测都是 TLS1.3 + H2 + X25519、无 Cloudflare。
readonly LD_SNI_LONG=(
  addons.mozilla.org download-installer.cdn.mozilla.net archive.mozilla.org www.mozilla.org support.mozilla.org
  steamcdn-a.akamaihd.net epicgames-download1.akamaized.net gamedownloads-rockstargames-com.akamaized.net
  vod-secure.twitch.tv download.nvidia.com swdist.apple.com dl.dell.com downloadmirror.intel.com
  ardownload2.adobe.com download.docker.com files.pythonhosted.org deb.debian.org dl-cdn.alpinelinux.org
  dlcdn.apache.org static.rust-lang.org dl.k8s.io dl.flathub.org cdn.openbsd.org
)
# 就近库：大学 / 研究机构 / 当地企业官网，不走 CDN（Cloudflare、Akamai、Fastly、CloudFront、Imperva、EdgeOne 等都排除），
# 服务器在当地机房或当地云区域，TLS1.3 + H2，不含微软 / 谷歌 / 苹果这类跨国大厂。2026-11 在当地实测；延迟相同时排前面的优先。
readonly LD_SNI_US_WEST=(
  www.sdsc.edu www.ics.uci.edu www.sandiego.edu www.washington.edu www.reed.edu www.up.edu
  www.unr.edu foothill.edu www.hmc.edu www.library.ucla.edu www.cpp.edu www.lmu.edu
  www.csueastbay.edu www.calacademy.org www.sonic.com www.quadranet.com
)
readonly LD_SNI_JP=(
  www.tmu.ac.jp www.toyo.ac.jp www.tufs.ac.jp www.saitama-u.ac.jp www.u-toyama.ac.jp www.ynu.ac.jp
  www.kanazawa-u.ac.jp www.aoyama.ac.jp www.chuo-u.ac.jp www.konan-u.ac.jp www.ritsumei.ac.jp
  www.ryukoku.ac.jp www.hit-u.ac.jp www.nig.ac.jp www.seinan-gu.ac.jp www.kindai.ac.jp
  www.yamada-denki.jp www.nojima.co.jp
)
readonly LD_SNI_HK=(
  hkust.edu.hk lib.hku.hk www.hkapa.edu www.chuhai.edu.hk www.hsu.edu.hk www.um.edu.mo
  www.hkah.org.hk www.hktvmall.com www.hkisp.org.hk www.citybus.com.hk www.sogo.com.hk
)
readonly LD_SNI_SG=(
  www.tll.org.sg www.oldchangkee.com www.stengg.com www.mustafa.com.sg www.transcab.com.sg
  www.sunteccity.com.sg www.bestdenki.com.sg www.aztech.com www.sea.com www.shopee.sg
  www.astons.com.sg www.tanglinclub.org.sg www.paragon.com.sg www.guocoland.com.sg www.yakun.com www.tunglok.com
)
# 地区判断：Cloudflare trace 的 loc（IP 所在国家）；美国 / 加拿大再看 colo（就近机房），落在这些机房才算美西
readonly LD_SNI_TRACE=https://www.cloudflare.com/cdn-cgi/trace
readonly LD_SNI_WEST_COLOS="LAX SJC SFO SEA PDX PHX LAS SAN SMF SLC DEN FAT OAK BUR ONT YVR"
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
# ld_sni_probe 域名 h2(0/1) → "HTTP版本 毫秒"（毫秒是 TCP 握手耗时，不含 DNS 解析）
ld_sni_probe() {
  local out
  local h2=()
  (($2)) && h2=(--http2)
  # 只要握手结果：HEAD 不下正文；curl 失败（超时等）时再试一次（不用 --retry：遇到 503 会复用连接，耗时变 0）
  out=$(curl -sI -o /dev/null --tlsv1.3 "${h2[@]}" --max-time 5 \
    -w '%{http_version} %{time_namelookup} %{time_connect}' "https://$1/" 2>/dev/null) ||
    out=$(curl -sI -o /dev/null --tlsv1.3 "${h2[@]}" --max-time 5 \
      -w '%{http_version} %{time_namelookup} %{time_connect}' "https://$1/" 2>/dev/null) || return 1
  LC_ALL=C awk '{ms = ($3 - $2) * 1000; printf "%s %d\n", $1, (ms > 0 ? ms + 0.5 : 0)}' <<<"$out"
}
ld_sni_check() {
  local h2=0 r
  ld_curl_h2 && h2=1
  r=$(ld_sni_probe "$1" "$h2") || { warn "$1 连不上或不支持 TLS1.3"; return 1; }
  if ((h2)) && [[ ${r%% *} != 2 ]]; then warn "$1 不支持 HTTP/2（协商到 HTTP/${r%% *}）"; return 1; fi
  ld_sni_cf "$1" && { warn "$1 走 Cloudflare，不适合做 Reality 目标"; return 1; }
  ok "$1 可用，延迟 ${r#* }ms"
}
# ld_cf_trace → Cloudflare trace 原文（优先 IPv4），取不到时返回 1（3x-ui 订阅旗帜也用它）
ld_cf_trace() {
  curl -4 -fsS --max-time 5 "$LD_SNI_TRACE" 2>/dev/null || curl -fsS --max-time 5 "$LD_SNI_TRACE" 2>/dev/null
}
# ld_sni_region → us-west / jp / hk / sg，不在预设地区时输出空（韩国归日本，台湾、澳门归香港，东南亚归新加坡）
ld_sni_region() {
  local t loc colo
  t=$(ld_cf_trace) || return 0
  loc=$(sed -n 's/^loc=//p' <<<"$t")
  colo=$(sed -n 's/^colo=//p' <<<"$t")
  case $loc in
    JP|KR) echo jp ;;
    HK|MO|TW) echo hk ;;
    SG|MY|ID|TH|VN|PH) echo sg ;;
    US|CA) [[ -n $colo && " $LD_SNI_WEST_COLOS " == *" $colo "* ]] && echo us-west ;;
  esac
  return 0
}
# ld_sni_rank 域名… → 测速（每批并发 4 个，太多会互相拖慢），输出可用的「毫秒 域名」，按延迟排序（同延迟按传入顺序）
ld_sni_rank() {
  local h2=0 d i=0 dir r
  local -a pids=()
  ld_curl_h2 && h2=1
  dir=$(mktemp -d) || return 1
  for d in "$@"; do
    {
      r=$(ld_sni_probe "$d" "$h2") && { ((!h2)) || [[ ${r%% *} == 2 ]]; } && echo "${r#* } $i $d" >"$dir/$i"
    } &
    pids+=($!)
    i=$((i + 1))
    ((${#pids[@]} < 4)) && continue
    wait "${pids[@]}" 2>/dev/null
    pids=()
  done
  ((${#pids[@]})) && wait "${pids[@]}" 2>/dev/null
  cat "$dir"/* 2>/dev/null | sort -n -k1,1 -k2,2 | awk '{print $1, $3}'
  rm -f "$dir"/*
  rmdir "$dir"
}
# 测速长流量库 + 本机地区的就近库：LD_SNI_RANK 是可用的「毫秒 域名」（按延迟排序，同延迟长流量库在前），
# LD_SNI_BEST 是最快且不走 Cloudflare 的
LD_SNI_RANK="" LD_SNI_BEST=""
ld_sni_auto() {
  local region name="" ms d
  local -a near=()
  LD_SNI_RANK="" LD_SNI_BEST=""
  region=$(ld_sni_region)
  case $region in
    us-west) name=美西; near=("${LD_SNI_US_WEST[@]}") ;;
    jp) name=日本; near=("${LD_SNI_JP[@]}") ;;
    hk) name=香港; near=("${LD_SNI_HK[@]}") ;;
    sg) name=新加坡; near=("${LD_SNI_SG[@]}") ;;
  esac
  if [[ -n $name ]]; then
    info "本机在${name}，测速 ${#LD_SNI_LONG[@]} 个长流量网站 + ${#near[@]} 个就近网站 ..."
  else
    info "本机不在就近库地区，测速 ${#LD_SNI_LONG[@]} 个长流量网站 ..."
  fi
  LD_SNI_RANK=$(ld_sni_rank "${LD_SNI_LONG[@]}" "${near[@]}")
  [[ -n $LD_SNI_RANK ]] || { warn "预设网站都连不上，默认 $LD_SNI_DEFAULT"; return 1; }
  while read -r ms d; do
    ld_sni_cf "$d" && continue
    LD_SNI_BEST=$d
    ok "推荐 $d，延迟 ${ms}ms"
    return 0
  done <<<"$LD_SNI_RANK"
  return 1
}
# Reality 目标默认值放 LD_SNI_DEF（设全局变量，不能在 $(...) 里调）：
# 已有的沿用（换了已导入的客户端就连不上），没有就用按地区挑出的，都没有用 Sony
ld_sni_pick_default() {
  local cur=$1
  ld_sni_banned "$cur" && { warn "$cur 是微软系域名，已禁用"; cur=""; }
  ld_sni_auto
  LD_SNI_DEF=${cur:-${LD_SNI_BEST:-$LD_SNI_DEFAULT}}
  if [[ -n $cur && -n $LD_SNI_BEST && $cur != "$LD_SNI_BEST" ]]; then
    info "回车沿用 $cur，换推荐的就输入 $LD_SNI_BEST"
  fi
  return 0
}
# 测速结果按长流量库 / 就近库分开，各列延迟最低的 5 个
ld_sni_suggest() {
  local d ms long="" near=""
  [[ -n $LD_SNI_RANK ]] || return 0
  while read -r ms d; do
    if [[ " ${LD_SNI_LONG[*]} " == *" $d "* ]]; then long+="    $d  ${ms}ms"$'\n'; else near+="    $d  ${ms}ms"$'\n'; fi
  done <<<"$LD_SNI_RANK"
  [[ -n $long ]] && { info "长流量网站："; printf '%s' "$long" | head -n 5; }
  [[ -n $near ]] && { info "就近网站："; printf '%s' "$near" | head -n 5; }
  return 0
}
# Reality 目标测试（3x-ui 和节点菜单里单独用，不改配置）：先测当前目标，再测预设网站，然后逐个测输入的网站
ld_sni_test() {
  local cur=${1:-} v
  title "Reality 目标测试"
  command -v curl &>/dev/null || pkg_install curl || return 1
  if [[ -n $cur ]]; then
    info "当前目标 $cur"
    ld_sni_banned "$cur" && warn "$cur 是微软系域名，建议更换"
    ld_sni_check "$cur"
  fi
  ld_sni_auto
  ld_sni_suggest
  while :; do
    read -rp "测试其它网站（回车结束）: " v || return 0
    v=${v,,}; v=${v#*://}; v=${v%%/*}; v=${v%%:*}
    [[ -n $v ]] || return 0
    valid_domain "$v" || { err "域名无效：$v"; continue; }
    ld_sni_banned "$v" && { err "不能用微软系域名"; continue; }
    ld_sni_check "$v"
  done
}
# Reality 目标网站与密钥（VLESS 和 Reality 模式的 AnyTLS 共用）
ld_ask_reality() {
  local v d
  ld_sni_pick_default "$LD_VL_SNI"
  d=$LD_SNI_DEF
  while :; do
    read -rp "Reality 目标网站（就近、不走 CDN）[$d]: " v || return 1
    v=${v:-$d}
    valid_domain "$v" || { err "域名格式不对：$v"; continue; }
    ld_sni_banned "$v" && { err "不能用微软系域名"; continue; }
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
  title "部署 / 重新配置"
  local -A keep=()
  local k
  if [[ ${1:-} == keep_up ]]; then
    for k in LD_UP_ADDR LD_UP_PORT LD_UP_METHOD LD_UP_KEY LD_UP_NAME; do keep[$k]=${!k}; done
  fi
  has_init || { err "需要 systemd 或 OpenRC"; return 1; }
  if nn_detected && ! [[ -s $LD_CONF ]]; then
    warn "发现旧版 nat-node.sh 节点"
    confirm "迁移它（密钥不变）？" Y && { ld_import_natnode; return; }
  fi
  if [[ -f $LD_UNIT_FILE ]] && ! grep -F 'server-harden' "$LD_UNIT_FILE" >/dev/null; then
    err "$LD_UNIT_FILE 不是本脚本创建的"; return 1
  fi
  ld_load
  for k in "${!keep[@]}"; do printf -v "$k" '%s' "${keep[$k]}"; done
  local old_conf v p sel allow=()
  old_conf=$(cat "$LD_CONF" 2>/dev/null)
  LD_OLD_PORTS=" $(ld_ports_list)"
  ui_item 1 "SS-2022（给中转机，或直连）"
  ui_item 2 "VLESS-Reality"
  ui_item 3 "AnyTLS"
  ui_item 4 "Hysteria2"
  ld_upstream && info "本机作中转，上游 $LD_UP_ADDR:$LD_UP_PORT"
  echo "  回车保留 [] 里的值"
  sel="" p=1
  ld_upstream && p=2
  ((LD_SS)) && sel+=1; ((LD_VL)) && sel+=2; ((LD_AT)) && sel+=3; ((LD_HY)) && sel+=4
  read -rp "启用（可多选，如 24）[${sel:-$p}]: " v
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
    ld_ask_port "SS" tcp "${LD_PORT:-$(rand_free_port)}" "$LD_SS_PUB" || return 1
    ld_port_busy udp "$P_IN" && { err "udp 端口 $P_IN 已被占用"; return 1; }
    LD_PORT=$P_IN LD_SS_PUB=$P_PUB
    # 填了但一个都不合法时重问：不能静默变成全网放行
    while :; do
      read -rp "只放行中转机 IP（空格分隔，- 不限）[${LD_ALLOW:-不限}]: " v
      if [[ $v == - ]]; then LD_ALLOW=""
      elif [[ -n $v ]]; then
        allow=()
        for p in $v; do valid_ip "$p" && allow+=("$p") || err "IP 无效，已忽略：$p"; done
        ((${#allow[@]})) || { err "没有有效 IP，请重填（不限填 -）"; continue; }
        LD_ALLOW="${allow[*]}"
      fi
      break
    done
    [[ -n $LD_KEY ]] || LD_KEY=$(ld_gen_key)
  fi
  if ((LD_VL)); then
    echo; info "VLESS-Reality"
    ld_ask_port "VLESS" tcp "${LD_VL_PORT:-$(rand_free_port)}" "$LD_VL_PUB" || return 1
    LD_VL_PORT=$P_IN LD_VL_PUB=$P_PUB
    [[ -n $LD_VL_UUID ]] || LD_VL_UUID=$("$LD_BIN" generate uuid)
  fi
  if ((LD_AT)); then
    echo; info "AnyTLS"
    ld_ask_port "AnyTLS" tcp "${LD_AT_PORT:-$(rand_free_port)}" "$LD_AT_PUB" || return 1
    LD_AT_PORT=$P_IN LD_AT_PUB=$P_PUB
    echo
    ui_item 1 "自签证书（Clash 可用）"
    ui_item 2 "Reality（仅 sing-box 内核客户端）"
    read -rp "AnyTLS 加密 [$((LD_AT_REALITY + 1))]: " v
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
    ld_ask_port "Hy2（UDP）" udp "${LD_HY_PORT:-${LD_VL_PORT:-${LD_AT_PORT:-$(rand_free_port)}}}" \
      "${LD_HY_PUB:-${LD_VL_PUB:-$LD_AT_PUB}}" || return 1
    LD_HY_PORT=$P_IN LD_HY_PUB=$P_PUB
    [[ -n $LD_HY_PASS ]] || LD_HY_PASS=$(ld_rand 16)
    read -rp "端口跳跃范围（如 20000-30000，- 关闭）[${LD_HY_HOP:-不开}]: " v
    if [[ $v == - ]]; then LD_HY_HOP=""
    elif [[ -n $v ]]; then LD_HY_HOP=$v
    fi
  fi
  ld_port_conflict && return 1
  if ld_hop_on; then
    ld_valid_hop "$LD_HY_HOP" || return 1
    pkg_install nftables || return 1
    ld_hop_rules | nft -c -f - &>/dev/null ||
      { err "nftables 无权限（容器常见），不能开端口跳跃"; return 1; }
    [[ -n $LD_HY_PUB && $LD_HY_PUB != "$LD_HY_PORT" ]] &&
      warn "NAT 机：$LD_HY_HOP 需商家同号映射，否则只有主端口可用"
  fi

  # 节点地址：直连客户端和中转机（SS 出站 / ss:// 链接）都用它，NAT 机常要换成商家给的域名
  if ((LD_SS)) || ld_direct; then
    echo
    [[ -n $LD_ADDR ]] || { info "探测公网地址 ..."; LD_ADDR=$(net_probe 4); LD_ADDR=${LD_ADDR:-$(local_ip4)}; }
    read -rp "节点地址（IP 或域名）[$LD_ADDR]: " v
    v=${v:-$LD_ADDR}
    valid_ip "$v" || valid_domain "$v" || { err "地址无效：$v"; return 1; }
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
    v6def=y; warn "本机没有 IPv4 出口，需允许 IPv6 或开 WARP"
  fi
  read -rp "出站允许 IPv6？[$v6def]: " v
  case ${v:-$v6def} in
    [Yy]*) LD_V6=1 ;; *) LD_V6=0 ;;
  esac

  echo
  info "入站：$(ld_summary)"
  ((LD_SS)) && info "SS-2022 来源：${LD_ALLOW:-不限}"
  ld_upstream && info "出站：上游 $LD_UP_ADDR:$LD_UP_PORT"
  ld_warp && info "出站：WARP"
  { ((LD_SS)) || ld_direct; } && info "地址：$LD_ADDR"
  info "出站：$([[ $LD_V6 == 1 ]] && echo "IPv4 + IPv6" || echo "仅 IPv4")"
  [[ -n $(ld_memlimit) ]] && info "$(ld_tune_desc)"
  confirm "开始部署？" Y || return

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
    ok "防火墙已放行：$(ld_ports_list)"
  elif command -v nft >/dev/null && nft list ruleset 2>/dev/null | grep 'hook input.*policy drop' >/dev/null; then
    warn "nftables 默认拒绝，请自行放行：$(ld_ports_list)"
  elif ((LD_SS)) && [[ -n $LD_ALLOW ]]; then
    warn "没有 UFW / firewalld，来源限制只能靠安全组"
  fi
  warn "安全组 / NAT 转发记得放行：$(ld_ports_list)$(ld_hop_on && echo " udp:$LD_HY_HOP")"
  ((LD_SS)) && ld_ensure_ntp
  ld_show_info
  if v6_stack && ! v6_disabled && ! ld_direct; then
    info "可在菜单 17 关闭 IPv6"
  fi
  [[ $(cc_now) == bbr ]] || info "建议在菜单 16 开启 BBR"
}

