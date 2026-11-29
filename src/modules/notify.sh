# ---------- 15. Telegram 通知 ----------
# 所有推送由 $NOTIFY_SCRIPT 完成，配置在 $NOTIFY_CONF：
#   SSH 登录：pam_exec 调用后立即转入后台，不拖慢登录；显示所用公钥备注、新来源 IP、密码登录告警；
#     同一来源 + 公钥的连续登录合并成一条（改写次数，不再响铃）
#   异常告警：systemd 定时器每 5 分钟跑一次（毫秒级，最低优先级，不写日志），状态变化才推送
#   开机通知：oneshot 单元，关机时记标记，开机时据此判断上次是否正常关机
#   每日摘要：定时器按第一个显示时区的固定时间静音推送（负载、流量、SSH、封禁、更新、服务、证书）
# 时间按 TG_TZ 显示，可设多个时区（不同用户看各自的时间）。
notify_enabled() { [[ -x $NOTIFY_SCRIPT && -s $NOTIFY_CONF ]]; }

# AI 巡检 / 备份：authorized_keys 里按备注识别的受限公钥，没有 shell
#   $NOTIFY_DG_KEY  只能执行「$NOTIFY_SCRIPT digest」，拿只读文本摘要（系统、服务、SSH、更新、变化、3x-ui 统计）
#   $NOTIFY_BK_KEY  只能执行「$NOTIFY_SCRIPT xui-backup」，导出 3x-ui 数据库（含密钥，只给自己的备份机）
readonly NOTIFY_DG_KEY=server-harden-digest NOTIFY_BK_KEY=server-harden-backup
notify_key_count() { grep -c " $1\$" "$AUTH_KEYS" 2>/dev/null || true; }
notify_key_del() { [[ -f $AUTH_KEYS ]] && sed -i "/ $1\$/d" "$AUTH_KEYS"; }
notify_dg_count() { notify_key_count "$NOTIFY_DG_KEY"; }
notify_bk_count() { notify_key_count "$NOTIFY_BK_KEY"; }
notify_dg_del() { notify_key_del "$NOTIFY_DG_KEY"; notify_key_del "$NOTIFY_BK_KEY"; }

# notify_key_add <备注> <子命令> <用途>
notify_key_add() {
  local tag=$1 cmd=$2 what=$3 line tmp type blob
  read -rp "${what}用公钥（一行，ssh-ed25519 开头）: " line
  line=$(sed -E 's/^[[:space:]]+|[[:space:]]+$//g; s/\r$//' <<<"$line")
  [[ $line == *"PRIVATE KEY"* ]] && { err "这是私钥！请重新生成密钥"; return 1; }
  read -r type blob _ < <(key_strip_opts <<<"$line")
  tmp=$(mktemp)
  printf '%s %s\n' "$type" "$blob" >"$tmp"
  if [[ -z $blob ]] || ! ssh-keygen -lf "$tmp" &>/dev/null; then
    rm -f "$tmp"; err "无效公钥"; return 1
  fi
  rm -f "$tmp"
  # sshd 按第一条匹配的公钥生效：同一把钥已作普通登录钥时限制无效
  if grep -qF "$blob" "$AUTH_KEYS" 2>/dev/null; then
    err "这把公钥已在 authorized_keys 里，请为${what}单独生成一把"; return 1
  fi
  fix_ssh_perms
  [[ -s $AUTH_KEYS && $(tail -c1 "$AUTH_KEYS" | od -An -c | tr -d ' ') != '\n' ]] && echo >>"$AUTH_KEYS"
  printf 'restrict,command="%s %s" %s %s %s\n' "$NOTIFY_SCRIPT" "$cmd" "$type" "$blob" "$tag" >>"$AUTH_KEYS"
  ok "已添加，这把钥只能执行：$cmd"
}

notify_dg_menu() {
  title "AI 巡检 / 备份"
  info "巡检公钥 $(notify_dg_count) 把：只读摘要"
  info "备份公钥 $(notify_bk_count) 把：导出 3x-ui 数据库"
  echo
  ui_item 1 "预览摘要"
  ui_item 2 "添加巡检公钥"
  ui_item 3 "删除巡检公钥"
  ui_item 4 "添加备份公钥"
  ui_item 5 "删除备份公钥"
  local c
  ui_prompt c
  case $c in
    1) DG_PREVIEW=1 "$NOTIFY_SCRIPT" digest 24 | ${PAGER:-less -R} ;;
    2) notify_key_add "$NOTIFY_DG_KEY" digest 巡检 ;;
    3) (($(notify_dg_count))) || { info "没有巡检公钥"; return; }
       confirm "删除全部 $(notify_dg_count) 把巡检公钥？" N && notify_key_del "$NOTIFY_DG_KEY" && ok "已删除" ;;
    4) notify_key_add "$NOTIFY_BK_KEY" xui-backup 备份 ;;
    5) (($(notify_bk_count))) || { info "没有备份公钥"; return; }
       confirm "删除全部 $(notify_bk_count) 把备份公钥？" N && notify_key_del "$NOTIFY_BK_KEY" && ok "已删除" ;;
  esac
}

