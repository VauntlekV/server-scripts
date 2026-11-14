# ---- WARP 出站：sing-box 自带 WireGuard 端点连 Cloudflare WARP，节点流量从 WARP 出去 ----
# 不装 wgcf / wireproxy / warp-cli：本脚本直接向 Cloudflare 注册免费账号，密钥存在 $LD_CONF（root 600）。
# 只影响节点流量（route.final = warp），SSH 等本机流量仍走原网卡；关闭时保留账号，再开出口不变。
# 本机作中转时出口是上游落地机，WARP 不生效。
readonly LD_WARP_API=https://api.cloudflareclient.com/v0a2158
readonly LD_WARP_TRACE=https://www.cloudflare.com/cdn-cgi/trace

ld_warp() { ((LD_WARP)) && [[ -n $LD_WARP_PRIV ]] && ! ld_upstream; }

# ld_warp_api 方法 路径 [JSON]：Authorization 头经 stdin 传给 curl，不出现在进程列表里
ld_warp_api() {
  local data=()
  [[ -n ${3:-} ]] && data=(--data "$3")
  # 用 if 而不是 &&：脚本开了 pipefail，没 token 时左侧返回 1 会让整条管道算失败
  { if [[ -n $LD_WARP_TOKEN ]]; then printf 'header = "Authorization: Bearer %s"\n' "$LD_WARP_TOKEN"; fi; } |
    curl -fsS --tlsv1.3 --max-time 15 -K - -X "$1" -H 'User-Agent: okhttp/3.12.1' -H 'CF-Client-Version: a-6.10-2158' \
      -H 'Content-Type: application/json' "${data[@]}" "$LD_WARP_API$2"
}

# curl 报错 → 原因
ld_warp_why() {
  case $(cat "$1" 2>/dev/null) in
    *" 429"*) echo "Cloudflare 限流（本机 IP 注册太频繁）" ;;
    *" 4"[0-9][0-9]*) echo "接口拒绝（$(grep -o 'error: [0-9]*' "$1" | head -1)）" ;;
    "") echo "返回内容无法识别" ;;
    *) echo "连不上 api.cloudflareclient.com" ;;
  esac
}

