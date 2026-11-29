# ---- 分流规则：按域名 / 关键词 / geosite / geoip / IP 段，把部分流量分到指定出口 ----
# 没命中的流量仍走默认出站（直连 / WARP / 上游落地机）。规则组可有多组：域名类规则先于 IP 类规则匹配（避免每个连接都解析 DNS），同类规则按添加顺序。
# 规则组存 $LD_ROUTES（JSON 数组，root 600）：[{name, match: {domain, domain_suffix, domain_keyword,
#   geosite, geoip, ip_cidr}, exit}]，exit 是 sing-box 出站对象（不含 tag），或 "direct" / "warp" / "block"。
# geosite / geoip 规则集（.srs）由本脚本下载到 $LD_RULES，配置里作本地 rule_set，sing-box 运行时不联网拉规则。
# template:名称 引用站点上的域名模板（$LD_TPL_URL/名称.txt，每行一个域名后缀），下载后转成本地 source 规则集；
#   「更新规则集」时重新下载，模板改了不用重新添加。
# 命令：v --route '<规则>'，规则可在 $LD_ROUTE_WEB 勾选生成；v --route 不带规则打开管理菜单。
readonly LD_ROUTES=$STATE_DIR/landing-routes.json
readonly LD_RULES=$LD_DIR/rules
readonly LD_GEOSITE_URL=https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set
readonly LD_GEOIP_URL=https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set
readonly LD_ROUTE_WEB=https://sh.vauntlek.cc/route
readonly LD_TPL_URL=https://sh.vauntlek.cc/rules
# 每天日本时间 05:00 自动更新规则集（有分流规则组时才装定时任务）；systemd 定时器错过时开机补跑
readonly LD_RULES_AT=05:00 LD_RULES_TZ=Asia/Tokyo
readonly LD_RULES_UNIT=landing-rules-update
readonly LD_RULES_UPDATER=/usr/local/sbin/$LD_RULES_UNIT

ld_routes() { if [[ -s $LD_ROUTES ]]; then cat "$LD_ROUTES"; else echo '[]'; fi; }
ld_routes_use_warp() { ld_routes | jq -e 'any(.[]; .exit == "warp")' >/dev/null; }

# ld_route_parse '规则'：类型:值1,值2 …，空格分隔 → R_MATCH（JSON）、R_NAME、R_EXIT
#   domain 完整域名 / suffix 域名后缀 / keyword 关键词 / geosite / geoip 国家代码 / ip 网段 / template 站点模板，
#   另有 name:组名、exit:direct|warp|block（不写则运行时询问出口）
ld_route_parse() {
  local tok key k re v toks=() vs=()
  local -A m=()
  R_MATCH="" R_NAME="" R_EXIT=""
  read -ra toks <<<"$1"
  for tok in "${toks[@]}"; do
    [[ $tok == *:* ]] || { err "无法识别：$tok（格式 类型:值）"; return 1; }
    key=${tok%%:*} key=${key,,}
    case $key in
      name) R_NAME=$(tr -d "'\"\\\\" <<<"${tok#*:}"); continue ;;
      exit) R_EXIT=${tok#*:} R_EXIT=${R_EXIT,,}
            [[ $R_EXIT =~ ^(direct|warp|block)$ ]] || { err "exit 只能是 direct / warp / block"; return 1; }
            continue ;;
      domain|full) k=domain re='^[A-Za-z0-9.-]+$' ;;
      suffix|domain_suffix|domain-suffix) k=domain_suffix re='^\.?[A-Za-z0-9.-]+$' ;;
      keyword|domain_keyword|domain-keyword) k=domain_keyword re='^[A-Za-z0-9.-]+$' ;;
      geosite) k=geosite re='^[a-z0-9@!._-]+$' ;;
      geoip) k=geoip re='^[a-z]{2}$' ;;
      template|tpl) k=template re='^[a-z0-9-]+$' ;;
      ip|cidr|ip_cidr|ip-cidr) k=ip_cidr re='^[0-9A-Fa-f:.]+(/[0-9]{1,3})?$' ;;
      *) err "未知类型：$key"; return 1 ;;
    esac
    IFS=, read -ra vs <<<"${tok#*:}"
    for v in "${vs[@]}"; do
      [[ -n $v ]] || continue
      [[ $k == geosite || $k == geoip || $k == template ]] && v=${v,,}
      [[ $v =~ $re ]] || { err "$key 的值无效：$v"; return 1; }
      m[$k]+="$v"$'\n'
    done
  done
  R_MATCH=$(jq -n --arg d "${m[domain]:-}" --arg s "${m[domain_suffix]:-}" --arg k "${m[domain_keyword]:-}" \
    --arg g "${m[geosite]:-}" --arg i "${m[geoip]:-}" --arg c "${m[ip_cidr]:-}" --arg t "${m[template]:-}" '
    def l: split("\n") | map(select(. != "")) | unique;
    {template: ($t | l), domain: ($d | l), domain_suffix: ($s | l), domain_keyword: ($k | l), geosite: ($g | l), geoip: ($i | l), ip_cidr: ($c | l)}
    | with_entries(select(.value | length > 0))')
  [[ $R_MATCH != "{}" ]] || { err "没有任何规则"; return 1; }
}