# 第一个显示时区：每日摘要按它定时（未设置时与推送时间一致，用 UTC）
notify_tz1() { local t=${TG_TZ:-UTC}; echo "${t%% *}"; }

notify_load() {
  TG_TOKEN="" TG_CHAT="" TG_ALIAS="" TG_TZ="" TG_LOGIN=0 TG_QUIET_KNOWN=1 TG_ALERT=0 TG_BOOT=0
  TG_UNITS="" TG_QUOTA_GB=0 TG_BILL_DAY=1 TG_QUOTA_MODE=sum TG_DAILY=0 TG_DAILY_AT=09:00
  TG_XR=0 TG_XR_LOG="" TG_XR_LOGSET=0 TG_XR_SKIP="" TG_XR_DST=300 TG_XR_PORTS=100 TG_XR_BLOCK=20 TG_XR_SRC=4 TG_XR_GB=10
  TG_XR_VPORTS=20 TG_XR_SWEEP=50 TG_XR_BRUTE=200 TG_XR_TRUST=""
  TG_V6=0 TG_V6_FAIL=3
  TG_GEO=0
  # shellcheck disable=SC1090
  [[ -s $NOTIFY_CONF ]] && . "$NOTIFY_CONF"
}

notify_save() {
  (umask 077; printf 'TG_TOKEN=%q\nTG_CHAT=%q\nTG_ALIAS=%q\nTG_TZ=%q\nTG_LOGIN=%q\nTG_QUIET_KNOWN=%q\nTG_ALERT=%q\nTG_BOOT=%q\nTG_UNITS=%q\nTG_QUOTA_GB=%q\nTG_BILL_DAY=%q\nTG_QUOTA_MODE=%q\nTG_DAILY=%q\nTG_DAILY_AT=%q\n' \
    "$TG_TOKEN" "$TG_CHAT" "$TG_ALIAS" "$TG_TZ" "$TG_LOGIN" "$TG_QUIET_KNOWN" "$TG_ALERT" "$TG_BOOT" \
    "$TG_UNITS" "$TG_QUOTA_GB" "$TG_BILL_DAY" "$TG_QUOTA_MODE" "$TG_DAILY" "$TG_DAILY_AT" >"$NOTIFY_CONF.new"
   printf 'TG_XR=%q\nTG_XR_LOG=%q\nTG_XR_LOGSET=%q\nTG_XR_SKIP=%q\nTG_XR_DST=%q\nTG_XR_PORTS=%q\nTG_XR_BLOCK=%q\nTG_XR_SRC=%q\nTG_XR_GB=%q\nTG_XR_VPORTS=%q\nTG_XR_SWEEP=%q\nTG_XR_BRUTE=%q\nTG_XR_TRUST=%q\n' \
    "$TG_XR" "$TG_XR_LOG" "$TG_XR_LOGSET" "$TG_XR_SKIP" "$TG_XR_DST" "$TG_XR_PORTS" "$TG_XR_BLOCK" "$TG_XR_SRC" "$TG_XR_GB" \
    "$TG_XR_VPORTS" "$TG_XR_SWEEP" "$TG_XR_BRUTE" "$TG_XR_TRUST" >>"$NOTIFY_CONF.new"
   printf 'TG_V6=%q\nTG_V6_FAIL=%q\nTG_GEO=%q\n' "$TG_V6" "$TG_V6_FAIL" "$TG_GEO" >>"$NOTIFY_CONF.new")
  # 写完再整个换上：写到一半中断不会留下半截配置（定时器 source 它，token 也在里面）
  chmod 600 "$NOTIFY_CONF.new" && mv -f "$NOTIFY_CONF.new" "$NOTIFY_CONF"
}

