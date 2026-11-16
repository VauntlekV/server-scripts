# ---------- 19. 3x-ui（可选 Nginx 伪装站） ----------
# 两种模式（XUI_SITE）：
#   1 = 带伪装站：需要自己的域名，下面说的 nginx / certbot / 订阅都只在这个模式
#   0 = 不要伪装站：只填 Reality 目标域名（借用别人的网站，如 www.sony.jp），Target 直接是 域名:443，
#       不装 nginx、不申请证书、不开 80；订阅服务关闭，部署完直接给 vless:// 分享链接
# 443 留给 Xray（脚本经面板 API 自动建 VLESS + Reality 入站和客户端），nginx 只听 127.0.0.1:$XUI_TLS_PORT 作为 Reality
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
readonly XUI_ACME=/var/www/acme
readonly XUI_ACCESS_LOG=/var/log/x-ui/access.log
readonly XUI_GEO_UNIT=server-harden-geo-update
readonly XUI_GEO_UPDATER=/usr/local/sbin/$XUI_GEO_UNIT
readonly XUI_GEO_STAMP=$STATE_DIR/geo-updated
readonly XUI_GEO_AT=04:30 XUI_GEO_TZ=Asia/Shanghai   # 国内凌晨，重启 x-ui 影响最小

xui_installed() { [[ -x $XUI_BIN ]]; }
xui_version() { "$XUI_BIN" -v 2>/dev/null; }
xui_active() { svc_active "$XUI_UNIT"; }
xui_ours() { [[ ! -f $XUI_UNIT_FILE ]] || grep -F 'server-harden' "$XUI_UNIT_FILE" >/dev/null; }
xui_cert() { echo "/etc/letsencrypt/live/$XUI_DOMAIN"; }
xui_site() { echo "/var/www/$XUI_DOMAIN"; }
# 订阅地址前缀（不含路径）：走公网订阅端口，不经过 443
xui_sub_base() { echo "https://$XUI_DOMAIN${XUI_SUB_PUB:+:$XUI_SUB_PUB}"; }
# Reality 回落目标：带伪装站时是本机 nginx，否则是目标网站本身
xui_target() { if ((XUI_SITE)); then echo "127.0.0.1:$XUI_TLS_PORT"; else echo "$XUI_DOMAIN:443"; fi; }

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
  XUI_REMARK="" XUI_CLIENT="" XUI_TRAFFIC_GB=0 XUI_RESET_DAY=0 XUI_CLASH_PATH="" XUI_SUB_PUB=""
  # shellcheck disable=SC1090
  [[ -s $XUI_CONF ]] && . "$XUI_CONF"
}

xui_save() {
  (umask 077; printf 'XUI_SITE=%q\nXUI_DOMAIN=%q\nXUI_TLS_PORT=%q\nXUI_PANEL_PORT=%q\nXUI_SUB_PORT=%q\nXUI_SUB_PATH=%q\nXUI_REMARK=%q\nXUI_CLIENT=%q\nXUI_TRAFFIC_GB=%q\nXUI_RESET_DAY=%q\nXUI_CLASH_PATH=%q\nXUI_SUB_PUB=%q\n' \
    "$XUI_SITE" "$XUI_DOMAIN" "$XUI_TLS_PORT" "$XUI_PANEL_PORT" "$XUI_SUB_PORT" "$XUI_SUB_PATH" \
    "$XUI_REMARK" "$XUI_CLIENT" "$XUI_TRAFFIC_GB" "$XUI_RESET_DAY" "$XUI_CLASH_PATH" "$XUI_SUB_PUB" >"$XUI_CONF")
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
    p=$((20000 + RANDOM % 40000))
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
  [[ -n $addrs ]] || { err "$1 没有解析记录，请先添加 A / AAAA 记录指向本机"; return 1; }
  mine=$(ip -o addr show scope global 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}')
  for a in $addrs; do grep -qxF "$a" <<<"$mine" && return 0; done
  mine=$(net_probe 4; net_probe 6)
  for a in $addrs; do grep -qxiF "$a" <<<"$mine" && { ok "$1 解析到本机公网 IP $a"; return 0; }; done
  warn "$1 解析到 $(paste -sd' ' <<<"$addrs")，与本机网卡和公网出口 IP${mine:+（$(paste -sd' ' <<<"$mine")）}都对不上"
  warn "若开了 Cloudflare 代理（橙色云朵）必须关掉，Reality 和证书签发都需要直连；端口转发的 NAT 机器可继续"
  confirm "继续？" N
}

# ---- 伪装站：随机站名 + 从文章池里抽几篇，每台机器内容不同，避免被批量关联 ----
xui_post() {
  case $1 in
    0) XP_TITLE="给 systemd 服务加上资源限制"
       XP_BODY='<p>家里那台小主机跑着十几个服务，某天一个同步脚本内存泄漏把整机拖死了。之后给所有自建服务都加了 cgroup 限制，写在 drop-in 里，升级软件包也不会被覆盖。</p>
<pre><code># systemctl edit sync-job.service
[Service]
MemoryMax=512M
CPUQuota=50%
TasksMax=64</code></pre>
<p>改完用 <code>systemctl show sync-job -p MemoryMax</code> 确认生效。<code>systemd-cgtop</code> 能实时看到每个服务的占用，比 top 里一堆进程名好认得多。</p>' ;;
    1) XP_TITLE="用 rsync 做增量备份的几个参数"
       XP_BODY='<p>一直用 rsync 把文档目录同步到另一块盘，后来发现误删的文件第二天就跟着没了。改成按日期保留快照，未改动的文件用硬链接，几乎不占额外空间。</p>
<pre><code>today=$(date +%F)
rsync -aH --delete --link-dest=/backup/latest \
  /home/me/docs/ /backup/$today/
ln -sfn /backup/$today /backup/latest</code></pre>
<p><code>--link-dest</code> 指向上一次的快照，内容没变的文件直接硬链接过去。清理旧快照只要删目录，不影响其它日期。</p>' ;;
    2) XP_TITLE="PostgreSQL 慢查询排查记录"
       XP_BODY='<p>一个列表页突然要三秒多才出来。先打开 <code>pg_stat_statements</code>，按总耗时排序，排第一的是一条带 <code>ORDER BY created_at</code> 的分页查询。</p>
<pre><code>EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM orders WHERE user_id = 42
ORDER BY created_at DESC LIMIT 20;</code></pre>
<p>执行计划里是 Seq Scan 加排序。建一个 <code>(user_id, created_at DESC)</code> 的联合索引后变成 Index Scan，耗时降到 2ms。教训：只给 user_id 建单列索引不够，排序字段也要放进去。</p>' ;;
    3) XP_TITLE="Git 里找回误删的分支"
       XP_BODY='<p>清理本地分支时手快删掉了一个还没推送的分支。分支只是指向提交的指针，提交本身还在，用 reflog 就能找回来。</p>
