# ---------- 16. BBR ----------
# 方案写在 $BBR_FILE 里，第二行「# profile: 名称」标记当前方案。
# 首次应用前把要改的参数原值存到 $BBR_ORIG，「恢复默认」和切换方案时先还原，避免旧方案的参数残留。
# 缓冲区上限按内存定（tcp_mem 由内核按内存自动限制总量，这里只放开单连接上限）：
#   均衡 / 低延迟：<512M 16MB，其余 32MB；跨境 / 定制上限：<512M 16MB，<2G 32MB，≥2G 64MB
#   （实测干净线路单连接速度≈缓冲区 / RTT：8MB 在 135ms 下只能跑约 500Mbps，所以均衡档不再给 8MB）
# rmem_max ≥ 8MB 同时满足 Hysteria2（quic-go 需要约 7MB 的 UDP 接收缓冲）。
readonly BBR_ORIG=$STATE_DIR/bbr.orig
readonly BBR_KEYS="net.core.default_qdisc net.ipv4.tcp_congestion_control net.core.rmem_max net.core.wmem_max
net.ipv4.tcp_rmem net.ipv4.tcp_wmem net.ipv4.tcp_notsent_lowat net.ipv4.tcp_slow_start_after_idle
net.ipv4.tcp_mtu_probing net.ipv4.tcp_fastopen net.core.netdev_max_backlog net.core.somaxconn net.ipv4.tcp_max_syn_backlog"
# BBRv3：装 XanMod LTS 内核（自带 BBRv3，名字仍是 bbr）。仓库按系统代号分 suite（旧的 releases suite 已停用）
readonly XM_LIST=/etc/apt/sources.list.d/xanmod-server-harden.list
readonly XM_KEY=/etc/apt/keyrings/xanmod-server-harden.asc
readonly XM_REPO=http://deb.xanmod.org

cc_now() { sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null; }

bbr_profile() { sed -n 's/^# profile: //p' "$BBR_FILE" 2>/dev/null | head -n1; }
bbr_profile_name() {
  case $1 in
    basic) echo "标准" ;; balanced) echo "均衡优化" ;; longhaul) echo "跨境高延迟" ;;
    lowlat) echo "低延迟" ;; custom*) echo "定制 ${1#custom }" ;; *) echo "$1" ;;
  esac
}

# 单连接缓冲区上限（字节）：bbr_buf_cap 内存MB [big]
bbr_buf_cap() {
  local mem=$1 mb
  if [[ ${2:-} == big ]]; then
    if ((mem < 512)); then mb=16; elif ((mem < 2048)); then mb=32; else mb=64; fi
  else
    if ((mem < 512)); then mb=16; else mb=32; fi
  fi
  echo $((mb << 20))
}

# 按 BDP 算缓冲区：bbr_bdp_buf 带宽Mbps 延迟ms 内存MB → 2×BDP 向上取 2 的幂（MB），限制在 8MB 到上限之间
bbr_bdp_buf() {
  local bdp=$(($1 * $2 * 125)) cap buf=$((8 << 20))
  cap=$(bbr_buf_cap "$3" big)
  while ((buf < bdp * 2 && buf < cap)); do buf=$((buf * 2)); done
  echo "$buf"
}

# 生成配置：bbr_conf 方案 内存MB [带宽Mbps 延迟ms]
bbr_conf() {
  local p=$1 mem=$2 buf lowat=131072 tag=$1
  case $p in
    basic) ;;
    balanced) buf=$(bbr_buf_cap "$mem") ;;
    lowlat) buf=$(bbr_buf_cap "$mem"); lowat=16384 ;;
    longhaul) buf=$(bbr_buf_cap "$mem" big) ;;
    custom) buf=$(bbr_bdp_buf "$3" "$4" "$mem"); tag="custom ${3}Mbps/${4}ms" ;;
    *) return 1 ;;
  esac
  printf '# 由 v（server-harden） 生成\n# profile: %s\n' "$tag"
  printf 'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n'
  [[ $p == basic ]] && return 0
  cat <<EOF
net.core.rmem_max = $buf
net.core.wmem_max = $buf
net.ipv4.tcp_rmem = 4096 131072 $buf
net.ipv4.tcp_wmem = 4096 16384 $buf
net.ipv4.tcp_notsent_lowat = $lowat
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.core.netdev_max_backlog = 16384
net.core.somaxconn = 4096
net.ipv4.tcp_max_syn_backlog = 8192
EOF
}