# tg_send <文本>：配置 Bot 时验证 token / chat id 用（token 经 stdin 传给 curl）
tg_send() {
  curl -fsS --max-time 10 -K - -o /dev/null \
    --data-urlencode "chat_id=$TG_CHAT" --data-urlencode "text=$1" \
    <<<"url = \"https://api.telegram.org/bot$TG_TOKEN/sendMessage\""
}

notify_helper() {
  echo '#!/bin/bash'
  echo '# 由 v（server-harden） 生成：Telegram 通知（SSH 登录 / 异常告警 / 开机），请用菜单修改'
  printf 'CONF=%q\nSTATE=%q\nIS_ALPINE=%q\nXUI_DB=%q\n' "$NOTIFY_CONF" "$NOTIFY_STATE" "$IS_ALPINE" "$XUI_DB"
  # 与主脚本共用：日志读取、服务状态
  declare -f has_systemd syslog_files ssh_log svc_logs v6_addrs
  cat <<'__TPL__'
#@embed templates/notify-agent.sh
__TPL__
}

notify_units() {  # 写定时器、每日摘要与开机单元
  cat >"/etc/systemd/system/$NOTIFY_MON_UNIT.service" <<EOF
# 由 v（server-harden） 生成
[Unit]
Description=server-harden Telegram 异常告警检查

[Service]
Type=oneshot
ExecStart=$NOTIFY_SCRIPT check
Nice=19
IOSchedulingClass=idle
LogLevelMax=warning
EOF
  cat >"/etc/systemd/system/$NOTIFY_MON_UNIT.timer" <<EOF
# 由 v（server-harden） 生成
[Unit]
Description=server-harden Telegram 异常告警（每 5 分钟）

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
AccuracySec=1min

[Install]
WantedBy=timers.target
EOF
  cat >"/etc/systemd/system/$NOTIFY_DAILY_UNIT.service" <<EOF
# 由 v（server-harden） 生成
[Unit]
Description=server-harden Telegram 每日摘要
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=$NOTIFY_SCRIPT daily
Nice=19
IOSchedulingClass=idle
LogLevelMax=warning
EOF
  cat >"/etc/systemd/system/$NOTIFY_DAILY_UNIT.timer" <<EOF
# 由 v（server-harden） 生成
[Unit]
Description=server-harden Telegram 每日摘要（$TG_DAILY_AT $(notify_tz1)）

[Timer]
OnCalendar=*-*-* $TG_DAILY_AT:00 $(notify_tz1)
Persistent=true

[Install]
WantedBy=timers.target
EOF
  cat >"/etc/systemd/system/$NOTIFY_BOOT_UNIT.service" <<EOF
# 由 v（server-harden） 生成
[Unit]
Description=server-harden Telegram 开机通知
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$NOTIFY_SCRIPT boot
ExecStop=$NOTIFY_SCRIPT shutdown

[Install]
WantedBy=multi-user.target
EOF
}

# OpenRC 开机通知：start 在开机时发送，stop 在关机时记下正常关机
notify_initd() {
  cat <<EOF
#!/sbin/openrc-run
# 由 v（server-harden） 生成
description="server-harden Telegram 开机通知"

depend() {
  need net
  after firewall
}

start() {
  ebegin "server-harden 开机通知"
  $NOTIFY_SCRIPT boot
  eend 0
}

stop() {
  $NOTIFY_SCRIPT shutdown
  return 0
}
EOF
}

# 没有 PAM 的 sshd：/etc/ssh/sshrc 每次登录执行（以登录用户身份，输出会进会话，必须静默）
notify_sshrc_set() {
  touch "$SSHRC"
  sed -i "/^$SSHRC_BEGIN\$/,/^$SSHRC_END\$/d" "$SSHRC"
  if [[ ${1:-0} == 1 ]]; then
    printf '%s\n[ -x %s ] && %s login-rc </dev/null >/dev/null 2>&1\n%s\n' \
      "$SSHRC_BEGIN" "$NOTIFY_SCRIPT" "$NOTIFY_SCRIPT" "$SSHRC_END" >>"$SSHRC"
  fi
  # 只剩空文件时删掉，恢复 sshd 默认的 xauth 处理
  [[ -s $SSHRC ]] || rm -f "$SSHRC"
  # ExposeAuthInfo 让 sshrc 拿到所用公钥（SSH_USER_AUTH）
  if [[ ${1:-0} == 1 && $(sshd_get exposeauthinfo) != yes ]]; then
    txn_begin; set_opt ExposeAuthInfo yes; txn_apply 0
  fi
}

# sshd 是否经 PAM 认证（Alpine 默认的 openssh 不带 PAM）
sshd_uses_pam() { [[ -f $PAM_SSHD && $(sshd_get usepam) == yes ]]; }