# 注册新账号 → LD_WARP_*（不改 LD_WARP 开关）
ld_warp_register() {
  local kp pub r v4 v6 ep res body i errf iid
  info "注册 Cloudflare WARP 账号 ..."
  errf=$(mktemp) || return 1
  # 注册接口按来源 IP 限流（429 / error 1015），隔一会儿就能恢复：最多试 8 次，每次间隔 15 秒；
  # 每次都换新密钥（同一公钥重复注册会 401）
  for i in 1 2 3 4 5 6 7 8; do
    kp=$("$LD_BIN" generate wg-keypair) || { err "生成 WireGuard 密钥失败"; rm -f "$errf"; return 1; }
    pub=$(awk '/PublicKey/{print $2}' <<<"$kp")
    # 与官方客户端一样带随机 install_id / fcm_token
    iid=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 22)
    body=$(jq -nc --arg k "$pub" --arg t "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" --arg iid "$iid" \
      --arg fcm "$iid:APA91b$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 134)" \
      '{key: $k, install_id: $iid, fcm_token: $fcm, tos: $t, model: "PC", serial_number: $iid, locale: "en-US"}')
    r=$(ld_warp_api POST /reg "$body" 2>"$errf") && jq -e '.config.peers[0]' <<<"$r" &>/dev/null && break
    r=""
    ((i < 8)) || break
    warn "注册未成功（$(ld_warp_why "$errf")），15 秒后重试（$i/7）..."
    sleep 15
  done
  if [[ -z $r ]]; then
    err "WARP 注册失败：$(ld_warp_why "$errf")"; rm -f "$errf"; return 1
  fi
  rm -f "$errf"
  v4=$(jq -r '.config.interface.addresses.v4 // empty' <<<"$r")
  v6=$(jq -r '.config.interface.addresses.v6 // empty' <<<"$r")
  res=$(jq -r '.config.client_id // empty' <<<"$r" | base64 -d 2>/dev/null | od -An -tu1 | xargs | tr ' ' ',')
  # 本机有 IPv4 出口就用 v4 端点，纯 IPv6 机器用 v6 端点
  if [[ -n $(ip -4 route show default 2>/dev/null) ]]; then
    ep=$(jq -r '.config.peers[0].endpoint.v4 // empty' <<<"$r"); ep=${ep%:*}
  else
    ep=$(jq -r '.config.peers[0].endpoint.v6 // empty' <<<"$r"); ep=${ep%:*}; ep=${ep#[}; ep=${ep%]}
  fi
  LD_WARP_PRIV=$(awk '/PrivateKey/{print $2}' <<<"$kp")
  LD_WARP_PEER=$(jq -r '.config.peers[0].public_key // empty' <<<"$r")
  LD_WARP_PORT=$(jq -r '.config.peers[0].endpoint.host // empty' <<<"$r"); LD_WARP_PORT=${LD_WARP_PORT##*:}
  LD_WARP_EP=$ep LD_WARP_V4=$v4 LD_WARP_V6=$v6 LD_WARP_RES=$res
  LD_WARP_ID=$(jq -r '.id // empty' <<<"$r") LD_WARP_TOKEN=$(jq -r '.token // empty' <<<"$r")
  ld_valid_port "$LD_WARP_PORT" || LD_WARP_PORT=2408
  if [[ -z $LD_WARP_PRIV || -z $LD_WARP_PEER || -z $LD_WARP_EP || -z $LD_WARP_V4 || ! $LD_WARP_RES =~ ^[0-9]+,[0-9]+,[0-9]+$ ]]; then
    err "WARP 注册返回的格式无法识别"; ld_warp_clear; return 1
  fi
  ok "WARP 账号已注册"
}

ld_warp_clear() {
  LD_WARP=0 LD_WARP_PRIV="" LD_WARP_PEER="" LD_WARP_EP="" LD_WARP_PORT="" LD_WARP_V4="" LD_WARP_V6=""
  LD_WARP_RES="" LD_WARP_ID="" LD_WARP_TOKEN=""
}

# 注销账号（尽力而为，失败不影响本地清理）
ld_warp_unregister() {
  [[ -n $LD_WARP_ID && -n $LD_WARP_TOKEN ]] && ld_warp_api DELETE "/reg/$LD_WARP_ID" &>/dev/null
  ld_warp_clear
}

# sing-box WireGuard 端点（1.12+ endpoints 格式）
ld_warp_json() {
  jq -n --arg priv "$LD_WARP_PRIV" --arg peer "$LD_WARP_PEER" --arg ep "$LD_WARP_EP" --arg port "$LD_WARP_PORT" \
    --arg v4 "$LD_WARP_V4" --arg v6 "$LD_WARP_V6" --arg res "$LD_WARP_RES" '{
    type: "wireguard", tag: "warp", mtu: 1280,
    address: ([$v4 + "/32"] + (if $v6 != "" then [$v6 + "/128"] else [] end)),
    private_key: $priv,
    peers: [{address: $ep, port: ($port | tonumber), public_key: $peer,
             allowed_ips: ["0.0.0.0/0", "::/0"], reserved: ($res | split(",") | map(tonumber)),
             persistent_keepalive_interval: 25}]
  }'
}

