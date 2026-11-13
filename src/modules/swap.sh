# ---------- 27. Swap 虚拟内存 ----------
# 只管理本脚本创建的 /swapfile（fstab 行带 server-harden 标记）；分区 swap、云厂商自带的 swap 只计入、不改动。
# 推荐总量按内存定：<2G 为 2 倍（最多 2G），2-8G 与内存相同，>8G 为一半（4-8G）；
# 再受硬盘限制：不超过根分区可用空间的 25%，且至少给系统留 2G。

swap_ours() { grep -E "^${SWAP_FILE}[[:space:]].*server-harden" /etc/fstab >/dev/null 2>&1; }
swap_ours_mb() { swap_ours && [[ -f $SWAP_FILE ]] && echo $(($(stat -c %s "$SWAP_FILE") / 1048576)) || echo 0; }
mem_mb() { awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo; }

# 其它来源的 swap（MB）：分区、zram、别人建的文件
swap_foreign_mb() {
  swapon --show=NAME,SIZE --bytes --noheadings 2>/dev/null |
    awk -v f="$SWAP_FILE" -v ours="$(swap_ours && echo 1)" '!(ours && $1 == f) {s += $2} END {print int(s / 1048576)}'
}

swap_recommend_mb() {
  local mem=$1 want
  if ((mem < 2048)); then want=$((mem * 2)); ((want > 2048)) && want=2048
  elif ((mem <= 8192)); then want=$mem
  else want=$((mem / 2)); ((want < 4096)) && want=4096; ((want > 8192)) && want=8192
  fi
  ((want < 512)) && want=512
  echo "$want"
}

# 硬盘允许的上限（MB）：可用空间（加回将被替换的旧 swap 文件）的 25%，且至少留 2G
swap_disk_cap_mb() {
  local avail cap
  avail=$(df -Pm / | awk 'NR == 2 {print $4}')
  avail=$((avail + $(swap_ours_mb)))
  cap=$((avail / 4))
  ((avail - cap < 2048)) && cap=$((avail - 2048))
  ((cap < 0)) && cap=0
  echo "$cap"
}

swap_show() {
  local mem foreign ours
  mem=$(mem_mb) foreign=$(swap_foreign_mb) ours=$(swap_ours_mb)
  info "内存 ${mem} MB，根分区可用 $(df -Pm / | awk 'NR == 2 {print $4}') MB，swappiness $(sysctl -n vm.swappiness 2>/dev/null)"
  if swapon --show --noheadings 2>/dev/null | grep . >/dev/null; then
    swapon --show=NAME,TYPE,SIZE,USED 2>/dev/null | sed 's/^/    /'
  else
    info "当前没有 swap"
  fi
  ((ours > 0)) && info "其中 $SWAP_FILE（${ours} MB）由本脚本管理"
  ((foreign > 0)) && info "非本脚本的 swap 共 ${foreign} MB，不会改动"
  return 0
}

swap_remove_ours() {
  swap_ours || [[ ! -f $SWAP_FILE ]] || { err "$SWAP_FILE 不是本脚本创建的，未处理"; return 1; }
  if swapon --show=NAME --noheadings 2>/dev/null | grep -qxF "$SWAP_FILE"; then
    local used avail
    used=$(swapon --show=NAME,USED --bytes --noheadings | awk -v f="$SWAP_FILE" '$1 == f {print int($2 / 1048576)}')
    avail=$(awk '/^MemAvailable:/ {print int($2 / 1024)}' /proc/meminfo)
    if ((used + 256 > avail)); then
      err "swap 已用 ${used} MB，可用内存只有 ${avail} MB，现在关闭会触发 OOM，请先释放内存"
      return 1
    fi
    info "关闭 $SWAP_FILE（已用 ${used} MB，回写内存中）..."
    swapoff "$SWAP_FILE" || { err "swapoff 失败"; return 1; }
  fi
  rm -f "$SWAP_FILE"
  sed -i "\|^${SWAP_FILE}[[:space:]].*server-harden|d" /etc/fstab
}