# 按配置写入脚本、PAM / sshrc、systemd 单元 / OpenRC 服务 + cron
notify_apply() {
  mkdir -p "$NOTIFY_STATE" && chmod 700 "$NOTIFY_STATE"
  notify_helper >"$NOTIFY_SCRIPT.new" && chmod 700 "$NOTIFY_SCRIPT.new" && mv -f "$NOTIFY_SCRIPT.new" "$NOTIFY_SCRIPT"
  rm -f "$NOTIFY_SCRIPT_OLD"
  [[ -f $PAM_SSHD ]] && sed -i -e "\|$NOTIFY_SCRIPT_OLD|d" -e "\|$NOTIFY_SCRIPT |d" "$PAM_SSHD"
  if sshd_uses_pam; then
    [[ $TG_LOGIN == 1 ]] && echo "session optional pam_exec.so quiet $NOTIFY_SCRIPT login" >>"$PAM_SSHD"
    [[ -f $SSHRC ]] && notify_sshrc_set 0
  else
    notify_sshrc_set "$TG_LOGIN"
  fi
  if ! has_systemd; then
    has_openrc || return 0
    # 只开每日摘要时，5 分钟任务只负责累计流量
    if [[ $TG_ALERT == 1 || $TG_DAILY == 1 || $TG_XR == 1 || $TG_V6 == 1 || $TG_GEO == 1 ]]; then
      cron_set notify-check "*/5 * * * * nice -n 19 $NOTIFY_SCRIPT check >/dev/null 2>&1"
    else
      cron_set notify-check ""
    fi
    if [[ $TG_DAILY == 1 ]]; then
      cron_set notify-daily "$(cron_daily_at "$TG_DAILY_AT" "$(notify_tz1)" "$NOTIFY_SCRIPT daily") >/dev/null 2>&1"
    else
      cron_set notify-daily ""
    fi
    if [[ $TG_BOOT == 1 ]]; then
      notify_initd >"/etc/init.d/$NOTIFY_BOOT_UNIT" && chmod 755 "/etc/init.d/$NOTIFY_BOOT_UNIT"
      svc_enable "$NOTIFY_BOOT_UNIT"
      if ! svc_active "$NOTIFY_BOOT_UNIT"; then
        touch "$NOTIFY_STATE/boot-skip"   # 现在启动服务不是开机，不发送
        svc_start "$NOTIFY_BOOT_UNIT"
      fi
    else
      svc_disable_now "$NOTIFY_BOOT_UNIT"
      rm -f "/etc/init.d/$NOTIFY_BOOT_UNIT" "$NOTIFY_STATE/shutdown" "$NOTIFY_STATE/boot-skip"
    fi
    return 0
  fi
  notify_units
  systemctl daemon-reload
  # 只开每日摘要时，5 分钟定时器只负责累计流量
  if [[ $TG_ALERT == 1 || $TG_DAILY == 1 || $TG_XR == 1 || $TG_V6 == 1 || $TG_GEO == 1 ]]; then
    systemctl enable --now "$NOTIFY_MON_UNIT.timer" &>/dev/null
  else
    systemctl disable --now "$NOTIFY_MON_UNIT.timer" &>/dev/null
  fi
  if [[ $TG_DAILY == 1 ]]; then
    systemctl enable "$NOTIFY_DAILY_UNIT.timer" &>/dev/null
    systemctl restart "$NOTIFY_DAILY_UNIT.timer" &>/dev/null   # 发送时间 / 时区可能变了
  else
    systemctl disable --now "$NOTIFY_DAILY_UNIT.timer" &>/dev/null
  fi
  if [[ $TG_BOOT == 1 ]]; then
    if ! systemctl is-active --quiet "$NOTIFY_BOOT_UNIT"; then
      touch "$NOTIFY_STATE/boot-skip"   # 现在启动单元不是开机，不发送
      systemctl enable --now "$NOTIFY_BOOT_UNIT" &>/dev/null
    fi
  else
    systemctl disable --now "$NOTIFY_BOOT_UNIT" &>/dev/null
    rm -f "$NOTIFY_STATE/shutdown" "$NOTIFY_STATE/boot-skip"
  fi
}

