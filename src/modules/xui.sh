# ---------- 19. 3x-ui（可选 Nginx 伪装站） ----------
# 四种模式（XUI_SITE + XUI_TARGET + XUI_SPLIT）：
#   1 = 带伪装站（XUI_SITE=1，XUI_TARGET 空）：需要自己的域名，Reality 回落到本机 nginx 伪装站
#   3 = 借别人的网站 + 自己的域名发订阅（XUI_SITE=1，XUI_TARGET=别人的网站）：节点 Target / SNI 是 XUI_TARGET:443，
#       XUI_DOMAIN 只用来签证书、在公网订阅端口上发订阅（nginx 仍听本机回落端口，给手动加的入站用）
#   2 = 不要伪装站（XUI_SITE=0）：只填 Reality 目标域名（借用别人的网站，如 www.sony.jp，存在 XUI_DOMAIN），
#       Target 直接是 域名:443，不装 nginx、不申请证书、不开 80；订阅服务关闭，部署完直接给 vless:// 分享链接
#   4 = 443 按 SNI 分流（XUI_SITE=1，XUI_TARGET=别人的网站，XUI_SPLIT=1）：443 由 nginx stream 接，只看 SNI 不解密：
#       SNI 是 XUI_DOMAIN → 本机伪装站（真证书，订阅也走这里，不另开订阅端口）；SNI 是 XUI_TARGET → Xray Reality 入站
#       （只听 127.0.0.1:$XUI_XRAY_PORT，订阅里经 externalProxy 写成 XUI_DOMAIN:443）；其它 SNI 拒绝握手。
#       两路都带 PROXY 协议（伪装站在 127.0.0.1:$XUI_PP_PORT 收），Xray 看到的仍是客户端真实 IP（限 IP、滥用监控要用）
# 下面说的 nginx / certbot / 订阅只在 XUI_SITE=1（模式 1、3、4）
# 模式 1-3：443 留给 Xray（脚本经面板 API 自动建 VLESS + Reality 入站和客户端），nginx 只听 127.0.0.1:$XUI_TLS_PORT 作为 Reality
# 的回落目标：未通过 Reality 认证的连接被原样转给 nginx，看到的是一个普通静态站。
# 证书由 certbot webroot 签发（80 端口 /.well-known/acme-challenge/），不用 3x-ui 自带的申请。
# 面板与订阅服务都只听 127.0.0.1，面板走 ssh -L。订阅经 nginx 挂在伪装站域名的随机路径下，并且走单独的公网
# TLS 端口（XUI_SUB_PUB），不经过 443：443 入站的 Target / SNI 改成别的网站、或手动加别的入站，订阅都不受影响。
# 旧部署（没有 XUI_SUB_PUB）在升级 / 重新部署时自动补上；Target 仍指向本机时，经 443 的旧订阅地址也继续可用。
# nginx 不认识的 SNI 直接拒绝握手、不认识的 Host 返回 444，避免暴露面板/订阅等多余信息。
readonly XUI_REPO=MHSanaei/3x-ui
readonly XUI_DIR=/usr/local/x-ui
readonly XUI_BIN=$XUI_DIR/x-ui
readonly XUI_DB=/etc/x-ui/x-ui.db
readonly XUI_UNIT=x-ui
readonly XUI_UNIT_FILE=$( ((IS_ALPINE)) && echo /etc/init.d/x-ui || echo /etc/systemd/system/x-ui.service)
readonly XUI_CONF=$STATE_DIR/xui.conf
# Alpine 的 nginx.conf 只 include http.d/*.conf
readonly XUI_NGINX=$( ((IS_ALPINE)) && echo /etc/nginx/http.d || echo /etc/nginx/conf.d)/server-harden-xui.conf
# 模式 4 的 stream {} 要放在 nginx.conf 顶层：Debian / Ubuntu 顶层 include modules-enabled，Alpine 顶层 include conf.d
# （99- 排在 50-mod-stream.conf 的 load_module 之后）
readonly XUI_STREAM=$( ((IS_ALPINE)) && echo /etc/nginx/conf.d || echo /etc/nginx/modules-enabled)/99-server-harden-xui-stream.conf
readonly XUI_ACME=/var/www/acme
readonly XUI_ACCESS_LOG=/var/log/x-ui/access.log
readonly XUI_GEO_UNIT=server-harden-geo-update
readonly XUI_GEO_UPDATER=/usr/local/sbin/$XUI_GEO_UNIT
readonly XUI_GEO_STAMP=$STATE_DIR/geo-updated
readonly XUI_GEO_CRON="0 4 * * *"   # Geodata Auto-Update 的时间（面板默认值），Xray 热加载、不重启
readonly XUI_WD_BIN=/usr/local/bin/xui-quota-watchdog.py
readonly XUI_WD_UNIT=xui-quota-watchdog
readonly XUI_WD_ALERT_UNIT=xui-watchdog-alerts

xui_installed() { [[ -x $XUI_BIN ]]; }
xui_version() { "$XUI_BIN" -v 2>/dev/null; }
xui_active() { svc_active "$XUI_UNIT"; }
xui_ours() { [[ ! -f $XUI_UNIT_FILE ]] || svc_managed_by_vkit "$XUI_UNIT_FILE"; }
xui_cert() { echo "/etc/letsencrypt/live/$XUI_DOMAIN"; }
xui_site() { echo "/var/www/$XUI_DOMAIN"; }
# 订阅地址前缀（不含路径）：走公网订阅端口，不经过 443
xui_sub_base() { echo "https://$XUI_DOMAIN${XUI_SUB_PUB:+:$XUI_SUB_PUB}"; }
# 是否借用别人的网站当 Reality 目标（模式 2、3、4）；模式 3、4 的目标在 XUI_TARGET，模式 2 的在 XUI_DOMAIN
xui_borrow() { ! ((XUI_SITE)) || [[ -n $XUI_TARGET ]]; }
xui_split() { ((XUI_SITE && ${XUI_SPLIT:-0})) && [[ -n $XUI_TARGET ]]; }
xui_mode() {
  if ! ((XUI_SITE)); then echo 2; elif xui_split; then echo 4; elif [[ -n $XUI_TARGET ]]; then echo 3; else echo 1; fi
}
# Reality 入站监听：模式 4 躲在 nginx stream 后面只听本机，其它模式直接听 443
xui_in_port() { if xui_split; then echo "$XUI_XRAY_PORT"; else echo 443; fi; }
xui_in_listen() { if xui_split; then echo 127.0.0.1; fi; }
# Reality 的 SNI，和回落目标：带伪装站时是本机 nginx，否则是目标网站本身
xui_sni() { if ((XUI_SITE)) && [[ -n $XUI_TARGET ]]; then echo "$XUI_TARGET"; else echo "$XUI_DOMAIN"; fi; }
xui_target() { if xui_borrow; then echo "$(xui_sni):443"; else echo "127.0.0.1:$XUI_TLS_PORT"; fi; }

xui_arch() {
  case $(uname -m) in
    x86_64) echo amd64 ;;
    aarch64) echo arm64 ;;
    armv7l) echo armv7 ;;
    armv6l) echo armv6 ;;
    i?86) echo 386 ;;
    s390x) echo s390x ;;
    *) return 1 ;;
  esac
}

xui_load() {
  XUI_SITE=1 XUI_DOMAIN="" XUI_TLS_PORT=8443 XUI_PANEL_PORT="" XUI_SUB_PORT="" XUI_SUB_PATH=""
  XUI_REMARK="" XUI_CLIENT="" XUI_TRAFFIC_GB=0 XUI_RESET_DAY=0 XUI_CLASH_PATH="" XUI_SUB_PUB="" XUI_TARGET=""
  XUI_SPLIT=0 XUI_XRAY_PORT="" XUI_PP_PORT=""
  # shellcheck disable=SC1090
  [[ -s $XUI_CONF ]] && . "$XUI_CONF"
}

xui_save() {
  (umask 077; printf 'XUI_SITE=%q\nXUI_DOMAIN=%q\nXUI_TLS_PORT=%q\nXUI_PANEL_PORT=%q\nXUI_SUB_PORT=%q\nXUI_SUB_PATH=%q\nXUI_REMARK=%q\nXUI_CLIENT=%q\nXUI_TRAFFIC_GB=%q\nXUI_RESET_DAY=%q\nXUI_CLASH_PATH=%q\nXUI_SUB_PUB=%q\nXUI_TARGET=%q\nXUI_SPLIT=%q\nXUI_XRAY_PORT=%q\nXUI_PP_PORT=%q\n' \
    "$XUI_SITE" "$XUI_DOMAIN" "$XUI_TLS_PORT" "$XUI_PANEL_PORT" "$XUI_SUB_PORT" "$XUI_SUB_PATH" \
    "$XUI_REMARK" "$XUI_CLIENT" "$XUI_TRAFFIC_GB" "$XUI_RESET_DAY" "$XUI_CLASH_PATH" "$XUI_SUB_PUB" "$XUI_TARGET" \
    "$XUI_SPLIT" "$XUI_XRAY_PORT" "$XUI_PP_PORT" >"$XUI_CONF")
}

xui_ready() {
  xui_installed || { err "3x-ui 未安装，请先选 1"; return 1; }
  [[ -s $XUI_CONF ]] || { err "尚未部署，请先选 1"; return 1; }
}

rand_str() { LC_ALL=C tr -dc "${2:-a-z0-9}" </dev/urandom | head -c "$1"; }

# 20000-59999 中一个未占用的 TCP 端口
rand_free_port() {
  local p
  while :; do
    p=$(( 20000 + (RANDOM * 32768 + RANDOM) % 40000 ))   # 单个 $RANDOM 最大 32767，到不了 59999
    [[ -z $(ss -Htln "sport = :$p" 2>/dev/null) ]] && { echo "$p"; return; }
  done
}

# 域名的全部 A / AAAA 地址；musl 的 getent 没有 ahosts，退回 busybox nslookup
resolve_addrs() {
  local out
  out=$(getent ahosts "$1" 2>/dev/null | awk '{print $1}' | sort -u)
  [[ -n $out ]] || out=$(nslookup "$1" 2>/dev/null |
    awk '/^Name:/ {f = 1; next} f && /^Address/ {sub(/^Address( [0-9]+)?: */, ""); sub(/ .*/, ""); print}' | sort -u)
  [[ -n $out ]] && echo "$out"
}

