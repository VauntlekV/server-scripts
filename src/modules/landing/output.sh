ld_show_info() {
  ld_load
  ((LD_SS)) && ld_relay_info
  ld_direct && ld_client_info
  return 0
}

ld_relay_info() {
  local ip name link port=${LD_SS_PUB:-$LD_PORT}
  ip=${LD_ADDR:-$(net_probe 4)}; ip=${ip:-$(local_ip4)}
  name="landing-$(hostname -s)"
  link="ss://$(printf '%s' "$LD_METHOD:$LD_KEY" | base64 -w0 | tr '+/' '-_' | tr -d '=')@$ip:$port#$name"
  title "中转机（3x-ui）配置"
  echo "  地址 $ip  端口 $port  加密 $LD_METHOD"
  echo "  密钥 $LD_KEY"
  echo
  echo "  ${C_W}1. 添加出站${C_0}：面板 → Xray 设置 → 出站 → 添加出站 → JSON，粘贴："
  jq -n --arg tag "$name" --arg ip "$ip" --argjson port "$port" --arg m "$LD_METHOD" --arg k "$LD_KEY" \
    '{tag: $tag, protocol: "shadowsocks", settings: {servers: [{address: $ip, port: $port, method: $m, password: $k}]}}' |
    sed 's/^/    /'
  echo "     （也可以在同一处用链接导入：$link）"
  echo "  ${C_W}2. 添加路由规则${C_0}：Xray 设置 → 路由规则 → 添加：入站标签选你的入站（如 inbound-443），"
  echo "     出站标签选 $name；保存后重启 Xray"
  echo "  中转机 Xray 不要把域名提前解析成 IP（路由 domainStrategy 保持 AsIs / IPIfNonMatch 即可），"
  echo "  让落地机自己解析，DNS 与出口地区才一致"
  echo "  中转机 3x-ui 依赖 Xray 的 Shadowsocks（新版已标记弃用）：升级前看更新说明，出问题可在面板首页切回旧版 Xray"
  echo
  echo "  ${C_W}不用 3x-ui 也行${C_0}：中转机直接运行下面这行，粘贴上面的 ss:// 链接，"
  echo "  自动部署 sing-box 中转（VLESS-Reality / Hy2 等入站 → 本落地机）："
  echo "    bash <(curl -fsSL https://sh.vauntlek.cc/v-core.sh) --relay"
  [[ -n $LD_ALLOW ]] && echo "  本机 SS 只放行 $LD_ALLOW，中转机 IP 不在其中时到菜单 1 里加上"
}