notify_remove() {
  notify_load
  [[ $TG_XR_LOGSET == 1 ]] && xui_installed && xui_access_log_set none && info "已关闭 Xray 访问日志"
  [[ -f $PAM_SSHD ]] && sed -i -e "\|$NOTIFY_SCRIPT_OLD|d" -e "\|$NOTIFY_SCRIPT |d" "$PAM_SSHD"
  [[ -f $SSHRC ]] && notify_sshrc_set 0
  if ! has_systemd && has_openrc; then
    cron_set notify-check ""; cron_set notify-daily ""
    svc_disable_now "$NOTIFY_BOOT_UNIT"
    rm -f "/etc/init.d/$NOTIFY_BOOT_UNIT"
  fi
  if has_systemd; then
    systemctl disable --now "$NOTIFY_MON_UNIT.timer" "$NOTIFY_DAILY_UNIT.timer" "$NOTIFY_BOOT_UNIT" &>/dev/null
    rm -f "/etc/systemd/system/$NOTIFY_MON_UNIT".{service,timer} "/etc/systemd/system/$NOTIFY_DAILY_UNIT".{service,timer} \
      "/etc/systemd/system/$NOTIFY_BOOT_UNIT.service"
    systemctl daemon-reload
  fi
  notify_dg_del   # 脚本删了，巡检 / 备份公钥也用不了了
  rm -rf "$NOTIFY_SCRIPT" "$NOTIFY_SCRIPT_OLD" "$NOTIFY_CONF" "$NOTIFY_STATE"
}

# 时间预览：按 TG_TZ 每个时区一行
notify_time_preview() {
  local z now
  now=$(date +%s)
  for z in ${TG_TZ:-UTC}; do
    echo "      $(TZ=$z date -d "@$now" '+%F %T') ${z##*/} (UTC$(TZ=$z date -d "@$now" +%:z))"
  done
}

notify_ask_tz() {
  local cur=${TG_TZ:-$(sys_tz)} v z out=()
  cat <<'EOF'
  推送里的时间按以下时区显示，可填多个（空格分隔），每个时区一行：
    1) America/Los_Angeles   2) Asia/Shanghai   3) UTC   也可直接填时区名，如 Europe/London
EOF
  read -rp "显示时区 [${cur:-UTC}]: " v
  if [[ -z $v ]]; then TG_TZ=${cur:-UTC}; return 0; fi
  [[ -d /usr/share/zoneinfo ]] || pkg_install tzdata || return 1
  for z in $v; do
    case $z in 1) z=America/Los_Angeles ;; 2) z=Asia/Shanghai ;; 3) z=UTC ;; esac
    [[ $z =~ ^[A-Za-z0-9_+/-]+$ && -f /usr/share/zoneinfo/$z ]] || { err "未知时区：$z"; return 1; }
    out+=("$z")
  done
  TG_TZ="${out[*]}"
}

notify_ask_bot() {
  local token chat
  pkg_install curl || return 1
  cat <<'EOF'
  需要：@BotFather 创建机器人拿到 token；先给机器人发一条消息，
        再访问 https://api.telegram.org/bot<token>/getUpdates 找到 chat.id
EOF
  read -rp "Bot Token${TG_TOKEN:+（回车保留当前）}: " token
  token=${token:-$TG_TOKEN}
  [[ $token =~ ^[0-9]+:[A-Za-z0-9_-]{30,}$ ]] || { err "Token 格式不对"; return 1; }
  read -rp "Chat ID [${TG_CHAT:-}]: " chat
  chat=${chat:-$TG_CHAT}
  [[ $chat =~ ^-?[0-9]+$ || $chat =~ ^@[A-Za-z0-9_]{5,}$ ]] || { err "Chat ID 格式不对"; return 1; }
  TG_TOKEN=$token TG_CHAT=$chat
  tg_send "✅ $(hostname) 已连接 Telegram 通知" || { err "测试消息发送失败，检查 Token / Chat ID"; return 1; }
  ok "已发送测试消息"
}

