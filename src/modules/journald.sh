# ---------- 28. 日志大小上限 ----------
# journald 默认最多占日志所在分区的 10%（上限 4G），小硬盘 VPS 上偏大。按分区总大小自动定上限：
# 2%，取 10 MB 的整数倍，限制在 50 MB 到 1 GB 之间（10G 盘约 200 MB，50G 盘 1 GB）。
# 只写自己的 drop-in，删掉它即恢复系统默认。
readonly JD_DROPIN=/etc/systemd/journald.conf.d/90-server-harden.conf

jd_available() { has_systemd && systemctl cat systemd-journald.service &>/dev/null; }

jd_dir() { [[ -d /var/log/journal ]] && echo /var/log/journal || echo /var/log; }

jd_recommend_mb() {
  local total want
  total=$(df -Pm "$(jd_dir)" | awk 'NR == 2 {print $2}')
  want=$((total * 2 / 100 / 10 * 10))
  ((want < 50)) && want=50
  ((want > 1024)) && want=1024
  echo "$want"
}

jd_current() { sed -n 's/^SystemMaxUse=//p' "$JD_DROPIN" 2>/dev/null; }
jd_usage() { journalctl --disk-usage 2>/dev/null | grep -oE '[0-9.]+[BKMGT]' | tail -1; }

jd_show() {
  info "日志分区 $(df -Ph "$(jd_dir)" | awk 'NR == 2 {print $2}')，journald 当前占用 $(jd_usage)"
  if [[ -s $JD_DROPIN ]]; then
    info "上限：$(jd_current)（$JD_DROPIN）"
  else
    info "上限：系统默认（分区的 10%，最多 4G）"
  fi
}

# jd_apply <MB>：写入上限、重启 journald，并立即清理到上限以内
jd_apply() {
  mkdir -p "${JD_DROPIN%/*}"
  cat >"$JD_DROPIN" <<CONF
# 由 v（server-harden） 生成：限制 journald 占用（按硬盘大小自动设定），删除本文件即恢复默认
[Journal]
SystemMaxUse=${1}M
RuntimeMaxUse=$(($1 < 100 ? $1 : 100))M
CONF
  systemctl restart systemd-journald || { err "重启 systemd-journald 失败"; return 1; }
  journalctl --vacuum-size="${1}M" &>/dev/null
  ok "journald 上限 ${1} MB，当前占用 $(jd_usage)"
}

# 向导 / 直接调用：按推荐值设置，不提问
jd_auto() { jd_available || return 0; jd_apply "$(jd_recommend_mb)"; }

jd_menu() {
  title "日志大小上限（journald）"
  if ! jd_available; then
    info "本机没有 systemd-journald（Alpine 等），无需设置"
    return 0
  fi
  jd_show
  local rec c v
  rec=$(jd_recommend_mb)
  echo
  ui_item 1 "按硬盘自动设置（推荐 ${rec} MB）"
  ui_item 2 "自定义上限"
  ui_item 3 "恢复系统默认"
  ui_prompt c
  case $c in
    1) jd_apply "$rec" ;;
    2)
      read -rp "上限 MB（50-4096）[$rec]: " v
      v=${v:-$rec}
      [[ $v =~ ^[0-9]+$ ]] && ((v >= 50 && v <= 4096)) || { err "请输入 50-4096 的整数"; return 1; }
      jd_apply "$v" ;;
    3)
      [[ -f $JD_DROPIN ]] || { info "已经是系统默认"; return 0; }
      rm -f "$JD_DROPIN"
      systemctl restart systemd-journald && ok "已恢复系统默认" ;;
  esac
}