swap_create() {  # MB
  local mb=$1 fs
  swap_remove_ours || return 1
  fs=$(stat -f -c %T / 2>/dev/null)
  case $fs in
    zfs|tmpfs|overlay*|nfs*) err "根分区文件系统是 $fs，不支持 swap 文件"; return 1 ;;
  esac
  info "创建 ${mb} MB 的 $SWAP_FILE（$fs）..."
  : >"$SWAP_FILE" && chmod 600 "$SWAP_FILE"
  # btrfs 上的 swap 文件必须关闭写时复制，且要在写入数据前设置
  [[ $fs == btrfs ]] && chattr +C "$SWAP_FILE" 2>/dev/null
  if ! fallocate -l "${mb}M" "$SWAP_FILE" 2>/dev/null; then
    dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$mb" status=none ||
      { err "写入 swap 文件失败（硬盘空间不足？）"; rm -f "$SWAP_FILE"; return 1; }
  fi
  if ! mkswap "$SWAP_FILE" >/dev/null || ! swapon "$SWAP_FILE" 2>/dev/null; then
    # 部分文件系统不接受 fallocate 预分配的空洞，退回 dd 再试一次
    rm -f "$SWAP_FILE"; : >"$SWAP_FILE"; chmod 600 "$SWAP_FILE"
    [[ $fs == btrfs ]] && chattr +C "$SWAP_FILE" 2>/dev/null
    if ! dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$mb" status=none || ! mkswap "$SWAP_FILE" >/dev/null ||
       ! swapon "$SWAP_FILE"; then
      err "启用 swap 失败（容器虚拟化或文件系统不支持）"; swapoff "$SWAP_FILE" 2>/dev/null; rm -f "$SWAP_FILE"; return 1
    fi
  fi
  echo "$SWAP_FILE none swap sw 0 0  # server-harden" >>/etc/fstab
  # Alpine：fstab 里的 swap 由 OpenRC 的 swap 服务在开机时挂载
  ((IS_ALPINE)) && rc-service --exists swap 2>/dev/null && ! svc_enabled swap && svc_enable swap boot
  ok "已启用 ${mb} MB swap，开机自动挂载"
}

# 小内存机器更依赖 swap 兜底，但仍尽量让进程留在内存里
swap_set_swappiness() {
  local v=$1
  printf '# 由 v（server-harden） 生成\nvm.swappiness = %s\nvm.vfs_cache_pressure = 50\n' "$v" >"$SWAP_SYSCTL"
  sysctl -p "$SWAP_SYSCTL" &>/dev/null && ok "vm.swappiness = $v"
  sysctl_persist
}

swap_auto() {
  local mem want foreign cap mb
  mem=$(mem_mb) foreign=$(swap_foreign_mb)
  want=$(swap_recommend_mb "$mem")
  cap=$(swap_disk_cap_mb)
  mb=$((want - foreign))
  if ((mb <= 0)); then
    ok "已有 ${foreign} MB 非本脚本的 swap，达到推荐的 ${want} MB，无需再建"
    return 0
  fi
  if ((mb > cap)); then
    warn "推荐 ${mb} MB，但硬盘只允许 ${cap} MB（可用空间的 25%，且留 2G 给系统）"
    mb=$cap
  fi
  mb=$((mb / 128 * 128))
  ((mb >= 256)) || { err "硬盘空间不足，至少要能放下 256 MB 的 swap"; return 1; }
  info "内存 ${mem} MB → 推荐 swap 总量 ${want} MB$( ((foreign > 0)) && echo "（已有 ${foreign} MB）")，本次创建 ${mb} MB"
  [[ $(swap_ours_mb) == "$mb" ]] && swapon --show=NAME --noheadings 2>/dev/null | grep -qxF "$SWAP_FILE" &&
    { ok "$SWAP_FILE 已是 ${mb} MB，无需调整"; swap_set_swappiness "$( ((mem < 2048)) && echo 20 || echo 10)"; return 0; }
  confirm "继续？" Y || return 0
  swap_create "$mb" || return 1
  swap_set_swappiness "$( ((mem < 2048)) && echo 20 || echo 10)"
}

swap_custom() {
  local v cap
  cap=$(swap_disk_cap_mb)
  read -rp "swap 文件大小 MB（硬盘建议上限 ${cap}）: " v
  [[ $v =~ ^[0-9]+$ ]] && ((v >= 128)) || { err "请输入不小于 128 的整数"; return 1; }
  local avail=$(( $(df -Pm / | awk 'NR == 2 {print $4}') + $(swap_ours_mb) ))
  ((v + 1024 <= avail)) || { err "根分区可用 ${avail} MB，放不下 ${v} MB 并留 1G 余量"; return 1; }
  ((v > cap)) && { warn "超过建议上限 ${cap} MB"; confirm "仍然创建？" N || return 0; }
  swap_create "$v" || return 1
  swap_set_swappiness "$( (($(mem_mb) < 2048)) && echo 20 || echo 10)"
}

swap_menu() {
  title "Swap 虚拟内存"
  if in_container; then
    warn "容器虚拟化（$(systemd-detect-virt -c 2>/dev/null || echo LXC / OpenVZ)）通常不能自建 swap，由宿主机决定"
  fi
  swap_show
  echo "  1) 自动设置（按内存与硬盘空间计算大小）"
  echo "  2) 自定义大小"
  echo "  3) 删除本脚本创建的 swap 文件"
  local c
  read -rp "选择（回车返回）: " c
  case $c in
    1) swap_auto ;;
    2) swap_custom ;;
    3)
      if ! swap_ours && [[ ! -f $SWAP_SYSCTL ]]; then info "没有本脚本创建的 swap"; return 0; fi
      confirm "关闭并删除 $SWAP_FILE？" N || return 0
      swap_remove_ours && rm -f "$SWAP_SYSCTL" && sysctl -qw vm.swappiness=60 vm.vfs_cache_pressure=100 &>/dev/null &&
        ok "已删除，swappiness 恢复为 60" ;;
  esac
}

