ld_show_info() {
  ld_load
  ((LD_SS)) && ld_relay_info
  ld_direct && ld_client_info
  return 0
}

ld_relay_info() {
  title "中转机（3x-ui：Xray 设置 → 出站 → 添加出站 → 链接导入）"
  ld_ss_link
  [[ -n $LD_ALLOW ]] && echo "本机 SS 只放行 $LD_ALLOW，中转机 IP 不在其中时到菜单 1 里加上"
  return 0
}

# SIP022：2022 系列 userinfo 用 URL 编码明文；3x-ui 导入时把 # 后的名称当出站 tag
ld_ss_link() {
  local h=${LD_ADDR:-$(net_probe 4)}
  h=${h:-$(local_ip4)}; [[ $h == *:* ]] && h="[$h]"
  echo "ss://$LD_METHOD:$(ld_urlenc "$LD_KEY")@$h:${LD_SS_PUB:-$LD_PORT}#$(ld_urlenc "${LD_NAME:-$(hostname -s)}-ss")"
}

ld_urlenc() { printf '%s' "$1" | jq -sRr @uri; }
ld_urldec() { printf '%b' "${1//%/\\x}"; }
# 客户端直连：分享链接、mihomo 配置、base64 订阅，同时存到 $LD_LINKS；终端里可再看二维码
ld_client_info() {
  local h=$LD_ADDR fp="" rq links=()
  [[ $h == *:* ]] && h="[$h]"
  ld_tls && [[ -s $LD_CERT ]] && fp=$(ld_cert_sha256)
  rq="security=reality&sni=$LD_VL_SNI&fp=chrome&pbk=$LD_VL_PBK&sid=$LD_VL_SID&type=tcp"
  ((LD_VL)) && links+=("vless://$LD_VL_UUID@$h:${LD_VL_PUB:-$LD_VL_PORT}?encryption=none&flow=xtls-rprx-vision&$rq#$(ld_urlenc "$LD_NAME-vless")")
  if ((LD_AT && LD_AT_REALITY)); then
    links+=("anytls://$LD_AT_PASS@$h:${LD_AT_PUB:-$LD_AT_PORT}/?$rq#$(ld_urlenc "$LD_NAME-anytls")")
  elif ((LD_AT)); then
    links+=("anytls://$LD_AT_PASS@$h:${LD_AT_PUB:-$LD_AT_PORT}/?sni=$LD_CN&insecure=1#$(ld_urlenc "$LD_NAME-anytls")")
  fi
  ((LD_HY)) && links+=("hysteria2://$LD_HY_PASS@$h:${LD_HY_PUB:-$LD_HY_PORT}/?sni=$LD_CN&alpn=h3&insecure=1&pinSHA256=$fp${LD_HY_HOP:+&mport=$LD_HY_HOP}#$(ld_urlenc "$LD_NAME-hy2")")
  ld_ss_client && links+=("$(ld_ss_link)")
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
    ((LD_AT && LD_AT_REALITY)) && echo "  # AnyTLS-Reality：mihomo 不支持，未列出（用上面的分享链接）"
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
    title "订阅（base64：存成文件放到任意静态地址，即可当订阅链接导入 v2rayN / Shadowrocket 等）"
    printf '%s\n' "${links[@]}" | base64 -w0
    echo; echo
    [[ -n $fp ]] && echo "自签证书 SHA256：$fp（客户端支持固定证书时填上，比单纯跳过验证安全）"
  } | (umask 077; tee "$LD_LINKS")
  echo "以上内容已保存到 $LD_LINKS"
  ld_qr "${links[@]}"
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