notify_ask_alert() {
  local v units=() u
  cat <<'EOF'
  每 5 分钟检查一次（毫秒级开销），状态变化才推送，恢复时也会推送：
    服务停止：landing（落地机）、x-ui、easytier、nginx、fail2ban、docker 中已启用的，及你额外指定的；
    装了商家 LazyCat 多出口代理（proxy 命令）时也监控它是否在运行
    磁盘使用 ≥ 90%、可用内存 < 5% 持续 10 分钟、证书剩余 < 14 天、月流量达到 80% / 95% / 100%
EOF
  if ! confirm "开启异常告警？" Y; then TG_ALERT=0; return 0; fi
  TG_ALERT=1
  read -rp "额外监控的服务（- 清空）[${TG_UNITS:-无}]: " v
  if [[ $v == - ]]; then TG_UNITS=""
  elif [[ -n $v ]]; then
    for u in $v; do [[ $u =~ ^[A-Za-z0-9@._-]+$ ]] && units+=("$u") || err "服务名无效，已忽略：$u"; done
    TG_UNITS="${units[*]}"
  fi
  read -rp "月流量上限 GB（0 不监控）[$TG_QUOTA_GB]: " v
  v=${v:-$TG_QUOTA_GB}
  [[ $v =~ ^[0-9]+$ ]] || { err "请输入整数"; return 1; }
  TG_QUOTA_GB=$v
  ((TG_QUOTA_GB > 0)) || return 0
  read -rp "每月重置日（1-28）[$TG_BILL_DAY]: " v
  v=${v:-$TG_BILL_DAY}
  [[ $v =~ ^[1-9][0-9]*$ ]] && ((v >= 1 && v <= 28)) || { err "请输入 1-28"; return 1; }
  TG_BILL_DAY=$v
  echo "  计费：1) 双向合计  2) 仅出站  3) 取较大者"
  read -rp "计费方式 [$(case $TG_QUOTA_MODE in out) echo 2 ;; max) echo 3 ;; *) echo 1 ;; esac)]: " v
  case ${v:-$(case $TG_QUOTA_MODE in out) echo 2 ;; max) echo 3 ;; *) echo 1 ;; esac)} in
    1) TG_QUOTA_MODE=sum ;; 2) TG_QUOTA_MODE=out ;; 3) TG_QUOTA_MODE=max ;; *) err "无效选择"; return 1 ;;
  esac
  read -rp "本期已用 GB（看商家面板，回车跳过）: " v
  if [[ -n $v ]]; then
    [[ $v =~ ^[0-9]+(\.[0-9]+)?$ ]] || { err "格式不对，已跳过校准"; return 0; }
    mkdir -p "$NOTIFY_STATE"
    awk -v g="$v" 'BEGIN{printf "%.0f\n", g * 1e9}' >"$NOTIFY_STATE/traffic-calibrate"
    info "5 分钟内生效"
  fi
}

