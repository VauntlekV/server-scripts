# ---------- 29. S-UI（sing-box 面板，可选 Nginx 伪装站） ----------
# 流程和 3x-ui（菜单 19）一样，伪装站 / nginx / 证书直接复用 xui_* 函数（用 sui_as_xui 把 SUI_* 映射成 XUI_*）：
#   SUI_SITE=1 带伪装站：443 是 sing-box 的 VLESS-Reality，握手目标是本机 nginx（127.0.0.1:$SUI_TLS_PORT），
#              订阅经 nginx 挂在伪装站域名的随机路径下，走单独的公网端口 $SUI_SUB_PUB
#   SUI_SITE=0 不要伪装站：Reality 借用别人的网站，订阅服务只听本机，部署完直接给 vless:// 链接
# 面板和订阅服务都只听 127.0.0.1，面板走 ssh -L。和 3x-ui 互斥（都要 443）。
# 入站和客户端经面板 apiv2 创建：停服务时往 tokens 表写一个 10 分钟有效的临时 token，用完删除。
# 订阅模板（subJsonExt / subClashExt）带分流规则：私有和国内直连、广告拦截、其余走代理。
readonly SUI_REPO=alireza0/s-ui
readonly SUI_DIR=/usr/local/s-ui
readonly SUI_BIN=$SUI_DIR/sui
readonly SUI_DB=$SUI_DIR/db/s-ui.db
readonly SUI_UNIT=s-ui
readonly SUI_UNIT_FILE=$( ((IS_ALPINE)) && echo /etc/init.d/s-ui || echo /etc/systemd/system/s-ui.service)
readonly SUI_CONF=$STATE_DIR/sui.conf
readonly SUI_NGINX=$( ((IS_ALPINE)) && echo /etc/nginx/http.d || echo /etc/nginx/conf.d)/server-harden-sui.conf
readonly SUI_TOKEN_DESC=server-harden-setup
readonly SUI_TLS_NAME=server-harden-reality

sui_installed() { [[ -x $SUI_BIN ]]; }
sui_version() { "$SUI_BIN" -v 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)+' | head -1; }
sui_active() { svc_active "$SUI_UNIT"; }
sui_ours() { [[ ! -f $SUI_UNIT_FILE ]] || grep -F 'server-harden' "$SUI_UNIT_FILE" >/dev/null; }
sui_deployed() { sui_installed || [[ -s $SUI_CONF ]]; }
sui_site() { echo "/var/www/$SUI_DOMAIN"; }
sui_sub_base() { echo "https://$SUI_DOMAIN${SUI_SUB_PUB:+:$SUI_SUB_PUB}"; }

sui_load() {
  SUI_SITE=1 SUI_DOMAIN="" SUI_TLS_PORT=8443 SUI_PANEL_PORT="" SUI_PANEL_PATH="" SUI_SUB_PORT="" SUI_SUB_PATH=""
  SUI_SUB_PUB="" SUI_CLIENT="" SUI_TRAFFIC_GB=0 SUI_RESET_DAYS=0
  # shellcheck disable=SC1090
  [[ -s $SUI_CONF ]] && . "$SUI_CONF"
}

sui_save() {
  (umask 077; printf 'SUI_SITE=%q\nSUI_DOMAIN=%q\nSUI_TLS_PORT=%q\nSUI_PANEL_PORT=%q\nSUI_PANEL_PATH=%q\nSUI_SUB_PORT=%q\nSUI_SUB_PATH=%q\nSUI_SUB_PUB=%q\nSUI_CLIENT=%q\nSUI_TRAFFIC_GB=%q\nSUI_RESET_DAYS=%q\n' \
    "$SUI_SITE" "$SUI_DOMAIN" "$SUI_TLS_PORT" "$SUI_PANEL_PORT" "$SUI_PANEL_PATH" "$SUI_SUB_PORT" "$SUI_SUB_PATH" \
    "$SUI_SUB_PUB" "$SUI_CLIENT" "$SUI_TRAFFIC_GB" "$SUI_RESET_DAYS" >"$SUI_CONF")
}

sui_ready() {
  sui_installed || { err "S-UI 未安装，请先选 1"; return 1; }
  [[ -s $SUI_CONF ]] || { err "尚未部署，请先选 1"; return 1; }
}

# 以 SUI_* 的值调用 xui_* 的伪装站 / nginx / 证书函数（bash 动态作用域：被调函数看到这里的 local）
sui_as_xui() {
  local XUI_SITE=$SUI_SITE XUI_DOMAIN=$SUI_DOMAIN XUI_TLS_PORT=$SUI_TLS_PORT XUI_SUB_PUB=$SUI_SUB_PUB
  local XUI_SUB_PATH=$SUI_SUB_PATH XUI_SUB_PORT=$SUI_SUB_PORT XUI_CLASH_PATH=""
  "$@"
}