<pre><code>git reflog | grep feature-x
git branch feature-x a1b2c3d</code></pre>
<p>reflog 默认保留 90 天，过期的会被 gc 清掉。以后删分支前先 <code>git log main..feature-x</code> 看看有没有没合并的提交。</p>' ;;
    4) XP_TITLE="SQLite 开启 WAL 之后"
       XP_BODY='<p>一个小工具用 SQLite 存数据，后台任务写入时前台读取经常报 database is locked。打开 WAL 模式后读写互不阻塞，问题消失。</p>
<pre><code>PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA busy_timeout = 5000;</code></pre>
<p>注意 WAL 会多出 <code>-wal</code> 和 <code>-shm</code> 两个文件，备份时要一起拷，或者直接用 <code>sqlite3 db ".backup out.db"</code>。</p>' ;;
    5) XP_TITLE="Bash 脚本的开头三行"
       XP_BODY='<p>写运维脚本这些年踩过最多的坑是：中间一步失败了，脚本还接着往下跑。现在所有脚本都从这几行开始。</p>
<pre><code>#!/usr/bin/env bash
set -euo pipefail
trap '"'"'echo "失败于第 $LINENO 行" >&2'"'"' ERR</code></pre>
<p><code>-u</code> 能抓住变量名拼错，<code>pipefail</code> 让管道中间的失败不被吞掉。需要容忍失败的命令显式写 <code>|| true</code>，读脚本的人也一眼能看出来。</p>' ;;
    6) XP_TITLE="硬盘 SMART 监控"
       XP_BODY='<p>NAS 里的两块盘已经通电三万多小时了，装了 smartmontools 做定期自检，有异常发邮件。</p>
<pre><code># /etc/smartd.conf
/dev/sda -a -o on -S on -s (S/../.././02|L/../../6/03) -m root
/dev/sdb -a -o on -S on -s (S/../.././02|L/../../6/03) -m root</code></pre>
<p>每天凌晨两点短测，每周六三点长测。重点看 Reallocated_Sector_Ct 和 Current_Pending_Sector，这两个开始涨就该准备换盘了。</p>' ;;
    7) XP_TITLE="用 journalctl 过滤日志"
       XP_BODY='<p>以前看日志习惯 <code>grep /var/log/syslog</code>，换到 journald 后发现过滤方便很多。</p>
<pre><code>journalctl -u nginx --since "1 hour ago" -p warning
journalctl -b -1 -e          # 上一次启动的日志
journalctl --disk-usage
journalctl --vacuum-time=30d</code></pre>
<p>默认日志可能只存在内存里，重启就没了。建 <code>/var/log/journal</code> 目录后会自动持久化，记得配合 vacuum 控制体积。</p>' ;;
    8) XP_TITLE="Python 项目换用 uv 管理依赖"
       XP_BODY='<p>几个小项目原来用 venv + pip + requirements.txt，换机器时版本总对不上。迁到 uv 之后锁文件和虚拟环境都由它管，装依赖也快得多。</p>
<pre><code>uv init
uv add httpx rich
uv run python main.py
uv lock --upgrade</code></pre>
<p><code>uv.lock</code> 提交进仓库，另一台机器上 <code>uv sync</code> 就能得到一模一样的环境。连 Python 版本都能用 <code>.python-version</code> 固定。</p>' ;;
  esac
}

xui_page() {  # 标题 正文 站名
  cat <<EOF
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>$1</title>
<link rel="stylesheet" href="/style.css">
</head>
<body>
<header><a class="brand" href="/">$3</a><nav><a href="/">文章</a><a href="/about/">关于</a></nav></header>
<main>
$2
</main>
<footer>© $(date +%Y) $3</footer>
</body>
</html>
EOF
}