ld_urlenc() { printf '%s' "$1" | jq -sRr @uri; }
ld_urldec() { printf '%b' "${1//%/\\x}"; }
# base64 / base64url，补齐 =
ld_b64d() {
  local s=${1//-/+}
  s=${s//_//}
  while ((${#s} % 4)); do s+="="; done
  base64 -d <<<"$s" 2>/dev/null
}

# ld_parse_ss 链接 → LD_UP_*：SIP002（userinfo 为 URL 编码明文或 base64url）与整段 base64 的旧格式都认
ld_parse_ss() {
  local s=${1#ss://} name="" ui hp
  [[ $1 == ss://* ]] || return 1
  if [[ $s == *'#'* ]]; then name=${s#*#}; s=${s%%#*}; fi
  s=${s%%\?*}; s=${s%/}
  [[ $s == *@* ]] || s=$(ld_b64d "$s") || return 1
  ui=${s%@*} hp=${s##*@}
  ui=$(ld_urldec "$ui")
  [[ $ui == *:* ]] || ui=$(ld_b64d "$ui") || return 1
  LD_UP_METHOD=${ui%%:*} LD_UP_KEY=${ui#*:}
  if [[ $hp == \[* ]]; then
    LD_UP_ADDR=${hp%%]*} LD_UP_PORT=${hp##*]:}; LD_UP_ADDR=${LD_UP_ADDR#[}
  else
    LD_UP_ADDR=${hp%:*} LD_UP_PORT=${hp##*:}
  fi
  LD_UP_NAME=$(ld_urldec "$name")
  [[ -n $LD_UP_METHOD && -n $LD_UP_KEY && $LD_UP_KEY != *[[:space:]]* ]] && ld_valid_port "$LD_UP_PORT" &&
    { valid_ip "$LD_UP_ADDR" || valid_domain "$LD_UP_ADDR"; }
}

# 本机作中转：客户端 → 本机（VLESS-Reality / Hy2 等）→ SS-2022 → 上游落地机
ld_relay_setup() {
  title "本机作中转（上游落地机）"
  local link=${1:-} c
  ld_load
  if ld_upstream && [[ -z $link ]]; then
    info "当前上游 $LD_UP_ADDR:$LD_UP_PORT（$LD_UP_METHOD）${LD_UP_NAME:+，$LD_UP_NAME}"
    echo "  1) 更换上游  2) 取消中转（恢复本机直连出站）"
    read -rp "选择（回车返回）: " c
    case $c in
      1) ;;
      2) ld_relay_off; return ;;
      *) return 0 ;;
    esac
  fi
  if [[ -z $link ]]; then
    cat <<'EOF'
  客户端连本机，本机把流量经 SS-2022 转给上游落地机，出口 IP 是落地机的。
  在落地机上运行 v nat --info，复制「中转机配置」里的 ss:// 链接（落地机需先开 SS-2022）。
EOF
    read -rsp "粘贴上游落地机的 ss:// 链接（输入不回显）: " link || return 1
    echo
  fi
  ld_parse_ss "$link" || { err "链接无法识别（要 ss://...@地址:端口 格式，不支持插件）"; return 1; }
  info "上游 $LD_UP_ADDR:$LD_UP_PORT（$LD_UP_METHOD）${LD_UP_NAME:+，$LD_UP_NAME}"
  [[ $LD_UP_METHOD == 2022-* ]] || warn "上游不是 SS-2022 加密（$LD_UP_METHOD），能用但不推荐"
  if timeout 5 bash -c ">/dev/tcp/$LD_UP_ADDR/$LD_UP_PORT" 2>/dev/null; then
    ok "上游 TCP 端口可达"
  else
    warn "连不上上游 TCP $LD_UP_PORT：落地机若限制了 SS 来源，需在落地机 v nat → 1 里加入本机 IP（$(net_probe 4)）"
    confirm "仍然继续？" N || return 1
  fi
  ld_deploy keep_up
}

ld_relay_off() {
  ld_ready || return 1
  confirm "取消中转，客户端流量改从本机直接出去？" Y || return 0
  LD_UP_ADDR="" LD_UP_PORT="" LD_UP_METHOD="" LD_UP_KEY="" LD_UP_NAME=""
  ld_save
  ld_apply && ok "已恢复本机直连出站"
}

# 客户端直连：分享链接、mihomo 配置、sing-box 出站、base64 订阅，同时存到 $LD_LINKS；终端里可再看二维码
ld_client_info() {
  local h=$LD_ADDR fp="" cert="" rq links=()
  [[ $h == *:* ]] && h="[$h]"
  if ld_tls && [[ -s $LD_CERT ]]; then fp=$(ld_cert_sha256); cert=$(<"$LD_CERT"); fi
  rq="security=reality&sni=$LD_VL_SNI&fp=chrome&pbk=$LD_VL_PBK&sid=$LD_VL_SID&type=tcp"
  ((LD_VL)) && links+=("vless://$LD_VL_UUID@$h:${LD_VL_PUB:-$LD_VL_PORT}?encryption=none&flow=xtls-rprx-vision&$rq#$(ld_urlenc "$LD_NAME-vless")")
  if ((LD_AT && LD_AT_REALITY)); then
    links+=("anytls://$LD_AT_PASS@$h:${LD_AT_PUB:-$LD_AT_PORT}/?$rq#$(ld_urlenc "$LD_NAME-anytls")")
  elif ((LD_AT)); then
    links+=("anytls://$LD_AT_PASS@$h:${LD_AT_PUB:-$LD_AT_PORT}/?sni=$LD_CN&insecure=1#$(ld_urlenc "$LD_NAME-anytls")")
  fi
  ((LD_HY)) && links+=("hysteria2://$LD_HY_PASS@$h:${LD_HY_PUB:-$LD_HY_PORT}/?sni=$LD_CN&alpn=h3&insecure=1&pinSHA256=$fp${LD_HY_HOP:+&mport=$LD_HY_HOP}#$(ld_urlenc "$LD_NAME-hy2")")
  # SIP002：2022 系列的 userinfo 用 URL 编码明文（不用 base64）
  ld_ss_client && links+=("ss://$LD_METHOD:$(ld_urlenc "$LD_KEY")@$h:${LD_SS_PUB:-$LD_PORT}#$(ld_urlenc "$LD_NAME-ss")")
  {
    title "客户端节点链接（v2rayN / NekoBox / Shadowrocket / Karing 等可直接导入）"
    printf '%s\n\n' "${links[@]}"
    title "mihomo / Clash Meta（proxies 段）"
    ((LD_VL)) && cat <<EOF
  - name: $LD_NAME-vless
    type: vless
    server: $LD_ADDR
    port: ${LD_VL_PUB:-$LD_VL_PORT}
    uuid: $LD_VL_UUID
    network: tcp
    udp: true
    tls: true
    flow: xtls-rprx-vision
    servername: $LD_VL_SNI
    client-fingerprint: chrome
    reality-opts:
      public-key: $LD_VL_PBK
      short-id: $LD_VL_SID
EOF
    ((LD_AT && !LD_AT_REALITY)) && cat <<EOF
  - name: $LD_NAME-anytls
    type: anytls
    server: $LD_ADDR
    port: ${LD_AT_PUB:-$LD_AT_PORT}
    password: $LD_AT_PASS
    udp: true
    sni: $LD_CN
    skip-cert-verify: true
    fingerprint: $fp
EOF
    ((LD_AT && LD_AT_REALITY)) && echo "  # AnyTLS-Reality：mihomo 不支持，未列出（用下面的 sing-box 配置或分享链接）"
    ((LD_HY)) && cat <<EOF
  - name: $LD_NAME-hy2
    type: hysteria2
    server: $LD_ADDR
    port: ${LD_HY_PUB:-$LD_HY_PORT}
${LD_HY_HOP:+    ports: $LD_HY_HOP
    hop-interval: 30
}    password: $LD_HY_PASS
    sni: $LD_CN
    alpn: [h3]
    skip-cert-verify: true
    fingerprint: $fp
EOF
    ld_ss_client && cat <<EOF
  - name: $LD_NAME-ss
    type: ss
    server: $LD_ADDR
    port: ${LD_SS_PUB:-$LD_PORT}
    cipher: $LD_METHOD
    password: "$LD_KEY"
    udp: true
EOF
    title "sing-box 客户端（outbounds 段，SFA / SFI / SFM 等；自签证书已内嵌，无需跳过验证）"
    ld_singbox_out "$cert"
    title "订阅（base64：存成文件放到任意静态地址，即可当订阅链接导入 v2rayN / Shadowrocket 等）"
    printf '%s\n' "${links[@]}" | base64 -w0
    echo; echo
    [[ -n $fp ]] && echo "自签证书 SHA256：$fp（客户端支持固定证书时填上，比单纯跳过验证安全）"
  } | (umask 077; tee "$LD_LINKS")
  echo "以上内容已保存到 $LD_LINKS"
  ld_qr "${links[@]}"
}

# sing-box 客户端出站 JSON；自签证书直接内嵌（certificate），不用 insecure
ld_singbox_out() {
  jq -n --arg name "$LD_NAME" --arg addr "$LD_ADDR" --arg cert "$1" --arg cn "$LD_CN" \
    --argjson vl "$LD_VL" --arg vlp "${LD_VL_PUB:-$LD_VL_PORT}" --arg uuid "$LD_VL_UUID" \
    --arg sni "$LD_VL_SNI" --arg pbk "$LD_VL_PBK" --arg sid "$LD_VL_SID" \
    --argjson at "$LD_AT" --argjson atr "$LD_AT_REALITY" --arg atp "${LD_AT_PUB:-$LD_AT_PORT}" --arg atpass "$LD_AT_PASS" \
    --argjson hy "$LD_HY" --arg hyp "${LD_HY_PUB:-$LD_HY_PORT}" --arg hypass "$LD_HY_PASS" --arg hop "$LD_HY_HOP" \
    --argjson ss "$(ld_ss_client && echo 1 || echo 0)" --arg ssp "${LD_SS_PUB:-$LD_PORT}" \
    --arg method "$LD_METHOD" --arg key "$LD_KEY" '
    {enabled: true, server_name: $sni, utls: {enabled: true, fingerprint: "chrome"},
     reality: {enabled: true, public_key: $pbk, short_id: $sid}} as $reality |
    ({enabled: true, server_name: $cn} +
     (if $cert != "" then {certificate: $cert} else {insecure: true} end)) as $tls |
    {outbounds: (
      (if $vl == 1 then [{type: "vless", tag: ($name + "-vless"), server: $addr, server_port: ($vlp | tonumber),
                          uuid: $uuid, flow: "xtls-rprx-vision", tls: $reality}] else [] end) +
      (if $at == 1 then [{type: "anytls", tag: ($name + "-anytls"), server: $addr, server_port: ($atp | tonumber),
                          password: $atpass, tls: (if $atr == 1 then $reality else $tls end)}] else [] end) +
      (if $hy == 1 then [{type: "hysteria2", tag: ($name + "-hy2"), server: $addr, server_port: ($hyp | tonumber),
                          password: $hypass, tls: ($tls + {alpn: ["h3"]})} +
                         (if $hop != "" then {server_ports: [$hop | sub("-"; ":")], hop_interval: "30s"} else {} end)]
       else [] end) +
      (if $ss == 1 then [{type: "shadowsocks", tag: ($name + "-ss"), server: $addr, server_port: ($ssp | tonumber),
                          method: $method, password: $key}] else [] end))}'
}

# 终端二维码（手机扫码导入）：只在交互终端、装了 qrencode 时问
ld_qr() {
  [[ -t 0 && -t 1 ]] && command -v qrencode >/dev/null && (($#)) || return 0
  confirm "显示二维码（手机扫码导入）？" N || return 0
  local l
  for l; do
    echo; info "$(ld_urldec "${l##*#}")"
    qrencode -t ANSIUTF8 -m 1 "$l"
  done
}