notify_ask_daily() {
  local v
  cat <<EOF
  每天固定时间静音推送一条摘要：运行时长、负载、内存、磁盘、流量（两次摘要之间与本期累计）、
  SSH 失败 / 成功登录、Fail2ban 封禁、待装更新与自动更新记录、是否需要重启、服务状态、证书剩余天数
EOF
  if ! confirm "开启每日摘要？" "$([[ $TG_DAILY == 1 ]] && echo Y || echo N)"; then TG_DAILY=0; return 0; fi
  read -rp "每天发送时间（$(notify_tz1)）[$TG_DAILY_AT]: " v
  v=${v:-$TG_DAILY_AT}
  [[ $v =~ ^[0-9]:[0-5][0-9]$ ]] && v="0$v"
  [[ $v =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || { err "时间格式不对，如 09:00"; return 1; }
  TG_DAILY=1 TG_DAILY_AT=$v
}

# ---- 3x-ui 代理用户滥用监控 ----
notify_ask_num() {  # 变量名 提示：回车保留当前值
  local v cur=${!1}
  read -rp "$2 [$cur]: " v
  v=${v:-$cur}
  [[ $v =~ ^[0-9]+$ ]] || { err "请输入整数"; return 1; }
  printf -v "$1" '%s' "$((10#$v))"
}

notify_xray_off() {
  TG_XR=0
  if [[ $TG_XR_LOGSET == 1 ]] && confirm "同时关闭 Xray 访问日志？" Y; then
    xui_access_log_set none && TG_XR_LOGSET=0 && ok "已关闭访问日志"
  fi
  return 0
}

notify_ask_xray() {
  local v cur u users=()
  if ! xui_installed || [[ ! -s $XUI_DB ]]; then err "未检测到 3x-ui"; return 1; fi
  pkg_install sqlite3 || return 1
  cat <<'EOF'
  按用户（3x-ui 客户端）读 Xray 访问日志和流量，每 5 分钟检查一次，发现以下情况推送 Telegram（只告警，不封禁）：
    探测：单个目标连了很多端口 / 同一端口扫很多主机 / 连了大量不同 IP、端口
    爆破：反复连同一个目标的同一端口
    拦截：频繁撞到屏蔽规则（BT、邮件端口、内网）
    共享：来源网段过多（链接可能被分享 / 转卖）
    流量：两次检查之间流量过大
  探测和共享另按每小时累计再查一次。同一用户同一类告警 6 小时内只推一次。自己的客户端在 3x-ui 面板里备注写 #self 即自动排除
EOF
  if ! confirm "开启代理用户监控？" Y; then notify_xray_off; return 0; fi
  info "现有用户：$(xui_sql "SELECT email FROM clients ORDER BY id;" | paste -sd' ' | sed 's/^$/无/')"
  read -rp "不监控的用户（- 清空）[${TG_XR_SKIP:-无}]: " v
  if [[ $v == - ]]; then TG_XR_SKIP=""
  elif [[ -n $v ]]; then
    for u in $v; do [[ $u =~ ^[^[:space:]\'\"]+$ ]] && users+=("$u"); done
    TG_XR_SKIP="${users[*]}"
  fi
  read -rp "不监控的目标 IP / 域名（- 清空）[${TG_XR_TRUST:-无}]: " v
  if [[ $v == - ]]; then TG_XR_TRUST=""
  elif [[ -n $v ]]; then
    users=()
    for u in ${v,,}; do
      if [[ $u =~ ^[0-9a-z.:_-]+$ ]]; then users+=("$u"); else warn "已忽略：$u"; fi
    done
    TG_XR_TRUST="${users[*]}"
  fi
  if ! confirm "使用默认告警阈值？" Y; then
    info "填 0 不查该项"
    notify_ask_num TG_XR_VPORTS "单个目标的端口数" || return 1
    notify_ask_num TG_XR_SWEEP "同一端口的主机数" || return 1
    notify_ask_num TG_XR_BRUTE "同一目标的连接次数（网页端口按 5 倍算）" || return 1
    notify_ask_num TG_XR_DST "不同目标 IP 数" || return 1
    notify_ask_num TG_XR_PORTS "不同目标端口数" || return 1
    notify_ask_num TG_XR_BLOCK "撞到拦截规则次数" || return 1
    notify_ask_num TG_XR_SRC "来源网段数（IPv4 /16、IPv6 /32）" || return 1
    notify_ask_num TG_XR_GB "流量 GB" || return 1
  fi
  cur=$(xui_access_log_get)
  if [[ $cur == /* ]]; then
    TG_XR_LOG=$cur
    info "访问日志：$cur"
  else
    confirm "需要开启 Xray 访问日志（会重启 x-ui），现在开启？" Y || return 1
    xui_access_log_set "$XUI_ACCESS_LOG" ||
      { err "开启失败，请在面板「Xray 设置 → 日志」手动开启"; return 1; }
    TG_XR_LOG=$XUI_ACCESS_LOG TG_XR_LOGSET=1
    ok "已开启访问日志"
  fi
  TG_XR=1
}

# ---- 租用 IPv6 ----
# 带源地址路由（ip -6 rule from 地址）的本机 /128 地址，商家租用的出口 IP 一般这样配置；与通知脚本共用
v6_addrs() {
  local r
  r=$(ip -6 rule show 2>/dev/null | awk '$2 == "from" && $3 ~ /:/ && $3 !~ /\// {print $3}')
  [[ -n $r ]] || return 0
  ip -6 -o addr show scope global 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}' | grep -xF "$r" | sort -u
}

notify_ask_v6() {
  local list
  list=$(v6_addrs)
  if [[ -z $list ]]; then
    warn "没有检测到租用 IPv6（带源地址路由的 /128 地址）"
    [[ $TG_V6 == 1 ]] && confirm "关闭租用 IPv6 监控？" Y && TG_V6=0
    return 0
  fi
  info "检测到 $(grep -c . <<<"$list") 个："
  sed 's/^/    /' <<<"$list"
  echo "  每 5 分钟检查：地址变化、能否出网、x-ui 出站绑定的地址是否还在"
  if ! confirm "开启租用 IPv6 监控？" Y; then TG_V6=0; return 0; fi
  notify_ask_num TG_V6_FAIL "连续几次出不了网才通知（0 不探测）" || return 1
  TG_V6=1
}

notify_ask_geo() {
  echo "  每周检查一次出站 IP 是否被 Google 送中，仅送中时通知"
  echo "  有租用 IPv6 时逐条检测每条出口"
  if confirm "开启每周 IP 送中检测？" "$([[ $TG_GEO == 1 ]] && echo Y || echo N)"; then
    TG_GEO=1
  else
    TG_GEO=0
  fi
}

notify_show() {
  notify_load
  if ! notify_enabled; then info "未启用"; return; fi
  info "主机：${TG_ALIAS:-$(hostname)}，时区：$TG_TZ"
  info "SSH 登录：$([[ $TG_LOGIN == 1 ]] && echo 开 || echo 关)"
  info "异常告警：$([[ $TG_ALERT == 1 ]] && echo "开$( ((TG_QUOTA_GB > 0)) && echo "，月流量 ${TG_QUOTA_GB} GB")" || echo 关)"
  info "开机：$([[ $TG_BOOT == 1 ]] && echo 开 || echo 关)"
  info "每日摘要：$([[ $TG_DAILY == 1 ]] && echo "$TG_DAILY_AT" || echo 关)"
  xui_installed && info "滥用监控：$([[ $TG_XR == 1 ]] && echo 开 || echo 关)"
  [[ $TG_V6 == 1 ]] && info "租用 IPv6：开，$(v6_addrs | grep -c .) 个"
  [[ $TG_GEO == 1 ]] && info "IP 送中检测：开（每周）"
  (($(notify_dg_count))) && info "AI 巡检公钥：$(notify_dg_count) 把"
  (($(notify_bk_count))) && info "备份公钥：$(notify_bk_count) 把"
}

notify_menu() {
  title "Telegram 通知"
  notify_load
  # 旧版只有登录通知：进菜单时顺带升级到新脚本
  if [[ -x $NOTIFY_SCRIPT_OLD && -s $NOTIFY_CONF ]]; then
    notify_apply && ok "已升级登录通知脚本"
  fi
  notify_show
  local c v
  if ! notify_enabled; then
    confirm "现在配置 Telegram 通知？" Y || return
    notify_ask_bot || return 1
    read -rp "主机备注名 [$(hostname)]: " v
    TG_ALIAS=${v:-$(hostname)}
    notify_ask_tz || return 1
    TG_LOGIN=0
    notify_ask_alert || return 1
    confirm "开启开机通知？" Y && TG_BOOT=1
    notify_ask_daily || return 1
    if xui_installed; then notify_ask_xray || return 1; fi
    [[ -n $(v6_addrs) ]] && { notify_ask_v6 || return 1; }
    notify_save
    notify_apply
    ok "已启用"
    notify_show
    return
  fi
  echo
  ui_item 1 "修改 Bot"
  ui_item 2 "备注名 / 时区"
  ui_item 3 "SSH 登录通知"
  ui_item 4 "异常告警"
  ui_item 5 "开机通知"
  ui_item 6 "每日摘要"
  ui_item 7 "发送测试消息"
  ui_item 8 "立即发送每日摘要"
  ui_item 9 "监控状态"
  ui_item 10 "全部停用"
  ui_item 11 "滥用监控（3x-ui）"
  ui_item 12 "租用 IPv6 监控"
  ui_item 13 "AI 巡检 / 备份（受限公钥）"
  ui_item 14 "IP 送中检测（每周）"
  ui_prompt c
  case $c in
    1) notify_ask_bot || return 1 ;;
    2)
      read -rp "主机备注名 [${TG_ALIAS:-$(hostname)}]: " v
      TG_ALIAS=${v:-${TG_ALIAS:-$(hostname)}}
      notify_ask_tz || return 1
      info "时间预览："; notify_time_preview ;;
    3)
      if confirm "开启 SSH 登录通知？" N; then
        TG_LOGIN=1
        if confirm "常用 IP 登录时静音？" Y; then
          TG_QUIET_KNOWN=1; else TG_QUIET_KNOWN=0; fi
        sshd_uses_pam || info "sshd 未用 PAM，改由 $SSHRC 触发"
      else
        TG_LOGIN=0
      fi ;;
    4) notify_ask_alert || return 1 ;;
    5) confirm "开启开机通知？" Y && TG_BOOT=1 || TG_BOOT=0 ;;
    6) notify_ask_daily || return 1 ;;
    7) "$NOTIFY_SCRIPT" test && ok "已发送" || err "发送失败"; return ;;
    8) "$NOTIFY_SCRIPT" daily && ok "已发送（静音）" || err "发送失败"; return ;;
    9) "$NOTIFY_SCRIPT" status; return ;;
    10) confirm "停用全部通知并删除配置？" N && { notify_remove; ok "已停用"; }; return ;;
    11) notify_ask_xray || return 1 ;;
    12) notify_ask_v6 || return 1 ;;
    13) notify_dg_menu; return ;;
    14) notify_ask_geo || return 1 ;;
    *) return ;;
  esac
  notify_save
  notify_apply && ok "已保存"
}

