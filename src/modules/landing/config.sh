# AnyTLS / Hysteria2 的自签证书（有效期 1200 天）
ld_ensure_cert() {
  ld_tls || return 0
  [[ -s $LD_CERT && -s $LD_CERT_KEY ]] && return 0
  local out
  out=$("$LD_BIN" generate tls-keypair "$LD_CN" -m 1200) || { err "生成自签证书失败"; return 1; }
  (umask 077
   sed -n '/BEGIN PRIVATE KEY/,/END PRIVATE KEY/p' <<<"$out" >"$LD_CERT_KEY"
   sed -n '/BEGIN CERTIFICATE/,/END CERTIFICATE/p' <<<"$out" >"$LD_CERT")
  [[ -s $LD_CERT && -s $LD_CERT_KEY ]] || { err "证书输出格式无法识别"; return 1; }
}

# 证书 DER 的 SHA256（Hysteria2 pinSHA256 / mihomo fingerprint）
ld_cert_sha256() { sed '/-----/d' "$LD_CERT" | base64 -d 2>/dev/null | sha256sum | awk '{print $1}'; }

# 本机有 IPv6 才监听 ::（IPv6 整个关掉时绑定 :: 会失败）
ld_listen() { if [[ -s /proc/net/if_inet6 ]]; then echo "::"; else echo "0.0.0.0"; fi; }

ld_config() {
  local cert="" key="" warp=null wfinal=0 routes
  if ld_tls; then cert=$(<"$LD_CERT") && key=$(<"$LD_CERT_KEY") || return 1; fi
  # WARP 端点：作默认出站，或有分流规则组用到它
  ld_warp && wfinal=1
  if [[ -n $LD_WARP_PRIV ]] && { ((wfinal)) || ld_routes_use_warp; }; then warp=$(ld_warp_json) || return 1; fi
  routes=$(ld_route_json "$( ((LD_V6)) && echo prefer_ipv4 || echo ipv4_only)") || return 1
  jq -n --argjson warp "$warp" --argjson wfinal "$wfinal" --argjson routes "$routes" --argjson v6 "$LD_V6" --arg l "$(ld_listen)" --arg loglevel "$(ld_loglevel)" \
    --argjson ss "$LD_SS" --arg port "$LD_PORT" --arg key "$LD_KEY" --arg method "$LD_METHOD" \
    --argjson vl "$LD_VL" --arg vlp "$LD_VL_PORT" --arg uuid "$LD_VL_UUID" --arg sni "$LD_VL_SNI" \
    --arg priv "$LD_VL_PRIV" --arg sid "$LD_VL_SID" \
    --argjson at "$LD_AT" --arg atp "$LD_AT_PORT" --arg atpass "$LD_AT_PASS" --argjson atr "$LD_AT_REALITY" \
    --argjson hy "$LD_HY" --arg hyp "$LD_HY_PORT" --arg hypass "$LD_HY_PASS" \
    --arg cn "$LD_CN" --arg cert "$cert" --arg ckey "$key" \
    --arg up "$LD_UP_ADDR" --arg upp "$LD_UP_PORT" --arg upm "$LD_UP_METHOD" --arg upk "$LD_UP_KEY" '
    (if $v6 == 1 then "prefer_ipv4" else "ipv4_only" end) as $strategy |
    {enabled: true, server_name: $cn, certificate: $cert, key: $ckey} as $tls |
    {enabled: true, server_name: $sni,
     reality: {enabled: true, handshake: {server: $sni, server_port: 443}, private_key: $priv, short_id: [$sid]}} as $reality | {
    log: {level: $loglevel},
    dns: {servers: [{type: "local", tag: "local"}], strategy: $strategy},
    inbounds: (
      (if $ss == 1 then [{type: "shadowsocks", tag: "ss-in", listen: $l, listen_port: ($port | tonumber),
                          method: $method, password: $key}] else [] end) +
      (if $vl == 1 then [{type: "vless", tag: "vless-in", listen: $l, listen_port: ($vlp | tonumber),
                          users: [{uuid: $uuid, flow: "xtls-rprx-vision"}], tls: $reality}] else [] end) +
      (if $at == 1 then [{type: "anytls", tag: "anytls-in", listen: $l, listen_port: ($atp | tonumber),
                          users: [{name: "user", password: $atpass}],
                          tls: (if $atr == 1 then $reality else $tls end)}] else [] end) +
      (if $hy == 1 then [{type: "hysteria2", tag: "hy2-in", listen: $l, listen_port: ($hyp | tonumber),
                          users: [{name: "user", password: $hypass}], tls: ($tls + {alpn: ["h3"]})}] else [] end)),
    endpoints: (if $warp != null then [$warp] else [] end),
    outbounds: ([{type: "direct", tag: "direct"}] +
      (if $up != "" then [{type: "shadowsocks", tag: "upstream", server: $up, server_port: ($upp | tonumber),
                           method: $upm, password: $upk}] else [] end) + $routes.outbounds),
    route: {
      default_domain_resolver: {server: "local", strategy: $strategy},
      rules: ([
        {action: "sniff"},
        {protocol: ["bittorrent"], action: "reject"},
        {port: [25, 465, 587], action: "reject"},
        {ip_is_private: true, action: "reject"}
      ] + (if $v6 == 1 then [] else [{ip_cidr: ["::/0"], action: "reject"}] end) + $routes.rules),
      rule_set: $routes.rule_set,
      final: (if $up != "" then "upstream" elif $wfinal == 1 then "warp" else "direct" end)
    }
  }'
}

# 按内存调优（128M 的 NAT 小鸡也能跑，实测四个入站全开空载约 58M）：
#   GOMEMLIMIT 软限制 Go 堆（超过只是更频繁 GC）；≤512M 再用 GOGC=50 压低堆峰值
#   ≤256M 日志只记致命错误（扫描流量多，小硬盘也不怕写满），其它记 warn
#   Hysteria2 开启且内存 ≥256M 时调大 UDP 收发缓冲（quic-go 建议 7.5M），否则用系统默认
ld_memlimit() {
  local m
  m=$(mem_mb)
  if ((m <= 256)); then echo 48MiB
  elif ((m <= 512)); then echo 64MiB
  elif ((m <= 1024)); then echo 128MiB
  fi
}
ld_gogc() { (($(mem_mb) <= 512)) && echo 50; }
ld_loglevel() { if (($(mem_mb) <= 256)); then echo fatal; else echo warn; fi; }
ld_tune_desc() {
  local lim gc
  lim=$(ld_memlimit) gc=$(ld_gogc)
  [[ -n $lim ]] || return 0
  echo "内存 $(mem_mb)M：Go 堆上限 $lim${gc:+，GOGC=$gc}，日志 $(ld_loglevel)"
}
ld_udp_buf() {
  rm -f "$LD_SYSCTL_OLD"
  if ((LD_HY)) && (($(mem_mb) >= 256)); then
    printf '# 由 v（server-harden） 生成：Hysteria2（QUIC）UDP 缓冲\nnet.core.rmem_max = 7500000\nnet.core.wmem_max = 7500000\n' >"$LD_SYSCTL"
    sysctl -p "$LD_SYSCTL" &>/dev/null
    sysctl_persist
  elif [[ -f $LD_SYSCTL ]]; then
    rm -f "$LD_SYSCTL"
    sysctl -qw net.core.rmem_max=212992 net.core.wmem_max=212992 &>/dev/null
  else
    return 0
  fi
  # 再套一遍 BBR 方案，它设的缓冲更大时以它为准
  [[ -f $BBR_FILE ]] && sysctl -p "$BBR_FILE" &>/dev/null
  return 0
}