valid_domain() { [[ $1 =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]; }

# 域名应解析到本机：网卡地址或公网出口 IP 之一（AWS / GCP / 阿里云等公网 IP 是 1:1 NAT，不在网卡上）；
# 都对不上时（端口转发的 NAT 机器、在别处转发）可以确认后继续
xui_check_dns() {
  local addrs mine a
  addrs=$(resolve_addrs "$1")
  [[ -n $addrs ]] || { err "$1 没有解析记录，请先指向本机"; return 1; }
  mine=$(ip -o addr show scope global 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}')
  for a in $addrs; do grep -qxF "$a" <<<"$mine" && return 0; done
  mine=$(net_probe 4; net_probe 6)
  for a in $addrs; do grep -qxiF "$a" <<<"$mine" && { ok "$1 已解析到本机"; return 0; }; done
  warn "$1 解析到 $(paste -sd' ' <<<"$addrs")，不是本机"
  warn "Cloudflare 小黄云要关掉；NAT 机可忽略"
  confirm "继续？" N
}

# ---- 伪装站：私人影音库的登录页 ----
# 只有登录壳，片子都在登录后面：少数人、长连接、下行大，和代理流量对得上；探测拿不到能下载的内容。
# 站名、配色、版本号、资源文件名、海报墙、文件时间每台随机，避免被批量关联。登录接口见 xui_nginx_conf。
xui_gen_site() {
  local dir=$1 owner name ver h hue tmp wall="" i x y age
  local -a owners=(阿哲 老周 小林 明远 一舟 青山 子墨 南风 北辰 远川)
  local -a suffix=(的片库 家的影音 的放映室 的影音库 家庭影院)
  owner=${owners[RANDOM % ${#owners[@]}]}
  name="$owner${suffix[RANDOM % ${#suffix[@]}]}"
  ver="1.$((5 + RANDOM % 5)).$((RANDOM % 12))"
  h=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
  hue=$((RANDOM % 360))
  tmp=$(mktemp -d)
  mkdir -p "$tmp/assets"

  # 登录页背后模糊的海报墙：10×4 张 2:3 色块
  for ((i = 0; i < 40; i++)); do
    x=$((i % 10 * 136)) y=$((i / 10 * 204))
    wall+="<rect x=\"$x\" y=\"$y\" width=\"120\" height=\"180\" rx=\"6\" fill=\"hsl($((RANDOM % 360)),$((15 + RANDOM % 30))%,$((18 + RANDOM % 22))%)\"/>"
  done
  printf '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1360 816">%s</svg>\n' "$wall" >"$tmp/assets/wall.$h.svg"

  printf '%s\n' '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect width="64" height="64" rx="14" fill="hsl('"$hue"',60%,45%)"/><path d="M25 19v26l21-13z" fill="#fff"/></svg>' >"$tmp/favicon.svg"

  cat >"$tmp/manifest.json" <<EOF
{"name":"$name","short_name":"$name","start_url":"/","display":"standalone","background_color":"#101114","theme_color":"#101114","icons":[{"src":"/favicon.svg","sizes":"any","type":"image/svg+xml"}]}
EOF

  cat >"$tmp/assets/app.$h.css" <<'EOF'
*{box-sizing:border-box}html,body{margin:0;height:100%}
body{background:#101114;color:#e6e6e9;font:15px/1.5 -apple-system,"PingFang SC","Noto Sans CJK SC","Microsoft YaHei",sans-serif;display:flex;flex-direction:column;align-items:center;justify-content:center;padding:16px;overflow:hidden}
.bg{position:fixed;inset:-40px;background:center/cover no-repeat;filter:blur(12px) saturate(1.3);opacity:.6;z-index:-2}
body:after{content:"";position:fixed;inset:0;background:radial-gradient(ellipse at center,rgba(16,17,20,.4),#101114 80%);z-index:-1}
.card{width:100%;max-width:360px;background:rgba(28,29,34,.88);border:1px solid rgba(255,255,255,.06);border-radius:14px;padding:32px 28px;box-shadow:0 20px 60px rgba(0,0,0,.5);backdrop-filter:blur(6px)}
h1{display:flex;align-items:center;gap:10px;margin:0 0 24px;font-size:20px;font-weight:600}h1 img{width:28px;height:28px}
label{display:block;margin-bottom:14px;font-size:13px;color:#9a9ba3}
input[type=text],input[type=password]{display:block;width:100%;margin-top:6px;padding:10px 12px;border-radius:8px;border:1px solid #2e2f36;background:#16171b;color:#e6e6e9;font:inherit;outline:none}
input:focus{border-color:var(--accent)}
.remember{display:flex;align-items:center;gap:8px;color:#c4c5cc}.remember input{accent-color:var(--accent)}
button{width:100%;margin-top:6px;padding:11px;border:0;border-radius:8px;background:var(--accent);color:#fff;font:inherit;font-weight:600;cursor:pointer}
button:disabled{opacity:.6;cursor:default}
.msg{min-height:20px;margin:12px 0 0;color:#f2777a;font-size:13px}
.hint{margin:16px 0 0;color:#6e6f78;font-size:12px;text-align:center}
footer{margin-top:20px;color:#4d4e56;font-size:12px}
EOF

  cat >"$tmp/assets/app.$h.js" <<'EOF'
(function () {
  var f = document.getElementById('login'), m = f.querySelector('.msg'), b = f.querySelector('button');
  try { var u = localStorage.getItem('lastUser'); if (u) { f.username.value = u; f.password.focus(); } } catch (e) {}
  f.addEventListener('submit', function (e) {
    e.preventDefault();
    m.textContent = ''; b.disabled = true; b.textContent = '登录中…';
    var user = f.username.value.trim();
    try { if (f.remember.checked) localStorage.setItem('lastUser', user); else localStorage.removeItem('lastUser'); } catch (e) {}
    fetch('/api/auth/login', {
      method: 'POST', credentials: 'same-origin',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ username: user, password: f.password.value, remember: f.remember.checked })
    }).then(function (r) {
      if (r.ok) { location.replace('/library/'); return; }
      m.textContent = r.status === 401 ? '用户名或密码错误' :
        r.status === 429 ? '尝试次数过多，请稍后再试' : '服务器暂时不可用（' + r.status + '）';
    }).catch(function () {
      m.textContent = '无法连接到服务器';
    }).then(function () {
      b.disabled = false; b.textContent = '登录'; f.password.value = '';
    });
  });
})();
EOF

  cat >"$tmp/index.html" <<EOF
<!doctype html>
<html lang="zh-CN" style="--accent:hsl($hue,60%,48%)">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="theme-color" content="#101114">
<meta name="robots" content="noindex, nofollow">
<title>$name</title>
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="manifest" href="/manifest.json">
<link rel="stylesheet" href="/assets/app.$h.css">
</head>
<body>
<div class="bg" style="background-image:url(/assets/wall.$h.svg)"></div>
<main class="card">
<h1><img src="/favicon.svg" alt="">$name</h1>
<form id="login">
<label>用户名<input type="text" name="username" autocomplete="username" autocapitalize="off" spellcheck="false" required></label>
<label>密码<input type="password" name="password" autocomplete="current-password"></label>
<label class="remember"><input type="checkbox" name="remember" checked>记住我</label>
<button type="submit">登录</button>
<p class="msg" role="alert"></p>
</form>
<p class="hint">账号由管理员开通</p>
</main>
<footer>v$ver</footer>
<script src="/assets/app.$h.js" defer></script>
</body>
</html>
EOF

  cat >"$tmp/404.html" <<EOF
<!doctype html>
<html lang="zh-CN" style="--accent:hsl($hue,60%,48%)">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>页面不存在 - $name</title>
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<link rel="stylesheet" href="/assets/app.$h.css">
</head>
<body>
<main class="card"><h1>404</h1><p>页面不存在。</p><p><a href="/" style="color:var(--accent)">返回登录</a></p></main>
</body>
</html>
EOF

  printf 'User-agent: *\nDisallow: /\n' >"$tmp/robots.txt"
  chmod -R a+rX "$tmp"
  # 文件时间改到几周到几个月前，像早就部署好的站
  age=$((20 + RANDOM % 160))
  find "$tmp" -exec touch -d "@$(($(date +%s) - age * 86400))" {} + 2>/dev/null || true
  rm -rf "$dir"
  mkdir -p "${dir%/*}"
  mv "$tmp" "$dir"
  ok "已生成伪装站「$name」：$dir"
}

# ---- nginx ----
xui_nginx_conf() {
  local cert http2_listen="" http2_on="" v6 pp=""
  cert=$(xui_cert)
  xui_split && pp=$XUI_PP_PORT
  et_ipv6_ok && v6=1
  echo "# 由 vkit 生成，请用菜单修改（重新部署会覆盖）"
  cat <<EOF
limit_req_zone \$server_name zone=xui_login:1m rate=10r/m;

server {
    listen 80 default_server;
${v6:+    listen [::]:80 default_server;
}    server_name _;
    server_tokens off;
    return 444;
}

server {
    listen 80;
${v6:+    listen [::]:80;
}    server_name $XUI_DOMAIN;
    server_tokens off;
    location ^~ /.well-known/acme-challenge/ { root $XUI_ACME; }
    location / { return 301 https://\$host\$request_uri; }
}
EOF
  [[ -s $cert/fullchain.pem ]] || return 0
  # nginx 1.25.1 起 http2 改为独立指令
  if [[ $(printf '%s\n' 1.25.1 "$(nginx -v 2>&1 | grep -o 'nginx/[0-9.]*' | cut -d/ -f2)" | sort -V | head -1) == 1.25.1 ]]; then
    http2_on="    http2 on;"
  else
    http2_listen=" http2"
  fi
  cat <<EOF

# 127.0.0.1:$XUI_TLS_PORT 是 Reality 回落目标（借别人的网站时 443 不用它，留给手动加的入站）${XUI_SUB_PUB:+；$XUI_SUB_PUB 是公网订阅端口（同一个站，不经过 443）}${pp:+
# 127.0.0.1:$pp 收 443 上 nginx stream 按 SNI 转来的连接（带 PROXY 协议）}
# SNI 不是本站域名的握手直接拒绝
server {
    listen 127.0.0.1:$XUI_TLS_PORT ssl$http2_listen default_server;
${pp:+    listen 127.0.0.1:$pp ssl$http2_listen proxy_protocol default_server;
}${XUI_SUB_PUB:+    listen $XUI_SUB_PUB ssl$http2_listen default_server;
}${XUI_SUB_PUB:+${v6:+    listen [::]:$XUI_SUB_PUB ssl$http2_listen default_server;
}}    server_tokens off;
    ssl_reject_handshake on;
}

server {
    listen 127.0.0.1:$XUI_TLS_PORT ssl$http2_listen;
${pp:+    listen 127.0.0.1:$pp ssl$http2_listen proxy_protocol;
}${XUI_SUB_PUB:+    listen $XUI_SUB_PUB ssl$http2_listen;
}${XUI_SUB_PUB:+${v6:+    listen [::]:$XUI_SUB_PUB ssl$http2_listen;
}}$http2_on
    server_name $XUI_DOMAIN;
    server_tokens off;

    ssl_certificate     $cert/fullchain.pem;
    ssl_certificate_key $cert/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:xui_ssl:10m;
    ssl_session_timeout 1d;

    root $(xui_site);
    index index.html;
    error_page 404 /404.html;

    # 订阅
    location ^~ $XUI_SUB_PATH {
        proxy_pass http://127.0.0.1:$XUI_SUB_PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-Proto https;
    }
EOF
  [[ -n $XUI_CLASH_PATH ]] && cat <<EOF

    # Clash / Mihomo 订阅
    location ^~ $XUI_CLASH_PATH {
        proxy_pass http://127.0.0.1:$XUI_SUB_PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-Proto https;
    }
EOF
  cat <<EOF

    # 手动追加的 location（如 Sub-Store 分享），本脚本不覆盖
    include /etc/nginx/server-harden.d/*.conf;

    # 伪装站登录接口：一律密码错误，全站共用一个限速（Reality 转进来的源地址都是本机）
    location = /api/auth/login {
        limit_req zone=xui_login burst=5 nodelay;
        limit_req_status 429;
        try_files /.none @xui_login;
    }
    location @xui_login {
        default_type application/json;
        if (\$request_method != POST) { return 405 '{"error":"method_not_allowed"}'; }
        return 401 '{"error":"invalid_credentials"}';
    }
    location = /api/health { default_type application/json; return 200 '{"status":"ok"}'; }
    location ^~ /api/ { types { } default_type application/json; return 401 '{"error":"unauthorized"}'; }
    location ^~ /stream/ { types { } default_type application/json; return 401 '{"error":"unauthorized"}'; }
    location ^~ /assets/ { expires 30d; access_log off; }
    location = /favicon.ico { access_log off; log_not_found off; }
    location / { try_files \$uri \$uri/ =404; }
}
EOF
}

# 写配置 → nginx -t → reload，失败还原
xui_nginx_apply() {
  local f=$XUI_NGINX old=""
  [[ -f $f ]] && old=$(cat "$f")
  # Debian 自带的 default 站点也占 80 default_server，删掉（只删符号链接，原文件保留）
  [[ -L /etc/nginx/sites-enabled/default ]] && rm -f /etc/nginx/sites-enabled/default
  # Alpine 自带的 http.d/default.conf 同理，改名停用
  if [[ -f /etc/nginx/http.d/default.conf ]] && grep -q 'default_server' /etc/nginx/http.d/default.conf; then
    mv -f /etc/nginx/http.d/default.conf /etc/nginx/http.d/default.conf.server-harden-off
  fi
  mkdir -p "$XUI_ACME" /etc/nginx/server-harden.d
  xui_nginx_conf >"$f"
  if ! nginx -t &>/dev/null; then
    err "nginx 配置校验失败："
    nginx -t 2>&1 | sed 's/^/    /'
    if [[ -n $old ]]; then printf '%s\n' "$old" >"$f"; else rm -f "$f"; fi
    return 1
  fi
  svc_enable nginx
  if svc_active nginx; then svc_reload nginx; else svc_restart nginx; fi ||
    { err "nginx 启动失败"; return 1; }
}

# 模式 4：443 只看 ClientHello 里的 SNI 分给伪装站或 Xray，不解密；两路都带 PROXY 协议，后端看到真实来源 IP
xui_stream_conf() {
  local v6=""
  et_ipv6_ok && v6=1
  cat <<EOF
# 由 vkit 生成：3x-ui 模式 4，443 按 SNI 分流（重新部署会覆盖）
stream {
    map \$ssl_preread_server_name \$xui_sni_upstream {
        $XUI_DOMAIN 127.0.0.1:$XUI_PP_PORT;
        $XUI_TARGET 127.0.0.1:$XUI_XRAY_PORT;
        default 127.0.0.1:$XUI_PP_PORT;
    }
    server {
        listen 443;
${v6:+        listen [::]:443;
}        ssl_preread on;
        proxy_pass \$xui_sni_upstream;
        proxy_protocol on;
        proxy_connect_timeout 5s;
    }
}
EOF
}

# 写 stream 配置并 nginx -t（只校验、不 reload：443 可能还在 Xray 手里，等入站挪到本机端口后再 xui_stream_up）
xui_stream_write() {
  local old=""
  [[ -f $XUI_STREAM ]] && old=$(cat "$XUI_STREAM")
  mkdir -p "${XUI_STREAM%/*}"
  xui_stream_conf >"$XUI_STREAM"
  nginx -t &>/dev/null && return 0
  err "nginx stream 配置校验失败："
  nginx -t 2>&1 | sed 's/^/    /'
  if [[ -n $old ]]; then printf '%s\n' "$old" >"$XUI_STREAM"; else rm -f "$XUI_STREAM"; fi
  return 1
}

# reload 后确认 443 已由 nginx 监听
xui_stream_up() {
  local i
  if svc_active nginx; then svc_reload nginx; else svc_restart nginx; fi || { err "nginx 启动失败"; return 1; }
  for ((i = 0; i < 10; i++)); do
    ss -Htlnp 'sport = :443' 2>/dev/null | grep -F '"nginx"' >/dev/null && { ok "443 已由 nginx 按 SNI 分流"; return 0; }
    sleep 1
  done
  err "nginx 没能监听 443（$(ss -Htlnp 'sport = :443' 2>/dev/null | grep -o 'users:(("[^"]*"' | head -n 1 | cut -d'"' -f2)）"
  return 1
}

# 离开模式 4：删 stream 配置并 reload，先把 443 还给 Xray
xui_stream_off() {
  [[ -f $XUI_STREAM ]] || return 0
  rm -f "$XUI_STREAM"
  svc_active nginx && svc_reload nginx
  info "已删除 443 的 SNI 分流"
}

# certbot 在 Debian 上自带 certbot.timer；Alpine 没有，用 cron 每天两次 renew
xui_certbot_renew_cron() {
  ((IS_ALPINE)) || return 0
  cron_set certbot-renew "$((RANDOM % 60)) 3,15 * * * certbot renew -q >/dev/null 2>&1"
}

xui_issue_cert() {
  [[ -s $(xui_cert)/fullchain.pem ]] && { xui_certbot_renew_cron; ok "已有 $XUI_DOMAIN 证书，会自动续期"; return 0; }
  info "申请 $XUI_DOMAIN 证书（需 80 端口可达）..."
  # Let's Encrypt 已停发到期提醒邮件，不注册邮箱；续期由 certbot.timer（Alpine 为 cron）完成，续期后 reload nginx
  certbot certonly --webroot -w "$XUI_ACME" -d "$XUI_DOMAIN" --cert-name "$XUI_DOMAIN" \
    --non-interactive --agree-tos --register-unsafely-without-email \
    --deploy-hook "$(has_systemd && echo "systemctl reload nginx" || echo "rc-service nginx reload")" 2>&1 | sed 's/^/    /'
  [[ -s $(xui_cert)/fullchain.pem ]] ||
    { err "证书申请失败：检查域名解析和 80 端口"; return 1; }
  xui_certbot_renew_cron
  ok "证书已签发"
}

# ---- 3x-ui ----
xui_install_bin() {
  local arch rel tag asset url sha tmp
  arch=$(xui_arch) || { err "不支持的架构：$(uname -m)"; return 1; }
  rel=$(curl -fsSL --max-time 20 "https://api.github.com/repos/$XUI_REPO/releases/latest") ||
    { err "获取最新版本失败（GitHub API）"; return 1; }
  tag=$(jq -r .tag_name <<<"$rel")
  asset="x-ui-linux-$arch.tar.gz"
  url=$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .browser_download_url' <<<"$rel")
  sha=$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .digest // empty' <<<"$rel")
  [[ -n $url ]] || { err "$tag 中没有 $asset"; return 1; }
  if xui_installed; then
    info "当前版本 $(xui_version)，最新 $tag"
    [[ $(xui_version) == "${tag#v}" ]] && { confirm "已是最新版，仍要重新安装？" N || return 0; }
  fi

  tmp=$(mktemp -d -p /var/tmp 2>/dev/null || mktemp -d)   # /tmp 可能是小内存盘
  info "下载 3x-ui $tag ..."
  if ! curl -fsSL --retry 3 --max-time 300 -o "$tmp/x.tgz" "$url"; then
    err "下载失败"; rm -rf "$tmp"; return 1
  fi
  if [[ $sha == sha256:* ]]; then
    if ! sha256sum -c --quiet - <<<"${sha#sha256:}  $tmp/x.tgz"; then
      err "SHA256 校验失败"; rm -rf "$tmp"; return 1
    fi
    ok "SHA256 校验通过"
  else
    warn "GitHub 未提供该文件的校验值"
    confirm "仍然安装？" N || { rm -rf "$tmp"; return 1; }
  fi
  if ! tar -xzf "$tmp/x.tgz" -C "$tmp"; then
    err "解压失败"; rm -rf "$tmp"; return 1
  fi
  chmod +x "$tmp/x-ui/x-ui" "$tmp/x-ui/bin/"xray-* 2>/dev/null
  # Alpine：二进制若动态链接 glibc，装 gcompat 兼容层再试
  if ! "$tmp/x-ui/x-ui" -v &>/dev/null && ((IS_ALPINE)); then
    info "安装 gcompat 后重试（musl 兼容）"
    pkg_install gcompat
  fi
  if ! "$tmp/x-ui/x-ui" -v &>/dev/null; then
    err "二进制无法运行"; rm -rf "$tmp"; return 1
  fi

  # 数据在 /etc/x-ui，程序目录整体替换即可（bin/config.json 启动时重新生成）
  xui_active && svc_stop "$XUI_UNIT"
  rm -rf "$XUI_DIR.old"
  [[ -d $XUI_DIR ]] && mv "$XUI_DIR" "$XUI_DIR.old"
  if ! mv "$tmp/x-ui" "$XUI_DIR"; then
    rm -rf "$XUI_DIR" "$tmp"
    [[ -d $XUI_DIR.old ]] && mv "$XUI_DIR.old" "$XUI_DIR" && svc_start "$XUI_UNIT"
    err "安装失败，已恢复原版本"; return 1
  fi
  rm -rf "$tmp" "$XUI_DIR.old"
  if ((IS_ALPINE)); then
    tpl_write "$XUI_UNIT_FILE" xui_initd || return 1
    chmod 755 "$XUI_UNIT_FILE"
  else
    # 沿用上游 unit（带 systemd 沙箱），加标记以便识别
    # 上游改名 / 缺文件时别写出空 unit
    [[ -s $XUI_DIR/x-ui.service.debian ]] || { err "安装包里没有 x-ui.service.debian（上游改了？）"; return 1; }
    { echo "# 由 vkit 安装（3x-ui 上游 x-ui.service.debian）"; cat "$XUI_DIR/x-ui.service.debian"; } >"$XUI_UNIT_FILE"
  fi
  svc_daemon_reload
  svc_enable "$XUI_UNIT"
  mkdir -p /etc/x-ui /var/log/x-ui
  [[ -s $XUI_DB ]] && "$XUI_BIN" migrate &>/dev/null
  ok "已安装 3x-ui $(xui_version)"
}

# Alpine：OpenRC 服务（对应上游 x-ui.service 的启动方式）
tpl_xui_openrc() {
  cat <<'__TPL__'
#@embed templates/x-ui.openrc
__TPL__
}
xui_initd() { tpl_render xui_openrc BIN="$XUI_BIN" DIR="$XUI_DIR"; }

xui_db_set() {  # key value（单引号转义成 SQL 的 ''）
  local k=${1//\'/\'\'} v=${2//\'/\'\'}
  sqlite3 -cmd '.timeout 5000' "$XUI_DB" "DELETE FROM settings WHERE key='$k'; INSERT INTO settings(key, value) VALUES('$k', '$v');"
}

xui_sql() { sqlite3 -cmd '.timeout 5000' -separator $'\t' "$XUI_DB" "$1" 2>/dev/null; }

# Xray 访问日志路径（模板里的 log.access；none / 空 = 未开启）。面板从没保存过 Xray 设置时库里没有模板，返回空
xui_access_log_get() {
  xui_sql "SELECT json_extract(value, '\$.log.access') FROM settings WHERE key='xrayTemplateConfig' AND json_valid(value);"
}
xui_access_log_set() {  # 路径 | none：写进模板后重启 x-ui 生效
  local n
  [[ $1 == none ]] || mkdir -p "$(dirname "$1")"
  n=$(xui_sql "UPDATE settings SET value = json_set(value, '\$.log.access', '$1')
    WHERE key='xrayTemplateConfig' AND json_valid(value); SELECT changes();")
  ((${n:-0} > 0)) || return 1
  svc_restart "$XUI_UNIT"
  sleep 2
  xui_active
}

# xui_flag 国家代码 → 地区旗帜（US → 🇺🇸），不是有效的两位字母代码时输出空
xui_flag() {
  local cc=${1^^} i
  [[ $cc =~ ^[A-Z]{2}$ && $cc != XX ]] || return 0
  for i in 0 1; do   # 字母 A-Z 对应区域指示符 U+1F1E6-U+1F1FF，UTF-8 为 F0 9F 87 A6-BF
    printf %b "\xF0\x9F\x87\x$(printf %X $(($(printf %d "'${cc:i:1}") - 65 + 0xA6)))"
  done
}
# 订阅里节点显示的名字：本机地区旗帜 + 入站备注（如「🇺🇸 LA-01」），测不出地区时只用入站备注
xui_remark_tpl() {
  local flag
  flag=$(xui_flag "$(ld_cf_trace | sed -n 's/^loc=//p')")
  [[ -n $flag ]] || warn "没测出本机地区，订阅节点名不带旗帜" >&2
  echo "${flag:+$flag }{{INBOUND}}"
}

# 面板 / 订阅只听本机，订阅地址用伪装站域名 + 公网订阅端口 + 随机路径（不要伪装站时订阅关闭）
xui_apply_settings() {
  # 旧版部署没有 Clash 路径 / 公网订阅端口：补上并让 nginx 反代、监听
  local mig=0
  [[ -z $XUI_CLASH_PATH ]] && { XUI_CLASH_PATH="/$(rand_str 24 'A-Za-z0-9')/"; mig=1; }
  if ((XUI_SITE)) && ! xui_split && [[ -z $XUI_SUB_PUB ]]; then
    XUI_SUB_PUB=$(rand_free_port)
    while [[ $XUI_SUB_PUB == "$XUI_TLS_PORT" || $XUI_SUB_PUB == "$XUI_PANEL_PORT" || $XUI_SUB_PUB == "$XUI_SUB_PORT" ]]; do
      XUI_SUB_PUB=$(rand_free_port)
    done
    mig=1
    fw_allow_port "$XUI_SUB_PUB" 3x-ui-sub
    info "订阅改走端口 $XUI_SUB_PUB，安全组记得放行"
  fi
  if ((mig)); then
    xui_save
    ((XUI_SITE)) && [[ -s $(xui_cert)/fullchain.pem ]] && { xui_nginx_apply || return 1; }
  fi
  xui_active && svc_stop "$XUI_UNIT"
  "$XUI_BIN" setting -port "$XUI_PANEL_PORT" -webBasePath / -listenIP 127.0.0.1 >/dev/null ||
    { err "写入面板设置失败"; return 1; }
  if ((XUI_SITE)); then
    xui_db_set subEnable true
  else
    xui_db_set subEnable false   # 没有伪装站就没有对外的 HTTPS，订阅不开（用分享链接）
  fi
  xui_db_set subListen 127.0.0.1
  xui_db_set subPort "$XUI_SUB_PORT"
  xui_db_set subPath "$XUI_SUB_PATH"
  xui_db_set subURI "$(xui_sub_base)$XUI_SUB_PATH"
  xui_db_set subDomain ""
  xui_db_set remarkTemplate "$(xui_remark_tpl)"
  # Clash / Mihomo：开启专用订阅，并在通用订阅地址上按 User-Agent 自动识别（正则留空 = 默认 (?i)(clash|mihomo)）
  xui_db_set subClashEnable true
  xui_db_set subClashPath "$XUI_CLASH_PATH"
  xui_db_set subClashURI "$(xui_sub_base)$XUI_CLASH_PATH"
  xui_db_set subClashAutoDetect true
  xui_db_set subClashUserAgentRegex ""
  xui_sync_inbound
  svc_restart "$XUI_UNIT"
  sleep 2
  if xui_active; then
    ok "3x-ui 已启动"
  else
    err "3x-ui 启动失败，最近日志："
    svc_logs "$XUI_UNIT" 20 | sed 's/^/    /'
    return 1
  fi
}

xui_reset_login() {
  local u p
  u=$(rand_str 10 'a-z')
  p=$(rand_str 20 'A-Za-z0-9')
  "$XUI_BIN" setting -username "$u" -password "$p" -resetTwoFactor >/dev/null ||
    { err "设置用户名密码失败"; return 1; }
  xui_active && svc_restart "$XUI_UNIT"
  title "面板登录"
  warn "只显示这一次，请保存"
  echo "  用户名：$u"
  echo "  密码：  $p"
}

# ---- 拦截规则与规则库自动更新 ----
# 在 Xray 模板的路由里加几条 → blocked 的规则（ruleTag 以 server-harden- 开头，便于识别和删除），放在 api 规则之后，
# 对所有用户生效；已有内容相同的 blocked 规则（面板里手工加的）不重复添加。恶意 / 钓鱼 / 挖矿列表来自 chocolate4u 的
# geosite_IR.dat / geoip_IR.dat（3x-ui 自带）。规则库用 3x-ui 的 Geodata Auto-Update（Xray 自己按 cron 下载并热加载），
# 源同面板的「Use standard sources」；Xray 只更新已存在的文件，开启时先由 $XUI_GEO_UPDATER 下载一次。
xui_block_rules() {
  cat <<'EOF'
[{"type":"field","ruleTag":"server-harden-private","outboundTag":"blocked","ip":["geoip:private"]},
 {"type":"field","ruleTag":"server-harden-bt","outboundTag":"blocked","protocol":["bittorrent"]},
 {"type":"field","ruleTag":"server-harden-smtp","outboundTag":"blocked","port":"25,465,587"},
 {"type":"field","ruleTag":"server-harden-threat-domain","outboundTag":"blocked",
  "domain":["ext:geosite_IR.dat:malware","ext:geosite_IR.dat:phishing","ext:geosite_IR.dat:cryptominers"]},
 {"type":"field","ruleTag":"server-harden-threat-ip","outboundTag":"blocked",
  "ip":["ext:geoip_IR.dat:malware","ext:geoip_IR.dat:phishing"]}]
EOF
}

# 3x-ui「Use standard sources」同款（3x-ui internal/web/service/server.go 的 geofileAllowlist）
xui_geodata_sources() {
  local gh=https://github.com
  jq -nc --arg l "$gh/Loyalsoldier/v2ray-rules-dat/releases/latest/download" \
    --arg i "$gh/chocolate4u/Iran-v2ray-rules/releases/latest/download" \
    --arg r "$gh/runetfreedom/russia-v2ray-rules-dat/releases/latest/download" '
    [{url: "\($l)/geoip.dat", file: "geoip.dat"}, {url: "\($i)/geoip.dat", file: "geoip_IR.dat"},
     {url: "\($r)/geoip.dat", file: "geoip_RU.dat"}, {url: "\($l)/geosite.dat", file: "geosite.dat"},
     {url: "\($i)/geosite.dat", file: "geosite_IR.dat"}, {url: "\($r)/geosite.dat", file: "geosite_RU.dat"}]'
}

# jq：去掉旧的 server-harden- 规则，再把 $new 中还没有等价规则的插到 api 规则之后；没有 blocked 出站时补一个。
# 开启时把 domainStrategy 从 AsIs 改成 IPIfNonMatch，否则解析到内网的域名（如 127-0-0-1.nip.io）不走 IP 规则，绕过内网拦截
readonly XUI_RULES_JQ='
  def core: del(.ruleTag, .type, .enabled);
  [(.routing.rules // [])[] | select((.ruleTag // "") | startswith("server-harden-") | not)] as $rest
  | [$new[] | . as $n
      | select(any($rest[]; .outboundTag == "blocked" and .enabled != false and core == ($n | core)) | not)] as $add
  | .routing.rules = [$rest[] | select(.outboundTag == "api")] + $add + [$rest[] | select(.outboundTag != "api")]
  | if ($add | length) == 0 or any(.outbounds[]?; .tag == "blocked") then .
    else .outbounds += [{"tag": "blocked", "protocol": "blackhole", "settings": {}}] end
  | if ($new | length) > 0 and (.routing.domainStrategy // "AsIs") == "AsIs"
    then .routing.domainStrategy = "IPIfNonMatch" else . end
  # Geodata Auto-Update：开启时补上缺的标准源（面板里加的其它文件、改过的 cron 保留）；关闭时只删标准源
  | [$geo[].file] as $gf
  | if ($new | length) > 0 then
      .geodata = ((.geodata // {}) | . as $g
        | .assets = (($g.assets // []) + [$geo[] | select(.file as $f | [$g.assets[]?.file] | index($f) | not)])
        | .cron = (if (($g.cron // "") | length) > 0 then $g.cron else $cron end))
    elif .geodata then
      .geodata.assets = [.geodata.assets[]? | select(.file as $f | $gf | index($f) | not)]
      | if (.geodata.assets | length) == 0 then del(.geodata) else . end
    else . end'

xui_xray() { echo "$XUI_DIR/bin/xray-linux-$(xui_arch)"; }

xui_tpl() { xui_sql "SELECT value FROM settings WHERE key='xrayTemplateConfig';"; }

# 新装的 3x-ui 在面板里保存过一次「Xray 配置」之前库里没有模板（面板用内置默认值）：经 API 取同一份默认模板
xui_tpl_default() {
  local resp
  [[ -n ${XUI_PANEL_PORT:-} ]] || xui_load
  xui_token_get || return 1
  resp=$(xui_api GET /xray/getDefaultJsonConfig)
  xui_token_drop
  jq -ce 'select(.success == true) | .obj | select(type == "object" and .outbounds)' <<<"$resp" 2>/dev/null
}

xui_geodata_cron() { xui_tpl | jq -r '.geodata.cron // empty' 2>/dev/null; }

xui_rules_count() {
  xui_sql "SELECT value FROM settings WHERE key='xrayTemplateConfig';" |
    jq '[.routing.rules[]? | select((.ruleTag // "") | startswith("server-harden-"))] | length' 2>/dev/null || echo 0
}

# xui_rules_apply on|off：拦截规则 + Geodata Auto-Update 一起写进 Xray 模板。
# 改模板前先把同样的改动套到当前运行配置上，用 xray -test 试加载，通过才写库并重启 x-ui
xui_rules_apply() {
  local new tpl cfg out geo
  [[ $1 == on ]] && new=$(xui_block_rules) || new='[]'
  geo=$(xui_geodata_sources)
  tpl=$(xui_tpl)
  if [[ -z $tpl ]]; then
    [[ $1 == on ]] || return 0   # 没有模板就没有要删的
    info "库里还没有 Xray 模板，取面板默认模板 ..."
    tpl=$(xui_tpl_default) || { err "取默认 Xray 模板失败"; return 1; }
  fi
  local jqa=(--argjson new "$new" --argjson geo "$geo" --arg cron "$XUI_GEO_CRON")
  tpl=$(jq -c "${jqa[@]}" "$XUI_RULES_JQ" <<<"$tpl") || { err "处理 Xray 模板失败"; return 1; }
  if [[ -s $XUI_DIR/bin/config.json ]]; then
    cfg=$(mktemp --suffix=.json)   # xray 按扩展名判断配置格式
    if ! jq "${jqa[@]}" "$XUI_RULES_JQ" "$XUI_DIR/bin/config.json" >"$cfg" ||
      ! out=$(XRAY_LOCATION_ASSET=$XUI_DIR/bin "$(xui_xray)" run -test -c "$cfg" 2>&1); then
      rm -f "$cfg"
      err "新规则校验未通过，未修改："; tail -n 3 <<<"${out:-}" | sed 's/^/    /'
      return 1
    fi
    rm -f "$cfg"
  fi
  # 库里原来没有这一行时 UPDATE 不生效，删了重插
  xui_sql "DELETE FROM settings WHERE key='xrayTemplateConfig';
    INSERT INTO settings(key, value) VALUES('xrayTemplateConfig', '${tpl//\'/\'\'}');" >/dev/null
  [[ -n $(xui_tpl) ]] || { err "写入 Xray 模板失败"; return 1; }
  svc_restart "$XUI_UNIT"
  sleep 2
  xui_active || { err "x-ui 重启失败"; svc_logs "$XUI_UNIT" 10 | sed 's/^/    /'; return 1; }
}

tpl_xui_geo_update() {
  cat <<'__TPL__'
#@embed templates/xui-geo-update.sh
__TPL__
}

# xui_geo_updater on|off：写 / 删规则库下载脚本（开启拦截规则时先下载一次，之后由 Geodata Auto-Update 更新）。
# 旧版用自己的每周定时器更新，两种情况都顺带删掉
xui_geo_updater() {
  local sd=/etc/systemd/system/$XUI_GEO_UNIT
  if ((IS_ALPINE)); then cron_set "$XUI_GEO_UNIT" ""
  elif [[ -f $sd.timer ]]; then systemctl disable --now "$XUI_GEO_UNIT.timer" &>/dev/null; rm -f "$sd.timer" "$sd.service"; svc_daemon_reload
  fi
  if [[ $1 == off ]]; then
    rm -f "$XUI_GEO_UPDATER" "$XUI_GEO_STAMP"
    return 0
  fi
  tpl_write "$XUI_GEO_UPDATER" tpl_render xui_geo_update DIR="$XUI_DIR/bin" XRAY="$(xui_xray)" NOTIFY="$NOTIFY_SCRIPT" \
    STAMP="$XUI_GEO_STAMP" RESTART="$( ((IS_ALPINE)) && echo "rc-service --ifstarted $XUI_UNIT restart" || echo "systemctl try-restart $XUI_UNIT")" || return 1
  chmod 700 "$XUI_GEO_UPDATER"
}

xui_rules_status() {
  local n f
  n=$(xui_rules_count)
  info "拦截规则：$( ((n > 0)) && echo "$n 条" || echo 未开启)"
  local cron
  cron=$(xui_geodata_cron)
  info "规则库自动更新：$([[ -n $cron ]] && echo "Geodata Auto-Update（cron $cron，热加载）" || echo 关)$(
    [[ -f $XUI_GEO_STAMP ]] && echo "，脚本上次下载 $(date -r "$XUI_GEO_STAMP" '+%F %H:%M')")"
  for f in geoip geosite geoip_IR geosite_IR geoip_RU geosite_RU; do
    [[ -f $XUI_DIR/bin/$f.dat ]] && echo "    $f.dat  $(date -r "$XUI_DIR/bin/$f.dat" +%F)  $(du -h "$XUI_DIR/bin/$f.dat" | cut -f1)"
  done
  return 0
}

xui_rules_enable() {
  pkg_install curl jq sqlite3 || return 1
  xui_geo_updater on || return 1
  # Xray 的 Geodata Auto-Update 只更新已存在的文件：先把标准源下载齐
  info "下载规则库（约 160 MB）…"
  "$XUI_GEO_UPDATER" --force | sed 's/^/    /'
  local f miss=""
  for f in $(xui_geodata_sources | jq -r '.[].file'); do [[ -s $XUI_DIR/bin/$f ]] || miss+=" $f"; done
  [[ -z $miss ]] || { err "规则库没下载齐：$miss，未开启（GitHub 不通时稍后再选「开启 / 重新应用」）"; return 1; }
  xui_rules_apply on || return 1
  local n all
  n=$(xui_rules_count) all=$(xui_block_rules | jq length)
  ok "已开启：拦截规则 $n 条$( ((n < all)) && echo "（另 $((all - n)) 条面板模板里已有）")；Geodata Auto-Update 用标准源，cron $(xui_geodata_cron)"
}

xui_rules_menu() {
  title "拦截规则"
  cat <<'EOF'
  对所有用户拦截：内网地址、BT、邮件端口（25 / 465 / 587）、恶意软件 / 钓鱼 / 挖矿的域名与 IP，
  后两项列表来自 chocolate4u/Iran-v2ray-rules（3x-ui 自带的 _IR 规则库）。规则库开启 3x-ui 的
  Geodata Auto-Update（面板「Use standard sources」同款），由 Xray 每天下载并热加载，不重启。
EOF
  xui_rules_status
  echo
  ui_item 1 "开启 / 重新应用"
  ui_item 2 "立即更新规则库"
  ui_item 3 "关闭"
  local c
  ui_prompt c
  case $c in
    1) xui_rules_enable ;;
    2)
      [[ -x $XUI_GEO_UPDATER ]] || { err "未开启拦截规则，请先选 1"; return 1; }
      "$XUI_GEO_UPDATER" --force ;;
    3)
      confirm "删除拦截规则并停止自动更新？" N || return
      xui_rules_apply off && xui_geo_updater off && ok "已关闭" ;;
  esac
}

# ---- 超额断连看门狗：3x-ui 禁用超额账号后，用 ss -K 截断残留长连接 ----
tpl_xui_quota_watchdog() {
  cat <<'__TPL__'
#@embed templates/xui-quota-watchdog.py
__TPL__
}

xui_wd_active() {
  if has_systemd; then svc_active "$XUI_WD_UNIT.timer"
  else cron_has "$XUI_WD_UNIT"; fi
}

xui_wd_service() {
  cat <<EOF
# 由 vkit 生成
[Unit]
Description=3x-ui over-quota active-connection watchdog
After=$XUI_UNIT.service

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 $XUI_WD_BIN
Nice=10
EOF
}

xui_wd_timer() {
  cat <<'EOF'
# 由 vkit 生成
[Unit]
Description=Run 3x-ui quota watchdog every 5s

[Timer]
OnBootSec=20s
OnUnitActiveSec=5s
AccuracySec=1s

[Install]
WantedBy=timers.target
EOF
}

xui_wd_alert_service() {
  cat <<EOF
# 由 vkit 生成
[Unit]
Description=Deliver queued quota watchdog alerts

[Service]
Type=oneshot
UMask=0077
ExecStart=/usr/bin/python3 $XUI_WD_BIN alerts
EOF
}

xui_wd_alert_timer() {
  cat <<'EOF'
# 由 vkit 生成
[Unit]
Description=Deliver 3x-ui quota watchdog alerts every 30s

[Timer]
OnBootSec=30s
OnUnitInactiveSec=30s

[Install]
WantedBy=timers.target
EOF
}

xui_wd_enable() {
  command -v python3 &>/dev/null || pkg_install python3 || return 1
  command -v ss &>/dev/null || pkg_install iproute2 || return 1
  if ! python3 - <<'PYPROBE'
import socket
import subprocess

with socket.socket() as listener:
    listener.bind(("127.0.0.1", 0))
    listener.listen(1)
    with socket.create_connection(listener.getsockname()) as client, listener.accept()[0] as peer:
        subprocess.run(["ss", "-H", "-4", "-t", "-K", "state", "established",
                        "src", "127.0.0.1", "sport", "=", str(peer.getsockname()[1]),
                        "dst", "127.0.0.1", "dport", "=", str(client.getsockname()[1])],
                       check=True, stdout=subprocess.DEVNULL, timeout=5)
        client.settimeout(1)
        try:
            client.recv(1)
        except ConnectionResetError:
            pass
        else:
            raise SystemExit(1)
PYPROBE
  then
    err "ss -K 未能截断临时回环连接，请检查内核支持和权限"
    return 1
  fi
  tpl_write "$XUI_WD_BIN" tpl_render xui_quota_watchdog XUI_DB="$XUI_DB" NOTIFY_CONF="$NOTIFY_CONF" || return 1
  chmod 755 "$XUI_WD_BIN"
  if has_systemd; then
    local sd=/etc/systemd/system
    tpl_write "$sd/$XUI_WD_UNIT.service" xui_wd_service || return 1
    tpl_write "$sd/$XUI_WD_UNIT.timer" xui_wd_timer || return 1
    tpl_write "$sd/$XUI_WD_ALERT_UNIT.service" xui_wd_alert_service || return 1
    tpl_write "$sd/$XUI_WD_ALERT_UNIT.timer" xui_wd_alert_timer || return 1
    svc_daemon_reload
    systemctl enable --now "$XUI_WD_UNIT.timer" "$XUI_WD_ALERT_UNIT.timer" &>/dev/null || {
      err "启用看门狗定时器失败"
      return 1
    }
    ok "已开启（每 5 秒检查，每 30 秒投递告警）"
  else
    cron_set "$XUI_WD_UNIT" "* * * * * /usr/bin/python3 $XUI_WD_BIN && /usr/bin/python3 $XUI_WD_BIN alerts"
    ok "已开启（cron 每分钟检查）"
  fi
}

xui_wd_disable() {
  if has_systemd; then
    local sd=/etc/systemd/system
    systemctl disable --now "$XUI_WD_UNIT.timer" "$XUI_WD_ALERT_UNIT.timer" \
      "$XUI_WD_UNIT.service" "$XUI_WD_ALERT_UNIT.service" &>/dev/null || true
    rm -f "$sd/$XUI_WD_UNIT.service" "$sd/$XUI_WD_UNIT.timer" \
      "$sd/$XUI_WD_ALERT_UNIT.service" "$sd/$XUI_WD_ALERT_UNIT.timer"
    svc_daemon_reload
  else
    cron_set "$XUI_WD_UNIT" ""
  fi
  rm -f "$XUI_WD_BIN" /run/xui-quota-watchdog.json /run/xui-quota-watchdog.lock /run/xui-watchdog-alerts/*
  rmdir /run/xui-watchdog-alerts 2>/dev/null || true
  return 0
}

xui_wd_status() {
  info "超额断连看门狗：$(xui_wd_active && echo 运行中 || echo 未开启)"
  notify_load
  if notify_enabled; then
    info "Telegram 告警：已联动"
  else
    info "Telegram 告警：未配置（菜单 15 可开启，不影响断连）"
  fi
  if has_systemd && xui_wd_active; then
    local kicks
    kicks=$(journalctl -u "$XUI_WD_UNIT.service" -n 50 --no-pager -q 2>/dev/null | grep '\[kick\]' | tail -n 5 || true)
    if [[ -n $kicks ]]; then
      echo "${C_W}最近截断记录${C_0}"
      sed 's/^/    /' <<<"$kicks"
    fi
  fi
  return 0
}

xui_wd_menu() {
  title "超额断连看门狗"
  cat <<'EOF'
  3x-ui 禁用超额账号后，已建立的长连接不会立刻断开。看门狗定期查表并用 ss -K 截断
  残留 TCP 连接；若已在菜单 15 配好 Telegram 通知，会异步推送断连告警（10 分钟冷却）。
EOF
  xui_wd_status
  echo
  ui_item 1 "开启 / 重新应用"
  ui_item 2 "立即检查一次"
  ui_item 3 "关闭"
  local c
  ui_prompt c
  case $c in
    1) xui_wd_enable ;;
    2)
      [[ -x $XUI_WD_BIN ]] || { err "未开启看门狗，请先选 1"; return 1; }
      python3 "$XUI_WD_BIN" && python3 "$XUI_WD_BIN" alerts && ok "已检查" ;;
    3)
      confirm "关闭超额断连看门狗？" N || return
      xui_wd_disable && ok "已关闭" ;;
  esac
}

# ---- 经面板 API 自动建入站与客户端 ----
# 用 x-ui CLI 签一个临时 admin API token（Bearer 免 CSRF），建完立即删除
readonly XUI_TOKEN_NAME=server-harden-setup
XUI_TOKEN=""

xui_api() {  # 方法 路径 [JSON]；token 经 stdin 传给 curl，不出现在进程参数里
  local args=(-fsS --max-time 30 -K - -X "$1")
  [[ -n ${3:-} ]] && args+=(-H 'Content-Type: application/json' --data-binary "$3")
  printf 'header = "Authorization: Bearer %s"\n' "$XUI_TOKEN" |
    curl "${args[@]}" "http://127.0.0.1:$XUI_PANEL_PORT/panel/api$2"
}

xui_token_drop() {
  XUI_TOKEN=""
  [[ -s $XUI_DB ]] && xui_sql "DELETE FROM api_tokens WHERE name='$XUI_TOKEN_NAME';"
  return 0
}

xui_token_get() {
  local out i
  xui_active && svc_stop "$XUI_UNIT"
  out=$("$XUI_BIN" setting -getApiToken -tokenName "$XUI_TOKEN_NAME" -tokenScope admin 2>&1)
  XUI_TOKEN=$(sed -n 's/^apiToken: *//p' <<<"$out" | tail -1)
  svc_start "$XUI_UNIT"
  [[ -n $XUI_TOKEN ]] || { err "生成临时 API token 失败：$out"; return 1; }
  # 中途 Ctrl+C / 出错退出也删掉这个 admin token（脚本里没有别的 EXIT trap）
  trap 'xui_token_drop' EXIT
  for ((i = 0; i < 30; i++)); do
    xui_api GET /server/status &>/dev/null && return 0
    sleep 1
  done
  err "面板 API 无响应（127.0.0.1:$XUI_PANEL_PORT）"
  xui_token_drop
  return 1
}

# 主入站（443，模式 4 是本机的 XUI_XRAY_PORT）已有时不重复创建
xui_inbound_main() {
  xui_sql "SELECT id FROM inbounds WHERE port IN (443${XUI_XRAY_PORT:+, $XUI_XRAY_PORT}) ORDER BY port = 443 DESC LIMIT 1;"
}

# 订阅里节点的地址：模式 4 的入站只听本机，经 externalProxy 写成 自己的域名:443（Reality 参数不变）
xui_ext_proxy() {
  if xui_split; then jq -nc --arg d "$XUI_DOMAIN" '[{forceTls: "same", dest: $d, port: 443, remark: ""}]'; else echo '[]'; fi
}

# 改了域名 / nginx 端口 / 模式后，同步已有主入站（服务停止时调用）：Reality Target 与 SNI；进出模式 4 时
# 还改监听（443 ↔ 127.0.0.1:XUI_XRAY_PORT）、tag、PROXY 协议和 externalProxy。
# 只改本脚本创建形式的入站：在 443 或 XUI_XRAY_PORT 上，Target 指向本机或等于上次的目标（XUI_OLD_TARGET）；
# 手工改成别的目标的不动。听 443 且不进模式 4 时不碰 externalProxy / PROXY 协议（面板里手动设的保留）
XUI_OLD_TARGET=""
xui_sync_inbound() {
  local t n sni port listen base full ss
  t=$(xui_target) sni=$(xui_sni) port=$(xui_in_port) listen=$(xui_in_listen)
  base="json_set(stream_settings, '\$.realitySettings.target', '$t', '\$.realitySettings.serverNames', json_array('$sni'))"
  full="json_set($base, '\$.tcpSettings.acceptProxyProtocol', json('$(xui_split && echo true || echo false)'),
    '\$.externalProxy', json('$(xui_ext_proxy)'))"
  if xui_split; then ss=$full; else ss="CASE WHEN port != 443 THEN $full ELSE $base END"; fi
  n=$(xui_sql "UPDATE inbounds SET port = $port,
      listen = CASE WHEN port != $port THEN '$listen' ELSE listen END,
      tag = CASE WHEN tag = 'in-' || port || '-tcp' THEN 'in-$port-tcp' ELSE tag END, stream_settings = $ss
    WHERE port IN (443${XUI_XRAY_PORT:+, $XUI_XRAY_PORT}) AND json_valid(stream_settings)
      AND json_extract(stream_settings, '\$.security') = 'reality'
      AND (json_extract(stream_settings, '\$.realitySettings.target') LIKE '127.0.0.1:%'
        OR json_extract(stream_settings, '\$.realitySettings.target') = '$XUI_OLD_TARGET')
      AND (port != $port OR json(stream_settings) != $ss);
    SELECT changes();")
  ((${n:-0} > 0)) || return 0
  warn "Reality 入站已更新：$(xui_split && echo "听 127.0.0.1:$port（nginx 在 443 按 SNI 转入）" || echo "听 443")，目标 $sni"
  warn "客户端需重新$( ((XUI_SITE)) && echo 更新订阅 || echo 导入链接)"
}

xui_provision() {
  if [[ -n $(xui_inbound_main) ]]; then
    info "已有 Reality 入站，跳过创建"
    return 0
  fi
  info "创建 VLESS-Reality 入站 ..."
  xui_token_get || return 1
  local resp keys priv pub sid1 sid2 sid3 uuid subid total body
  resp=$(xui_api GET /server/getNewX25519Cert)
  priv=$(jq -r '.obj.privateKey // empty' <<<"$resp" 2>/dev/null)
  pub=$(jq -r '.obj.publicKey // empty' <<<"$resp" 2>/dev/null)
  if [[ -z $priv || -z $pub ]]; then
    err "生成 Reality 密钥失败：${resp:-无响应}"; xui_token_drop; return 1
  fi
  sid1=$(openssl rand -hex 4) sid2=$(openssl rand -hex 6) sid3=$(openssl rand -hex 8)
  uuid=$(cat /proc/sys/kernel/random/uuid)
  subid=$(rand_str 16 'a-z0-9')
  total=$((XUI_TRAFFIC_GB * 1024 * 1024 * 1024))
  body=$(jq -n --arg remark "$XUI_REMARK" --arg email "$XUI_CLIENT" --arg uuid "$uuid" --arg subid "$subid" \
    --argjson total "$total" --argjson day "$XUI_RESET_DAY" \
    --arg target "$(xui_target)" --arg sni "$(xui_sni)" --arg priv "$priv" --arg pub "$pub" \
    --arg listen "$(xui_in_listen)" --argjson port "$(xui_in_port)" --argjson ep "$(xui_ext_proxy)" \
    --argjson pp "$(xui_split && echo true || echo false)" \
    --arg s1 "$sid1" --arg s2 "$sid2" --arg s3 "$sid3" '{
      remark: $remark, enable: true, listen: $listen, port: $port, protocol: "vless",
      up: 0, down: 0, total: 0, expiryTime: 0,
      trafficReset: (if $day > 0 then "monthly" else "never" end),
      trafficResetDay: (if $day > 0 then $day else 1 end),
      settings: {
        clients: [{ id: $uuid, flow: "xtls-rprx-vision", email: $email, limitIp: 0,
                    totalGB: $total, expiryTime: 0, enable: true, tgId: 0, subId: $subid,
                    comment: "", reset: 0 }],
        decryption: "none", encryption: "none"
      },
      streamSettings: {
        network: "tcp", security: "reality", externalProxy: $ep,
        realitySettings: {
          show: false, xver: 0, target: $target, serverNames: [$sni],
          privateKey: $priv, minClientVer: "", maxClientVer: "", maxTimediff: 0,
          shortIds: [$s1, $s2, $s3], mldsa65Seed: "",
          settings: { publicKey: $pub, fingerprint: "chrome", serverName: "", spiderX: "/", mldsa65Verify: "" }
        },
        tcpSettings: { acceptProxyProtocol: $pp, header: { type: "none" } }
      },
      sniffing: { enabled: true, destOverride: ["http", "tls", "quic"], metadataOnly: false, routeOnly: true }
    }')
  resp=$(xui_api POST /inbounds/add "$body")
  xui_token_drop
  if ! jq -e '.success == true' <<<"$resp" &>/dev/null; then
    err "创建入站失败：$(jq -r '.msg // empty' <<<"$resp" 2>/dev/null || echo "$resp")"
    return 1
  fi
  sleep 2
  ok "已创建入站「$XUI_REMARK」和客户端 $XUI_CLIENT"
}

# 打印所有客户端的订阅地址（订阅 ID 取自 clients 表）
xui_sub_links() {
  local rows email sid
  rows=$(xui_sql "SELECT email, sub_id FROM clients WHERE sub_id != '' ORDER BY id;")
  if [[ -z $rows ]]; then
    echo "  （还没有客户端）"
    return 0
  fi
  while IFS=$'\t' read -r email sid; do
    echo "  $email"
    echo "    通用：  $(xui_sub_base)$XUI_SUB_PATH$sid"
    [[ -n $XUI_CLASH_PATH ]] && echo "    Clash： $(xui_sub_base)$XUI_CLASH_PATH$sid"
  done <<<"$rows"
}

# 不要伪装站时没有订阅：直接从数据库拼 443 Reality 入站里每个客户端的 vless:// 链接
xui_share_links() {
  local ip h rows
  ip=$(net_probe 4); ip=${ip:-$(local_ip4)}
  h=$ip; [[ $h == *:* ]] && h="[$h]"
  rows=$(xui_sql "SELECT json_object('remark', i.remark, 'id', json_extract(c.value, '\$.id'),
      'flow', json_extract(c.value, '\$.flow'), 'email', json_extract(c.value, '\$.email'),
      'enable', json_extract(c.value, '\$.enable'), 'r', json_extract(i.stream_settings, '\$.realitySettings'))
    FROM inbounds i, json_each(i.settings, '\$.clients') c
    WHERE i.port=443 AND i.protocol='vless' AND json_valid(i.settings) AND json_valid(i.stream_settings)
      AND json_extract(i.stream_settings, '\$.security')='reality' ORDER BY i.id, c.key;")
  if [[ -z $rows ]]; then
    echo "  （443 上没有 VLESS-Reality 入站）"
    return 0
  fi
  jq -r --arg h "$h" '
    "  " + .email + (if .enable == false or .enable == 0 then "（已停用）" else "" end) + "\n    vless://" + .id + "@" + $h + ":443?encryption=none"
    + (if (.flow // "") != "" then "&flow=" + .flow else "" end)
    + "&security=reality&sni=" + (.r.serverNames[0] // "") + "&fp=" + (.r.settings.fingerprint // "chrome")
    + "&pbk=" + (.r.settings.publicKey // "") + "&sid=" + (.r.shortIds[0] // "")
    + "&spx=" + ((.r.settings.spiderX // "/") | @uri) + "&type=tcp#" + ((.remark + "-" + .email) | @uri)' <<<"$rows"
  [[ $ip =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.) ]] &&
    warn "内网地址：链接里换成公网 IP 和映射端口"
  return 0
}

xui_traffic_desc() {
  if ((XUI_TRAFFIC_GB > 0)); then
    echo "${XUI_TRAFFIC_GB} GB$( ((XUI_RESET_DAY > 0)) && echo "，每月 $XUI_RESET_DAY 日重置" || echo "，不自动重置")"
  else
    echo "不限"
  fi
}

xui_deploy() {
  title "部署 3x-ui"
  has_init || { err "需要 systemd 或 OpenRC"; return 1; }
  xui_ours || { err "已有别的 3x-ui，请先卸载"; return 1; }
  if [[ -f /etc/nginx/sites-enabled/default && ! -L /etc/nginx/sites-enabled/default ]]; then
    warn "sites-enabled/default 若占用 80 default_server，nginx 会报错"
  fi
  xui_load
  local first=1 old_domain=$XUI_DOMAIN old_site=$XUI_SITE old_pub=$XUI_SUB_PUB old_mode v
  old_mode=$(xui_mode)
  [[ -s $XUI_CONF ]] && { first=0; XUI_OLD_TARGET=$(xui_target); }
  ui_item 1 "带伪装站（需自己的域名，有订阅）"
  ui_item 2 "不要伪装站（借用别人的网站，只给链接）"
  ui_item 3 "借用别人的网站 + 自己的域名发订阅"
  ui_item 4 "443 按 SNI 分流：自己的伪装站 + 借别人的网站"
  local mode
  read -rp "选择 [$old_mode]: " mode
  mode=${mode:-$old_mode}
  [[ $mode == [1234] ]] || { err "无效选择"; return 1; }
  # 自己的域名（模式 1、3、4 的 XUI_DOMAIN）和别人的网站（模式 2 的 XUI_DOMAIN、模式 3、4 的 XUI_TARGET）分开沿用
  local own="" borrow=""
  if ((first == 0)); then
    case $old_mode in
      1) own=$XUI_DOMAIN ;;
      2) borrow=$XUI_DOMAIN ;;
      3 | 4) own=$XUI_DOMAIN borrow=$XUI_TARGET ;;
    esac
  fi
  XUI_TARGET=""
  if [[ $mode == 2 ]]; then XUI_SITE=0; else XUI_SITE=1; fi
  if [[ $mode == 4 ]]; then XUI_SPLIT=1; else XUI_SPLIT=0; fi

  if ((XUI_SITE)); then
    read -rp "$([[ $mode == 3 ]] && echo 订阅域名 || echo 伪装站域名) [${own:-无}]: " v
    v=${v:-$own}
    v=${v,,}
    valid_domain "$v" || { err "域名格式不对"; return 1; }
    XUI_DOMAIN=$v
    xui_check_dns "$XUI_DOMAIN" || return 1
  fi
  if [[ $mode != 1 ]]; then
    xui_ask_target "$borrow" || return 1
    if [[ $mode == [34] ]]; then
      [[ $XUI_PICKED != "$XUI_DOMAIN" ]] || { err "节点要借别人的网站，不能和自己的域名相同"; return 1; }
      XUI_TARGET=$XUI_PICKED
    else
      XUI_DOMAIN=$XUI_PICKED
    fi
  fi

  if [[ $mode == 1 ]]; then
  read -rp "nginx 本地端口 [$XUI_TLS_PORT]: " v
  v=${v:-$XUI_TLS_PORT}
  [[ $v =~ ^[1-9][0-9]*$ ]] && ((v >= 1024 && v <= 65535 && v != 443)) || { err "端口无效（1024-65535，不能是 443）"; return 1; }
  if [[ $v != "$XUI_TLS_PORT" || $first == 1 ]] && [[ -n $(ss -Htln "sport = :$v" 2>/dev/null) ]] &&
     ! ss -Htlnp "sport = :$v" 2>/dev/null | grep -F '"nginx"' >/dev/null; then
    err "端口 $v 已被占用"; return 1
  fi
  XUI_TLS_PORT=$v
  elif ((XUI_SITE)) && [[ $first == 1 ]] && [[ -n $(ss -Htln "sport = :$XUI_TLS_PORT" 2>/dev/null) ]] &&
       ! ss -Htlnp "sport = :$XUI_TLS_PORT" 2>/dev/null | grep -F '"nginx"' >/dev/null; then
    XUI_TLS_PORT=$(rand_free_port)   # 模式 3、4 不问本机端口，默认的被占了就换一个
  fi

  [[ -n $XUI_PANEL_PORT ]] || XUI_PANEL_PORT=$(rand_free_port)
  read -rp "面板端口（只听 127.0.0.1）[$XUI_PANEL_PORT]: " v
  v=${v:-$XUI_PANEL_PORT}
  [[ $v =~ ^[1-9][0-9]*$ ]] && ((v >= 1024 && v <= 65535 && v != 443 && v != XUI_TLS_PORT)) || { err "端口无效"; return 1; }
  if ss -Htlnp "sport = :$v" 2>/dev/null | grep -v '"x-ui"' | grep . >/dev/null; then
    err "端口 $v 已被占用"; return 1
  fi
  XUI_PANEL_PORT=$v
  [[ -n $XUI_SUB_PORT && $XUI_SUB_PORT != "$XUI_PANEL_PORT" ]] || XUI_SUB_PORT=$(rand_free_port)
  [[ -n $XUI_SUB_PATH ]] || XUI_SUB_PATH="/$(rand_str 24 'A-Za-z0-9')/"
  [[ -n $XUI_CLASH_PATH && $XUI_CLASH_PATH != "$XUI_SUB_PATH" ]] || XUI_CLASH_PATH="/$(rand_str 24 'A-Za-z0-9')/"
  if xui_split; then
    # 订阅经 443 → 伪装站；Xray 与伪装站各要一个本机端口（不问，沿用上次的，没有就随机）
    XUI_SUB_PUB=""
    local taken="$XUI_TLS_PORT $XUI_PANEL_PORT $XUI_SUB_PORT"
    [[ -n $XUI_XRAY_PORT && " $taken " != *" $XUI_XRAY_PORT "* ]] || XUI_XRAY_PORT=$(rand_free_port)
    while [[ " $taken " == *" $XUI_XRAY_PORT "* ]]; do XUI_XRAY_PORT=$(rand_free_port); done
    taken+=" $XUI_XRAY_PORT"
    [[ -n $XUI_PP_PORT && " $taken " != *" $XUI_PP_PORT "* ]] || XUI_PP_PORT=$(rand_free_port)
    while [[ " $taken " == *" $XUI_PP_PORT "* ]]; do XUI_PP_PORT=$(rand_free_port); done
  elif ((XUI_SITE)); then
    [[ -n $XUI_SUB_PUB ]] || XUI_SUB_PUB=$(rand_free_port)
    read -rp "订阅端口 [$XUI_SUB_PUB]: " v
    v=${v:-$XUI_SUB_PUB}
    [[ $v =~ ^[1-9][0-9]*$ ]] && ((v >= 1024 && v <= 65535 && v != 443 && v != XUI_TLS_PORT && v != XUI_PANEL_PORT)) ||
      { err "端口无效或与其它端口重复"; return 1; }
    if [[ $v != "$old_pub" ]] && [[ -n $(ss -Htln "sport = :$v" 2>/dev/null) ]] &&
       ! ss -Htlnp "sport = :$v" 2>/dev/null | grep -F '"nginx"' >/dev/null; then
      err "端口 $v 已被占用"; return 1
    fi
    XUI_SUB_PUB=$v
    while [[ $XUI_SUB_PORT == "$XUI_SUB_PUB" ]]; do XUI_SUB_PORT=$(rand_free_port); done
  fi

  local has_inbound="" busy
  [[ -s $XUI_DB ]] && command -v sqlite3 &>/dev/null && has_inbound=$(xui_inbound_main)
  # 443 要给 Xray（模式 4 给 nginx stream）：被别的程序（如另装的 nginx / caddy）占着就起不来
  busy=$(ss -Htlnp 'sport = :443' 2>/dev/null)
  if [[ -n $busy && $busy != *'"xray'* && $busy != *'"x-ui'* ]] && ! [[ -f $XUI_STREAM && $busy == *'"nginx"'* ]]; then
    err "TCP 443 已被占用：$(grep -o 'users:(("[^"]*"' <<<"$busy" | head -n 1 | cut -d'"' -f2)，先停掉它"; return 1
  fi
  if [[ -n $has_inbound ]]; then
    info "已有 Reality 入站，保持不变"
  else
    echo
    [[ -n $XUI_REMARK ]] || XUI_REMARK=$(hostname -s 2>/dev/null)
    read -rp "节点名称 [${XUI_REMARK:-node}]: " v
    v=${v:-${XUI_REMARK:-node}}
    [[ $v != *[\|\"\\]* && ${#v} -le 40 ]] || { err "节点名称不能含 | \" \\，最多 40 字"; return 1; }
    XUI_REMARK=$v
    read -rp "客户端名称 [${XUI_CLIENT:-user1}]: " v
    v=${v:-${XUI_CLIENT:-user1}}
    [[ $v =~ ^[A-Za-z0-9._@-]{1,32}$ ]] || { err "客户端名称只能用字母数字 . _ - @"; return 1; }
    XUI_CLIENT=$v
    read -rp "流量上限 GB（0 不限）[$XUI_TRAFFIC_GB]: " v
    v=${v:-$XUI_TRAFFIC_GB}
    [[ $v =~ ^[0-9]{1,6}$ ]] || { err "请输入整数 GB"; return 1; }
    XUI_TRAFFIC_GB=$((10#$v))
    if ((XUI_TRAFFIC_GB > 0)); then
      # 默认沿用 Telegram 通知里设的账单日
      if ((XUI_RESET_DAY == 0)) && [[ -s $NOTIFY_CONF ]]; then
        XUI_RESET_DAY=$( # shellcheck disable=SC1090
          . "$NOTIFY_CONF" 2>/dev/null; echo "${TG_BILL_DAY:-1}")
      fi
      ((XUI_RESET_DAY > 0)) || XUI_RESET_DAY=1
      read -rp "每月重置日（0 不重置）[$XUI_RESET_DAY]: " v
      v=${v:-$XUI_RESET_DAY}
      [[ $v =~ ^[0-9]{1,2}$ ]] && ((10#$v <= 28)) || { err "重置日应为 0-28"; return 1; }
      XUI_RESET_DAY=$((10#$v))
    else
      XUI_RESET_DAY=0
    fi
  fi

  echo
  if xui_split; then
    info "443 按 SNI 分流：$XUI_DOMAIN → 伪装站和订阅，$XUI_TARGET → Reality 节点；面板端口 $XUI_PANEL_PORT"
  elif ((XUI_SITE)); then
    info "域名 $XUI_DOMAIN，订阅端口 $XUI_SUB_PUB，面板端口 $XUI_PANEL_PORT"
    [[ -n $XUI_TARGET ]] && info "Reality 目标 $XUI_TARGET（节点借用它，订阅走自己的域名）"
  else
    info "Reality 目标 $XUI_DOMAIN，面板端口 $XUI_PANEL_PORT"
  fi
  [[ -z $has_inbound ]] && info "节点「$XUI_REMARK」，客户端 $XUI_CLIENT，流量 $(xui_traffic_desc)"
  confirm "开始部署？" Y || return

  if ((XUI_SITE)); then
    pkg_install nginx certbot sqlite3 curl jq tar openssl ca-certificates || return 1
    if xui_split; then
      pkg_install libnginx-mod-stream || return 1   # Debian / Ubuntu 的 stream 是单独的动态模块包
    fi
    fw_allow_port 80 HTTP
    fw_allow_port 443 Xray
    [[ -n $XUI_SUB_PUB ]] && fw_allow_port "$XUI_SUB_PUB" 3x-ui-sub
    [[ -n $old_pub && $old_pub != "$XUI_SUB_PUB" ]] && fw_remove_port "$old_pub"
    warn "安全组记得放行 TCP 80、443${XUI_SUB_PUB:+、$XUI_SUB_PUB}"
    if xui_split; then
      info "$XUI_DOMAIN 是伪装站（订阅也走 443），节点 SNI 是 $XUI_TARGET"
    elif [[ -n $XUI_TARGET ]]; then
      info "$XUI_DOMAIN 只用来发订阅，节点 SNI 是 $XUI_TARGET"
    fi

    if [[ ! -d $(xui_site) ]] || confirm "伪装站已存在，重新生成？" N; then
      xui_gen_site "$(xui_site)"
    fi
    xui_save
    xui_nginx_apply || return 1      # 先只有 80，供 certbot 验证
    xui_issue_cert || return 1
    xui_nginx_apply || return 1      # 有证书后加上本机 TLS 站点
    ok "nginx 已就绪"
    [[ -n $old_domain && $old_domain != "$XUI_DOMAIN" && $old_site == 1 ]] &&
      info "旧域名证书未删，可执行：certbot delete --cert-name $old_domain"
    # 模式 4：先只写 stream 配置并校验，入站挪到本机端口、让出 443 后再 reload
    if xui_split; then xui_stream_write || return 1; fi
  else
    pkg_install sqlite3 curl jq tar openssl ca-certificates || return 1
    fw_allow_port 443 Xray
    warn "安全组记得放行 TCP 443"
    xui_save
    if [[ -n $old_pub ]]; then
      fw_remove_port "$old_pub"
      XUI_SUB_PUB=""
      xui_save
    fi
    if [[ $first == 0 && $old_site == 1 && -f $XUI_NGINX ]]; then
      rm -f "$XUI_NGINX"
      svc_active nginx && svc_reload nginx
      info "已删除 nginx 站点配置；旧证书和 /var/www/$old_domain 保留"
    fi
  fi

  xui_split || xui_stream_off   # 离开模式 4：先把 443 还给 Xray
  xui_installed || xui_install_bin || return 1
  local fresh=0
  [[ -s $XUI_DB ]] || fresh=1
  xui_apply_settings || return 1
  if ((fresh)); then
    xui_reset_login
  else
    info "沿用原面板账号（忘记密码选 4 重置）"
  fi
  xui_provision || return 1
  if xui_split; then xui_stream_up || return 1; fi
  confirm "开启拦截规则（BT / 邮件 / 恶意网站）？" Y && xui_rules_enable
  xui_info
}

# 借用别人网站时的 Reality 目标：默认值（按地区自动挑）、TLS1.3 + H2 检查与候选测速沿用节点模块的 ld_sni_*
# 结果放 XUI_PICKED（交互输入，不能在 $(...) 里调）
XUI_PICKED=""
xui_ask_target() {
  local v d
  command -v curl &>/dev/null || pkg_install curl || return 1
  ld_sni_pick_default "$1"
  d=$LD_SNI_DEF
  while :; do
    read -rp "Reality 目标网站（就近、不走 CDN）[$d]: " v || return 1
    v=${v:-$d}
    v=${v,,}
    valid_domain "$v" || { err "域名无效：$v"; continue; }
    ld_sni_banned "$v" && { err "不能用微软系域名"; continue; }
    if ld_sni_check "$v"; then
      confirm "使用 $v？" Y && break
      continue
    fi
    ld_sni_suggest
    confirm "仍然使用 $v？" N && break
  done
  XUI_PICKED=$v
}

xui_info() {
  xui_load
  local ssh_port ip4
  ssh_port=$(ssh_ports | head -1)
  ip4=$(local_ip4)
  title "访问方式"
  cat <<EOF
  面板：本地电脑执行下面命令，再打开 http://127.0.0.1:$XUI_PANEL_PORT/
    ssh -N -L $XUI_PANEL_PORT:127.0.0.1:$XUI_PANEL_PORT -p ${ssh_port:-22} root@${ip4:-<服务器IP>}

EOF
  if ((XUI_SITE)); then
    cat <<EOF
  伪装站：$(xui_sub_base)/
  节点：VLESS-Reality 443${XUI_TARGET:+，目标 $XUI_TARGET}$(xui_split && echo "（nginx 按 SNI 分流）")，流量 $(xui_traffic_desc)
EOF
    title "订阅链接"
    xui_sub_links
  else
    cat <<EOF
  节点：VLESS-Reality 443，目标 $XUI_DOMAIN，流量 $(xui_traffic_desc)
EOF
    title "分享链接"
    xui_share_links
  fi
  [[ $ip4 =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]] &&
    warn "NAT 机：ssh 命令里换成公网 IP 和映射端口"
  return 0
}

xui_status() {
  title "3x-ui 状态"
  xui_ready || return 1
  xui_load
  ((XUI_SITE)) && printf "  %-10s %s\n" nginx "$(svc_state nginx)"
  printf "  %-10s %s\n" 3x-ui "$(svc_state "$XUI_UNIT")（$(xui_version)）"
  xui_wd_active && printf "  %-10s %s\n" 看门狗 active
  if ((XUI_SITE)); then
    local end
    end=$(openssl x509 -enddate -noout -in "$(xui_cert)/fullchain.pem" 2>/dev/null | cut -d= -f2)
    printf "  %-10s %s\n" 证书到期 "${end:-无}"
    if xui_split; then
      printf "  %-10s %s\n" 443分流 "$XUI_DOMAIN → 伪装站，$XUI_TARGET → Xray 127.0.0.1:$XUI_XRAY_PORT"
    elif [[ -n $XUI_TARGET ]]; then
      printf "  %-10s %s\n" 目标网站 "$XUI_TARGET:443（订阅走 $XUI_DOMAIN）"
    fi
  else
    printf "  %-10s %s\n" 目标网站 "$XUI_DOMAIN:443（不要伪装站）"
  fi
  echo "${C_W}监听端口${C_0}"
  local ports="80|443|$XUI_TLS_PORT|$XUI_PANEL_PORT|$XUI_SUB_PORT${XUI_SUB_PUB:+|$XUI_SUB_PUB}"
  xui_split && ports+="|$XUI_XRAY_PORT|$XUI_PP_PORT"
  ss -Htlnp 2>/dev/null | awk -v p=":($ports)\$" '$4 ~ p {print "    " $4, $6}'
  echo "${C_W}3x-ui 最近日志${C_0}"
  svc_logs "$XUI_UNIT" 15 | sed 's/^/    /'
}

xui_uninstall() {
  title "卸载 3x-ui"
  xui_installed || [[ -f $XUI_NGINX ]] || { info "未部署"; return 0; }
  xui_ours || { err "这个 3x-ui 不是本脚本装的，未处理"; return 1; }
  confirm "删除 3x-ui？" N || return
  xui_load
  svc_disable_now "$XUI_UNIT"
  xui_geo_updater off
  xui_wd_disable
  rm -f "$XUI_UNIT_FILE"
  svc_daemon_reload
  rm -rf "$XUI_DIR"
  if [[ -f $XUI_DB ]] && confirm "同时删除面板数据库（入站、客户端全部丢失）？" N; then
    rm -rf /etc/x-ui /var/log/x-ui
  fi
  if [[ -f $XUI_NGINX || -f $XUI_STREAM ]]; then
    rm -f "$XUI_NGINX" "$XUI_STREAM"
    svc_active nginx && svc_reload nginx
  fi
  if ((XUI_SITE)) && [[ -n $XUI_DOMAIN ]] && confirm "删除证书和伪装站？" N; then
    certbot delete --non-interactive --cert-name "$XUI_DOMAIN" &>/dev/null
    rm -rf "$(xui_site)"
    ((IS_ALPINE)) && [[ -z $(ls /etc/letsencrypt/live 2>/dev/null | grep -v README) ]] && cron_set certbot-renew ""
  fi
  if ((XUI_SITE)); then
    confirm "关闭防火墙的 80、443${XUI_SUB_PUB:+、$XUI_SUB_PUB} 端口？" N &&
      { fw_remove_port 80; fw_remove_port 443; [[ -n $XUI_SUB_PUB ]] && fw_remove_port "$XUI_SUB_PUB"; }
  else
    confirm "关闭防火墙的 443 端口？" N && fw_remove_port 443
  fi
  rm -f "$XUI_CONF"
  ok "已卸载"
}

xui_menu() {
  title "3x-ui"
  xui_load
  if xui_installed; then
    info "3x-ui $(xui_version)，服务$(xui_active && echo 运行中 || echo 未运行)$( ((XUI_SITE)) && echo "；nginx $(svc_state nginx)")"
    if xui_split; then
      info "443 按 SNI 分流：伪装站 $XUI_DOMAIN，Reality 目标 $XUI_TARGET，面板端口 $XUI_PANEL_PORT"
    elif [[ -n $XUI_TARGET ]] && ((XUI_SITE)); then
      info "Reality 目标 $XUI_TARGET，订阅域名 $XUI_DOMAIN，面板端口 $XUI_PANEL_PORT"
    elif [[ -n $XUI_DOMAIN ]] && ((XUI_SITE)); then
      info "伪装站 $XUI_DOMAIN，面板端口 $XUI_PANEL_PORT"
    elif [[ -n $XUI_DOMAIN ]]; then
      info "Reality 目标 $XUI_DOMAIN，面板端口 $XUI_PANEL_PORT"
    fi
  else
    info "未部署"
  fi
  echo
  ui_item 1 "部署 / 重新部署"
  ui_item 2 "访问方式与链接"
  ui_item 3 "升级 3x-ui"
  ui_item 4 "重置面板密码"
  ui_item 5 "重新生成伪装站"
  ui_item 6 "状态与日志"
  ui_item 7 "卸载"
  ui_item 8 "滥用监控（Telegram）"
  ui_item 9 "拦截规则"
  ui_item 10 "Reality 目标测试"
  ui_item 11 "超额断连看门狗"
  local c
  ui_prompt c
  case $c in
    1) xui_deploy ;;
    2) xui_ready && xui_info ;;
    3) xui_ready && pkg_install curl jq tar && xui_install_bin && xui_apply_settings ;;
    4) xui_ready && xui_reset_login ;;
    5)
      xui_ready || return 1
      ((XUI_SITE)) || { err "当前没有伪装站"; return 1; }
      xui_gen_site "$(xui_site)" && xui_nginx_apply ;;
    6) xui_status ;;
    7) xui_uninstall ;;
    8)
      xui_installed || { err "3x-ui 未安装"; return 1; }
      notify_load
      notify_enabled || { err "先在菜单 15 配置 Telegram 通知"; return 1; }
      notify_ask_xray && notify_save && notify_apply && ok "已保存" ;;
    9) if xui_installed; then xui_rules_menu; else err "3x-ui 未安装"; fi ;;
    # 模式 1 回落本机伪装站，没有借用的目标
    10) ld_sni_test "$(xui_installed && xui_borrow && xui_sni)" ;;
    11) if xui_installed; then xui_wd_menu; else err "3x-ui 未安装"; fi ;;
  esac
}
