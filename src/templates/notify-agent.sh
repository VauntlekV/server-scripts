set -u
umask 077

# 消息头用的主机名：有备注名用备注名
host() { echo "${TG_ALIAS:-$(hostname)}"; }

# fmt_time [时间戳]：按 TG_TZ（可多个）各显示一行
fmt_time() {
  local ts=${1:-$(date +%s)} z out=""
  for z in ${TG_TZ:-UTC}; do
    out+="${out:+$'\n'　 }$(TZ=$z date -d "@$ts" '+%F %T') ${z##*/} (UTC$(TZ=$z date -d "@$ts" +%:z))"
  done
  echo "$out"
}

fmt_dur() {
  local s=$1
  if ((s >= 86400)); then echo "$((s / 86400)) 天 $((s % 86400 / 3600)) 小时"
  elif ((s >= 3600)); then echo "$((s / 3600)) 小时 $((s % 3600 / 60)) 分"
  else echo "$((s / 60)) 分钟"; fi
}

fmt_gb() { awk -v b="$1" 'BEGIN{printf "%.2f GB", b / 1e9}'; }

# ---------- 发送 ----------
# 消息写法（纯文本 + 几个标记，send 统一转成 Telegram HTML，其余内容全部转义）：
#   第一行是标题（加粗）；单独一行 -- 是分隔线；## 开头是小节标题（加粗）；`…` 是等宽（点按可复制）
readonly SEP='━━━━━━━━━━━━━━━━'
tg_html() {
  sed -e 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g' -e '1s/.*/<b>&<\/b>/' -e "s/^--\$/$SEP/" \
    -e 's/^## \(.*\)/<b>\1<\/b>/' -e 's/`\([^`]\{1,\}\)`/<code>\1<\/code>/g' <<<"$1"
}
tg_plain() { sed -e "s/^--\$/$SEP/" -e 's/^## //' -e 's/`\([^`]\{1,\}\)`/\1/g' <<<"$1"; }