bbr_save_orig() {
  [[ -s $BBR_ORIG ]] && return 0
  mkdir -p "$STATE_DIR"
  local k v
  for k in $BBR_KEYS; do
    v=$(sysctl -n "$k" 2>/dev/null) || continue
    # 旧版本已开过 BBR（有 $BBR_FILE 但没存原值）：当前值是我们改的，记为内核默认
    if [[ -f $BBR_FILE ]]; then
      case $k in
        net.ipv4.tcp_congestion_control) v=cubic ;;
        net.core.default_qdisc) v=fq_codel ;;
      esac
    fi
    printf '%s = %s\n' "$k" "${v//$'\t'/ }"
  done >"$BBR_ORIG"
}

bbr_restore_orig() {
  if [[ -s $BBR_ORIG ]]; then
    sysctl -p "$BBR_ORIG" &>/dev/null
  else  # 旧版本开启的 BBR 没有存原值
    sysctl -qw net.ipv4.tcp_congestion_control=cubic net.core.default_qdisc=fq_codel &>/dev/null
  fi
  # 原值里的缓冲可能比 Hysteria2 需要的小：重新套用节点的 UDP 缓冲设置
  [[ -f $LD_SYSCTL ]] && sysctl -p "$LD_SYSCTL" &>/dev/null
  return 0
}

# 其它 sysctl 文件里同名的设置会覆盖本方案（按文件名排序，后加载的生效；/etc/sysctl.conf 最后加载）
bbr_conflicts() {
  local keys f
  keys=$(sed -n 's/^\([a-z0-9._]*\) = .*/\1/p' "$BBR_FILE" | paste -sd'|' | sed 's/\./\\./g')
  [[ -n $keys ]] || return 0
  for f in /etc/sysctl.d/*.conf /usr/lib/sysctl.d/*.conf /run/sysctl.d/*.conf; do
    [[ -f $f && $f != "$BBR_FILE" ]] || continue
    [[ ${f##*/} > ${BBR_FILE##*/} ]] || continue
    grep -EHn "^[[:space:]]*($keys)[[:space:]]*=" "$f" 2>/dev/null
  done
}

bbr_apply() {
  local conf out
  conf=$(bbr_conf "$@") || return 1
  bbr_save_orig
  bbr_restore_orig
  printf '%s\n' "$conf" >"$BBR_FILE"
  # 注释掉 sysctl.conf 里的同名设置，避免覆盖
  local keys
  keys=$(sed -n 's/^\([a-z0-9._]*\) = .*/\1/p' "$BBR_FILE" | paste -sd'|' | sed 's/\./\\./g')
  sed -i -E "/^[[:space:]]*($keys)[[:space:]]*=/s/^/# server-harden: /" /etc/sysctl.conf 2>/dev/null
  modprobe tcp_bbr &>/dev/null
  out=$(sysctl -p "$BBR_FILE" 2>&1 >/dev/null)
  if [[ -n $out ]]; then
    warn "部分参数未生效（OpenVZ/LXC 等容器虚拟化常见）："
    sed 's/^/    /' <<<"$out"
  fi
  sysctl_persist
  out=$(bbr_conflicts)
  if [[ -n $out ]]; then
    warn "以下文件在本方案之后加载，同名参数会在重启后覆盖本方案："
    sed 's/^/    /' <<<"$out"
  fi
  [[ $(cc_now) == bbr ]]
}


bbr_show() {
  local p avail ver
  p=$(bbr_profile)
  avail=$(cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null)
  ver=$(modinfo tcp_bbr 2>/dev/null | awk '/^version:/ {print $2}')
  info "内核 $(uname -r)$(bbr_is_xanmod && echo "（XanMod，bbr 即 BBRv3）")，内存 $(mem_mb) MB$([[ -n $ver ]] && echo "，tcp_bbr 版本 $ver")"
  info "拥塞控制 $(cc_now)，队列 $(sysctl -n net.core.default_qdisc 2>/dev/null)，方案：$([[ -n $p ]] && bbr_profile_name "$p" || echo 未设置)"
  info "单连接缓冲上限 读 $(($(sysctl -n net.core.rmem_max 2>/dev/null || echo 0) >> 10)) KB / 写 $(($(sysctl -n net.core.wmem_max 2>/dev/null || echo 0) >> 10)) KB"
  [[ -n $avail ]] && info "可用算法：$avail"
}

# x86-64 psABI 等级（同 XanMod 的 check_x86-64_psabi.sh）：bbr_psabi [CPU flags]，不支持 x86-64 输出 0
bbr_psabi() {
  local f l=0 lv x
  f=" ${1:-$(grep -m1 '^flags' /proc/cpuinfo 2>/dev/null | cut -d: -f2)} "
  for lv in "lm cmov cx8 fpu fxsr mmx syscall sse2" "cx16 lahf_lm popcnt sse4_1 sse4_2 ssse3" \
    "avx avx2 bmi1 bmi2 f16c fma abm movbe xsave" "avx512f avx512bw avx512cd avx512dq avx512vl"; do
    for x in $lv; do [[ $f == *" $x "* ]] || break 2; done
    l=$((l + 1))
  done
  echo "$l"
}

