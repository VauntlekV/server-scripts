# ---------- 日志（journald / syslog 通用） ----------
syslog_files() {
  local f
  for f in /var/log/auth.log.1 /var/log/auth.log /var/log/messages.0 /var/log/messages; do
    [[ -s $f ]] && echo "$f"
  done
}
# 本机有可读的 sshd 日志
ssh_log_ok() { has_systemd || [[ -n $(syslog_files) ]]; }

# ssh_log 秒数：近 N 秒的 sshd 日志，每行 "YYYY-MM-DDTHH:MM:SS 消息"（本地时间）
ssh_log() {
  local since
  since=$(($(date +%s) - $1))
  if has_systemd; then
    # OpenSSH 9.8+ 认证日志来自 sshd-session，按标识符取比按单元名可靠
    journalctl -t sshd -t sshd-session --since "@$since" -o short-iso --no-pager -q 2>/dev/null |
      awk '{ts = substr($1, 1, 19); $1 = $2 = $3 = ""; sub(/^ +/, ""); print ts, $0}'
    return
  fi
  local files
  files=$(syslog_files)
  [[ -n $files ]] || return 0
  # syslog 时间戳没有年份：月份大于当前月的算去年
  # shellcheck disable=SC2086
  cat $files 2>/dev/null | awk -v since="$(date -d "@$since" +%FT%T)" -v y="$(date +%Y)" -v cm="$(date +%-m)" '
    BEGIN {split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", M, " "); for (i = 1; i <= 12; i++) mon[M[i]] = i}
    !($1 in mon) {next}
    {
      for (i = 4; i <= 6 && i <= NF; i++) if ($i ~ /^sshd(-session)?(\[[0-9]+\])?:$/) break
      if (i > 6 || i > NF) next
      mo = mon[$1]; yy = (mo > cm) ? y - 1 : y
      ts = sprintf("%04d-%02d-%02dT%s", yy, mo, $2, $3)
      if (ts < since) next
      msg = ""; for (j = i + 1; j <= NF; j++) msg = msg (j > i + 1 ? " " : "") $j
      print ts, msg
    }'
}

# 出口 IPv4（默认路由的源地址；NAT 机器上是内网地址）
local_ip4() { ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}'; }