sui_sql() { sqlite3 -cmd '.timeout 5000' -separator $'\t' "$SUI_DB" "$1" 2>/dev/null; }
sui_db_set() {  # key value
  local v=${2//\'/\'\'}
  sui_sql "DELETE FROM settings WHERE key='$1'; INSERT INTO settings(key, value) VALUES('$1', '$v');"
}
sui_db_set_file() {  # key 文件：大段 JSON / YAML 用 readfile 写入，免转义
  sui_sql "DELETE FROM settings WHERE key='$1'; INSERT INTO settings(key, value) VALUES('$1', CAST(readfile('$2') AS TEXT));"
  [[ $(sui_sql "SELECT length(value) FROM settings WHERE key='$1';") -gt 0 ]]
}

# ---- 安装 ----
sui_install_bin() {
  local arch rel tag asset url sha tmp
  arch=$(xui_arch) || { err "不支持的架构：$(uname -m)"; return 1; }
  rel=$(curl -fsSL --max-time 20 "https://api.github.com/repos/$SUI_REPO/releases/latest") ||
    { err "获取最新版本失败（GitHub API）"; return 1; }
  tag=$(jq -r .tag_name <<<"$rel")
  asset="s-ui-linux-$arch.tar.gz"
  url=$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .browser_download_url' <<<"$rel")
  sha=$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .digest // empty' <<<"$rel")
  [[ -n $url ]] || { err "$tag 中没有 $asset"; return 1; }
  if sui_installed; then
    info "当前版本 $(sui_version)，最新 $tag"
    [[ $(sui_version) == "${tag#v}" ]] && { confirm "已是最新版，仍要重新安装？" N || return 0; }
  fi

  tmp=$(mktemp -d -p /var/tmp 2>/dev/null || mktemp -d)
  info "下载 S-UI $tag ..."
  if ! curl -fsSL --retry 3 --max-time 600 -o "$tmp/s.tgz" "$url"; then
    err "下载失败"; rm -rf "$tmp"; return 1
  fi
  if [[ $sha == sha256:* ]]; then
    if ! sha256sum -c --quiet - <<<"${sha#sha256:}  $tmp/s.tgz"; then
      err "SHA256 校验失败"; rm -rf "$tmp"; return 1
    fi
    ok "SHA256 校验通过"
  else
    warn "GitHub 未提供该文件的校验值"
    confirm "仍然安装？" N || { rm -rf "$tmp"; return 1; }
  fi
  if ! tar -xzf "$tmp/s.tgz" -C "$tmp" s-ui/sui; then
    err "解压失败（磁盘空间？）"; rm -rf "$tmp"; return 1
  fi
  chmod +x "$tmp/s-ui/sui"
  "$tmp/s-ui/sui" -v &>/dev/null || { err "二进制无法运行"; rm -rf "$tmp"; return 1; }

  # 数据库在 $SUI_DIR/db，只替换程序文件
  sui_active && svc_stop "$SUI_UNIT"
  mkdir -p "$SUI_DIR/db"
  [[ -f $SUI_BIN ]] && cp -f "$SUI_BIN" "$SUI_BIN.old"
  if ! mv -f "$tmp/s-ui/sui" "$SUI_BIN"; then
    [[ -f $SUI_BIN.old ]] && mv -f "$SUI_BIN.old" "$SUI_BIN" && svc_start "$SUI_UNIT"
    rm -rf "$tmp"; err "安装失败，已恢复原版本"; return 1
  fi
  rm -rf "$tmp" "$SUI_BIN.old"
  if ((IS_ALPINE)); then
    tpl_write "$SUI_UNIT_FILE" sui_initd || return 1
    chmod 755 "$SUI_UNIT_FILE"
  else
    tpl_write "$SUI_UNIT_FILE" sui_unit || return 1
  fi
  svc_daemon_reload
  svc_enable "$SUI_UNIT"
  (cd "$SUI_DIR" && "$SUI_BIN" migrate &>/dev/null)
  ok "已安装 S-UI $(sui_version)"
}

tpl_sui_openrc() {
  cat <<'__TPL__'
#@embed templates/s-ui.openrc
__TPL__
}
sui_initd() { tpl_render sui_openrc BIN="$SUI_BIN" DIR="$SUI_DIR"; }

# 上游 s-ui.service 的启动方式，加标记以便识别
sui_unit() {
  cat <<EOF
# 由 v（server-harden） 安装（S-UI）
[Unit]
Description=S-UI panel (server-harden)
After=network-online.target nginx.service
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$SUI_DIR/
ExecStart=$SUI_BIN
Restart=on-failure
RestartSec=10s
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
}

tpl_sui_sub_singbox() {
  cat <<'__TPL__'
#@embed templates/sui-sub-singbox.json
__TPL__
}
tpl_sui_sub_clash() {
  cat <<'__TPL__'
#@embed templates/sui-sub-clash.yaml
__TPL__
}

# ---- 面板设置 ----
# 面板、订阅只听本机；订阅地址 = 伪装站域名 + 公网订阅端口 + 随机路径；订阅带流量信息和分流规则
SUI_FRESH=0   # 部署时库还不存在 = 新装，要换掉默认账号
sui_apply_settings() {
  local tmp
  sui_active && svc_stop "$SUI_UNIT"
  (cd "$SUI_DIR" && "$SUI_BIN" setting -port "$SUI_PANEL_PORT" -path "$SUI_PANEL_PATH" \
    -subPort "$SUI_SUB_PORT" -subPath "$SUI_SUB_PATH" >/dev/null) || { err "写入面板设置失败"; return 1; }
  sui_db_set webListen 127.0.0.1
  sui_db_set webDomain ""
  sui_db_set webCertFile ""
  sui_db_set webKeyFile ""
  sui_db_set subListen 127.0.0.1
  sui_db_set subDomain ""
  sui_db_set subCertFile ""
  sui_db_set subKeyFile ""
  sui_db_set subShowInfo true
  if ((SUI_SITE)); then
    sui_db_set subURI "$(sui_sub_base)$SUI_SUB_PATH"
  else
    sui_db_set subURI ""
  fi
  tmp=$(mktemp)
  tpl_sui_sub_singbox >"$tmp" && sui_db_set_file subJsonExt "$tmp" || { rm -f "$tmp"; err "写入订阅模板失败"; return 1; }
  tpl_sui_sub_clash >"$tmp" && sui_db_set_file subClashExt "$tmp" || { rm -f "$tmp"; err "写入订阅模板失败"; return 1; }
  rm -f "$tmp"
  if ((SUI_FRESH)); then sui_reset_login quiet || return 1; SUI_FRESH=0; fi
  sui_start
}

sui_start() {
  svc_restart "$SUI_UNIT"
  local i
  for ((i = 0; i < 15; i++)); do
    sleep 1
    [[ -n $(ss -Htln "sport = :$SUI_PANEL_PORT" 2>/dev/null) ]] && { ok "S-UI 已启动"; return 0; }
  done
  err "S-UI 启动失败，最近日志："
  svc_logs "$SUI_UNIT" 20 | sed 's/^/    /'
  return 1
}

SUI_LOGIN_U="" SUI_LOGIN_P=""
sui_reset_login() {  # [quiet]：只设置不显示（部署结束时一起显示）
  SUI_LOGIN_U=$(rand_str 10 'a-z')
  SUI_LOGIN_P=$(rand_str 20 'A-Za-z0-9')
  local was=0
  sui_active && { was=1; svc_stop "$SUI_UNIT"; }
  (cd "$SUI_DIR" && "$SUI_BIN" admin -username "$SUI_LOGIN_U" -password "$SUI_LOGIN_P" >/dev/null) ||
    { err "设置用户名密码失败"; return 1; }
  ((was)) && sui_start >/dev/null
  [[ ${1:-} == quiet ]] || sui_show_login
}

sui_show_login() {
  [[ -n $SUI_LOGIN_U ]] || return 0
  title "面板登录"
  warn "只显示这一次，请保存"
  echo "  用户名：$SUI_LOGIN_U"
  echo "  密码：  $SUI_LOGIN_P"
}

# ---- 服务端拦截规则（sing-box 路由，放在 sniff / hijack-dns 之后）----
# 内容固定，开关时按内容整条匹配增删；resolve 是为了让解析到内网的域名也被拦住
sui_block_rules() {
  cat <<'EOF'
[{"protocol":["bittorrent"],"action":"reject"},
 {"port":[25],"action":"reject"},
 {"action":"resolve","strategy":"prefer_ipv4"},
 {"ip_is_private":true,"action":"reject"},
 {"ip_cidr":["0.0.0.0/8","100.64.0.0/10","169.254.0.0/16","224.0.0.0/4","240.0.0.0/4","fe80::/10","ff00::/8"],"action":"reject"}]
EOF
}

sui_config_get() { sui_sql "SELECT value FROM settings WHERE key='config';"; }

# sui_rules_has 配置JSON：拦截规则是否都在
sui_rules_has() {
  jq -e --argjson r "$(sui_block_rules)" '((.route.rules // []) as $x | all($r[]; . as $i | $x | index([$i]) != null))' <<<"$1" &>/dev/null
}
sui_rules_on() { local c; c=$(sui_config_get); [[ -n $c ]] && sui_rules_has "$c"; }

# sui_rules_json 配置JSON on|off：先去掉已有的同内容规则，on 时插到开头的 sniff / hijack-dns 之后
sui_rules_json() {
  jq -c --argjson r "$(sui_block_rules)" --arg on "$2" '
    (.route.rules // []) as $all
    | [$all[] | select(. as $i | $r | index([$i]) | not)] as $rest
    | ([$rest[] | select(.action == "sniff" or .action == "hijack-dns")]) as $head
    | ([$rest[] | select(.action != "sniff" and .action != "hijack-dns")]) as $tail
    | .route.rules = $head + (if $on == "on" then $r else [] end) + $tail' <<<"$1"
}

# sui_rules_apply on|off：服务停着时改库里的 config，再启动
sui_rules_apply() {
  local cfg new tmp
  cfg=$(sui_config_get)
  [[ -n $cfg ]] || { err "面板配置为空"; return 1; }
  new=$(sui_rules_json "$cfg" "$1") && [[ -n $new ]] || { err "生成路由规则失败"; return 1; }
  tmp=$(mktemp)
  printf '%s' "$new" >"$tmp"
  sui_active && svc_stop "$SUI_UNIT"
  sui_db_set_file config "$tmp" || { rm -f "$tmp"; err "写入失败"; sui_start; return 1; }
  rm -f "$tmp"
  sui_start >/dev/null || return 1
  if [[ $1 == on ]]; then ok "已开启拦截：BT、25 端口、内网"; else ok "已关闭拦截规则"; fi
}

sui_rules_menu() {
  sui_ready || return 1
  title "拦截规则"
  if sui_rules_on; then info "当前：已开启（BT、25 端口、内网）"; else info "当前：未开启"; fi
  echo
  ui_item 1 "开启"
  ui_item 2 "关闭"
  local c
  ui_prompt c
  case $c in
    1) sui_rules_apply on ;;
    2) sui_rules_apply off ;;
  esac
}