# 规则 / 出口的一行说明
ld_route_desc() {
  jq -r '[(.template // [] | if length > 0 then "模板 " + join(",") else empty end),
          (.domain // [] | if length > 0 then "域名 " + join(",") else empty end),
          (.domain_suffix // [] | if length > 0 then "后缀 " + join(",") else empty end),
          (.domain_keyword // [] | if length > 0 then "关键词 " + join(",") else empty end),
          (.geosite // [] | if length > 0 then "geosite " + join(",") else empty end),
          (.geoip // [] | if length > 0 then "geoip " + join(",") else empty end),
          (.ip_cidr // [] | if length > 0 then "IP " + join(",") else empty end)] | join("；")' <<<"$1"
}
ld_exit_desc() {
  jq -r 'if . == "direct" then "本机直连" elif . == "warp" then "Cloudflare WARP" elif . == "block" then "拦截"
         else "\(.type) \(.server):\(.server_port)" end' <<<"$1"
}

# 查询串取参数：ld_qp 查询串 键
ld_qp() {
  local kv x
  IFS='&' read -ra kv <<<"$1"
  for x in "${kv[@]}"; do [[ ${x%%=*} == "$2" ]] && { ld_urldec "${x#*=}"; return 0; }; done
  return 1
}

# ld_parse_exit 链接 → sing-box 出站 JSON（不含 tag）
#   ss:// socks5:// http(s):// vless://（TCP，none / tls / reality） trojan:// hysteria2:// hy2:// anytls://
ld_parse_exit() {
  local l=$1 scheme rest q="" ui="" hp host port user="" pass="" sec sni fp ins
  [[ $l == *://* ]] || return 1
  scheme=${l%%://*} scheme=${scheme,,}
  if [[ $scheme == ss ]]; then
    # 子 shell：ld_parse_ss 会改 LD_UP_*（中转配置），这里只借用解析
    ( ld_parse_ss "$l" || exit 1
      jq -n --arg s "$LD_UP_ADDR" --arg p "$LD_UP_PORT" --arg m "$LD_UP_METHOD" --arg k "$LD_UP_KEY" \
        '{type: "shadowsocks", server: $s, server_port: ($p | tonumber), method: $m, password: $k}' )
    return
  fi
  rest=${l#*://} rest=${rest%%#*}
  [[ $rest == *'?'* ]] && q=${rest#*\?}
  rest=${rest%%\?*} rest=${rest%/}
  if [[ $rest == *@* ]]; then ui=${rest%@*} hp=${rest##*@}; else hp=$rest; fi
  if [[ $hp == \[* ]]; then host=${hp%%]*} host=${host#[} port=${hp##*]:}
  else host=${hp%:*} port=${hp##*:}; fi
  ld_valid_port "$port" && { valid_ip "$host" || valid_domain "$host"; } || return 1
  sni=$(ld_qp "$q" sni || ld_qp "$q" peer || echo "$host")
  fp=$(ld_qp "$q" fp || echo chrome)
  ins=false
  [[ $(ld_qp "$q" insecure || ld_qp "$q" allowInsecure) =~ ^(1|true)$ ]] && ins=true
  local base
  base=$(jq -n --arg s "$host" --argjson p "$port" '{server: $s, server_port: $p}')
  case $scheme in
    socks|socks5|socks5h|http|https)
      if [[ -n $ui ]]; then
        [[ $ui == *:* ]] || ui=$(ld_b64d "$ui")
        user=$(ld_urldec "${ui%%:*}") pass=$(ld_urldec "${ui#*:}")
      fi
      jq -n --argjson b "$base" --arg t "$scheme" --arg u "$user" --arg pw "$pass" --arg sni "$sni" '
        $b + (if ($t | startswith("socks")) then {type: "socks", version: "5"} else {type: "http"} end)
        + (if $u != "" then {username: $u, password: $pw} else {} end)
        + (if $t == "https" then {tls: {enabled: true, server_name: $sni}} else {} end)' ;;
    vless)
      [[ $(ld_qp "$q" type || echo tcp) =~ ^(tcp|raw)$ ]] || { err "VLESS 出口暂只支持 TCP 传输"; return 1; }
      sec=$(ld_qp "$q" security || echo none)
      jq -n --argjson b "$base" --arg uuid "$ui" --arg flow "$(ld_qp "$q" flow)" --arg sec "$sec" --arg sni "$sni" \
        --arg fp "$fp" --argjson ins "$ins" --arg pbk "$(ld_qp "$q" pbk)" --arg sid "$(ld_qp "$q" sid)" '
        $b + {type: "vless", uuid: $uuid} + (if $flow != "" then {flow: $flow} else {} end)
        + (if $sec == "reality" then {tls: {enabled: true, server_name: $sni, utls: {enabled: true, fingerprint: $fp},
                                             reality: {enabled: true, public_key: $pbk, short_id: $sid}}}
           elif $sec == "tls" then {tls: {enabled: true, server_name: $sni, insecure: $ins, utls: {enabled: true, fingerprint: $fp}}}
           else {} end)' ;;
    trojan)
      [[ $(ld_qp "$q" type || echo tcp) =~ ^(tcp|raw)$ ]] || { err "Trojan 出口暂只支持 TCP 传输"; return 1; }
      jq -n --argjson b "$base" --arg pw "$(ld_urldec "$ui")" --arg sni "$sni" --argjson ins "$ins" \
        '$b + {type: "trojan", password: $pw, tls: {enabled: true, server_name: $sni, insecure: $ins}}' ;;
    hysteria2|hy2)
      # sing-box 出站没有证书哈希固定，pinSHA256 用不上：insecure 时中转与出口之间可被中间人
      [[ $ins == true ]] && ld_qp "$q" pinSHA256 >/dev/null &&
        warn "sing-box 不支持 pinSHA256 证书固定，这条 Hy2 出口将不校验证书（建议出口用正式证书）" >&2
      jq -n --argjson b "$base" --arg pw "$(ld_urldec "$ui")" --arg sni "$sni" --argjson ins "$ins" \
        --arg obfs "$(ld_qp "$q" obfs)" --arg op "$(ld_qp "$q" obfs-password)" --arg mport "$(ld_qp "$q" mport)" '
        $b + {type: "hysteria2", password: $pw, tls: {enabled: true, server_name: $sni, insecure: $ins, alpn: ["h3"]}}
        + (if $obfs == "salamander" then {obfs: {type: "salamander", password: $op}} else {} end)
        + (if $mport != "" then {server_ports: ($mport | split(",") | map(gsub("-"; ":")))} else {} end)' ;;
    anytls)
      sec=$(ld_qp "$q" security || echo tls)
      jq -n --argjson b "$base" --arg pw "$(ld_urldec "$ui")" --arg sec "$sec" --arg sni "$sni" --arg fp "$fp" \
        --argjson ins "$ins" --arg pbk "$(ld_qp "$q" pbk)" --arg sid "$(ld_qp "$q" sid)" '
        $b + {type: "anytls", password: $pw}
        + (if $sec == "reality" then {tls: {enabled: true, server_name: $sni, utls: {enabled: true, fingerprint: $fp},
                                             reality: {enabled: true, public_key: $pbk, short_id: $sid}}}
           else {tls: {enabled: true, server_name: $sni, insecure: $ins}} end)' ;;
    *) return 1 ;;
  esac
}

# ld_sb_probe 出站JSON（带 tag） outbound|endpoint：临时 sing-box（本机回环 SOCKS 入站 → 该出站）访问
# Cloudflare trace，输出 trace 内容；不碰正在运行的服务。握手需要一两秒，最多等 15 秒
# 函数体跑在子 shell 里，trap 只管这一次：Ctrl+C 时后台 sing-box 不吃 SIGINT，要自己杀掉，
# 否则留下 root 跑的无鉴权回环 SOCKS5，和含明文凭据 / WARP 私钥的临时配置
ld_sb_probe() (
  local tmp="" log="" port pid="" out="" i
  trap '[[ -n $pid ]] && kill "$pid" 2>/dev/null; rm -f "$tmp" "$log"' EXIT
  trap 'exit 130' INT TERM HUP
  tmp=$(mktemp) && log=$(mktemp) || return 1
  port=$(rand_free_port)
  (umask 077; jq -n --argjson o "$1" --arg kind "$2" --argjson p "$port" '{
    log: {level: "error"},
    dns: {servers: [{type: "local", tag: "local"}]},
    inbounds: [{type: "socks", tag: "probe-in", listen: "127.0.0.1", listen_port: $p}],
    outbounds: ([{type: "direct", tag: "direct"}] + (if $kind == "outbound" then [$o] else [] end)),
    route: {final: $o.tag, default_domain_resolver: "local"}}
    + (if $kind == "endpoint" then {endpoints: [$o]} else {} end)' >"$tmp")
  "$LD_BIN" run -c "$tmp" >"$log" 2>&1 &
  pid=$!
  for i in {1..15}; do
    sleep 1
    kill -0 "$pid" 2>/dev/null || break
    out=$(curl -s --max-time 5 --socks5-hostname "127.0.0.1:$port" "$LD_WARP_TRACE" 2>/dev/null)
    grep -q '^ip=' <<<"$out" && break
  done
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; pid=""
  if grep -q '^ip=' <<<"$out"; then
    echo "$out"
  else
    head -n 3 "$log" | sed 's/^/    /' >&2
    return 1
  fi
)

# 规则集：ld_rules_fetch geosite|geoip|template 名称 [force]
ld_rules_fetch() {
  local f url tmp
  case $1 in
    geosite) f=$LD_RULES/geosite-$2.srs url=$LD_GEOSITE_URL/geosite-$2.srs ;;
    geoip) f=$LD_RULES/geoip-$2.srs url=$LD_GEOIP_URL/geoip-$2.srs ;;
    template) f=$LD_RULES/template-$2.json url=$LD_TPL_URL/$2.txt ;;
  esac
  [[ -s $f && ${3:-} != force ]] && return 0
  mkdir -p "$LD_RULES"
  tmp=$(mktemp) || return 1
  if ! curl -fsSL --retry 2 --max-time 60 -o "$tmp" "$url" || ! [[ -s $tmp ]]; then
    rm -f "$tmp"; err "下载 $1:$2 失败"; return 1
  fi
  if [[ $1 == template ]]; then
    # 每行一个域名后缀 → sing-box source 规则集；格式不对的行跳过
    if ! tr -d '\r' <"$tmp" | grep -E '^\.?[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*$' |
        jq -Rn '{version: 2, rules: [{domain_suffix: [inputs | ltrimstr(".")] | unique}]}' >"$tmp.json" ||
        [[ $(jq '.rules[0].domain_suffix | length' "$tmp.json") == 0 ]]; then
      rm -f "$tmp" "$tmp.json"; err "模板 $2 内容无法识别"; return 1
    fi
    mv -f "$tmp.json" "$tmp"
  fi
  mv -f "$tmp" "$f"
  # 服务以 $LD_USER 运行，需要能读
  chown "root:$LD_USER" "$LD_RULES" "$f" 2>/dev/null
  chmod 750 "$LD_RULES"; chmod 640 "$f"
}
# 规则组用到的规则集：缺的下载（force 时全部重下），不再用到的删除
ld_rules_sync() {
  local kind name want=" " f
  while read -r kind name; do
    [[ -n $name ]] || continue
    ld_rules_fetch "$kind" "$name" "${1:-}" || return 1
    if [[ $kind == template ]]; then want+="$kind-$name.json "; else want+="$kind-$name.srs "; fi
  done < <(ld_routes | jq -r '.[].match | ((.geosite // [])[] | "geosite " + .), ((.geoip // [])[] | "geoip " + .),
                                         ((.template // [])[] | "template " + .)')
  for f in "$LD_RULES"/*; do
    [[ -e $f && $want != *" ${f##*/} "* ]] && rm -f "$f"
  done
  return 0
}

# sing-box 配置片段：分流用到的出站、规则、规则集（ld_config 调用）。$1 解析策略，$2 拦内网规则
ld_route_json() {
  ld_routes | jq --arg dir "$LD_RULES" --arg strategy "$1" --argjson guard "${2:-[]}" '
    to_entries as $g |
    def act($i; $e): if ($e | type) == "object" then {outbound: ("route-" + ($i | tostring))}
                     elif $e == "block" then {action: "reject"}
                     elif $e == "warp" then {outbound: "warp"} else {outbound: "direct"} end;
    def nonempty: with_entries(select(.value != null and (.value | length) > 0));
    ([$g[] | .value.match.geosite // [] | .[]] | unique) as $gs |
    ([$g[] | .value.match.geoip // [] | .[]] | unique) as $gi |
    ([$g[] | .value.match.template // [] | .[]] | unique) as $tp |
    ([$g[] | act(.key; .value.exit) as $a | .value.match |
      ({domain, domain_suffix, domain_keyword} | nonempty | if length > 0 then . + $a else empty end),
      (((.template // []) | map("template-" + .)) + ((.geosite // []) | map("geosite-" + .))
        | if length > 0 then {rule_set: .} + $a else empty end)]) as $dom |
    ([$g[] | act(.key; .value.exit) as $a | .value.match |
      ((.ip_cidr // []) | if length > 0 then {ip_cidr: .} + $a else empty end),
      ((.geoip // []) | map("geoip-" + .) | if length > 0 then {rule_set: .} + $a else empty end)]) as $ip |
    {
      outbounds: [$g[] | select(.value.exit | type == "object") | .value.exit + {tag: ("route-" + (.key | tostring))}],
      # IP 规则要先把域名解析成 IP 才能匹配；只在有 IP 规则时解析，解析后再拦一次内网。
      # 直连的域名规则同理：同样的匹配条件先解析、拦内网，再直连
      rules: ([$dom[] | if .outbound == "direct" then (del(.outbound) + {action: "resolve", strategy: $strategy}), $guard[], . else . end]
              + (if ($ip | length) > 0 then [{action: "resolve", strategy: $strategy}] + $guard + $ip else [] end)),
      rule_set: ([$tp[] | {type: "local", tag: ("template-" + .), format: "source", path: ($dir + "/template-" + . + ".json")}] +
                 [$gs[] | {type: "local", tag: ("geosite-" + .), format: "binary", path: ($dir + "/geosite-" + . + ".srs")}] +
                 [$gi[] | {type: "local", tag: ("geoip-" + .), format: "binary", path: ($dir + "/geoip-" + . + ".srs")}])
    }'
}

ld_route_list() {
  local n
  n=$(ld_routes | jq length)
  if ((n == 0)); then info "还没有分流规则"; return; fi
  info "分流规则（规则集每天 $LD_RULES_AT 自动更新）："
  ld_routes | jq -c '.[]' | {
    local i=0 g
    while IFS= read -r g; do
      i=$((i + 1))
      printf '  %s) %s → %s\n     %s\n' "$i" "$(jq -r .name <<<"$g")" "$(ld_exit_desc "$(jq -c .exit <<<"$g")")" \
        "$(ld_route_desc "$(jq -c .match <<<"$g")")"
    done
  }
}

tpl_landing_rules_update() {
  cat <<'__TPL__'
#@embed templates/landing-rules-update.sh
__TPL__
}

# 有规则组就装每日更新任务，没有就删
ld_rules_timer() {
  local sd=/etc/systemd/system/$LD_RULES_UNIT
  if [[ $(ld_routes | jq length) == 0 ]]; then
    if ((IS_ALPINE)); then cron_set "$LD_RULES_UNIT" ""
    elif [[ -f $sd.timer ]]; then systemctl disable --now "$LD_RULES_UNIT.timer" &>/dev/null; rm -f "$sd.timer" "$sd.service"; svc_daemon_reload
    fi
    rm -f "$LD_RULES_UPDATER"
    return 0
  fi
  tpl_write "$LD_RULES_UPDATER" tpl_render landing_rules_update RULES="$LD_RULES" JSON="$LD_JSON" BIN="$LD_BIN" \
    USER="$LD_USER" GEOSITE_URL="$LD_GEOSITE_URL" GEOIP_URL="$LD_GEOIP_URL" TPL_URL="$LD_TPL_URL" \
    RESTART="$( ((IS_ALPINE)) && echo "rc-service --ifstarted $LD_UNIT restart" || echo "systemctl try-restart $LD_UNIT")" || return 1
  chmod 700 "$LD_RULES_UPDATER"
  if ((IS_ALPINE)); then
    cron_set "$LD_RULES_UNIT" "$(cron_daily_at "$LD_RULES_AT" "$LD_RULES_TZ" "$LD_RULES_UPDATER") >/dev/null 2>&1"
    return 0
  fi
  cat >"$sd.service" <<EOF
# 由 v（server-harden） 生成：更新分流规则集
[Unit]
Description=Update landing route rule-sets
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$LD_RULES_UPDATER
EOF
  cat >"$sd.timer" <<EOF
# 由 v（server-harden） 生成：每天 $LD_RULES_AT（$LD_RULES_TZ）更新分流规则集
[Unit]
Description=Daily landing route rule-set update

[Timer]
OnCalendar=*-*-* $LD_RULES_AT:00 $LD_RULES_TZ
Persistent=true

[Install]
WantedBy=timers.target
EOF
  svc_daemon_reload
  systemctl enable --now "$LD_RULES_UNIT.timer" &>/dev/null
}

# 写入新规则组列表并应用；失败回滚
ld_routes_commit() {
  local old
  old=$(ld_routes)
  (umask 077; printf '%s\n' "$1" >"$LD_ROUTES")
  if ld_rules_sync && ld_apply; then ld_rules_timer; return 0; fi
  err "应用失败，已恢复原分流规则"
  (umask 077; printf '%s\n' "$old" >"$LD_ROUTES")
  ld_rules_sync; ld_apply; ld_rules_timer
  return 1
}

# ld_route_add '规则'：解析 → 询问 / 校验出口 → 下载规则集 → 写入并应用
ld_route_add() {
  ld_ready || return 1
  ld_route_parse "$1" || return 1
  local ex out n
  n=$(ld_routes | jq length)
  info "规则：$(ld_route_desc "$R_MATCH")"
  if [[ -z $R_EXIT ]]; then
    read -rp "出口（节点链接，或 direct / warp / block）: " R_EXIT || return 1
    R_EXIT=${R_EXIT//[[:space:]]/}
  fi
  case ${R_EXIT,,} in
    direct|block) ex=$(jq -n --arg e "${R_EXIT,,}" '$e') ;;
    warp)
      ex='"warp"'
      if [[ -z $LD_WARP_PRIV ]]; then ld_warp_register || return 1; ld_save; fi
      ld_warp_test || { confirm "WARP 不通，仍然保存？" N || return 1; } ;;
    *)
      ex=$(ld_parse_exit "$R_EXIT") ||
        { err "出口链接无法识别（支持 ss / socks5 / http / vless / trojan / hy2 / anytls）"; return 1; }
      info "测试出口 $(ld_exit_desc "$ex") ..."
      if out=$(ld_sb_probe "$(jq '. + {tag: "probe"}' <<<"$ex")" outbound); then
        ok "出口可用：$(awk -F= '$1=="ip"{print $2}' <<<"$out")（$(awk -F= '$1=="loc"{print $2}' <<<"$out")）"
      else
        warn "经该出口访问失败"
        confirm "仍然保存？" N || return 1
      fi ;;
  esac
  [[ -n $R_NAME ]] || R_NAME="规则组 $((n + 1))"
  ld_routes_commit "$(ld_routes | jq --arg name "$R_NAME" --argjson m "$R_MATCH" --argjson e "$ex" \
    '. + [{name: $name, match: $m, exit: $e}]')" || return 1
  ok "已添加分流：$R_NAME → $(ld_exit_desc "$ex")"
}

ld_route_menu() {
  title "分流规则"
  ld_ready || return 1
  ld_route_list
  echo
  echo "  可在 $LD_ROUTE_WEB 勾选生成命令"
  echo
  ui_item 1 "添加规则"
  ui_item 2 "删除规则"
  ui_item 3 "更新规则集"
  ui_item 4 "清空规则"
  local c v n
  ui_prompt c
  case $c in
    1) echo "  类型：domain suffix keyword geosite geoip ip template，可加 name:组名"
       read -rp "规则（如 geosite:netflix suffix:example.com）: " v || return 1
       ld_route_add "$v" ;;
    2) n=$(ld_routes | jq length)
       ((n > 0)) || return 0
       read -rp "删除第几组 [1-$n]: " v || return 1
       [[ $v =~ ^[1-9][0-9]*$ ]] && ((v >= 1 && v <= n)) || { err "序号不对"; return 1; }
       ld_routes_commit "$(ld_routes | jq --argjson i "$((v - 1))" 'del(.[$i])')" && ok "已删除" ;;
    3) ld_rules_sync force && ld_apply && ok "规则集已更新" ;;
    4) confirm "清空全部规则？" N || return 0
       ld_routes_commit '[]' && ok "已清空" ;;
  esac
}