xui_gen_site() {
  local dir=$1 owner name i n d list="" tmp
  local -a owners=(阿哲 老周 小林 明远 一舟 青山 子墨 南风 北辰 远川)
  local -a suffix=(的笔记 的折腾记录 的博客 的备忘录 的技术笔记)
  owner=${owners[RANDOM % ${#owners[@]}]}
  name="$owner${suffix[RANDOM % ${#suffix[@]}]}"
  tmp=$(mktemp -d)
  mkdir -p "$tmp/posts" "$tmp/about"
  cat >"$tmp/style.css" <<'EOF'
body{max-width:720px;margin:0 auto;padding:0 16px;font:16px/1.75 -apple-system,"PingFang SC","Noto Sans CJK SC",sans-serif;color:#24292f;background:#fff}
header{display:flex;justify-content:space-between;align-items:center;padding:24px 0;border-bottom:1px solid #eee}
header a{color:inherit;text-decoration:none}.brand{font-weight:600;font-size:18px}nav a{margin-left:16px;color:#57606a}
main{padding:24px 0;min-height:60vh}h1{font-size:24px}a{color:#0969da}
ul.posts{list-style:none;padding:0}ul.posts li{margin:12px 0;display:flex;gap:16px}ul.posts time{color:#8c959f;flex:none}
pre{background:#f6f8fa;padding:12px 16px;overflow-x:auto;border-radius:6px;font-size:14px}code{font-family:ui-monospace,Menlo,monospace}
.meta{color:#8c959f;font-size:14px}footer{padding:24px 0;border-top:1px solid #eee;color:#8c959f;font-size:14px}
@media(prefers-color-scheme:dark){body{background:#0d1117;color:#c9d1d9}pre{background:#161b22}header,footer{border-color:#30363d}a{color:#58a6ff}}
EOF
  # 9 篇里随机抽 5~7 篇，日期分散在过去一年，越新越靠前
  n=$((5 + RANDOM % 3))
  d=$((3 + RANDOM % 20))
  for i in $(shuf -i 0-8 -n "$n"); do
    xui_post "$i"
    local day
    day=$(date -d "-$d days" +%F)
    mkdir -p "$tmp/posts/$day"
    xui_page "$XP_TITLE - $name" "<article><h1>$XP_TITLE</h1><p class=\"meta\">$day</p>
$XP_BODY</article>" "$name" >"$tmp/posts/$day/index.html"
    list+="<li><time>$day</time><a href=\"/posts/$day/\">$XP_TITLE</a></li>"$'\n'
    d=$((d + 20 + RANDOM % 50))
  done
  xui_page "$name" "<ul class=\"posts\">
$list</ul>" "$name" >"$tmp/index.html"
  xui_page "关于 - $name" "<h1>关于</h1>
<p>写后端的，业余折腾家里的小服务器。这里记一些工作和折腾中踩过的坑，主要写给以后的自己。</p>
<p>博客是纯静态页面，没有评论和统计。</p>" "$name" >"$tmp/about/index.html"
  xui_page "页面不存在 - $name" "<h1>404</h1><p>页面不存在，<a href=\"/\">回到首页</a>。</p>" "$name" >"$tmp/404.html"
  printf 'User-agent: *\nAllow: /\n' >"$tmp/robots.txt"
  chmod -R a+rX "$tmp"
  rm -rf "$dir"
  mkdir -p "${dir%/*}"
  mv "$tmp" "$dir"
  ok "已生成伪装站「$name」：$dir（可整个换成自己的静态站）"
}

# ---- nginx ----
xui_nginx_conf() {
  local cert http2_listen="" http2_on="" v6
  cert=$(xui_cert)
  et_ipv6_ok && v6=1
  echo "# 由 v（server-harden） 生成，请用菜单修改（重新部署会覆盖）"
  cat <<EOF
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

# 127.0.0.1:$XUI_TLS_PORT 是 Reality 回落目标${XUI_SUB_PUB:+；$XUI_SUB_PUB 是公网订阅端口（同一个站，不经过 443）}
# SNI 不是本站域名的握手直接拒绝
server {
    listen 127.0.0.1:$XUI_TLS_PORT ssl$http2_listen default_server;
${XUI_SUB_PUB:+    listen $XUI_SUB_PUB ssl$http2_listen default_server;
}${XUI_SUB_PUB:+${v6:+    listen [::]:$XUI_SUB_PUB ssl$http2_listen default_server;
}}    server_tokens off;
    ssl_reject_handshake on;
}

server {
    listen 127.0.0.1:$XUI_TLS_PORT ssl$http2_listen;
${XUI_SUB_PUB:+    listen $XUI_SUB_PUB ssl$http2_listen;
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

    # 3x-ui 订阅（通用；Clash / Mihomo 客户端按 User-Agent 自动拿到 YAML）
    location ^~ $XUI_SUB_PATH {
        proxy_pass http://127.0.0.1:$XUI_SUB_PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-Proto https;
    }
EOF
  [[ -n $XUI_CLASH_PATH ]] && cat <<EOF

    # 3x-ui Clash / Mihomo 订阅
    location ^~ $XUI_CLASH_PATH {
        proxy_pass http://127.0.0.1:$XUI_SUB_PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-Proto https;
    }
EOF
  cat <<EOF

    # 手动追加的 location（如 Sub-Store 分享），本脚本不覆盖
    include /etc/nginx/server-harden.d/*.conf;

    location = /favicon.ico { access_log off; log_not_found off; }
    location = /style.css { expires 7d; }
    location / { try_files \$uri \$uri/ =404; }
}
EOF
}

# 写配置 → nginx -t → reload，失败还原
xui_nginx_apply() {
  local old=""
  [[ -f $XUI_NGINX ]] && old=$(cat "$XUI_NGINX")
  # Debian 自带的 default 站点也占 80 default_server，删掉（只删符号链接，原文件保留）
  [[ -L /etc/nginx/sites-enabled/default ]] && rm -f /etc/nginx/sites-enabled/default
  # Alpine 自带的 http.d/default.conf 同理，改名停用
  if [[ -f /etc/nginx/http.d/default.conf ]] && grep -q 'default_server' /etc/nginx/http.d/default.conf; then
    mv -f /etc/nginx/http.d/default.conf /etc/nginx/http.d/default.conf.server-harden-off
  fi
  mkdir -p "$XUI_ACME" /etc/nginx/server-harden.d
  xui_nginx_conf >"$XUI_NGINX"
  if ! nginx -t &>/dev/null; then
    err "nginx 配置校验失败："
    nginx -t 2>&1 | sed 's/^/    /'
    if [[ -n $old ]]; then printf '%s\n' "$old" >"$XUI_NGINX"; else rm -f "$XUI_NGINX"; fi
    return 1
  fi
  svc_enable nginx
  if svc_active nginx; then svc_reload nginx; else svc_restart nginx; fi ||
    { err "nginx 启动失败"; return 1; }
}

# certbot 在 Debian 上自带 certbot.timer；Alpine 没有，用 cron 每天两次 renew
xui_certbot_renew_cron() {
  ((IS_ALPINE)) || return 0
  cron_set certbot-renew "$((RANDOM % 60)) 3,15 * * * certbot renew -q >/dev/null 2>&1"
}

xui_issue_cert() {
  [[ -s $(xui_cert)/fullchain.pem ]] && { xui_certbot_renew_cron; ok "已有 $XUI_DOMAIN 的证书，certbot 会自动续期"; return 0; }
  info "用 certbot 申请 $XUI_DOMAIN 的证书（HTTP-01，需公网 80 端口可达）..."
  # Let's Encrypt 已停发到期提醒邮件，不注册邮箱；续期由 certbot.timer（Alpine 为 cron）完成，续期后 reload nginx
  certbot certonly --webroot -w "$XUI_ACME" -d "$XUI_DOMAIN" --cert-name "$XUI_DOMAIN" \
    --non-interactive --agree-tos --register-unsafely-without-email \
    --deploy-hook "$(has_systemd && echo "systemctl reload nginx" || echo "rc-service nginx reload")" 2>&1 | sed 's/^/    /'
  [[ -s $(xui_cert)/fullchain.pem ]] ||
    { err "证书申请失败：检查域名解析、云厂商安全组是否放行 80，以及上面的 certbot 输出"; return 1; }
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
    info "x-ui 无法直接在 musl 上运行，安装 gcompat 兼容层后重试"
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
    err "安装失败（磁盘空间不足？），已恢复原版本"; return 1
  fi
  rm -rf "$tmp" "$XUI_DIR.old"
  if ((IS_ALPINE)); then
    tpl_write "$XUI_UNIT_FILE" xui_initd || return 1
    chmod 755 "$XUI_UNIT_FILE"
  else
    # 沿用上游 unit（带 systemd 沙箱），加标记以便识别
    { echo "# 由 v（server-harden） 安装（3x-ui 上游 x-ui.service.debian）"; cat "$XUI_DIR/x-ui.service.debian"; } >"$XUI_UNIT_FILE"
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

xui_db_set() {  # key value
  sqlite3 "$XUI_DB" "DELETE FROM settings WHERE key='$1'; INSERT INTO settings(key, value) VALUES('$1', '$2');"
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

# 订阅里节点显示的名字：入站备注 + 剩余流量
readonly XUI_REMARK_TPL='{{INBOUND}}|🫠{{TRAFFIC_LEFT}}'

# 面板 / 订阅只听本机，订阅地址用伪装站域名 + 公网订阅端口 + 随机路径（不要伪装站时订阅关闭）
xui_apply_settings() {
  # 旧版部署没有 Clash 路径 / 公网订阅端口：补上并让 nginx 反代、监听
  local mig=0
  [[ -z $XUI_CLASH_PATH ]] && { XUI_CLASH_PATH="/$(rand_str 24 'A-Za-z0-9')/"; mig=1; }
  if ((XUI_SITE)) && [[ -z $XUI_SUB_PUB ]]; then
    XUI_SUB_PUB=$(rand_free_port)
    while [[ $XUI_SUB_PUB == "$XUI_TLS_PORT" || $XUI_SUB_PUB == "$XUI_PANEL_PORT" || $XUI_SUB_PUB == "$XUI_SUB_PORT" ]]; do
      XUI_SUB_PUB=$(rand_free_port)
    done
    mig=1
    fw_allow_port "$XUI_SUB_PUB" 3x-ui-sub
    info "订阅改走单独的端口 $XUI_SUB_PUB（不经过 443）；如有云厂商安全组请放行 TCP $XUI_SUB_PUB"
    info "Reality Target 仍指向本机时，旧的 443 订阅地址也继续可用"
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
  xui_db_set remarkTemplate "$XUI_REMARK_TPL"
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
# geosite_IR.dat / geoip_IR.dat（3x-ui 自带），规则库由定时任务每周更新，校验通过才替换。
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

# jq：去掉旧的 server-harden- 规则，再把 $new 中还没有等价规则的插到 api 规则之后；没有 blocked 出站时补一个
readonly XUI_RULES_JQ='
  def core: del(.ruleTag, .type, .enabled);
  [(.routing.rules // [])[] | select((.ruleTag // "") | startswith("server-harden-") | not)] as $rest
  | [$new[] | . as $n
      | select(any($rest[]; .outboundTag == "blocked" and .enabled != false and core == ($n | core)) | not)] as $add
  | .routing.rules = [$rest[] | select(.outboundTag == "api")] + $add + [$rest[] | select(.outboundTag != "api")]
  | if ($add | length) == 0 or any(.outbounds[]?; .tag == "blocked") then .
    else .outbounds += [{"tag": "blocked", "protocol": "blackhole", "settings": {}}] end'

xui_xray() { echo "$XUI_DIR/bin/xray-linux-$(xui_arch)"; }

xui_rules_count() {
  xui_sql "SELECT value FROM settings WHERE key='xrayTemplateConfig';" |
    jq '[.routing.rules[]? | select((.ruleTag // "") | startswith("server-harden-"))] | length' 2>/dev/null || echo 0
}

# xui_rules_apply on|off：改模板前先把同样的改动套到当前运行配置上，用 xray -test 试加载，通过才写库并重启
xui_rules_apply() {
  local new tpl cfg out
  [[ $1 == on ]] && new=$(xui_block_rules) || new='[]'
  tpl=$(xui_sql "SELECT value FROM settings WHERE key='xrayTemplateConfig';")
  [[ -n $tpl ]] || { err "库里没有 Xray 模板：先在面板「Xray 配置」里保存一次"; return 1; }
  tpl=$(jq -c --argjson new "$new" "$XUI_RULES_JQ" <<<"$tpl") || { err "处理 Xray 模板失败"; return 1; }
  if [[ -s $XUI_DIR/bin/config.json ]]; then
    cfg=$(mktemp --suffix=.json)   # xray 按扩展名判断配置格式
    if ! jq --argjson new "$new" "$XUI_RULES_JQ" "$XUI_DIR/bin/config.json" >"$cfg" ||
      ! out=$(XRAY_LOCATION_ASSET=$XUI_DIR/bin "$(xui_xray)" run -test -c "$cfg" 2>&1); then
      rm -f "$cfg"
      err "新规则校验未通过，未修改："; tail -n 3 <<<"${out:-}" | sed 's/^/    /'
      return 1
    fi
    rm -f "$cfg"
  fi
  xui_sql "UPDATE settings SET value='${tpl//\'/\'\'}' WHERE key='xrayTemplateConfig';" >/dev/null
  svc_restart "$XUI_UNIT"
  sleep 2
  xui_active || { err "x-ui 重启失败"; svc_logs "$XUI_UNIT" 10 | sed 's/^/    /'; return 1; }
}

tpl_xui_geo_update() {
  cat <<'__TPL__'
#@embed templates/xui-geo-update.sh
__TPL__
}

# xui_geo_timer on|off：每天 04:30（北京时间）触发，更新脚本自己按「距上次成功 6 天」限成每周一次
xui_geo_timer() {
  local sd=/etc/systemd/system/$XUI_GEO_UNIT
  if [[ $1 == off ]]; then
    if ((IS_ALPINE)); then cron_set "$XUI_GEO_UNIT" ""
    elif [[ -f $sd.timer ]]; then systemctl disable --now "$XUI_GEO_UNIT.timer" &>/dev/null; rm -f "$sd.timer" "$sd.service"; svc_daemon_reload
    fi
    rm -f "$XUI_GEO_UPDATER" "$XUI_GEO_STAMP"
    return 0
  fi
  tpl_write "$XUI_GEO_UPDATER" tpl_render xui_geo_update DIR="$XUI_DIR/bin" XRAY="$(xui_xray)" NOTIFY="$NOTIFY_SCRIPT" \
    STAMP="$XUI_GEO_STAMP" RESTART="$( ((IS_ALPINE)) && echo "rc-service $XUI_UNIT restart" || echo "systemctl restart $XUI_UNIT")" || return 1
  chmod 700 "$XUI_GEO_UPDATER"
  if ((IS_ALPINE)); then
    cron_set "$XUI_GEO_UNIT" "$(cron_daily_at "$XUI_GEO_AT" "$XUI_GEO_TZ" "$XUI_GEO_UPDATER") >/dev/null 2>&1"
    return 0
  fi
  cat >"$sd.service" <<EOF
# 由 v（server-harden） 生成：更新 3x-ui 规则库
[Unit]
Description=server-harden 3x-ui geo rule update
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$XUI_GEO_UPDATER
Nice=19
IOSchedulingClass=idle
EOF
  cat >"$sd.timer" <<EOF
# 由 v（server-harden） 生成：每天 $XUI_GEO_AT（$XUI_GEO_TZ）检查，距上次更新满 6 天才更新
[Unit]
Description=server-harden 3x-ui geo rule update (weekly)

[Timer]
OnCalendar=*-*-* $XUI_GEO_AT:00 $XUI_GEO_TZ
RandomizedDelaySec=20min
Persistent=true

[Install]
WantedBy=timers.target
EOF
  svc_daemon_reload
  systemctl enable --now "$XUI_GEO_UNIT.timer" &>/dev/null
}

xui_rules_status() {
  local n f
  n=$(xui_rules_count)
  info "拦截规则：$( ((n > 0)) && echo "已加 $n 条（与面板里已有的相同规则不重复）" || echo 未开启)"
  info "规则库自动更新：$([[ -x $XUI_GEO_UPDATER ]] && echo "开（每周，北京时间凌晨 $XUI_GEO_AT 前后）" || echo 关)$(
    [[ -f $XUI_GEO_STAMP ]] && echo "，上次 $(date -r "$XUI_GEO_STAMP" '+%F %H:%M')")"
  for f in geoip geosite geoip_IR geosite_IR; do
    [[ -f $XUI_DIR/bin/$f.dat ]] && echo "    $f.dat  $(date -r "$XUI_DIR/bin/$f.dat" +%F)  $(du -h "$XUI_DIR/bin/$f.dat" | cut -f1)"
  done
  return 0
}

xui_rules_enable() {
  pkg_install curl jq sqlite3 || return 1
  xui_geo_timer on || return 1
  info "先更新一次规则库（约 50 MB，有变化会重启 x-ui）…"
  "$XUI_GEO_UPDATER" --force | sed 's/^/    /'
  xui_rules_apply on || return 1
  ok "已开启：拦截规则 $(xui_rules_count) 条，规则库每周自动更新"
}

xui_rules_menu() {
  title "拦截规则与规则库自动更新"
  cat <<'EOF'
  对所有用户拦截：内网地址、BT、邮件端口（25 / 465 / 587）、恶意软件 / 钓鱼 / 挖矿的域名与 IP，
  后两项列表来自 chocolate4u/Iran-v2ray-rules（3x-ui 自带的 _IR 规则库）。规则库（含 Loyalsoldier 的
  geoip / geosite）每周自动更新，新文件经 xray 校验通过才替换并重启 x-ui，结果推送到 Telegram 通知。
EOF
  xui_rules_status
  echo
  ui_item 1 "开启 / 重新应用"
  ui_item 2 "立即更新规则库"
  ui_item 3 "关闭（删除本脚本加的规则，停止自动更新）"
  local c
  ui_prompt c
  case $c in
    1) xui_rules_enable ;;
    2)
      [[ -x $XUI_GEO_UPDATER ]] || { err "未开启自动更新，请先选 1"; return 1; }
      "$XUI_GEO_UPDATER" --force ;;
    3)
      confirm "删除本脚本加的拦截规则并停止自动更新（会重启 x-ui）？" N || return
      xui_rules_apply off && xui_geo_timer off && ok "已关闭" ;;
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
  for ((i = 0; i < 30; i++)); do
    xui_api GET /server/status &>/dev/null && return 0
    sleep 1
  done
  err "面板 API 无响应（127.0.0.1:$XUI_PANEL_PORT）"
  xui_token_drop
  return 1
}

# 已有监听 443 的入站时不重复创建
xui_inbound_443() { xui_sql "SELECT id FROM inbounds WHERE port=443 LIMIT 1;"; }

# 改了域名 / nginx 端口 / 模式后，同步已有 443 入站的 Reality Target 与 SNI（服务停止时调用）。
# 只改本脚本创建形式的入站：Target 指向本机，或等于上次部署的目标（XUI_OLD_TARGET）；手工改成别的目标的不动。
XUI_OLD_TARGET=""
xui_sync_inbound() {
  local t n
  t=$(xui_target)
  n=$(xui_sql "UPDATE inbounds SET stream_settings = json_set(stream_settings,
      '\$.realitySettings.target', '$t', '\$.realitySettings.serverNames', json_array('$XUI_DOMAIN'))
    WHERE port=443 AND json_valid(stream_settings)
      AND (json_extract(stream_settings, '\$.realitySettings.target') LIKE '127.0.0.1:%'
        OR json_extract(stream_settings, '\$.realitySettings.target') = '$XUI_OLD_TARGET')
      AND (json_extract(stream_settings, '\$.realitySettings.target') != '$t'
        OR json_extract(stream_settings, '\$.realitySettings.serverNames') != json_array('$XUI_DOMAIN'));
    SELECT changes();")
  ((${n:-0} > 0)) && warn "已把 443 入站的 Reality Target / SNI 改为 $t / $XUI_DOMAIN，客户端需重新$( ((XUI_SITE)) && echo 拉取订阅 || echo 导入分享链接)"
  return 0
}

xui_provision() {
  if [[ -n $(xui_inbound_443) ]]; then
    info "面板里已有 443 入站，跳过自动创建（节点名、流量请在面板里改）"
    return 0
  fi
  info "创建 VLESS + Reality 入站与客户端 ..."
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
    --arg target "$(xui_target)" --arg sni "$XUI_DOMAIN" --arg priv "$priv" --arg pub "$pub" \
    --arg s1 "$sid1" --arg s2 "$sid2" --arg s3 "$sid3" '{
      remark: $remark, enable: true, listen: "", port: 443, protocol: "vless",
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
        network: "tcp", security: "reality", externalProxy: [],
        realitySettings: {
          show: false, xver: 0, target: $target, serverNames: [$sni],
          privateKey: $priv, minClientVer: "", maxClientVer: "", maxTimediff: 0,
          shortIds: [$s1, $s2, $s3], mldsa65Seed: "",
          settings: { publicKey: $pub, fingerprint: "chrome", serverName: "", spiderX: "/", mldsa65Verify: "" }
        },
        tcpSettings: { acceptProxyProtocol: false, header: { type: "none" } }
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
  ok "已创建入站「$XUI_REMARK」（443，Reality → $(xui_target)）与客户端 $XUI_CLIENT"
}

# 打印所有客户端的订阅地址（订阅 ID 取自 clients 表）
xui_sub_links() {
  local rows email sid
  rows=$(xui_sql "SELECT email, sub_id FROM clients WHERE sub_id != '' ORDER BY id;")
  if [[ -z $rows ]]; then
    echo "  （面板里还没有带订阅 ID 的客户端）"
    return 0
  fi
  while IFS=$'\t' read -r email sid; do
    echo "  $email"
    echo "    通用（Clash / Mihomo 自动识别）：$(xui_sub_base)$XUI_SUB_PATH$sid"
    [[ -n $XUI_CLASH_PATH ]] && echo "    Clash / Mihomo 专用：          $(xui_sub_base)$XUI_CLASH_PATH$sid"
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
    echo "  （443 上没有 VLESS + Reality 入站或客户端）"
    return 0
  fi
  jq -r --arg h "$h" '
    "  " + .email + (if .enable == false or .enable == 0 then "（已停用）" else "" end) + "\n    vless://" + .id + "@" + $h + ":443?encryption=none"
    + (if (.flow // "") != "" then "&flow=" + .flow else "" end)
    + "&security=reality&sni=" + (.r.serverNames[0] // "") + "&fp=" + (.r.settings.fingerprint // "chrome")
    + "&pbk=" + (.r.settings.publicKey // "") + "&sid=" + (.r.shortIds[0] // "")
    + "&spx=" + ((.r.settings.spiderX // "/") | @uri) + "&type=tcp#" + ((.remark + "-" + .email) | @uri)' <<<"$rows"
  [[ $ip =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.) ]] &&
    warn "地址是内网地址：链接里请换成公网 IP / 映射后的端口"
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
  xui_ours || { err "$XUI_UNIT_FILE 不是本脚本创建的，请先卸载原有的 3x-ui"; return 1; }
  if [[ -f /etc/nginx/sites-enabled/default && ! -L /etc/nginx/sites-enabled/default ]]; then
    warn "/etc/nginx/sites-enabled/default 是手工文件，若它占用 80 default_server，nginx 校验会失败"
  fi
  xui_load
  local first=1 old_domain=$XUI_DOMAIN old_site=$XUI_SITE old_pub=$XUI_SUB_PUB v
  [[ -s $XUI_CONF ]] && { first=0; XUI_OLD_TARGET=$(xui_target); }
  cat <<'EOF'
  443 留给 Xray（自动建 VLESS + Reality 入站与客户端）
  面板只听 127.0.0.1，经 SSH 隧道访问
    1) 带伪装站：需要自己的域名（已解析到本机）
       nginx 作 Reality 回落，提供伪装站与订阅
       订阅走单独的公网端口，不经过 443（改 Target / 加入站不影响订阅）
       certbot 申请证书（需公网 80 端口）
    2) 不要伪装站：只填 Reality 目标域名（借用别人的网站）
       不装 nginx / certbot、不开 80
       没有订阅，部署完给 vless:// 分享链接
EOF
  local cur_mode=2
  ((XUI_SITE)) && cur_mode=1
  read -rp "选择 [$cur_mode]: " v
  case ${v:-$cur_mode} in
    1) XUI_SITE=1 ;;
    2) XUI_SITE=0 ;;
    *) err "无效选择"; return 1 ;;
  esac
  # 换了模式就不沿用旧域名（自己的域名 ≠ 别人的网站）
  local def_domain=$XUI_DOMAIN
  [[ $first == 0 && $old_site != "$XUI_SITE" ]] && def_domain=""

  if ((XUI_SITE)); then
    read -rp "伪装站域名（需已解析到本机，如 www.example.com）[${def_domain:-无}]: " v
    v=${v:-$def_domain}
    v=${v,,}
    valid_domain "$v" || { err "域名格式不对"; return 1; }
    XUI_DOMAIN=$v
    xui_check_dns "$XUI_DOMAIN" || return 1
  else
    xui_ask_target "${def_domain:-$LD_SNI_DEFAULT}" || return 1
  fi

  if ((XUI_SITE)); then
  read -rp "nginx 本机 TLS 端口（Reality 的 Target 填 127.0.0.1:此端口）[$XUI_TLS_PORT]: " v
  v=${v:-$XUI_TLS_PORT}
  [[ $v =~ ^[0-9]+$ ]] && ((v >= 1024 && v <= 65535 && v != 443)) || { err "端口无效（1024-65535，且不能是 443）"; return 1; }
  if [[ $v != "$XUI_TLS_PORT" || $first == 1 ]] && [[ -n $(ss -Htln "sport = :$v" 2>/dev/null) ]] &&
     ! ss -Htlnp "sport = :$v" 2>/dev/null | grep -F '"nginx"' >/dev/null; then
    err "端口 $v 已被占用"; return 1
  fi
  XUI_TLS_PORT=$v
  fi

  [[ -n $XUI_PANEL_PORT ]] || XUI_PANEL_PORT=$(rand_free_port)
  read -rp "面板端口（只听 127.0.0.1）[$XUI_PANEL_PORT]: " v
  v=${v:-$XUI_PANEL_PORT}
  [[ $v =~ ^[0-9]+$ ]] && ((v >= 1024 && v <= 65535 && v != 443 && v != XUI_TLS_PORT)) || { err "端口无效"; return 1; }
  if ss -Htlnp "sport = :$v" 2>/dev/null | grep -v '"x-ui"' | grep . >/dev/null; then
    err "端口 $v 已被占用"; return 1
  fi
  XUI_PANEL_PORT=$v
  [[ -n $XUI_SUB_PORT && $XUI_SUB_PORT != "$XUI_PANEL_PORT" ]] || XUI_SUB_PORT=$(rand_free_port)
  [[ -n $XUI_SUB_PATH ]] || XUI_SUB_PATH="/$(rand_str 24 'A-Za-z0-9')/"
  [[ -n $XUI_CLASH_PATH && $XUI_CLASH_PATH != "$XUI_SUB_PATH" ]] || XUI_CLASH_PATH="/$(rand_str 24 'A-Za-z0-9')/"
  if ((XUI_SITE)); then
    [[ -n $XUI_SUB_PUB ]] || XUI_SUB_PUB=$(rand_free_port)
    read -rp "订阅端口（公网，nginx TLS，不走 443）[$XUI_SUB_PUB]: " v
    v=${v:-$XUI_SUB_PUB}
    [[ $v =~ ^[0-9]+$ ]] && ((v >= 1024 && v <= 65535 && v != 443 && v != XUI_TLS_PORT && v != XUI_PANEL_PORT)) ||
      { err "端口无效（1024-65535，且不能与 443 / nginx 本机端口 / 面板端口相同）"; return 1; }
    if [[ $v != "$old_pub" ]] && [[ -n $(ss -Htln "sport = :$v" 2>/dev/null) ]] &&
       ! ss -Htlnp "sport = :$v" 2>/dev/null | grep -F '"nginx"' >/dev/null; then
      err "端口 $v 已被占用"; return 1
    fi
    XUI_SUB_PUB=$v
    while [[ $XUI_SUB_PORT == "$XUI_SUB_PUB" ]]; do XUI_SUB_PORT=$(rand_free_port); done
  fi

  local has_inbound=""
  [[ -s $XUI_DB ]] && command -v sqlite3 &>/dev/null && has_inbound=$(xui_inbound_443)
  if [[ -n $has_inbound ]]; then
    info "面板里已有 443 入站，节点与客户端保持不变（域名 / TLS 端口有变化时自动同步）"
  else
    echo
    echo "  节点信息（自动创建 VLESS + Reality 入站和一个客户端）"
    [[ -n $XUI_REMARK ]] || XUI_REMARK=$(hostname -s 2>/dev/null)
    read -rp "节点名称（订阅里显示为「节点名称|🫠剩余流量」）[${XUI_REMARK:-node}]: " v
    v=${v:-${XUI_REMARK:-node}}
    [[ $v != *[\|\"\\]* && ${#v} -le 40 ]] || { err "节点名称不能含 | \" \\，且不超过 40 个字符"; return 1; }
    XUI_REMARK=$v
    read -rp "客户端名称（面板里的 email，字母数字 . _ - @）[${XUI_CLIENT:-user1}]: " v
    v=${v:-${XUI_CLIENT:-user1}}
    [[ $v =~ ^[A-Za-z0-9._@-]{1,32}$ ]] || { err "客户端名称不合法"; return 1; }
    XUI_CLIENT=$v
    read -rp "流量上限 GB（0 = 不限）[$XUI_TRAFFIC_GB]: " v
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
      read -rp "每月流量重置日（1-28，0 = 不自动重置）[$XUI_RESET_DAY]: " v
      v=${v:-$XUI_RESET_DAY}
      [[ $v =~ ^[0-9]{1,2}$ ]] && ((10#$v <= 28)) || { err "重置日应为 0-28"; return 1; }
      XUI_RESET_DAY=$((10#$v))
    else
      XUI_RESET_DAY=0
    fi
  fi

  echo
  if ((XUI_SITE)); then
    info "伪装站域名 $XUI_DOMAIN，nginx 127.0.0.1:$XUI_TLS_PORT，面板 127.0.0.1:$XUI_PANEL_PORT"
    info "订阅地址前缀 $(xui_sub_base)$XUI_SUB_PATH（端口 $XUI_SUB_PUB，不经过 443）"
  else
    info "Reality 目标 $XUI_DOMAIN:443（不要伪装站），面板 127.0.0.1:$XUI_PANEL_PORT"
  fi
  [[ -z $has_inbound ]] && info "节点「$XUI_REMARK」，客户端 $XUI_CLIENT，流量 $(xui_traffic_desc)"
  confirm "开始部署？" Y || return

  if ((XUI_SITE)); then
    pkg_install nginx certbot sqlite3 curl jq tar openssl ca-certificates || return 1
    fw_allow_port 80 HTTP
    fw_allow_port 443 Xray
    fw_allow_port "$XUI_SUB_PUB" 3x-ui-sub
    [[ -n $old_pub && $old_pub != "$XUI_SUB_PUB" ]] && fw_remove_port "$old_pub"
    warn "如有云厂商安全组，请放行 TCP 80、443、$XUI_SUB_PUB"

    if [[ ! -d $(xui_site) ]] || confirm "$(xui_site) 已存在，重新生成伪装站（覆盖）？" N; then
      xui_gen_site "$(xui_site)"
    fi
    xui_save
    xui_nginx_apply || return 1      # 先只有 80，供 certbot 验证
    xui_issue_cert || return 1
    xui_nginx_apply || return 1      # 有证书后加上本机 TLS 站点
    ok "nginx 已就绪"
    [[ -n $old_domain && $old_domain != "$XUI_DOMAIN" && $old_site == 1 ]] &&
      info "旧域名 $old_domain 的证书与站点目录未删除，不需要可执行：certbot delete --cert-name $old_domain"
  else
    pkg_install sqlite3 curl jq tar openssl ca-certificates || return 1
    fw_allow_port 443 Xray
    warn "如有云厂商安全组，请放行 TCP 443"
    xui_save
    if [[ -n $old_pub ]]; then
      fw_remove_port "$old_pub"
      XUI_SUB_PUB=""
      xui_save
    fi
    if [[ $first == 0 && $old_site == 1 && -f $XUI_NGINX ]]; then
      rm -f "$XUI_NGINX"
      svc_active nginx && svc_reload nginx
      info "已删除本脚本的 nginx 配置；nginx、旧域名 $old_domain 的证书与站点目录保留，80 端口放行未撤销"
      info "不需要可执行：certbot delete --cert-name $old_domain，并删掉 /var/www/$old_domain"
    fi
  fi

  xui_installed || xui_install_bin || return 1
  local fresh=0
  [[ -s $XUI_DB ]] || fresh=1
  xui_apply_settings || return 1
  if ((fresh)); then
    xui_reset_login
  else
    info "沿用已有面板数据库与登录账号（忘记密码可在菜单中重置）"
  fi
  xui_provision || return 1
  confirm "加拦截规则（内网、BT、邮件端口、恶意 / 钓鱼 / 挖矿）并每周自动更新规则库？" Y && xui_rules_enable
  xui_info
}

# 不要伪装站时的 Reality 目标网站：TLS1.3 + H2 检查与候选测速沿用节点模块的 ld_sni_*
xui_ask_target() {
  local v d=$1
  ld_sni_banned "$d" && d=$LD_SNI_DEFAULT
  command -v curl &>/dev/null || pkg_install curl || return 1
  echo "  Reality 目标网站：需支持 TLS1.3 + H2；最好选本机附近、不走 Cloudflare 等 CDN 的网站（如当地大学官网）"
  while :; do
    read -rp "Reality 目标域名 [$d]: " v || return 1
    v=${v:-$d}
    v=${v,,}
    valid_domain "$v" || { err "域名格式不对：$v"; continue; }
    ld_sni_banned "$v" && { err "不允许使用微软系域名（$v）：用的人太多，特征明显"; continue; }
    if ld_sni_check "$v"; then
      confirm "使用 $v？" Y && break
      continue
    fi
    ld_sni_suggest
    confirm "仍然使用 $v？" N && break
  done
  XUI_DOMAIN=$v
}

xui_info() {
  xui_load
  local ssh_port ip4
  ssh_port=$(ssh_ports | head -1)
  ip4=$(local_ip4)
  title "访问方式"
  cat <<EOF
  面板（只听 127.0.0.1:$XUI_PANEL_PORT，不对公网开放）：
    在本地电脑执行（保持窗口不关）：
      ssh -N -L $XUI_PANEL_PORT:127.0.0.1:$XUI_PANEL_PORT -p ${ssh_port:-22} root@${ip4:-<服务器IP>}
    然后浏览器打开 http://127.0.0.1:$XUI_PANEL_PORT/
    本地端口被占用时把第一个 $XUI_PANEL_PORT 换成别的端口，浏览器地址同步改

EOF
  if ((XUI_SITE)); then
    cat <<EOF
  伪装站：$(xui_sub_base)/   站点目录 $(xui_site)

  节点：VLESS + Reality，端口 443，Target $(xui_target)，SNI $XUI_DOMAIN
    订阅节点名模板 $XUI_REMARK_TPL，流量 $(xui_traffic_desc)
    Clash / Mihomo 订阅已开启，通用链接会按 User-Agent 自动返回 Clash YAML
    之后在面板里加的客户端，订阅链接同样使用 $(xui_sub_base)$XUI_SUB_PATH<订阅 ID>
    订阅走端口 ${XUI_SUB_PUB:-443}，不经过 443 入站：在面板里改 443 入站的 Target / SNI、另加入站都不影响订阅
EOF
    title "订阅链接（导入客户端即可使用）"
    xui_sub_links
  else
    cat <<EOF
  节点：VLESS + Reality，端口 443，Target / SNI $XUI_DOMAIN（不要伪装站，无订阅），流量 $(xui_traffic_desc)
    之后在面板里加的客户端，回到这里（菜单 2）即可看到它的链接
EOF
    title "分享链接（导入客户端即可使用）"
    xui_share_links
  fi
  [[ $ip4 =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]] &&
    warn "出口地址是内网地址（NAT 机器），ssh 命令里请换成公网 IP 和映射后的 SSH 端口"
  return 0
}

xui_status() {
  title "3x-ui 状态"
  xui_ready || return 1
  xui_load
  ((XUI_SITE)) && printf "  %-10s %s\n" nginx "$(svc_state nginx)"
  printf "  %-10s %s\n" 3x-ui "$(svc_state "$XUI_UNIT")（$(xui_version)）"
  if ((XUI_SITE)); then
    local end
    end=$(openssl x509 -enddate -noout -in "$(xui_cert)/fullchain.pem" 2>/dev/null | cut -d= -f2)
    printf "  %-10s %s\n" 证书到期 "${end:-无}"
  else
    printf "  %-10s %s\n" 目标网站 "$XUI_DOMAIN:443（不要伪装站）"
  fi
  echo "${C_W}监听端口${C_0}"
  ss -Htlnp 2>/dev/null | awk -v p=":(80|443|$XUI_TLS_PORT|$XUI_PANEL_PORT|$XUI_SUB_PORT${XUI_SUB_PUB:+|$XUI_SUB_PUB})\$" '$4 ~ p {print "    " $4, $6}'
  echo "${C_W}3x-ui 最近日志${C_0}"
  svc_logs "$XUI_UNIT" 15 | sed 's/^/    /'
}

xui_uninstall() {
  title "卸载 3x-ui"
  xui_installed || [[ -f $XUI_NGINX ]] || { info "未部署"; return 0; }
  xui_ours || { err "$XUI_UNIT_FILE 不是本脚本创建的，未处理"; return 1; }
  confirm "停止并删除 3x-ui 程序与本脚本的 nginx 配置（如有）？" N || return
  xui_load
  svc_disable_now "$XUI_UNIT"
  xui_geo_timer off
  rm -f "$XUI_UNIT_FILE"
  svc_daemon_reload
  rm -rf "$XUI_DIR"
  if [[ -f $XUI_DB ]] && confirm "同时删除面板数据库 /etc/x-ui（入站、客户端全部丢失）？" N; then
    rm -rf /etc/x-ui /var/log/x-ui
  fi
  if [[ -f $XUI_NGINX ]]; then
    rm -f "$XUI_NGINX"
    svc_active nginx && svc_reload nginx
  fi
  if ((XUI_SITE)) && [[ -n $XUI_DOMAIN ]] && confirm "删除证书与伪装站目录 $(xui_site)？" N; then
    certbot delete --non-interactive --cert-name "$XUI_DOMAIN" &>/dev/null
    rm -rf "$(xui_site)"
    ((IS_ALPINE)) && [[ -z $(ls /etc/letsencrypt/live 2>/dev/null | grep -v README) ]] && cron_set certbot-renew ""
  fi
  if ((XUI_SITE)); then
    confirm "从防火墙删除 80、443${XUI_SUB_PUB:+、$XUI_SUB_PUB} 端口放行？" N &&
      { fw_remove_port 80; fw_remove_port 443; [[ -n $XUI_SUB_PUB ]] && fw_remove_port "$XUI_SUB_PUB"; }
  else
    confirm "从防火墙删除 443 端口放行？" N && fw_remove_port 443
  fi
  rm -f "$XUI_CONF"
  ok "已卸载（nginx / certbot 软件包保留）"
}

xui_menu() {
  title "3x-ui（Reality，可选 Nginx 伪装站 + 订阅）"
  xui_load
  if xui_installed; then
    info "3x-ui $(xui_version)，服务$(xui_active && echo 运行中 || echo 未运行)$( ((XUI_SITE)) && echo "；nginx $(svc_state nginx)")"
    if [[ -n $XUI_DOMAIN ]] && ((XUI_SITE)); then
      info "伪装站域名 $XUI_DOMAIN，面板 127.0.0.1:$XUI_PANEL_PORT"
    elif [[ -n $XUI_DOMAIN ]]; then
      info "Reality 目标 $XUI_DOMAIN（不要伪装站），面板 127.0.0.1:$XUI_PANEL_PORT"
    fi
  else
    info "未部署"
  fi
  echo
  ui_item 1 "部署 / 重新部署（可带伪装站，也可只填 Reality 目标域名）"
  ui_item 2 "显示访问方式（ssh -L 命令、订阅 / 分享链接）"
  ui_item 3 "升级 3x-ui 到最新版"
  ui_item 4 "重置面板用户名密码（同时关闭两步验证）"
  ui_item 5 "重新生成伪装站（仅带伪装站模式）"
  ui_item 6 "状态与日志"
  ui_item 7 "卸载"
  ui_item 8 "代理用户滥用监控（Telegram 告警）"
  ui_item 9 "拦截规则与规则库自动更新（恶意 / 钓鱼 / 挖矿 / BT / 邮件）"
  local c
  ui_prompt c
  case $c in
    1) xui_deploy ;;
    2) xui_ready && xui_info ;;
    3) xui_ready && pkg_install curl jq tar && xui_install_bin && xui_apply_settings ;;
    4) xui_ready && xui_reset_login ;;
    5)
      xui_ready || return 1
      ((XUI_SITE)) || { err "当前是不要伪装站模式，没有伪装站"; return 1; }
      xui_gen_site "$(xui_site)" ;;
    6) xui_status ;;
    7) xui_uninstall ;;
    8)
      xui_installed || { err "3x-ui 未安装"; return 1; }
      notify_load
      notify_enabled || { err "先在菜单 15 配置 Telegram 通知"; return 1; }
      notify_ask_xray && notify_save && notify_apply && ok "已保存" ;;
    9) if xui_installed; then xui_rules_menu; else err "3x-ui 未安装"; fi ;;
  esac
}
