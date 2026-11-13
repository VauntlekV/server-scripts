# ---- 本机作中转：上游落地机的 ss:// 链接解析与部署 ----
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
    echo
    ui_item 1 "更换上游"
    ui_item 2 "取消中转（恢复本机直连出站）"
    ui_prompt c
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