# 经 WARP 访问 Cloudflare trace：另起一个临时 sing-box（只含 WARP 端点 + 本机回环 SOCKS 入站），
# 不碰正在运行的服务；WireGuard 握手需要一两秒，最多等 15 秒
ld_warp_test() {
  local tmp log port pid out="" i
  tmp=$(mktemp) && log=$(mktemp) || return 1
  port=$(rand_free_port)
  (umask 077; jq -n --argjson w "$(ld_warp_json)" --argjson p "$port" '{
    log: {level: "error"},
    inbounds: [{type: "socks", tag: "test-in", listen: "127.0.0.1", listen_port: $p}],
    endpoints: [$w], outbounds: [{type: "direct", tag: "direct"}], route: {final: "warp"}}' >"$tmp")
  "$LD_BIN" run -c "$tmp" >"$log" 2>&1 &
  pid=$!
  for i in {1..15}; do
    sleep 1
    kill -0 "$pid" 2>/dev/null || break
    out=$(curl -s --max-time 5 --socks5-hostname "127.0.0.1:$port" "$LD_WARP_TRACE" 2>/dev/null)
    grep -qx 'warp=on' <<<"$out" && break
  done
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  rm -f "$tmp"
  if grep -qx 'warp=on' <<<"$out"; then
    rm -f "$log"
    ok "WARP 出口正常：$(awk -F= '$1=="loc"{l=$2} $1=="colo"{c=$2} END{print "地区 " l "，Cloudflare 节点 " c}' <<<"$out")"
  else
    err "经 WARP 访问失败（UDP $LD_WARP_PORT 可能被云厂商或运营商拦截，可在本菜单重新注册再试）"
    head -n 3 "$log" | sed 's/^/    /'
    rm -f "$log"
    return 1
  fi
}

ld_warp_menu() {
  title "WARP 出站（Cloudflare WARP 作节点出口）"
  ld_ready || return 1
  if ld_upstream; then
    warn "本机作中转时出口是上游落地机，WARP 不生效；先在 4) 取消中转"
    return 0
  fi
  local c
  if ((LD_WARP)); then
    info "WARP 出站已开启：节点流量从 Cloudflare WARP 出去"
    echo
    ui_item 1 "检测出口"
    ui_item 2 "重新注册（换 WARP 账号与出口 IP）"
    ui_item 3 "关闭（恢复本机直连出站，保留账号）"
    ui_prompt c
    case $c in
      1) ld_warp_test ;;
      2) ld_warp_reregister ;;
      3) LD_WARP=0; ld_save; ld_apply && ok "已关闭 WARP 出站" ;;
    esac
    return
  fi
  cat <<'EOF'
  本机 IP 被风控（验证码、AI / 流媒体拒绝访问）时，让节点流量改从 Cloudflare WARP 出去。
  只影响节点流量，SSH 等本机流量不变；WARP 走 UDP（默认 2408），云厂商需允许出站 UDP。
  WARP 出口是共享 IP，速度与稳定性不如直连，部分网站也会识别 WARP。
EOF
  confirm "开启 WARP 出站？" Y || return 0
  if [[ -z $LD_WARP_PRIV ]]; then ld_warp_register || return 1; fi
  # 先单独测通再切换，测不通不动正在运行的节点
  ld_warp_test || { ld_save; warn "未开启 WARP 出站（账号已保存，可稍后重试）"; return 1; }
  LD_WARP=1
  ld_save
  ld_apply || { LD_WARP=0; ld_save; ld_apply; return 1; }
  ok "已开启 WARP 出站"
}

# 换账号：新账号测通后才切换并注销旧账号；失败则保持原样
ld_warp_reregister() {
  local old_id=$LD_WARP_ID old_token=$LD_WARP_TOKEN v saved=()
  for v in LD_WARP_PRIV LD_WARP_PEER LD_WARP_EP LD_WARP_PORT LD_WARP_V4 LD_WARP_V6 LD_WARP_RES LD_WARP_ID LD_WARP_TOKEN; do
    saved+=("$v=${!v}")
  done
  LD_WARP_TOKEN=""
  if ! ld_warp_register || ! ld_warp_test; then
    for v in "${saved[@]}"; do printf -v "${v%%=*}" '%s' "${v#*=}"; done
    LD_WARP=1; warn "已保留原 WARP 账号"; return 1
  fi
  LD_WARP=1
  ld_save
  ld_apply || return 1
  # 注销旧账号
  [[ -n $old_id && -n $old_token ]] && ( LD_WARP_TOKEN=$old_token; ld_warp_api DELETE "/reg/$old_id" &>/dev/null )
  ok "已换用新的 WARP 账号"
}