bbr_is_xanmod() { [[ $(uname -r) == *xanmod* ]]; }
bbr_xm_pkgs() { dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' 2>/dev/null | awk '$1 ~ /^i/ && $2 ~ /xanmod/ {print $2}'; }

# 安装后默认启动的内核（GRUB 按版本号取最新）
bbr_boot_kernel() { find /boot -maxdepth 1 -name 'vmlinuz-*' -printf '%f\n' 2>/dev/null | sed 's/^vmlinuz-//' | sort -V | tail -n1; }

bbr_xanmod_install() {
  local lvl code pkg
  if ((IS_ALPINE)) || ! command -v dpkg >/dev/null; then err "BBRv3 内核只支持 Debian / Ubuntu"; return 1; fi
  [[ $(uname -m) == x86_64 ]] || { err "XanMod 只提供 x86_64 内核（当前 $(uname -m)）"; return 1; }
  in_container && { err "容器虚拟化（LXC/OpenVZ）不能更换内核"; return 1; }
  lvl=$(bbr_psabi)
  ((lvl >= 1)) || { err "无法识别 CPU 的 x86-64 等级"; return 1; }
  ((lvl > 3)) && lvl=3   # LTS 分支只有 v1-v3
  # shellcheck disable=SC1091
  code=$(. /etc/os-release && echo "${VERSION_CODENAME:-}")
  [[ -n $code ]] && curl -fsS --max-time 15 "$XM_REPO/dists/$code/Release" -o /dev/null 2>/dev/null ||
    { err "XanMod 仓库没有 ${code:-当前系统} 的软件源，或连不上 deb.xanmod.org"; return 1; }
  pkg=linux-xanmod-lts-x64v$lvl
  cat <<EOF
  安装 XanMod LTS 内核（$pkg），自带 BBRv3，装好后需要重启。
  · BBRv3 丢包超过约 2% 就主动降速：国内三网高峰期等丢包高的跨境线路，实测可能比 BBRv1 慢很多，
    这类线路建议保持系统内核的 BBRv1；适合丢包低的线路（如 CN2 GIA / CMI / 国际互联）
  · 当前内核保留在系统里，可在本菜单卸载切回
  · 云厂商面板「救援模式 / VNC」可用时再操作更稳妥；少数特殊引导的 VPS 可能无法启动新内核
EOF
  confirm "继续？" N || return 1
  mkdir -p "${XM_KEY%/*}"
  curl -fsSL --max-time 30 https://dl.xanmod.org/gpg.key -o "$XM_KEY.tmp" && grep -q 'BEGIN PGP PUBLIC KEY' "$XM_KEY.tmp" ||
    { rm -f "$XM_KEY.tmp"; err "下载 XanMod 签名密钥失败"; return 1; }
  mv "$XM_KEY.tmp" "$XM_KEY"
  echo "deb [signed-by=$XM_KEY] $XM_REPO $code main" >"$XM_LIST"
  APT_UPDATED=0
  if ! pkg_install "$pkg"; then
    rm -f "$XM_LIST" "$XM_KEY"
    return 1
  fi
  [[ -f $BBR_FILE ]] || bbr_apply basic "$(mem_mb)" >/dev/null
  if [[ $(bbr_boot_kernel) != *xanmod* ]]; then
    warn "默认启动的仍是 $(bbr_boot_kernel)（版本号更高），需在 GRUB 里手动选择 XanMod 内核"
  fi
  ok "已安装 $pkg，重启后拥塞控制 bbr 即为 BBRv3"
  confirm "现在重启？" Y && { info "正在重启，稍后重新连接..."; sleep 1; reboot; }
  return 0
}

bbr_xanmod_remove() {
  local pkgs
  pkgs=$(bbr_xm_pkgs)
  [[ -n $pkgs ]] || { info "没有安装 XanMod 内核"; rm -f "$XM_LIST" "$XM_KEY"; return 0; }
  [[ -n $(find /boot -maxdepth 1 -name 'vmlinuz-*' ! -name '*xanmod*' 2>/dev/null) ]] ||
    { err "/boot 里没有其它内核，卸载后将无法启动"; return 1; }
  info "将卸载：$(echo $pkgs)"
  confirm "卸载 XanMod 内核并切回系统内核？" N || return 1
  # 正在运行的内核默认不让删（debconf 询问），这里明确允许，卸载后立即重启
  echo 'linux-base linux-base/removing-running-kernel boolean false' | debconf-set-selections 2>/dev/null
  # shellcheck disable=SC2086
  DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq $pkgs >/dev/null || { err "卸载失败"; return 1; }
  rm -f "$XM_LIST" "$XM_KEY"
  command -v update-grub >/dev/null && update-grub &>/dev/null
  ok "已卸载，下次启动内核：$(bbr_boot_kernel)"
  if bbr_is_xanmod; then
    confirm "当前仍运行 XanMod 内核，现在重启？" Y && { info "正在重启..."; sleep 1; reboot; }
  fi
  return 0
}

bbr_read_num() {  # bbr_read_num 变量 提示 最小 最大
  local v
  read -rp "$2: " v || return 1
  [[ $v =~ ^[0-9]+$ ]] && ((10#$v >= $3 && 10#$v <= $4)) || { err "请输入 $3-$4 的整数"; return 1; }
  printf -v "$1" '%d' "$((10#$v))"
}

bbr_menu() {
  title "BBR 拥塞控制"
  bbr_show
  echo
  ui_item 1 "标准 BBR（只开 fq + bbr）"
  ui_item 2 "均衡优化（推荐：按内存放大缓冲区，适合多数 VPS）"
  ui_item 3 "跨境高延迟（大窗口，RTT 150ms+ 的落地 / 中转机）"
  ui_item 4 "低延迟（游戏 / SSH / 网页，压低发送队列）"
  ui_item 5 "按带宽定制（输入带宽和延迟，按 BDP 算缓冲区）"
  ui_item 6 "恢复默认（还原修改前的参数）"
  if [[ -n $(bbr_xm_pkgs) ]]; then
    ui_item 7 "卸载 BBRv3 内核（删除 XanMod，切回系统内核）"
  else
    ui_item 7 "安装 BBRv3（XanMod 内核，需重启；丢包高的线路不如 v1）"
  fi
  local c mem bw rtt
  ui_prompt c
  mem=$(mem_mb)
  case $c in
    [1-5])
      grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || modprobe tcp_bbr &>/dev/null
      if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
        if in_container; then err "容器虚拟化（LXC/OpenVZ）共用宿主机内核，无法开启 BBR，需要服务商在宿主机开启"
        else err "内核没有 BBR 模块（需要 4.9+），当前 $(uname -r)"; fi
        return
      fi
      in_container && warn "容器虚拟化可能无法修改部分参数"
      ;;&
    1) bbr_apply basic "$mem" ;;
    2) bbr_apply balanced "$mem" ;;
    3) bbr_apply longhaul "$mem" ;;
    4) bbr_apply lowlat "$mem" ;;
    5)
      info "带宽取本机端口和对端的较小值；延迟为客户端到本机的 ping 值（如国内到美西约 150-200ms）"
      bbr_read_num bw "带宽（Mbps）" 1 100000 || return
      bbr_read_num rtt "往返延迟（ms）" 1 1000 || return
      local buf cap
      buf=$(bbr_bdp_buf "$bw" "$rtt" "$mem") cap=$(bbr_buf_cap "$mem" big)
      info "BDP $((bw * rtt * 125 >> 10)) KB，缓冲区上限取 $((buf >> 20)) MB"
      ((buf >= cap && bw * rtt * 250 > cap)) && warn "已按内存（${mem} MB）限制在 $((cap >> 20)) MB，单连接跑不满该带宽"
      bbr_apply custom "$mem" "$bw" "$rtt" ;;
    6)
      bbr_restore_orig
      rm -f "$BBR_FILE" "$BBR_ORIG"
      # 应用方案时注释掉的 sysctl.conf 同名设置，恢复回来（重启后生效）
      sed -i -E 's/^# server-harden: (net\.(core|ipv4)\.)/\1/' /etc/sysctl.conf 2>/dev/null
      ok "已恢复为 $(cc_now)，队列 $(sysctl -n net.core.default_qdisc 2>/dev/null)"
      return ;;
    7)
      if [[ -n $(bbr_xm_pkgs) ]]; then bbr_xanmod_remove; else bbr_xanmod_install; fi
      return ;;
    *) return ;;
  esac
  if [[ $(cc_now) == bbr ]]; then
    ok "已应用：$(bbr_profile_name "$(bbr_profile)")（写入 $BBR_FILE）"
    info "队列 fq 对已存在的网卡在重启后生效；4.13+ 内核的 BBR 自带 pacing，不影响使用"
  else
    err "开启失败，当前为 $(cc_now)"
  fi
}