# tg_post <方法> <文本> <parse_mode> [curl 参数…]：token 经 stdin 传给 curl，不出现在进程列表；
# 返回的消息 ID 放进 TG_MID（编辑消息要用）
tg_post() {
  local r rc
  TG_MID=""
  r=$(curl -fsS --max-time 10 --retry 2 -K - \
    --data-urlencode "chat_id=$TG_CHAT" --data-urlencode "text=$2" \
    ${3:+--data parse_mode=$3} --data disable_web_page_preview=true "${@:4}" \
    <<<"url = \"https://api.telegram.org/bot$TG_TOKEN/$1\"" 2>/dev/null); rc=$?
  [[ $r =~ \"message_id\":([0-9]+) ]] && TG_MID=${BASH_REMATCH[1]}
  return $rc
}

# tg_out <方法> <文本> [curl 参数…]：Telegram 拒收（HTTP 错误，多半是内容里有意外字符）时退回纯文本；
# 网络不通 / 超时不重发，免得耗时翻倍或对方其实已收到
tg_out() {
  local m=$1 t=$2 rc
  shift 2
  tg_post "$m" "$(tg_html "$t")" HTML "$@"; rc=$?
  ((rc == 22)) || return $rc
  tg_post "$m" "$(tg_plain "$t")" "" "$@"
}
# send <文本> [silent]
send() { tg_out sendMessage "$1" ${2:+--data disable_notification=true}; }
# edit <消息 ID> <文本>：改写已发出的消息（不会再响铃）；消息被删或超过 48 小时返回失败
edit() { tg_out editMessageText "$2" --data "message_id=$1"; }

# ---------- 状态（key=value） ----------
declare -A S
st_load() {
  local k v
  [[ -r $STATE/monitor.state ]] || return 0
  while IFS='=' read -r k v; do [[ -n $k ]] && S[$k]=$v; done <"$STATE/monitor.state"
}
st_save() {
  local k
  for k in "${!S[@]}"; do printf '%s=%s\n' "$k" "${S[$k]}"; done >"$STATE/monitor.state.new" &&
    mv -f "$STATE/monitor.state.new" "$STATE/monitor.state"
}

# ---------- SSH 登录 ----------
# 同一用户 + 来源 + 公钥的连续登录合并成一条：后续登录改写那条消息的次数和时间，不再响铃。
# 距上次登录超过 LOGIN_GAP、或这条消息已开了 LOGIN_SPAN，另起一条；密码登录每次单独发。
readonly LOGIN_GAP=3600 LOGIN_SPAN=21600

# sshd 在打开 PAM 会话时总会导出 SSH_AUTH_INFO_0（认证方式 + 所用公钥），拿不到时退回日志
login_bg() {
  local ip=${PAM_RHOST:-?} user=${PAM_USER:-?} info=${SSH_AUTH_INFO_0:-} now methods line fp="" name="" home
  local mtext known=0 pwd=0 tty=0
  now=$(date +%s)
  if [[ -n $info ]]; then
    methods=$(awk 'NF {print $1}' <<<"$info" | paste -sd, -)
    line=$(grep -m1 '^publickey ' <<<"$info")
    [[ -n $line ]] && fp=$(ssh-keygen -lf - <<<"${line#publickey }" 2>/dev/null | awk '{print $2}')
  else
    sleep 1
    line=$(journalctl -t sshd -t sshd-session --since "-2min" -o cat -q 2>/dev/null |
      grep '^Accepted ' | grep -F " from $ip " | tail -n 1)
    methods=$(awk '{print $2}' <<<"$line")
    fp=$(grep -o 'SHA256:[^ ]*' <<<"$line")
  fi
  if [[ -n $fp ]]; then
    home=$(getent passwd "$user" | cut -d: -f6)
    name=$(ssh-keygen -lf "$home/.ssh/authorized_keys" 2>/dev/null |
      awk -v f="$fp" '$2 == f {$1 = $2 = $NF = ""; gsub(/^ +| +$/, ""); print; exit}')
  fi
  case $methods in
    publickey) mtext="公钥「${name:-无备注}」${fp:+ ${fp:0:19}…}" ;;
    *password*) mtext="密码 🚨（本机应只用密钥，确认是否本人）"; pwd=1 ;;
    keyboard-interactive*) mtext="键盘交互（密码 / OTP）" ;;
    "") mtext="未知" ;;
    *) mtext=$methods ;;
  esac
  [[ ${PAM_TTY:-} == */* ]] && tty=1

  # 并发登录（如脚本一次开多个连接）排队处理，免得合并状态互相覆盖
  if command -v flock >/dev/null; then exec 8>"$STATE/.login-lock"; flock -w 60 8 || return 0; fi
  # 常用 IP：最近 50 个登录来源
  awk -v ip="$ip" '$1 == ip {f = 1} END {exit !f}' "$STATE/known-ips" 2>/dev/null && known=1
  { awk -v ip="$ip" '$1 != ip' "$STATE/known-ips" 2>/dev/null; echo "$ip $now"; } |
    sort -k2,2n | tail -n 50 >"$STATE/known-ips.new" && mv -f "$STATE/known-ips.new" "$STATE/known-ips"

  login_push "$user|$ip|${fp:-$methods}" "$user" "$ip" "$mtext" "$tty" "$known" "$pwd" "$now"
}

# login_push <合并键> <用户> <来源> <方式> <有终端 0/1> <常用来源 0/1> <密码 0/1> <时间戳>
# 合并状态 $STATE/login-merge 每行：键 消息ID 首次 最近 终端次数 无终端次数 首次时是否常用来源
login_push() {
  local key=$1 user=$2 ip=$3 mtext=$4 tty=$5 known=$6 pwd=$7 now=$8 f=$STATE/login-merge
  local _ mid="" first="" last="" nt="" nr="" k0="" silent=""
  ((pwd)) || read -r _ mid first last nt nr k0 < <(awk -v k="$key" '$1 == k' "$f" 2>/dev/null)
  if [[ -z $mid ]] || ((now - last > LOGIN_GAP || now - first > LOGIN_SPAN)); then
    mid="" first=$now nt=0 nr=0 k0=$known
  fi
  if ((tty)); then nt=$((nt + 1)); else nr=$((nr + 1)); fi

  # 改写失败（消息被删 / 太旧）就另发一条，从这次重新计数
  if [[ -z $mid ]] || ! edit "$mid" "$(login_msg)"; then
    [[ -n $mid ]] && { first=$now k0=$known nt=$tty nr=$((1 - tty)); }
    ((!pwd && k0)) && [[ ${TG_QUIET_KNOWN:-1} == 1 ]] && silent=1
    send "$(login_msg)" $silent || return 1
    mid=$TG_MID
  fi
  ((pwd)) && return 0
  { awk -v k="$key" -v t="$now" -v g="$LOGIN_GAP" '$1 != k && t - $4 <= g' "$f" 2>/dev/null
    [[ -n $mid ]] && echo "$key $mid $first $now $nt $nr $k0"; } >"$f.new" && mv -f "$f.new" "$f"
}

# 登录消息正文（读 login_push 的局部变量）
login_msg() {
  local n=$((nt + nr)) hdr sess="" when
  if ((pwd)); then hdr="🚨 SSH 密码登录 · $(host)"
  elif ((n > 1)); then hdr="🔐 SSH 登录 ×$n · $(host)"
  else hdr="🔐 SSH 登录 · $(host)"; fi
  if ((n == 1)); then
    ((tty)) && sess="交互终端" || sess="无终端（sftp / scp / 远程命令）"
  else
    ((nt)) && sess="交互终端 ×$nt"
    ((nr)) && sess+="${sess:+ · }无终端 ×$nr"
  fi
  when=$(fmt_time "$now")
  ((n > 1)) && when+="
⏮ 首次　$(TZ=${TG_TZ%% *} date -d "@$first" "$( ((now - first < 86400)) && echo +%T || echo '+%m-%d %T')")"
  echo "$hdr
--
👤 用户　\`$user\`
🌍 来源　\`$ip\`$( ((k0)) && echo "（常用）" || echo "  ⚠️ 新来源")
🔑 方式　$mtext
💻 会话　$sess
--
🕐 $when"
}

# ---------- 异常告警（定时器每 5 分钟） ----------
# 只在状态变化时推送，恢复时也推送；发送失败不记状态，下次重试

# 监控的服务中已启用的，每行 "名称|ActiveState"（一次 systemctl 调用）
svc_list() {
  local -a units=()
  local u
  if ! has_systemd; then
    # OpenRC：加入了运行级别的算已启用；status 返回 0 运行、32 崩溃
    local enabled
    enabled=" $(rc-update show 2>/dev/null | awk -F'|' '{gsub(/[ \t]/, "", $1); printf "%s ", $1}')"
    for u in landing x-ui easytier nginx fail2ban docker ${TG_UNITS:-}; do
      u=${u%.service}
      [[ $enabled == *" $u "* ]] || continue
      rc-service "$u" status &>/dev/null
      case $? in 0) echo "$u|active" ;; 32) echo "$u|failed" ;; *) echo "$u|inactive" ;; esac
    done
    lc_state
    return 0
  fi
  for u in landing x-ui easytier nginx fail2ban docker ${TG_UNITS:-}; do units+=("${u%.service}.service"); done
  systemctl show -p Id -p ActiveState -p UnitFileState "${units[@]}" 2>/dev/null |
    awk -F= '/^Id=/ {id = $2} /^ActiveState=/ {a = $2} /^UnitFileState=/ {f = $2}
             /^$/ {if (f == "enabled") print id "|" a; id = a = f = ""}
             END {if (f == "enabled") print id "|" a}' | sed 's/\.service|/|/'
  lc_state
}

# 商家 LazyCat 多出口代理（/usr/local/bin/proxy 菜单）：不是系统服务，由 `proxy -watchdog`
# 拉起核心 pproxy，建 tun 网卡 cat0。三者都在才算运行；装了才输出一行 "lazycat-proxy|状态"
readonly LC_DIR=/opt/.lazycat
lc_state() {
  [[ -x $LC_DIR/pproxy ]] || return 0
  local pid bad=()
  pid=$(cat "$LC_DIR/dog.pid" 2>/dev/null)
  [[ $pid =~ ^[0-9]+$ ]] && { tr '\0' ' ' <"/proc/$pid/cmdline"; } 2>/dev/null | grep -q -- ' -watchdog' || bad+=(看门狗)
  pgrep -x pproxy >/dev/null || bad+=(pproxy)
  [[ -e /sys/class/net/cat0 ]] || bad+=(cat0)
  if ((${#bad[@]})); then echo "lazycat-proxy|已停止（缺 ${bad[*]}）"; else echo "lazycat-proxy|active"; fi
}

chk_services() {
  local u act logs
  while IFS='|' read -r u act; do
    if [[ $act == active ]]; then
      S[svcn_$u]=0
      if [[ -n ${S[svcd_$u]:-} ]]; then
        send "✅ 服务恢复 · $(host)
--
⚙️ \`$u\` 已恢复运行
⏱ 中断约 $(fmt_dur $((NOW - S[svcd_$u])))
--
🕐 $(fmt_time "$NOW")" && unset "S[svcd_$u]"
      fi
    else
      S[svcn_$u]=$((${S[svcn_$u]:-0} + 1))
      if ((S[svcn_$u] >= 2)) && [[ -z ${S[svcd_$u]:-} ]]; then
        if [[ $u == lazycat-proxy ]]; then
          logs="节点：$(head -c 100 "$LC_DIR/current_node" 2>/dev/null || echo ?)
$(tail -n 3 "$LC_DIR/proxy.log" 2>/dev/null | cut -c1-200)
用 proxy 菜单重新启动；重启机器后它不会自动恢复"
        else
          logs=$(if has_systemd; then journalctl -u "$u" -n 5 -o cat -q --no-pager 2>/dev/null; else svc_logs "$u" 5; fi | cut -c1-200)
        fi
        send "🔴 服务异常 · $(host)
--
⚙️ 服务　\`$u\`
❌ 状态　$act（连续 2 次检测）
--
## 📜 最近日志
$(tr -d '`' <<<"${logs:-（无）}")
--
🕐 $(fmt_time "$NOW")" && S[svcd_$u]=$((NOW - 300))
      fi
    fi
  done < <(svc_list)
}

chk_disk() {
  local pct avail mnt key
  while read -r pct avail mnt; do
    key="disk_${mnt//[^A-Za-z0-9]/_}"
    if ((pct >= 90)) && [[ -z ${S[$key]:-} ]]; then
      send "🟠 磁盘空间不足 · $(host)
--
💽 \`$mnt\` 已用 $pct%
📦 剩余 $(fmt_gb $((avail * 1024)))
--
🕐 $(fmt_time "$NOW")" && S[$key]=1
    elif ((pct < 85)) && [[ -n ${S[$key]:-} ]]; then
      send "✅ 磁盘空间恢复 · $(host)
--
💽 \`$mnt\` 已用 $pct%
--
🕐 $(fmt_time "$NOW")" && unset "S[$key]"
    fi
  done < <(df -P -l -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null |
    awk 'NR > 1 {sub(/%/, "", $5); print $5, $4, $6}')
}

chk_mem() {
  local total avail pct top
  read -r total avail < <(awk '/^MemTotal:/ {t = $2} /^MemAvailable:/ {a = $2} END {print t, a}' /proc/meminfo)
  ((total > 0)) || return 0
  pct=$((avail * 100 / total))
  if ((pct < 5)); then
    S[memn]=$((${S[memn]:-0} + 1))
    if ((S[memn] >= 2)) && [[ -z ${S[memd]:-} ]]; then
      top=$(ps -eo rss=,comm= --sort=-rss 2>/dev/null | head -n 3 | awk '{printf "▫️ %s　%d MB\n", $2, $1 / 1024}')
      send "🟠 内存不足 · $(host)
--
🧠 可用 $((avail / 1024)) MB / 共 $((total / 1024)) MB（$pct%）
⏱ 已持续 10 分钟
--
## 📊 占用最高
$top
--
🕐 $(fmt_time "$NOW")" && S[memd]=1
    fi
  else
    S[memn]=0
    if ((pct >= 10)) && [[ -n ${S[memd]:-} ]]; then
      send "✅ 内存恢复 · $(host)
--
🧠 可用 $((avail / 1024)) MB（$pct%）
--
🕐 $(fmt_time "$NOW")" && unset "S[memd]"
    fi
  fi
}

# 流量：自己累计 /proc/net/dev（重启后计数器归零也能接上），按账单日分期；
# tot_rx / tot_tx 永不清零，每日摘要用它算两次摘要之间的流量
tr_on() { ((${TG_QUOTA_GB:-0} > 0)) || [[ ${TG_DAILY:-0} == 1 ]]; }
tr_period() {
  local bd=${TG_BILL_DAY:-1}
  if (($(date +%-d) >= bd)); then date +%Y-%m; else date -d "$(date +%Y-%m-15) -1 month" +%Y-%m; fi
}
tr_reset_date() {
  local bd=${TG_BILL_DAY:-1}
  if (($(date +%-d) >= bd)); then date -d "$(date +%Y-%m-01) +1 month +$((bd - 1)) days" +%F
  else date -d "$(date +%Y-%m-01) +$((bd - 1)) days" +%F; fi
}
tr_raw() {  # 按计费方式算本期原始用量
  local rx=${S[tr_rx]:-0} tx=${S[tr_tx]:-0}
  case ${TG_QUOTA_MODE:-sum} in
    out) echo "$tx" ;;
    max) echo $((rx > tx ? rx : tx)) ;;
    *) echo $((rx + tx)) ;;
  esac
}
tr_used() { echo $((${S[tr_base]:-0} + $(tr_raw))); }

tr_update() {
  local dev rx tx period drx dtx
  dev=$(ip route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
  [[ -n $dev ]] || return 1
  read -r rx tx < <(awk -v d="$dev" '{sub(/^ +/, ""); split($0, a, ":"); if (a[1] == d) {split(a[2], f, " "); print f[1], f[9]}}' /proc/net/dev)
  [[ -n ${rx:-} ]] || return 1
  period=$(tr_period)
  if [[ ${S[tr_period]:-} != "$period" ]]; then
    if [[ -n ${S[tr_period]:-} ]]; then
      send "📊 流量账期结算 · $(host)
--
📅 上期　${S[tr_period]}
📦 用量　$(fmt_gb "$(tr_used)")$( ((${TG_QUOTA_GB:-0} > 0)) && echo " / ${TG_QUOTA_GB} GB")
--
🕐 $(fmt_time "$NOW")" silent
    fi
    S[tr_period]=$period S[tr_rx]=0 S[tr_tx]=0 S[tr_base]=0 S[tr_lvl]=0
  fi
  if [[ ${S[tr_dev]:-} == "$dev" ]]; then
    drx=$((rx >= S[tr_lrx] ? rx - S[tr_lrx] : rx))
    dtx=$((tx >= S[tr_ltx] ? tx - S[tr_ltx] : tx))
    S[tr_rx]=$((S[tr_rx] + drx)) S[tr_tx]=$((S[tr_tx] + dtx))
    S[tot_rx]=$((${S[tot_rx]:-0} + drx)) S[tot_tx]=$((${S[tot_tx]:-0} + dtx))
  fi
  S[tr_dev]=$dev S[tr_lrx]=$rx S[tr_ltx]=$tx
  if [[ -s $STATE/traffic-calibrate ]]; then
    S[tr_base]=$(($(<"$STATE/traffic-calibrate") - $(tr_raw)))
    rm -f "$STATE/traffic-calibrate"
  fi
}

chk_traffic() {
  ((${TG_QUOTA_GB:-0} > 0)) || return 0
  tr_update || return 0
  local used quota pct lvl=0
  used=$(tr_used) quota=$((TG_QUOTA_GB * 1000000000))
  pct=$((used * 100 / quota))
  if ((pct >= 100)); then lvl=100; elif ((pct >= 95)); then lvl=95; elif ((pct >= 80)); then lvl=80; fi
  if ((lvl > ${S[tr_lvl]:-0})); then
    send "$( ((lvl >= 100)) && echo 🔴 || echo 🟠) 流量已用 $pct% · $(host)
--
📦 本期　$(fmt_gb "$used") / ${TG_QUOTA_GB} GB
🔄 重置　$(tr_reset_date)
--
🕐 $(fmt_time "$NOW")" && S[tr_lvl]=$lvl
  fi
}

# 证书：每天查一次，剩余不足 14 天提醒（certbot 本应自动续期，提醒即续期失败）
chk_certs() {
  ((NOW - ${S[cert_ts]:-0} >= 86400)) || return 0
  S[cert_ts]=$NOW
  local f name end endts left key
  for f in /etc/letsencrypt/live/*/fullchain.pem; do
    [[ -r $f ]] || continue
    name=${f%/fullchain.pem}; name=${name##*/}
    end=$(openssl x509 -enddate -noout -in "$f" 2>/dev/null | cut -d= -f2)
    endts=$(date -d "$end" +%s 2>/dev/null) || continue
    left=$(((endts - NOW) / 86400))
    key="cert_${name//[^A-Za-z0-9]/_}"
    if ((left < 14)) && [[ ${S[$key]:-} != "$endts" ]]; then
      send "🟠 证书即将过期 · $(host)
--
🔒 \`$name\`
⏳ 剩 $left 天（$(fmt_time "$endts" | head -n 1) 到期）
--
💡 certbot 自动续期可能失败，检查：
\`certbot renew --dry-run\`
--
🕐 $(fmt_time "$NOW")" && S[$key]=$endts
    fi
  done
}

# ---------- 3x-ui 代理用户滥用监控（只告警） ----------
# 每次检查读 Xray 访问日志里上次之后新增的部分，按用户（客户端 email）统计；流量取 3x-ui 的 client_traffics。
# 另外每小时把这一小时的日志再整体看一遍，抓每 5 分钟都不到阈值的慢速扫描 / 分散共享。
# 3x-ui 每天清空访问日志、超过 64 MB 时截断：文件变小或 inode 变了就从头读。
readonly XR_COOL=21600      # 同一用户同一类告警 6 小时内只推一次
readonly XR_MAXREAD=33554432  # 单次最多读 32 MB（定时器停过很久时只看最近的）
readonly XR_HOUR=3600       # 累计检查的间隔
readonly XR_STALE=900       # 距上次检查超过这么久算停过
# sing-box 前置：给不兼容新版 REALITY 的 sing-box 客户端用，解开后从本机转给 Xray，
# Xray 日志里来源全是 127.0.0.1，真实来源 IP 从这个服务的 journal（info 级）里取
readonly XR_SB_UNIT=sing-box-xui

# xr_key 用户 变量名：状态键用的名字。纯 ASCII 原样；含中文等字符时加校验值，免得「张三」「李四」都成 __
xr_key() {
  local _s=${1//[^A-Za-z0-9_.@-]/_} _h=0 _i _c
  if [[ $_s != "$1" ]]; then
    for ((_i = 0; _i < ${#1}; _i++)); do printf -v _c '%d' "'${1:_i:1}"; _h=$(((_h * 31 + _c) % 4294967291)); done
    _s+="~$_h"
  fi
  printf -v "$2" '%s' "$_s"
}
xr_skip() { [[ " ${XR_SKIP:-} " == *" $1 "* ]]; }

# 不监控的用户：配置里的名单 + 3x-ui 里备注含 #self 的客户端（每次检查现查，面板里改了立即生效）
xr_skip_list() {
  local self=""
  [[ -r ${XUI_DB:-} ]] && self=$(sqlite3 -readonly -cmd '.timeout 5000' "$XUI_DB" \
    "SELECT email FROM clients WHERE comment LIKE '%#self%';" 2>/dev/null | paste -sd' ')
  printf '%s\n' ${TG_XR_SKIP:-} $self | sort -u | paste -sd' '
}
# 日志时段（Xray 按服务器本地时间写日志）换成第一个显示时区
xr_win() {
  local a b z=${TG_TZ%% *}
  z=${z:-UTC}
  [[ -n $1 ]] && a=$(date -d "${1//\//-}" +%s 2>/dev/null) && b=$(date -d "${2//\//-}" +%s 2>/dev/null) || return 0
  printf '⏱ 日志时段　%s ~ %s %s\n' "$(TZ=$z date -d "@$a" +%T)" "$(TZ=$z date -d "@$b" +%T)" "${z##*/}"
}
xr_cooling() { local k; xr_key "$1" k; ((NOW - ${S[xra_${2}_$k]:-0} < XR_COOL)); }
# xr_due 用户 类型：没在冷却，且本次检查还没报过（5m 和 1h 同时超标只报一次）
xr_due() { [[ " ${kinds[$1]:-} " != *" $2 "* ]] && ! xr_cooling "$1" "$2"; }
# xr_hit 值 阈值：阈值 0 表示不查这一项
xr_hit() { [[ $1 =~ ^[0-9]{1,12}$ && $2 =~ ^[0-9]{1,12}$ ]] && ((10#$2 > 0 && 10#$1 >= 10#$2)); }

# xr_range <状态前缀>：算出该前缀上次读到之后新增的日志范围（XR_FROM 起 XR_LEN 字节）；
# 首次只记下位置，不回看旧日志。必须在当前 shell 里调用（要更新状态），不能放进管道 / 进程替换
xr_range() {
  local p=$1 log=${TG_XR_LOG:-} size ino pino poff
  pino=${S[${p}_ino]:-} poff=${S[${p}_off]:-}
  XR_FROM=0 XR_LEN=0
  [[ -n $log && -r $log ]] || return 0
  read -r size ino < <(stat -c '%s %i' "$log" 2>/dev/null) || return 0
  [[ $size =~ ^[0-9]+$ ]] || return 0
  S[${p}_off]=$size S[${p}_ino]=$ino
  [[ -n $poff ]] || return 0
  [[ $pino == "$ino" ]] && ((size >= poff)) || poff=0
  ((size - poff > XR_MAXREAD)) && poff=$((size - XR_MAXREAD))
  XR_FROM=$poff XR_LEN=$((size - poff))
}

# sing-box 前置在 [起始, NOW] 内的来源，每个连接输出一行：@sb 用户 源IP
# 日志里同一连接 id 先有 "inbound connection from 源:端口"，认证后才有 "[用户] inbound connection to"（UDP 为 "inbound packet connection to"）
xr_sb_src() {
  command -v journalctl >/dev/null || return 0
  journalctl -q -u "$XR_SB_UNIT" --since "@$1" --until "@$NOW" -o cat --no-pager 2>/dev/null | awk '
    { gsub(/\033\[[0-9;]*m/, "")
      if (!match($0, /\[[0-9]+ /)) next
      id = substr($0, RSTART + 1, RLENGTH - 2)
      if ((i = index($0, ": inbound connection from "))) {
        s = substr($0, i + 26); sub(/[ \t\r]+$/, "", s); sub(/:[0-9]+$/, "", s); gsub(/[\[\]]/, "", s)
        SRC[id] = s; next
      }
      if (match($0, /\] inbound (packet )?connection to /) && (id in SRC)) {
        u = substr($0, 1, RSTART - 1); sub(/^.*: \[/, "", u)
        if (u != "") print "@sb", u, SRC[id]
        delete SRC[id]
      } }'
}

# 访问日志行：<时间> from [tcp:]源IP:端口 accepted|rejected tcp:目标:端口 [入站 >>|->|==> 出站] email: 用户
# 另有 xr_sb_src 的 "@sb 用户 源IP" 行，只计来源；本机来源（sing-box 转进来的）不计。
# 目标在 TG_XR_TRUST 里的连接也只计来源。
# 来源网段：IPv4 取 /16、IPv6 取 /32——同一人换网 / 代理池轮换出口通常仍在同一网段，几个人分享则落在不同网段。
# 每个用户输出一行，\037 分隔（空字段不会像 Tab 那样被 read 合并）：
#   用户 连接数 来源IP数 来源网段数 目标端口数 目标IP数 被拦次数 常见端口 被拦端口 被拦示例
#   单目标最多端口数 该目标 单端口最多主机数（不含 80/443） 该端口
#   单目标连接次数（80/443/53/853 折算成 1/5） 该目标 实际次数 主要来源 首条时间 末条时间
xr_scan() {
  local trust=${TG_XR_TRUST:-}
  awk -v skip=" ${XR_SKIP:-} " -v trust=" ${trust,,} " -v mode="${1:-5m}" '
    # 按次数取前 lim 个：键表 kl[e, 1..nk[e]]，次数 cnt[e, 键]
    function top(e, cnt, nk, kl, lim,   p, best, bv, out, n, i, used) {
      out = ""
      for (n = 0; n < lim; n++) {
        best = ""; bv = 0
        for (i = 1; i <= nk[e]; i++) {
          p = kl[e, i]
          if (((e, p) in cnt) && cnt[e, p] > bv && !((e, p) in used)) { best = p; bv = cnt[e, p] }
        }
        if (best == "") break
        used[e, best] = 1
        out = out (out == "" ? "" : " ") best "×" bv
      }
      return out
    }
    function netof(s,   a) {
      if (index(s, ":")) { split(s, a, ":"); return a[1] ":" a[2] }
      split(s, a, "."); return a[1] "." a[2]
    }
    function user(e) { if (!(e in N)) { U[++nu] = e; N[e] = 0 } }
    function addsrc(e, s,   k) {
      sub(/^::ffff:/, "", s)
      if (s == "" || s ~ /^(127\.|::1$)/) return
      if (!((e, s) in SC)) { NS[e]++; SL[e, NS[e]] = s }
      SC[e, s]++
      # IPv4、IPv6 网段分开计，取较大者：同一人双栈不会算成两倍
      k = netof(s)
      if (!((e, k) in SN)) {
        SN[e, k] = 1
        if (index(k, ":")) { if (++N6[e] > NN[e]) NN[e] = N6[e] } else if (++N4[e] > NN[e]) NN[e] = N4[e]
      }
    }
    BEGIN { n = split("80 443 53 853 123 3478 5222 5223 5228 19302 27015", a, " "); for (i = 1; i <= n; i++) COMMON[a[i]] = 1 }
    $1 == "@sb" {
      if ($2 == "" || index(skip, " " $2 " ")) next
      user($2); addsrc($2, $3); next
    }
    {
      i = index($0, " email: "); if (!i) next
      e = substr($0, i + 8); sub(/[ \t\r].*$/, "", e)
      if (e == "" || index(skip, " " e " ")) next
      for (f = 1; f < NF; f++) if ($f == "from") break
      if (f + 3 > NF) next
      src = $(f + 1); st = $(f + 2); dst = $(f + 3)
      sub(/^(tcp|udp):/, "", src); sub(/:[0-9]+$/, "", src); gsub(/[\[\]]/, "", src)
      sub(/^(tcp|udp):/, "", dst)
      port = dst; sub(/^.*:/, "", port)
      host = dst; sub(/:[0-9]+$/, "", host); gsub(/[\[\]]/, "", host)
      # 出站 tag：目标后面的 [入站 >> 出站]（按字段取，来源是 [IPv6]:端口 时不会认错）
      out = ""
      if ($(f + 4) ~ /^\[/) { for (g = f + 4; g < NF && $g !~ /\]$/; g++); out = $g; gsub(/[\[\]]/, "", out) }
      user(e); N[e]++
      addsrc(e, src)
      if (index(trust, " " tolower(host) " ")) next   # 信任的目标（如用户自己的落地代理）只计来源
      # 1h 只看个数类指标，次数类的计数省掉
      if (mode != "1h") {
        if (!((e, port) in PC)) { NP[e]++; KL[e, NP[e]] = port }
        PC[e, port]++
        # 单目标高频连接（暴力破解 / 刷接口 / 攻击）；网页、DNS 端口正常也会连很多次，按 1/5 折算
        k = ++CC[e, host, port]; w = (port == 80 || port == 443 || port == 53 || port == 853) ? 5 : 1
        if (int(k / w) > BF[e]) { BF[e] = int(k / w); BT[e] = host ":" port; BN[e] = k }
      }
      if (host ~ /^[0-9.]+$/ || host ~ /:/) {
        if (!((e, host) in HS)) { HS[e, host] = 1; NH[e]++ }
        # 单目标多端口（纵向扫描，不计 49152 以上的临时端口：语音 / TURN 会连一串）
        # 同一端口扫多台主机（横向扫描，不计网页、DNS、NTP、STUN、推送、Steam 服务器列表这类本来就连很多台的端口）
        if (!((e, host, port) in HP)) {
          HP[e, host, port] = 1
          if (port + 0 < 49152 && ++VP[e, host] > VM[e]) { VM[e] = VP[e, host]; VT[e] = host }
          if (!(port in COMMON) && ++SP[e, port] > SM[e]) { SM[e] = SP[e, port]; ST[e] = port }
        }
      }
      t = $1 " " substr($2, 1, 8); if (!(e in TF)) TF[e] = t; TL[e] = t
      if (st == "rejected" || out == "blocked") { NB[e]++; BC[e, port]++; if (!(e in BX)) BX[e] = dst }
    }
    END {
      for (j = 1; j <= nu; j++) {
        e = U[j]
        printf "%s\037%d\037%d\037%d\037%d\037%d\037%d\037%s\037%s\037%s\037%d\037%s\037%d\037%s\037%d\037%s\037%d\037%s\037%s\037%s\n",
          e, N[e], NS[e], NN[e], NP[e], NH[e], NB[e], top(e, PC, NP, KL, 5), top(e, BC, NP, KL, 5), BX[e],
          VM[e], VT[e], SM[e], ST[e], BF[e], BT[e], BN[e], top(e, SC, NS, SL, 3), TF[e], TL[e]
      }
    }'
}

# xr_eval 5m|1h：读 xr_scan 的输出，把告警写进调用方（chk_xray）的 msg / kinds / srcs。
# 1h 只看「个数」类指标（单目标端口、单端口主机、来源网段），次数类指标按小时累计会误报
# 告警块里用：本用户第一次需要时才算日志时段
xr_win_once() { [[ -n $win ]] || { win=$(xr_win "$tf" "$tl"); [[ -n $win ]] && win+=$'\n'; }; }
xr_eval() {
  local mode=$1 e n ns nn np nh nb tp bp bx vm vt sm sp bf bt bn sx tf tl win tag=""
  [[ $mode == 1h ]] && tag="（1 小时累计）"
  while IFS=$'\037' read -r e n ns nn np nh nb tp bp bx vm vt sm sp bf bt bn sx tf tl; do
    [[ -n $e && $n =~ ^[0-9]+$ ]] || continue
    [[ -n $sx && -z ${srcs[$e]:-} ]] && srcs[$e]=$sx
    win=""   # 日志时段要 fork date，真要告警时才算
    if xr_hit "$vm" "${TG_XR_VPORTS:-20}" && xr_due "$e" vscan; then
      xr_win_once
      msg[$e]+="## 🎯 单目标多端口探测$tag
🖥 目标　\`$vt\` · $vm 个端口
$win--
"; kinds[$e]+=" vscan"
    fi
    if xr_hit "$sm" "${TG_XR_SWEEP:-50}" && xr_due "$e" sweep; then
      xr_win_once
      msg[$e]+="## 📡 同端口扫多台主机$tag
🔌 端口　\`$sp\` · $sm 个 IP
$win--
"; kinds[$e]+=" sweep"
    fi
    if xr_hit "$nn" "${TG_XR_SRC:-4}" && xr_due "$e" src; then
      xr_win_once
      msg[$e]+="## 👥 来源 $nn 个网段（$ns 个 IP）$tag
💬 链接可能被分享 / 转卖
$win--
"; kinds[$e]+=" src"
    fi
    [[ $mode == 1h ]] && continue
    if xr_hit "$bf" "${TG_XR_BRUTE:-200}" && xr_due "$e" brute; then
      xr_win_once
      msg[$e]+="## 🔨 单目标高频连接
🎯 目标　\`$bt\` · $bn 次
💬 疑似暴力破解 / 刷接口 / 攻击
$win--
"; kinds[$e]+=" brute"
    fi
    # 已按单目标 / 单端口报过的，不再重复报总量
    if ! xr_hit "$vm" "${TG_XR_VPORTS:-20}" && ! xr_hit "$sm" "${TG_XR_SWEEP:-50}" &&
      { xr_hit "$nh" "${TG_XR_DST:-300}" || xr_hit "$np" "${TG_XR_PORTS:-100}"; } && xr_due "$e" scan; then
      xr_win_once
      msg[$e]+="## 🔍 疑似扫描
🔗 $n 个连接 · $nh 个目标 IP · $np 个端口
🎯 常见端口　\`$tp\`
$win--
"; kinds[$e]+=" scan"
    fi
    if xr_hit "$nb" "${TG_XR_BLOCK:-20}" && xr_due "$e" block; then
      xr_win_once
      msg[$e]+="## ⛔ 撞到拦截规则 $nb 次
🧱 BT / 邮件端口 / 内网等
🎯 端口　\`$bp\`
📝 例　\`$bx\`
$win--
"; kinds[$e]+=" block"
    fi
  done
}

# xr_sb_since <状态前缀> <默认回看秒数>：设置 SB_FROM（sing-box 前置没在跑则为空）
xr_sb_since() {
  SB_FROM=""
  systemctl is-active -q "$XR_SB_UNIT" 2>/dev/null || return 0
  SB_FROM=${S[${1}_sbts]:-$((NOW - $2))}
  ((NOW - SB_FROM > 86400)) && SB_FROM=$((NOW - 86400))
  S[${1}_sbts]=$NOW
}
# 输出 xr_range / xr_sb_since 算好的范围：访问日志 + sing-box 来源行（交给 xr_scan）
xr_feed() {
  ((XR_LEN > 0)) && tail -c +$((XR_FROM + 1)) "$TG_XR_LOG" 2>/dev/null | head -c "$XR_LEN"
  [[ -n $SB_FROM ]] && { echo; xr_sb_src "$SB_FROM"; }
}

chk_xray() {
  local -A msg=() kinds=() srcs=()
  local e used last k t mins head XR_FROM XR_LEN XR_SKIP SB_FROM
  XR_SKIP=$(xr_skip_list)
  # 停过（监控关过、定时器停过、等锁跳过）：积压的日志 / 流量不能按 5 分钟算，本次只把位置和基准挪到现在
  local stale=0
  [[ -n ${S[xr_tts]:-} ]] && ((NOW - S[xr_tts] > XR_STALE)) && stale=1
  xr_range xr; xr_sb_since xr 300
  ((stale)) || xr_eval 5m < <(xr_feed | xr_scan 5m)
  if ((stale || NOW - ${S[xrh_ts]:-0} >= XR_HOUR)); then
    S[xrh_ts]=$NOW
    xr_range xrh; xr_sb_since xrh "$XR_HOUR"
    ((stale)) || xr_eval 1h < <(xr_feed | xr_scan 1h)
  fi

  S[xr_tts]=$NOW
  # 流量：与上次检查比的增量（3x-ui 重置流量后变小，只更新基准）。基准单独记时间：
  # 流量项关过 / 数据库读不到过，期间的累计不能当成这几分钟的
  local -A seen=()
  local tstale=0
  if ((10#${TG_XR_GB:-0} > 0)) && [[ -r ${XUI_DB:-} ]]; then
    ((stale || NOW - ${S[xr_gts]:-0} > XR_STALE)) && tstale=1
    mins=$(((NOW - ${S[xr_gts]:-$((NOW - 300))}) / 60)); ((mins < 1)) && mins=1
    S[xr_gts]=$NOW
    while IFS=$'\t' read -r e used; do
      [[ -n $e && $used =~ ^[0-9]+$ ]] || continue
      xr_key "$e" k; k=xrt_$k; last=${S[$k]:-}; seen[$k]=1
      S[$k]=$used   # 不监控的用户也更新基准，移出名单后不会把期间的流量算成一次
      ((tstale)) && continue
      xr_skip "$e" && continue
      [[ -n $last ]] && ((used >= last && used - last >= 10#$TG_XR_GB * 1000000000)) || continue
      xr_cooling "$e" gb && continue
      msg[$e]+="## 📈 流量异常
📦 $mins 分钟内 $(fmt_gb $((used - last)))
--
"; kinds[$e]+=" gb"
    done < <(sqlite3 -readonly -cmd '.timeout 5000' -separator $'\t' "$XUI_DB" \
      'SELECT email, COALESCE(up, 0) + COALESCE(down, 0) FROM client_traffics;' 2>/dev/null)
  fi

  for e in "${!msg[@]}"; do
    head="👤 用户　\`$e\`"
    [[ -n ${srcs[$e]:-} ]] && head+="
📍 来源　\`${srcs[$e]}\`"
    send "⚠️ 代理用户异常 · $(host)
--
$head
--
${msg[$e]}🕐 $(fmt_time "$NOW")"; t=$?
    ((t == 0)) || { ((t == 22)) && continue; break; }   # 网络不通：剩下的这次不再试
    xr_key "$e" k
    for t in ${kinds[$e]}; do S[xra_${t}_$k]=$NOW; done
  done
  # 过了冷却的告警时间、已删除客户端的流量基准不再保留
  for k in "${!S[@]}"; do
    case $k in
      xra_*) ((NOW - ${S[$k]:-0} >= XR_COOL)) && unset "S[$k]" ;;
      xrt_*) ((${#seen[@]})) && [[ -z ${seen[$k]:-} ]] && unset "S[$k]" ;;
    esac
  done
}

# ---------- 租用 IPv6 监控 ----------
# 监控对象：本机上带源地址路由（ip -6 rule from 地址）的 /128 地址，商家租用的出口 IP 一般这样配置（v6_addrs）。
#   地址变了：连续 2 次检查结果一致才报（商家程序同步时会短暂抖动）
#   出网：每个地址 1 个小 ping（约 120 字节），不通再用 HTTP 试一次（ICMP 可能被挡）；连续 TG_V6_FAIL 次失败才报
#   x-ui 出站 sendThrough 绑的 IPv6 不在本机上（地址换了，出站就发不出去）
readonly V6_PROBE=2606:4700:4700::1111

v6_probe() {  # v6_probe [源地址]
  ping -6 -c1 -W3 -s8 ${1:+-I "$1"} "$V6_PROBE" &>/dev/null && return 0
  curl -s -o /dev/null --connect-timeout 5 -m 8 ${1:+--interface "$1"} "http://[$V6_PROBE]/" 2>/dev/null
}
# v6_minus "A" "B"：A 里有、B 里没有的词，每行一个
v6_minus() { awk -v b=" $2 " '{for (i = 1; i <= NF; i++) if (!index(b, " " $i " ")) print $i}' <<<"$1"; }
# x-ui 出站绑定的 IPv6：每行「tag@地址」
v6_binds() {
  [[ -r ${XUI_DB:-} ]] && command -v sqlite3 >/dev/null || return 0
  sqlite3 -readonly -cmd '.timeout 5000' "$XUI_DB" "SELECT json_extract(o.value, '\$.tag') || '@' || json_extract(o.value, '\$.sendThrough')
    FROM settings s, json_each(s.value, '\$.outbounds') o WHERE s.key = 'xrayTemplateConfig' AND json_valid(s.value)
    AND json_extract(o.value, '\$.sendThrough') LIKE '%:%';" 2>/dev/null
}

chk_v6() {
  local cur all a k n fail=${TG_V6_FAIL:-3} lines bad="" up="" miss="" b gone back nat
  cur=$(v6_addrs | paste -sd' ')
  # 1. 地址变化
  if [[ -z ${S[v6_set]+x} ]]; then
    S[v6_set]=$cur
  elif [[ $cur == "${S[v6_set]}" ]]; then
    unset "S[v6_pend]"
  elif [[ ${S[v6_pend]:-} != "#$cur" ]]; then
    S[v6_pend]="#$cur"
  else
    lines=""
    for a in $(v6_minus "${S[v6_set]}" "$cur"); do lines+="➖ \`$a\`"$'\n'; done
    for a in $(v6_minus "$cur" "${S[v6_set]}"); do lines+="➕ \`$a\`"$'\n'; done
    send "🔄 租用 IPv6 变化 · $(host)
--
${lines}📦 现有 $(wc -w <<<"$cur") 个
--
🕐 $(fmt_time "$NOW")" && { S[v6_set]=$cur; unset "S[v6_pend]"; }
  fi
  # 2. 出网（0 = 不探测）
  if ((fail > 0)); then
    for a in $cur; do
      k=${a//:/_}
      if v6_probe "$a"; then
        S[v6f_$k]=0
        [[ -n ${S[v6d_$k]:-} ]] && up+="$a "
      else
        n=$((${S[v6f_$k]:-0} + 1)); S[v6f_$k]=$n
        ((n >= fail)) && [[ -z ${S[v6d_$k]:-} ]] && bad+="$a "
      fi
    done
    if [[ -n $bad ]]; then
      v6_probe && nat="正常" || nat="也不通"
      lines=""; for a in $bad; do lines+="🌐 \`$a\`"$'\n'; done
      send "🔴 租用 IPv6 出不了网 · $(host)
--
${lines}❌ 连续 $fail 次探测失败
🏠 原生 IPv6 $nat
--
🕐 $(fmt_time "$NOW")" && for a in $bad; do S[v6d_${a//:/_}]=$((NOW - (fail - 1) * 300)); done
    fi
    if [[ -n $up ]]; then
      lines=""; for a in $up; do lines+="🌐 \`$a\`　中断约 $(fmt_dur $((NOW - S[v6d_${a//:/_}])))"$'\n'; done
      send "✅ 租用 IPv6 恢复出网 · $(host)
--
${lines%$'\n'}
--
🕐 $(fmt_time "$NOW")" && for a in $up; do unset "S[v6d_${a//:/_}]"; done
    fi
  fi
  # 地址已不在（变化里报过）或不探测了：清掉计数
  for k in "${!S[@]}"; do
    [[ $k == v6[fd]_* ]] || continue
    a=${k#v6?_}; a=${a//_/:}
    ((fail > 0)) && [[ " $cur " == *" $a "* ]] || unset "S[$k]"
  done
  # 3. x-ui 出站绑定
  all=" $(ip -6 -o addr show scope global 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}' | paste -sd' ') "
  for b in $(v6_binds); do [[ $all == *" ${b#*@} "* ]] || miss+="$b "; done
  miss=${miss% }
  if [[ $miss != "${S[v6_miss]:-}" ]]; then
    gone=$(v6_minus "$miss" "${S[v6_miss]:-}") back=$(v6_minus "${S[v6_miss]:-}" "$miss") lines=""
    for b in $gone; do lines+="❌ \`${b%%@*}\` → \`${b#*@}\` 不在本机"$'\n'; done
    for b in $back; do lines+="✅ \`${b%%@*}\` 已恢复"$'\n'; done
    send "$([[ -n $gone ]] && echo "🟠 x-ui 出站绑定失效" || echo "✅ x-ui 出站绑定恢复") · $(host)
--
${lines%$'\n'}
--
🕐 $(fmt_time "$NOW")" && S[v6_miss]=$miss
  fi
}

# 定时器入口：开了告警就全查；只开每日摘要时只累计流量
check() {
  NOW=$(date +%s)
  st_load
  if [[ ${TG_ALERT:-0} == 1 ]]; then
    chk_services
    chk_disk
    chk_mem
    if ((${TG_QUOTA_GB:-0} > 0)); then chk_traffic; elif tr_on; then tr_update; fi
    chk_certs
  elif tr_on; then
    tr_update
  fi
  [[ ${TG_XR:-0} == 1 ]] && chk_xray
  [[ ${TG_V6:-0} == 1 ]] && chk_v6
  st_save
}

# ---------- 每日摘要（静音推送） ----------
daily() {
  NOW=$(date +%s)
  st_load
  tr_on && tr_update
  local up l1 l5 l15 mt ma st sf j fails oks nf nfi nok okips cur tot apt upd sec uu nuu svc certs msg
  local f name end left
  up=$(cut -d. -f1 /proc/uptime)
  read -r l1 l5 l15 _ </proc/loadavg
  read -r mt ma st sf < <(awk '/^MemTotal:/ {t = $2} /^MemAvailable:/ {a = $2} /^SwapTotal:/ {s = $2} /^SwapFree:/ {f = $2}
                               END {print t, a, s, f}' /proc/meminfo)
  msg="📋 每日摘要 · $(host)
--
## 🖥 系统
⏱ 运行　$(fmt_dur "$up")
📈 负载　$l1 / $l5 / $l15（$(nproc) 核）
🧠 内存　$(((mt - ma) / 1024)) / $((mt / 1024)) MB（$(((mt - ma) * 100 / mt))%）$( ((st > 0)) && echo " · Swap $(((st - sf) / 1024)) / $((st / 1024)) MB")
$(df -P -l -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null |
    awk 'NR > 1 {printf "💽 磁盘　%s %s（剩 %.1f GB）\n", $6, $5, $4 * 1024 / 1e9}')"

  # 流量：两次摘要之间 + 本期累计
  if tr_on && [[ -n ${S[tr_period]:-} ]]; then
    msg+="
--
## 🌐 流量"
    if [[ -n ${S[d_tot_rx]:-} ]]; then
      msg+="
⬇️ 入　$(fmt_gb $((S[tot_rx] - S[d_tot_rx])))　⬆️ 出　$(fmt_gb $((S[tot_tx] - S[d_tot_tx])))（自上次摘要）"
    else
      msg+="
🆕 从本次起统计每日用量"
    fi
    if ((${TG_QUOTA_GB:-0} > 0)); then
      msg+="
📅 本期　$(fmt_gb "$(tr_used)") / ${TG_QUOTA_GB} GB（$(($(tr_used) * 100 / (TG_QUOTA_GB * 1000000000)))%）
🔄 重置　$(tr_reset_date)"
    else
      msg+="
📅 本月　$(fmt_gb "$(tr_used)")"
    fi
  fi

  # SSH：近 24 小时失败 / 成功
  j=$(ssh_log 86400 | cut -d' ' -f2-)
  fails=$(awk '/Invalid user / || /Connection closed by authenticating user / ||
               (/Failed password for / && !/for invalid user/) {
                 for (i = 2; i <= NF; i++) if ($i == "port") {print $(i - 1); break}}' <<<"$j")
  oks=$(awk '/^Accepted / {for (i = 1; i <= NF; i++) if ($i == "from") {print $(i + 1); break}}' <<<"$j")
  nf=$(grep -c . <<<"$fails"); nfi=$(sort -u <<<"$fails" | grep -c .)
  nok=$(grep -c . <<<"$oks")
  okips=$(sort <<<"$oks" | uniq -c | sort -rn | head -n 3 | awk '{printf "　▫️ `%s` × %s\n", $2, $1}')
  msg+="
--
## 🔐 安全（24 小时）
$( ((nf)) && echo "🚫" || echo "✅") SSH 失败　$nf 次（$nfi 个 IP）
🔑 SSH 登录　$nok 次${okips:+
$okips}"

  # Fail2ban：当前封禁，及两次摘要之间新增（Total banned 在 fail2ban 重启后归零）
  if fail2ban-client ping &>/dev/null; then
    read -r cur tot < <(fail2ban-client status sshd 2>/dev/null |
      awk -F: '/Currently banned/ {c = $2 + 0} /Total banned/ {t = $2 + 0} END {print c + 0, t + 0}')
    msg+="
🛡 Fail2ban　封禁 $cur 个$([[ -n ${S[d_f2b]:-} ]] && echo "，新增 $((tot >= S[d_f2b] ? tot - S[d_f2b] : tot)) 个")"
  fi

  # 更新：待装（安全更新）、是否需重启、近 24 小时自动更新装了什么
  if ((IS_ALPINE)); then
    # 待装：本地索引里比已装版本新的包（索引由每天的自动更新刷新）；自动更新日志按 "== 时间" 分段
    upd=$(apk version -l '<' 2>/dev/null | tail -n +2 | grep -c .)
    uu=$(awk -v s="$(date -d "@$((NOW - 86400))" '+%F %T')" '/^== / {t = $2 " " $3; next}
           t >= s && / Upgrading / {for (i = 1; i <= NF; i++) if ($i == "Upgrading") {print $(i + 1); break}}' \
           /var/log/server-harden-apk.log 2>/dev/null | sort -u | grep .)
  else
    apt=$(apt-get -s -o Debug::NoLocking=1 upgrade 2>/dev/null | grep '^Inst ')
    upd=$(grep -c . <<<"$apt"); sec=$(grep -ci 'security' <<<"$apt")
    uu=$(awk -v s="$(date -d "@$((NOW - 86400))" '+%F %T')" 'substr($0, 1, 19) >= s && /Packages that will be upgraded:/ {
           sub(/.*upgraded: /, ""); print}' /var/log/unattended-upgrades/unattended-upgrades.log 2>/dev/null | tr ' ' '\n' | sort -u | grep .)
  fi
  nuu=$(grep -c . <<<"$uu")
  msg+="
--
## 📦 更新
⏳ 待装　$upd 个$( ((IS_ALPINE)) || echo "（安全 $sec 个）")"
  ((nuu)) && msg+="
🤖 已自动安装 $nuu 个
　▫️ $(head -n 6 <<<"$uu" | paste -sd' ')$( ((nuu > 6)) && echo " 等")"
  [[ -f /var/run/reboot-required ]] && msg+="
⚠️ 需要重启生效$( [[ -s /var/run/reboot-required.pkgs ]] && echo "（$(sort -u /var/run/reboot-required.pkgs | head -n 3 | paste -sd' ')）")"

  # 服务与证书
  svc=$(svc_list | awk -F'|' '{printf "%s %s\n", ($2 == "active" ? "✅" : "❌"), $1 ($2 == "active" ? "" : "（" $2 "）")}')
  certs=""
  for f in /etc/letsencrypt/live/*/fullchain.pem; do
    [[ -r $f ]] || continue
    name=${f%/fullchain.pem}; name=${name##*/}
    end=$(openssl x509 -enddate -noout -in "$f" 2>/dev/null | cut -d= -f2)
    left=$((($(date -d "$end" +%s 2>/dev/null || echo "$NOW") - NOW) / 86400))
    certs+="${certs:+$'\n'}$( ((left < 14)) && echo "⚠️" || echo "🔒") \`$name\` 剩 $left 天"
  done
  if [[ -n $svc || -n $certs ]]; then
    msg+="
--"
    [[ -n $svc ]] && msg+="
## ⚙️ 服务
$svc"
    [[ -n $certs ]] && msg+="
## 📜 证书
$certs"
  fi

  msg+="
--
🕐 $(fmt_time "$NOW")"
  local rc=1
  if send "$msg" silent; then
    rc=0 S[d_tot_rx]=${S[tot_rx]:-0} S[d_tot_tx]=${S[tot_tx]:-0}
    [[ -n ${tot:-} ]] && S[d_f2b]=$tot
  fi
  st_save
  return $rc
}

status() {
  st_load
  NOW=$(date +%s)
  echo "监控的服务（已启用的）："
  svc_list | awk -F'|' '{printf "  %-20s %s\n", $1, $2}'
  if tr_on; then
    if [[ -n ${S[tr_period]:-} ]]; then
      echo "本期流量（${S[tr_period]} 起，$(tr_reset_date) 重置，网卡 ${S[tr_dev]:-?}）："
      echo "  计费用量 $(fmt_gb "$(tr_used)")$( ((${TG_QUOTA_GB:-0} > 0)) && echo " / ${TG_QUOTA_GB} GB")（入站 $(fmt_gb "${S[tr_rx]:-0}")，出站 $(fmt_gb "${S[tr_tx]:-0}")）"
    else
      echo "流量：尚未开始统计（定时器首次运行后开始）"
    fi
  fi
  if [[ ${TG_XR:-0} == 1 ]]; then
    echo "代理用户监控：访问日志 ${TG_XR_LOG:-?}（$( [[ -r ${TG_XR_LOG:-} ]] && du -h "$TG_XR_LOG" | cut -f1 || echo 不存在)）"
    local n v
    echo "  阈值（每次检查之间，0 为不查）："
    for n in "单目标端口 ${TG_XR_VPORTS:-20}" "单端口主机 ${TG_XR_SWEEP:-50}" "单目标连接 ${TG_XR_BRUTE:-200}" \
      "目标 IP ${TG_XR_DST:-300}" "目标端口 ${TG_XR_PORTS:-100}" "拦截 ${TG_XR_BLOCK:-20}" "来源网段 ${TG_XR_SRC:-4}" "流量 GB ${TG_XR_GB:-0}"; do
      v=${n##* }; ((10#$v > 0)) && echo "    ${n% *} ≥$v" || echo "    ${n% *} 关"
    done
    echo "  每小时另查一次累计：单目标端口、单端口主机、来源网段"
    local XR_SKIP
    XR_SKIP=$(xr_skip_list)
    echo "  不监控：${XR_SKIP:-无}（名单 + 备注含 #self 的客户端）"
    echo "  不监控的目标：${TG_XR_TRUST:-无}"
    if [[ -r ${TG_XR_LOG:-} ]]; then
      # sing-box 前置的真实来源：取同一时段（从这 2 万行的第一行起，最多 1 天）
      local first since="" from=""
      first=$(tail -n 20000 "$TG_XR_LOG" | head -n 1 | cut -c1-19)
      from=$(date -d "${first//\//-}" +%s 2>/dev/null) || from=""
      if systemctl is-active -q "$XR_SB_UNIT" 2>/dev/null; then
        since=${from:-$((NOW - 3600))}
        ((NOW - since > 86400)) && since=$((NOW - 86400))
      fi
      echo "  最近 2 万行${from:+（$(TZ=${TG_TZ%% *} date -d "@$from" '+%m-%d %H:%M') 起）}按用户统计（连接 / 来源网段 / 来源 IP / 端口 / 目标 IP / 被拦 / 单目标端口 / 单端口主机 / 单目标连接，网页端口按 1/5）："
      { tail -n 20000 "$TG_XR_LOG"; [[ -n $since ]] && { echo; xr_sb_src "$since"; }; } | xr_scan |
        awk -F'\037' '{printf "    %-20s %6d %3d %4d %5d %6d %5d %4d %4d %5d  %s\n", $1, $2, $4, $3, $5, $6, $7, $11, $13, $15, $8}'
    fi
  fi
  if [[ ${TG_V6:-0} == 1 ]]; then
    local a k
    echo "租用 IPv6（连续 ${TG_V6_FAIL:-3} 次出不了网才通知，0 为不探测）："
    for a in $(v6_addrs); do
      k=${a//:/_}
      echo "  $a　$([[ -n ${S[v6d_$k]:-} ]] && echo 不通 || echo "正常")$( ((${S[v6f_$k]:-0} > 0)) && echo "，连续失败 ${S[v6f_$k]} 次")"
    done
    [[ -n ${S[v6_miss]:-} ]] && echo "  x-ui 出站绑定失效：${S[v6_miss]}"
  fi
}

# ---------- 开机 / 关机 ----------
boot() {
  local up last bootts msg
  [[ -f $STATE/boot-skip ]] && { rm -f "$STATE/boot-skip"; return 0; }
  up=$(cut -d. -f1 /proc/uptime)
  ((up < 600)) || return 0
  bootts=$(($(date +%s) - up))
  if [[ -s $STATE/shutdown ]]; then
    last="✅ 正常关机 / 重启（$(fmt_time "$(<"$STATE/shutdown")" | head -n 1)）"
  else
    last="⚠️ 未记录到正常关机：可能断电、宿主机故障、内核崩溃或被商家强制重启"
  fi
  rm -f "$STATE/shutdown"
  msg="🟢 服务器已启动 · $(host)
--
## 🔁 上次关机
$last
🐧 内核　\`$(uname -r)\`
--
🕐 $(fmt_time "$bootts")"
  # 后台重试发送（网络可能还没完全就绪），不拖慢开机
  (for _ in {1..12}; do send "$msg" && exit 0; sleep 10; done) </dev/null &>/dev/null &
}

main() {
  case ${1:-} in
    login)
      # pam_exec 同步等待：立即转入后台，登录不受影响
      [[ ${PAM_TYPE:-} == open_session ]] || exit 0
      setsid "$0" login-bg </dev/null &>/dev/null &
      exit 0 ;;
    login-rc)
      # /etc/ssh/sshrc 调用（没有 PAM 的 sshd，如 Alpine）：ExposeAuthInfo 给出的认证信息文件
      # 会话结束即删除，先读出来再转后台；换成与 pam_exec 相同的变量
      local c=${SSH_CONNECTION:-}
      PAM_RHOST=${c%% *} PAM_USER=${USER:-$(id -un)} PAM_TTY=${SSH_TTY:-}
      SSH_AUTH_INFO_0=$(cat "${SSH_USER_AUTH:-/dev/null}" 2>/dev/null)
      export PAM_RHOST PAM_USER PAM_TTY SSH_AUTH_INFO_0
      setsid "$0" login-bg </dev/null &>/dev/null &
      exit 0 ;;
  esac
  [[ -r $CONF ]] || exit 0
  # shellcheck disable=SC1090
  . "$CONF"
  # 手改配置写错的数字按 0（不查）处理，不能让算术报错中止整次检查（状态就存不下来了）
  local v
  for v in TG_XR_DST TG_XR_PORTS TG_XR_BLOCK TG_XR_SRC TG_XR_GB TG_XR_VPORTS TG_XR_SWEEP TG_XR_BRUTE TG_QUOTA_GB TG_V6_FAIL; do
    [[ -z ${!v+x} ]] && continue
    if [[ ${!v} =~ ^[0-9]{1,12}$ ]]; then printf -v "$v" '%d' "$((10#${!v}))"; else printf -v "$v" 0; fi
  done
  : "${TG_TZ:=}"
  mkdir -p "$STATE"
  # check / daily 都读改写状态文件，同一分钟触发时互相覆盖：串行执行
  case ${1:-} in
    check|daily) if command -v flock >/dev/null; then exec 9>"$STATE/.lock"; flock -w 60 9 || exit 0; fi ;;
  esac
  case ${1:-} in
    login-bg) [[ ${TG_LOGIN:-1} == 1 ]] && login_bg ;;
    check) check ;;
    daily) daily ;;
    status) status ;;
    # msg loud|silent 标题 正文：给其它 v 组件（如规则库更新）发通知，统一加主机名、分隔线与时间
    msg) send "${3:-通知} · $(host)
--
${4:-}
--
🕐 $(fmt_time)" "$([[ ${2:-} == silent ]] && echo 1)" ;;
    boot) [[ ${TG_BOOT:-0} == 1 ]] && boot ;;
    shutdown) date +%s >"$STATE/shutdown" ;;
    test) send "🧪 测试消息 · $(host)
--
✅ Telegram 通知工作正常
--
🕐 $(fmt_time)" ;;
    *) echo "用法：$0 {check|daily|status|test}"; exit 1 ;;
  esac
}

[[ ${BASH_SOURCE[0]} == "$0" ]] && main "$@"