# ---- 经 apiv2 建入站与客户端 ----
SUI_TOKEN=""
sui_api() {  # GET 路径 | POST 路径 object action data；token 经 stdin 给 curl，不出现在进程参数里
  local m=$1 p=$2 args=(-fsS --max-time 30 -K -)
  if [[ $m == POST ]]; then
    args+=(--data-urlencode "object=$3" --data-urlencode "action=$4" --data-urlencode "data=$5")
  fi
  printf 'header = "Token: %s"\nheader = "Host: %s"\n' "$SUI_TOKEN" "$(sui_link_host)" |
    curl "${args[@]}" "http://127.0.0.1:$SUI_PANEL_PORT${SUI_PANEL_PATH}apiv2/$p"
}

sui_token_drop() {
  SUI_TOKEN=""
  [[ -s $SUI_DB ]] && sui_sql "DELETE FROM tokens WHERE desc='$SUI_TOKEN_DESC';"
  return 0
}

# tokens 只在启动时读入：停服务写库，再启动
sui_token_get() {
  local i
  SUI_TOKEN=$(rand_str 40 'A-Za-z0-9')
  sui_active && svc_stop "$SUI_UNIT"
  sui_sql "DELETE FROM tokens WHERE desc='$SUI_TOKEN_DESC';
    INSERT INTO tokens(desc, token, expiry, user_id)
    SELECT '$SUI_TOKEN_DESC', '$SUI_TOKEN', strftime('%s','now') + 600, id FROM users ORDER BY id LIMIT 1;"
  [[ -n $(sui_sql "SELECT id FROM tokens WHERE desc='$SUI_TOKEN_DESC';") ]] ||
    { err "写入临时 token 失败"; sui_start; return 1; }
  sui_start >/dev/null || return 1
  for ((i = 0; i < 20; i++)); do
    sui_api GET tls 2>/dev/null | jq -e '.success == true' &>/dev/null && return 0
    sleep 1
  done
  err "面板 API 无响应（127.0.0.1:$SUI_PANEL_PORT）"
  sui_token_drop
  return 1
}

# 链接里的服务器地址：带伪装站用域名，否则用公网 IPv4（探测一次后缓存）
SUI_IP4=""
sui_link_host() {
  if ((SUI_SITE)); then echo "$SUI_DOMAIN"; return; fi
  if [[ -z $SUI_IP4 ]]; then
    SUI_IP4=$(net_probe 4)
    [[ $SUI_IP4 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || SUI_IP4=$(local_ip4)
  fi
  echo "$SUI_IP4"
}

sui_inbound_443() { sui_sql "SELECT id FROM inbounds WHERE json_extract(CAST(options AS TEXT), '\$.listen_port') = 443 LIMIT 1;"; }

# 重新部署改了域名 / 模式 / nginx 端口：同步本脚本建的 Reality 配置（SNI、握手目标）和入站地址，面板会重新生成链接。
# 只改名字是 $SUI_TLS_NAME 的 TLS 配置；面板里换过的不动
sui_sync_inbound() {
  local id tid hs_host hs_port host cur resp tls inb
  id=$(sui_inbound_443)
  [[ -n $id ]] || return 0
  tid=$(sui_sql "SELECT tls_id FROM inbounds WHERE id=$id;")
  [[ -n $tid && $(sui_sql "SELECT name FROM tls WHERE id=$tid;") == "$SUI_TLS_NAME" ]] || return 0
  if ((SUI_SITE)); then hs_host=127.0.0.1 hs_port=$SUI_TLS_PORT; else hs_host=$SUI_DOMAIN hs_port=443; fi
  host=$(sui_link_host)
  cur=$(sui_sql "SELECT json_extract(CAST(t.server AS TEXT), '\$.server_name') || ' ' ||
      json_extract(CAST(t.server AS TEXT), '\$.reality.handshake.server') || ' ' ||
      json_extract(CAST(t.server AS TEXT), '\$.reality.handshake.server_port') || ' ' ||
      ifnull(json_extract(CAST(i.addrs AS TEXT), '\$[0].server'), '')
    FROM tls t, inbounds i WHERE t.id=$tid AND i.id=$id;")
  [[ $cur == "$SUI_DOMAIN $hs_host $hs_port $host" ]] && return 0
  sui_token_get || return 1
  tls=$(sui_api GET tls | jq -c --argjson id "$tid" --arg sni "$SUI_DOMAIN" --arg h "$hs_host" --argjson p "$hs_port" \
    '.obj.tls[] | select(.id == $id) | .server.server_name = $sni | .server.reality.handshake = {server: $h, server_port: $p}')
  resp=$(sui_api POST save tls edit "$tls")
  sui_api_ok "$resp" "更新 Reality 配置" || { sui_token_drop; return 1; }
  inb=$(sui_api GET "inbounds?id=$id" | jq -c --arg h "$host" \
    '.obj.inbounds[0] | .addrs = [((.addrs // [])[0] // {server_port: 443}) | .server = $h]')
  resp=$(sui_api POST save inbounds edit "$inb")
  sui_token_drop
  sui_api_ok "$resp" "更新入站地址" || return 1
  warn "443 入站已改为 $SUI_DOMAIN，客户端需重新$( ((SUI_SITE)) && echo 更新订阅 || echo 导入链接)"
}

sui_api_ok() {  # 响应 描述
  jq -e '.success == true' <<<"$1" &>/dev/null && return 0
  err "$2失败：$(jq -r '.msg // empty' <<<"$1" 2>/dev/null || echo "$1")"
  return 1
}

sui_provision() {
  if [[ -n $(sui_inbound_443) ]]; then
    info "已有 443 入站，跳过创建"
    return 0
  fi
  info "创建 VLESS-Reality 入站 ..."
  sui_token_get || return 1
  local resp priv pub sid tls_id inb_id hs_host hs_port sni host listen uuid vol
  resp=$(sui_api GET 'keypairs?k=reality')
  priv=$(jq -r '.obj[]? | select(startswith("PrivateKey: ")) | sub("PrivateKey: "; "")' <<<"$resp" 2>/dev/null)
  pub=$(jq -r '.obj[]? | select(startswith("PublicKey: ")) | sub("PublicKey: "; "")' <<<"$resp" 2>/dev/null)
  [[ -n $priv && -n $pub ]] || { err "生成 Reality 密钥失败：${resp:-无响应}"; sui_token_drop; return 1; }
  sid=$(openssl rand -hex 8)
  sni=$SUI_DOMAIN
  if ((SUI_SITE)); then hs_host=127.0.0.1 hs_port=$SUI_TLS_PORT; else hs_host=$SUI_DOMAIN hs_port=443; fi
  host=$(sui_link_host)
  listen=0.0.0.0
  et_ipv6_ok && listen="::"

  sui_sql "DELETE FROM tls WHERE name='$SUI_TLS_NAME' AND id NOT IN (SELECT tls_id FROM inbounds WHERE tls_id IS NOT NULL);"
  resp=$(sui_api POST save tls new "$(jq -nc --arg n "$SUI_TLS_NAME" --arg sni "$sni" --arg h "$hs_host" \
    --argjson p "$hs_port" --arg priv "$priv" --arg pub "$pub" --arg sid "$sid" '{
      name: $n,
      server: {enabled: true, server_name: $sni,
        reality: {enabled: true, handshake: {server: $h, server_port: $p}, private_key: $priv, short_id: [$sid]}},
      client: {utls: {enabled: true, fingerprint: "chrome"}, reality: {public_key: $pub}}}')")
  sui_api_ok "$resp" "创建 Reality 配置" || { sui_token_drop; return 1; }
  tls_id=$(sui_sql "SELECT id FROM tls WHERE name='$SUI_TLS_NAME' ORDER BY id DESC LIMIT 1;")

  resp=$(sui_api POST save inbounds new "$(jq -nc --argjson t "$tls_id" --arg l "$listen" --arg h "$host" '{
      type: "vless", tag: "reality", listen: $l, listen_port: 443, tls_id: $t,
      addrs: [{server: $h, server_port: 443}]}')")
  sui_api_ok "$resp" "创建入站" || { sui_token_drop; return 1; }
  inb_id=$(sui_inbound_443)

  uuid=$(cat /proc/sys/kernel/random/uuid)
  vol=$((SUI_TRAFFIC_GB * 1024 * 1024 * 1024))
  resp=$(sui_api POST save clients new "$(jq -nc --arg n "$SUI_CLIENT" --arg u "$uuid" --argjson i "$inb_id" \
    --argjson v "$vol" --argjson d "$SUI_RESET_DAYS" '{
      enable: true, name: $n, inbounds: [$i], links: [], volume: $v, expiry: 0, up: 0, down: 0,
      desc: "", group: "", remark: "", delayStart: false, autoReset: ($d > 0), resetDays: $d,
      config: {vless: {name: $n, uuid: $u, flow: "xtls-rprx-vision"}}}')")
  sui_token_drop
  sui_api_ok "$resp" "创建客户端" || return 1
  ok "已创建入站 reality 和客户端 $SUI_CLIENT"
}

# ---- 链接 ----
sui_sub_links() {
  local rows
  rows=$(sui_sql "SELECT name FROM clients WHERE enable = 1 ORDER BY id;")
  [[ -n $rows ]] || { echo "  （还没有客户端）"; return 0; }
  while read -r n; do
    echo "  $n"
    echo "    通用：    $(sui_sub_base)$SUI_SUB_PATH$n"
    echo "    Clash：   $(sui_sub_base)$SUI_SUB_PATH$n?format=clash"
    echo "    sing-box：$(sui_sub_base)$SUI_SUB_PATH$n?format=json"
  done <<<"$rows"
}

# 不要伪装站时没有对外订阅：直接给库里存的分享链接（links 是带缩进的 JSON，用 json_each 拆）
sui_share_links() {
  local rows n u last=""
  rows=$(sui_sql "SELECT c.name, json_extract(l.value, '\$.uri') FROM clients c, json_each(CAST(c.links AS TEXT)) l
    WHERE json_valid(CAST(c.links AS TEXT)) AND json_extract(l.value, '\$.type') = 'local' ORDER BY c.id;")
  [[ -n $rows ]] || { echo "  （还没有客户端）"; return 0; }
  while IFS=$'\t' read -r n u; do
    [[ $n == "$last" ]] || echo "  $n"
    last=$n
    echo "    $u"
  done <<<"$rows"
}

sui_traffic_desc() {
  if ((SUI_TRAFFIC_GB > 0)); then
    echo "${SUI_TRAFFIC_GB} GB$( ((SUI_RESET_DAYS > 0)) && echo "，每 $SUI_RESET_DAYS 天重置" || echo "，不自动重置")"
  else
    echo "不限"
  fi
}

# ---- 部署 ----
sui_deploy() {
  title "部署 S-UI"
  has_init || { err "需要 systemd 或 OpenRC"; return 1; }
  sui_ours || { err "已有别的 S-UI，请先卸载"; return 1; }
  { xui_installed || [[ -s $XUI_CONF ]]; } && { err "已部署 3x-ui（菜单 19），两者都要用 443"; return 1; }
  sui_load
  local first=1 old_domain=$SUI_DOMAIN old_site=$SUI_SITE old_pub=$SUI_SUB_PUB v
  [[ -s $SUI_CONF ]] && first=0
  ui_item 1 "带伪装站（需自己的域名，有订阅）"
  ui_item 2 "不要伪装站（借用别人的网站，只给链接）"
  local cur_mode=2
  ((SUI_SITE)) && cur_mode=1
  read -rp "选择 [$cur_mode]: " v
  case ${v:-$cur_mode} in
    1) SUI_SITE=1 ;;
    2) SUI_SITE=0 ;;
    *) err "无效选择"; return 1 ;;
  esac
  local def_domain=$SUI_DOMAIN
  [[ $first == 0 && $old_site != "$SUI_SITE" ]] && def_domain=""

  if ((SUI_SITE)); then
    read -rp "伪装站域名 [${def_domain:-无}]: " v
    v=${v:-$def_domain}
    v=${v,,}
    valid_domain "$v" || { err "域名格式不对"; return 1; }
    SUI_DOMAIN=$v
    xui_check_dns "$SUI_DOMAIN" || return 1
    read -rp "nginx 本地端口 [$SUI_TLS_PORT]: " v
    v=${v:-$SUI_TLS_PORT}
    [[ $v =~ ^[0-9]+$ ]] && ((v >= 1024 && v <= 65535 && v != 443)) || { err "端口无效（1024-65535，不能是 443）"; return 1; }
    if [[ $v != "$SUI_TLS_PORT" || $first == 1 ]] && [[ -n $(ss -Htln "sport = :$v" 2>/dev/null) ]] &&
       ! ss -Htlnp "sport = :$v" 2>/dev/null | grep -F '"nginx"' >/dev/null; then
      err "端口 $v 已被占用"; return 1
    fi
    SUI_TLS_PORT=$v
  else
    local XUI_DOMAIN=""
    xui_ask_target "${def_domain:-$LD_SNI_DEFAULT}" || return 1
    SUI_DOMAIN=$XUI_DOMAIN
  fi

  if [[ -n $(ss -Htlnp "sport = :443" 2>/dev/null | grep -v '"sui"') ]]; then
    err "443 已被占用："
    ss -Htlnp "sport = :443" 2>/dev/null | awk '{print "    " $4, $6}'
    return 1
  fi

  [[ -n $SUI_PANEL_PORT ]] || SUI_PANEL_PORT=$(rand_free_port)
  read -rp "面板端口（只听 127.0.0.1）[$SUI_PANEL_PORT]: " v
  v=${v:-$SUI_PANEL_PORT}
  [[ $v =~ ^[0-9]+$ ]] && ((v >= 1024 && v <= 65535 && v != 443 && v != SUI_TLS_PORT)) || { err "端口无效"; return 1; }
  if ss -Htlnp "sport = :$v" 2>/dev/null | grep -v '"sui"' | grep . >/dev/null; then
    err "端口 $v 已被占用"; return 1
  fi
  SUI_PANEL_PORT=$v
  [[ -n $SUI_PANEL_PATH ]] || SUI_PANEL_PATH="/$(rand_str 16 'a-z0-9')/"
  [[ -n $SUI_SUB_PORT && $SUI_SUB_PORT != "$SUI_PANEL_PORT" ]] || SUI_SUB_PORT=$(rand_free_port)
  [[ -n $SUI_SUB_PATH ]] || SUI_SUB_PATH="/$(rand_str 24 'A-Za-z0-9')/"
  if ((SUI_SITE)); then
    [[ -n $SUI_SUB_PUB ]] || SUI_SUB_PUB=$(rand_free_port)
    read -rp "订阅端口 [$SUI_SUB_PUB]: " v
    v=${v:-$SUI_SUB_PUB}
    [[ $v =~ ^[0-9]+$ ]] && ((v >= 1024 && v <= 65535 && v != 443 && v != SUI_TLS_PORT && v != SUI_PANEL_PORT)) ||
      { err "端口无效或与其它端口重复"; return 1; }
    if [[ $v != "$old_pub" ]] && [[ -n $(ss -Htln "sport = :$v" 2>/dev/null) ]] &&
       ! ss -Htlnp "sport = :$v" 2>/dev/null | grep -F '"nginx"' >/dev/null; then
      err "端口 $v 已被占用"; return 1
    fi
    SUI_SUB_PUB=$v
    while [[ $SUI_SUB_PORT == "$SUI_SUB_PUB" ]]; do SUI_SUB_PORT=$(rand_free_port); done
  fi

  local has_inbound=""
  [[ -s $SUI_DB ]] && command -v sqlite3 &>/dev/null && has_inbound=$(sui_inbound_443)
  if [[ -n $has_inbound ]]; then
    info "已有 443 入站，保持不变"
  else
    echo
    read -rp "客户端名称 [${SUI_CLIENT:-user1}]: " v
    v=${v:-${SUI_CLIENT:-user1}}
    [[ $v =~ ^[A-Za-z0-9._-]{1,32}$ ]] || { err "客户端名称只能用字母数字 . _ -"; return 1; }
    SUI_CLIENT=$v
    read -rp "流量上限 GB（0 不限）[$SUI_TRAFFIC_GB]: " v
    v=${v:-$SUI_TRAFFIC_GB}
    [[ $v =~ ^[0-9]{1,6}$ ]] || { err "请输入整数 GB"; return 1; }
    SUI_TRAFFIC_GB=$((10#$v))
    if ((SUI_TRAFFIC_GB > 0)); then
      ((SUI_RESET_DAYS > 0)) || SUI_RESET_DAYS=30
      read -rp "每几天重置流量（0 不重置）[$SUI_RESET_DAYS]: " v
      v=${v:-$SUI_RESET_DAYS}
      [[ $v =~ ^[0-9]{1,3}$ ]] || { err "请输入天数"; return 1; }
      SUI_RESET_DAYS=$((10#$v))
    else
      SUI_RESET_DAYS=0
    fi
  fi

  echo
  if ((SUI_SITE)); then
    info "域名 $SUI_DOMAIN，订阅端口 $SUI_SUB_PUB，面板端口 $SUI_PANEL_PORT"
  else
    info "Reality 目标 $SUI_DOMAIN，面板端口 $SUI_PANEL_PORT"
  fi
  [[ -z $has_inbound ]] && info "客户端 $SUI_CLIENT，流量 $(sui_traffic_desc)"
  confirm "开始部署？" Y || return

  if ((SUI_SITE)); then
    pkg_install nginx certbot sqlite3 curl jq tar openssl ca-certificates || return 1
    fw_allow_port 80 HTTP
    fw_allow_port 443 Reality
    fw_allow_port "$SUI_SUB_PUB" s-ui-sub
    [[ -n $old_pub && $old_pub != "$SUI_SUB_PUB" ]] && fw_remove_port "$old_pub"
    warn "安全组记得放行 TCP 80、443、$SUI_SUB_PUB"
    if [[ ! -d $(sui_site) ]] || confirm "伪装站已存在，重新生成？" N; then
      xui_gen_site "$(sui_site)"
    fi
    sui_save
    sui_as_xui xui_nginx_apply "$SUI_NGINX" || return 1
    sui_as_xui xui_issue_cert || return 1
    sui_as_xui xui_nginx_apply "$SUI_NGINX" || return 1
    ok "nginx 已就绪"
    [[ -n $old_domain && $old_domain != "$SUI_DOMAIN" && $old_site == 1 ]] &&
      info "旧域名证书未删，可执行：certbot delete --cert-name $old_domain"
  else
    pkg_install sqlite3 curl jq tar openssl ca-certificates || return 1
    fw_allow_port 443 Reality
    warn "安全组记得放行 TCP 443"
    [[ -n $old_pub ]] && fw_remove_port "$old_pub"
    SUI_SUB_PUB=""
    sui_save
    if [[ $first == 0 && $old_site == 1 && -f $SUI_NGINX ]]; then
      rm -f "$SUI_NGINX"
      svc_active nginx && svc_reload nginx
      info "已删除 nginx 站点配置；旧证书和 /var/www/$old_domain 保留"
    fi
  fi

  SUI_FRESH=0
  [[ -s $SUI_DB ]] || SUI_FRESH=1
  sui_installed || sui_install_bin || return 1
  SUI_LOGIN_U=""
  sui_apply_settings || return 1
  [[ -z $SUI_LOGIN_U ]] && info "沿用原面板账号（忘记密码选 4 重置）"
  sui_sync_inbound || return 1
  sui_provision || return 1
  sui_rules_on || { confirm "开启拦截规则（BT / 25 端口 / 内网）？" Y && sui_rules_apply on; }
  sui_info
  sui_show_login
}

sui_info() {
  sui_load
  local ssh_port ip4
  ssh_port=$(ssh_ports | head -1)
  ip4=$(local_ip4)
  title "访问方式"
  cat <<EOF
  面板：本地电脑执行下面命令，再打开 http://127.0.0.1:$SUI_PANEL_PORT$SUI_PANEL_PATH
    ssh -N -L $SUI_PANEL_PORT:127.0.0.1:$SUI_PANEL_PORT -p ${ssh_port:-22} root@${ip4:-<服务器IP>}

EOF
  if ((SUI_SITE)); then
    echo "  伪装站：$(sui_sub_base)/"
    echo "  节点：VLESS-Reality 443，流量 $(sui_traffic_desc)"
    title "订阅链接"
    sui_sub_links
    echo
    info "sing-box 订阅需要客户端 1.14 以上"
  else
    echo "  节点：VLESS-Reality 443，目标 $SUI_DOMAIN，流量 $(sui_traffic_desc)"
    title "分享链接"
    sui_share_links
  fi
  [[ $ip4 =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]] &&
    warn "NAT 机：ssh 命令里换成公网 IP 和映射端口"
  return 0
}

sui_status() {
  title "S-UI 状态"
  sui_ready || return 1
  sui_load
  ((SUI_SITE)) && printf "  %-10s %s\n" nginx "$(svc_state nginx)"
  printf "  %-10s %s\n" S-UI "$(svc_state "$SUI_UNIT")（$(sui_version)）"
  if ((SUI_SITE)); then
    local end
    end=$(openssl x509 -enddate -noout -in "/etc/letsencrypt/live/$SUI_DOMAIN/fullchain.pem" 2>/dev/null | cut -d= -f2)
    printf "  %-10s %s\n" 证书到期 "${end:-无}"
  else
    printf "  %-10s %s\n" 目标网站 "$SUI_DOMAIN:443"
  fi
  printf "  %-10s %s\n" 拦截规则 "$(sui_rules_on && echo 已开启 || echo 未开启)"
  echo "${C_W}监听端口${C_0}"
  ss -Htlnp 2>/dev/null | awk -v p=":(80|443|$SUI_TLS_PORT|$SUI_PANEL_PORT|$SUI_SUB_PORT${SUI_SUB_PUB:+|$SUI_SUB_PUB})\$" '$4 ~ p {print "    " $4, $6}'
  echo "${C_W}S-UI 最近日志${C_0}"
  svc_logs "$SUI_UNIT" 15 | sed 's/^/    /'
}

sui_uninstall() {
  title "卸载 S-UI"
  sui_installed || [[ -f $SUI_NGINX ]] || { info "未部署"; return 0; }
  sui_ours || { err "这个 S-UI 不是本脚本装的，未处理"; return 1; }
  confirm "删除 S-UI？" N || return
  sui_load
  svc_disable_now "$SUI_UNIT"
  rm -f "$SUI_UNIT_FILE"
  svc_daemon_reload
  if [[ -f $SUI_DB ]] && ! confirm "同时删除面板数据库（入站、客户端全部丢失）？" N; then
    rm -f "$SUI_BIN"
    info "数据库保留在 $SUI_DB"
  else
    rm -rf "$SUI_DIR"
  fi
  rm -f /var/log/s-ui.log
  if [[ -f $SUI_NGINX ]]; then
    rm -f "$SUI_NGINX"
    svc_active nginx && svc_reload nginx
  fi
  if ((SUI_SITE)) && [[ -n $SUI_DOMAIN ]] && confirm "删除证书和伪装站？" N; then
    certbot delete --non-interactive --cert-name "$SUI_DOMAIN" &>/dev/null
    rm -rf "$(sui_site)"
    ((IS_ALPINE)) && [[ -z $(ls /etc/letsencrypt/live 2>/dev/null | grep -v README) ]] && cron_set certbot-renew ""
  fi
  if ((SUI_SITE)); then
    confirm "关闭防火墙的 80、443${SUI_SUB_PUB:+、$SUI_SUB_PUB} 端口？" N &&
      { fw_remove_port 80; fw_remove_port 443; [[ -n $SUI_SUB_PUB ]] && fw_remove_port "$SUI_SUB_PUB"; }
  else
    confirm "关闭防火墙的 443 端口？" N && fw_remove_port 443
  fi
  rm -f "$SUI_CONF"
  ok "已卸载"
}

sui_menu() {
  title "S-UI"
  sui_load
  if sui_installed; then
    info "S-UI $(sui_version)，服务$(sui_active && echo 运行中 || echo 未运行)$( ((SUI_SITE)) && echo "；nginx $(svc_state nginx)")"
    if [[ -n $SUI_DOMAIN ]] && ((SUI_SITE)); then
      info "伪装站 $SUI_DOMAIN，面板端口 $SUI_PANEL_PORT"
    elif [[ -n $SUI_DOMAIN ]]; then
      info "Reality 目标 $SUI_DOMAIN，面板端口 $SUI_PANEL_PORT"
    fi
  else
    info "未部署"
  fi
  echo
  ui_item 1 "部署 / 重新部署"
  ui_item 2 "访问方式与链接"
  ui_item 3 "升级 S-UI"
  ui_item 4 "重置面板密码"
  ui_item 5 "重新生成伪装站"
  ui_item 6 "状态与日志"
  ui_item 7 "卸载"
  ui_item 8 "拦截规则"
  local c
  ui_prompt c
  case $c in
    1) sui_deploy ;;
    2) sui_ready && sui_info ;;
    3) sui_ready && pkg_install curl jq tar sqlite3 && sui_install_bin && sui_apply_settings ;;
    4) sui_ready && sui_reset_login ;;
    5)
      sui_ready || return 1
      ((SUI_SITE)) || { err "当前没有伪装站"; return 1; }
      xui_gen_site "$(sui_site)" && sui_as_xui xui_nginx_apply "$SUI_NGINX" ;;
    6) sui_status ;;
    7) sui_uninstall ;;
    8) sui_rules_menu ;;
  esac
}
