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
# 自动调优：到国内的延迟用 TcpQuality 作者维护的三网节点（getNodes），拉不到时用北京三网兜底；
# 本机带宽用 Cloudflare 测速上传（最多 5 秒 / 50MB）。缓冲区 = 2 × 带宽 × 最远节点延迟。
readonly BBR_NODES_URL='https://tcpquality.ibsgss.uk/getNodes?format=tsv&scope=v4'
readonly BBR_PROBE_PROV="北京 上海 广东"
readonly BBR_PROBE_FALLBACK="北京 电信 42.81.80.86 443
北京 联通 221.194.175.109 443
北京 移动 120.255.0.180 443"
readonly BBR_UP_URL=https://speed.cloudflare.com/__up
# 落地机调优：落地机发数据的两段是「到中转机」（下载）和「到网站」（上传），到国内的延迟用不上
readonly BBR_LANDING_SITES="Google www.google.com 443
GitHub github.com 443
YouTube www.youtube.com 443"
# 初始拥塞窗口：挂在默认路由上，重启 / 网络重配后会丢，由开机服务重新设置
readonly CWND_SCRIPT=/usr/local/sbin/server-harden-initcwnd
readonly CWND_UNIT=server-harden-initcwnd
readonly CWND_UNIT_FILE=/etc/systemd/system/server-harden-initcwnd.service
readonly CWND_LOCALD=/etc/local.d/server-harden-initcwnd.start
readonly DV6_CONF=/etc/dynamicv6-next/guest.json  # 商家 DynamicV6 程序管理 IPv6 路由时不碰 IPv6 默认路由

cc_now() { sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null; }

bbr_profile() { sed -n 's/^# profile: //p' "$BBR_FILE" 2>/dev/null | head -n1; }
bbr_profile_name() {
  case $1 in
    basic) echo "标准" ;; balanced) echo "均衡优化" ;; longhaul) echo "跨境高延迟" ;;
    lowlat) echo "低延迟" ;; custom*) echo "定制 ${1#custom }" ;; auto*) echo "自动 ${1#auto }" ;;
    landing*) echo "落地 ${1#landing }" ;; *) echo "$1" ;;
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
    custom|auto|landing) buf=$(bbr_bdp_buf "$3" "$4" "$mem"); tag="$p ${3}Mbps/${4}ms" ;;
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
    warn "部分参数未生效（容器常见）："
    sed 's/^/    /' <<<"$out"
  fi
  sysctl_persist
  out=$(bbr_conflicts)
  if [[ -n $out ]]; then
    warn "以下文件会在重启后覆盖同名参数："
    sed 's/^/    /' <<<"$out"
  fi
  [[ $(cc_now) == bbr ]]
}


bbr_show() {
  local p
  p=$(bbr_profile)
  info "内核 $(uname -r)$(bbr_is_xanmod && echo "（BBRv3）")，内存 $(mem_mb) MB"
  info "当前 $(cc_now) + $(sysctl -n net.core.default_qdisc 2>/dev/null)，方案：$([[ -n $p ]] && bbr_profile_name "$p" || echo 未设置)"
  info "单连接缓冲上限 读 $(($(sysctl -n net.core.rmem_max 2>/dev/null || echo 0) >> 10)) KB / 写 $(($(sysctl -n net.core.wmem_max 2>/dev/null || echo 0) >> 10)) KB"
  info "初始拥塞窗口：$(bbr_cwnd_now || true)$([[ -z $(bbr_cwnd_now) ]] && echo "默认 10")"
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

# 内核版本 ≥ 主.次：bbr_kernel_ge 4 13 [版本串，默认 uname -r]
bbr_kernel_ge() {
  local v=${3:-$(uname -r)} maj min
  maj=${v%%.*}; min=${v#*.}; min=${min%%[!0-9]*}
  [[ $maj =~ ^[0-9]+$ && $min =~ ^[0-9]+$ ]] || return 1
  ((maj > $1 || (maj == $1 && min >= $2)))
}

bbr_is_xanmod() { [[ $(uname -r) == *xanmod* ]]; }
bbr_xm_pkgs() { dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' 2>/dev/null | awk '$1 ~ /^i/ && $2 ~ /xanmod/ {print $2}'; }

# 安装后默认启动的内核（GRUB 按版本号取最新）
bbr_boot_kernel() { find /boot -maxdepth 1 -name 'vmlinuz-*' -printf '%f\n' 2>/dev/null | sed 's/^vmlinuz-//' | sort -V | tail -n1; }

bbr_xanmod_install() {
  local lvl code pkg
  if ((IS_ALPINE)) || ! command -v dpkg >/dev/null; then err "BBRv3 内核只支持 Debian / Ubuntu"; return 1; fi
  [[ $(uname -m) == x86_64 ]] || { err "XanMod 只支持 x86_64"; return 1; }
  in_container && { err "容器不能更换内核"; return 1; }
  lvl=$(bbr_psabi)
  ((lvl >= 1)) || { err "无法识别 CPU 的 x86-64 等级"; return 1; }
  ((lvl > 3)) && lvl=3   # LTS 分支只有 v1-v3
  # shellcheck disable=SC1091
  code=$(. /etc/os-release && echo "${VERSION_CODENAME:-}")
  [[ -n $code ]] && curl -fsS --max-time 15 "$XM_REPO/dists/$code/Release" -o /dev/null 2>/dev/null ||
    { err "XanMod 不支持 ${code:-当前系统}，或连不上仓库"; return 1; }
  pkg=linux-xanmod-lts-x64v$lvl
  info "安装 $pkg，需要重启"
  warn "BBRv3 在丢包高的线路上不如 BBRv1"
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
    warn "默认仍启动 $(bbr_boot_kernel)，需在 GRUB 里选 XanMod"
  fi
  ok "已安装 $pkg，重启后生效"
  confirm "现在重启？" Y && { info "正在重启..."; sleep 1; reboot; }
  return 0
}

bbr_xanmod_remove() {
  local pkgs
  pkgs=$(bbr_xm_pkgs)
  [[ -n $pkgs ]] || { info "没有安装 XanMod 内核"; rm -f "$XM_LIST" "$XM_KEY"; return 0; }
  [[ -n $(find /boot -maxdepth 1 -name 'vmlinuz-*' ! -name '*xanmod*' 2>/dev/null) ]] ||
    { err "没有其它内核，卸载后无法启动"; return 1; }
  info "将卸载：$(echo $pkgs)"
  confirm "卸载 XanMod，切回系统内核？" N || return 1
  # 正在运行的内核默认不让删（debconf 询问），这里明确允许，卸载后立即重启
  echo 'linux-base linux-base/removing-running-kernel boolean false' | debconf-set-selections 2>/dev/null
  # shellcheck disable=SC2086
  DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq $pkgs >/dev/null || { err "卸载失败"; return 1; }
  rm -f "$XM_LIST" "$XM_KEY"
  command -v update-grub >/dev/null && update-grub &>/dev/null
  ok "已卸载，下次启动 $(bbr_boot_kernel)"
  if bbr_is_xanmod; then
    confirm "现在重启？" Y && { info "正在重启..."; sleep 1; reboot; }
  fi
  return 0
}

# ---- 自动调优
# TCP 握手耗时（ms），连不上返回 1
bbr_tcp_ms() {
  local t0 t1
  t0=$(date +%s%N)
  timeout 2 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null || return 1
  t1=$(date +%s%N)
  echo $(((t1 - t0) / 1000000))
}

# 探测点：每行「省份 运营商 IP 端口」
bbr_probe_targets() {
  local r
  r=$(curl -fsS --max-time 10 "$BBR_NODES_URL" 2>/dev/null) &&
    awk -F'\t' -v want=" $BBR_PROBE_PROV " '$1 == "cdn" && $2 == 4 && $6 != "" && index(want, " " $3 " ") {
      print $3, $4, $6, ($7 ? $7 : 80) }' <<<"$r" | grep . && return 0
  echo "$BBR_PROBE_FALLBACK"
}

# 并行探测，每个点 3 次：stdin 探测点 → stdout「省份 运营商 最小ms 丢包次数」（没有有效样本时最小值为 -）。
# 握手 ≥1 秒说明 SYN 丢了靠重传才连上：记一次丢包，耗时含 1 秒重传等待，不算进延迟
bbr_probe_all() {
  local prov isp ip port d i=0
  d=$(mktemp -d)
  while read -r prov isp ip port; do
    i=$((i + 1))
    (
      local min="" lost=0 v _
      for _ in 1 2 3; do
        if v=$(bbr_tcp_ms "$ip" "$port"); then
          if ((v >= 1000)); then lost=$((lost + 1)); continue; fi
          [[ -z $min ]] || ((v < min)) && min=$v
        else
          lost=$((lost + 1))
        fi
      done
      echo "$prov $isp ${min:--} $lost" >"$d/$i"
    ) &
  done
  wait
  cat "$d"/* 2>/dev/null
  rm -rf "$d"
}

# 汇总：stdin 为 bbr_probe_all 的输出 → 「延迟ms 丢包% 成功点数」，延迟取各点最小值里最大的（最远的也要跑满）
bbr_rtt_summary() {
  awk '{ n++; lost += $4; if ($3 != "-") { ok++; if ($3 > rtt) rtt = $3 } }
    END { printf "%d %d %d\n", rtt, n ? lost * 100 / (n * 3) : 0, ok }'
}

# 本机上传带宽（Mbps），失败输出空
bbr_upload_mbps() {
  local v
  v=$(head -c 50000000 /dev/zero | curl -s -o /dev/null --max-time 6 -w '%{speed_upload}' -T - -X POST "$BBR_UP_URL" 2>/dev/null)
  awk -v v="${v:-0}" 'BEGIN { m = int(v * 8 / 1000000); if (m >= 1) print m }'
}

# ---- 调优前后对比
# 字节数转成易读形式：整 MB 显示 16MB，其它按 KB
bbr_hbytes() {
  awk -v b="$1" 'BEGIN {
    if (b !~ /^[0-9]+$/) { print (b == "" ? "?" : b); exit }
    if (b >= 1048576 && b % 1048576 == 0) printf "%dMB\n", b / 1048576
    else if (b >= 1048576) printf "%.1fMB\n", b / 1048576
    else printf "%dKB\n", b / 1024 }'
}

# 当前设置快照：每行「项目|值」
bbr_snapshot() {
  local p v
  p=$(bbr_profile)
  echo "方案|$([[ -n $p ]] && bbr_profile_name "$p" || echo 未设置)"
  echo "拥塞控制|$(cc_now)"
  echo "队列|$(sysctl -n net.core.default_qdisc 2>/dev/null)"
  echo "单连接读缓冲上限|$(bbr_hbytes "$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null | awk '{print $3}')")"
  echo "单连接写缓冲上限|$(bbr_hbytes "$(sysctl -n net.ipv4.tcp_wmem 2>/dev/null | awk '{print $3}')")"
  echo "rmem_max / wmem_max|$(bbr_hbytes "$(sysctl -n net.core.rmem_max 2>/dev/null)") / $(bbr_hbytes "$(sysctl -n net.core.wmem_max 2>/dev/null)")"
  v=$(sysctl -n net.ipv4.tcp_notsent_lowat 2>/dev/null)
  echo "发送队列阈值|$([[ $v == 4294967295 ]] && echo 不限 || bbr_hbytes "$v")"
  v=$(sysctl -n net.ipv4.tcp_slow_start_after_idle 2>/dev/null)
  echo "空闲后重新慢启动|$(case $v in 0) echo 关 ;; 1) echo 开 ;; *) echo "${v:-?}" ;; esac)"
  v=$(sysctl -n net.ipv4.tcp_mtu_probing 2>/dev/null)
  echo "MTU 探测|$(case $v in 0) echo 关 ;; 1) echo 遇到黑洞时 ;; 2) echo 始终 ;; *) echo "${v:-?}" ;; esac)"
  v=$(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null)
  echo "TCP Fast Open|$(case $v in 0) echo 关 ;; 1) echo 仅客户端 ;; 2) echo 仅服务端 ;; 3) echo 双向 ;; *) echo "${v:-?}" ;; esac)"
  echo "连接队列 somaxconn|$(sysctl -n net.core.somaxconn 2>/dev/null)"
  v=$(bbr_cwnd_now)
  echo "初始拥塞窗口|${v:-10（默认）}"
}

# 对比表：bbr_diff_show 前快照 后快照（同顺序）。变了的项高亮，没变的暗色
bbr_diff_show() {
  local -a a b
  local i name va vb pad1 pad2 n=0
  mapfile -t a <<<"$1"; mapfile -t b <<<"$2"
  title "调优前后对比"
  for i in "${!a[@]}"; do
    name=${a[$i]%%|*} va=${a[$i]#*|} vb=${b[$i]#*|}
    str_width "$name"; printf -v pad1 '%*s' $((REPLY < 20 ? 20 - REPLY : 1)) ''
    str_width "$va"; printf -v pad2 '%*s' $((REPLY < 16 ? 16 - REPLY : 1)) ''
    if [[ $va == "$vb" ]]; then
      echo "   ${C_D}${name}${pad1}${va}${pad2}  （不变）${C_0}"
    else
      echo "   ${name}${pad1}${C_D}${va}${C_0}${pad2}→ ${C_G}${C_W}${vb}${C_0}"
      n=$((n + 1))
    fi
  done
  echo "   ${C_D}共 $n 项有变化${C_0}"
}

bbr_auto() {  # bbr_auto v1|v3
  local mem res rtt loss ok bw line before
  if [[ $1 == v3 ]]; then
    if ! bbr_is_xanmod; then
      if [[ -n $(bbr_xm_pkgs) ]]; then warn "XanMod 已安装，重启后再选"; return 1; fi
      info "BBRv3 需要先装 XanMod 内核"
      bbr_xanmod_install || return 1
      info "重启后再选 v → 16 → 2"
      return 0
    fi
  elif bbr_is_xanmod; then
    err "当前是 BBRv3 内核，要用 v1 请先卸载（选 9）"; return 1
  fi
  mem=$(mem_mb)
  before=$(bbr_snapshot)
  info "测国内三网延迟..."
  res=$(bbr_probe_targets | bbr_probe_all)
  read -r rtt loss ok <<<"$(bbr_rtt_summary <<<"$res")"
  # 每个运营商取最远的点
  for line in 电信 联通 移动; do
    awk -v isp="$line" '$2 == isp && $3 != "-" { if ($3 > m) m = $3; f = 1 } END { if (f) printf "  %s %dms", isp, m; else printf "  %s 不通", isp }' <<<"$res"
  done
  echo
  if ((ok == 0)); then
    warn "测不到延迟，按 150ms 算"; rtt=150
  fi
  ((loss >= 5)) && warn "丢包约 ${loss}%$([[ $1 == v3 ]] && echo "，这类线路 BBRv1 更好")"
  bbr_tune_apply auto "$mem" "$rtt" "$loss" "$before"
}

# 测带宽后应用：bbr_tune_apply 方案 内存MB 延迟ms 丢包% 调优前快照
bbr_tune_apply() {
  local p=$1 mem=$2 rtt=$3 loss=$4 before=$5 bw
  info "测上传带宽..."
  bw=$(bbr_upload_mbps)
  if [[ -z $bw ]]; then
    warn "测速失败，按 1000Mbps 算"; bw=1000
  fi
  ((bw > 100000)) && bw=100000
  info "带宽 ${bw}Mbps，延迟 ${rtt}ms → 缓冲 $(($(bbr_bdp_buf "$bw" "$rtt" "$mem") >> 20)) MB"
  bbr_apply "$p" "$mem" "$bw" "$rtt" || return 1
  info "丢包 ${loss}% → 初始窗口 $(bbr_cwnd_pick "$loss")"
  bbr_cwnd_set "$(bbr_cwnd_pick "$loss")" || warn "初始窗口没设上，不影响 BBR"
  bbr_diff_show "$before" "$(bbr_snapshot)"
  return 0
}

# 落地机探测点：bbr_landing_targets 中转机地址 → 每行「名称 - 地址 端口」。
# 地址可写 host、host:端口、[IPv6]:端口 或裸 IPv6，默认端口 443
bbr_landing_targets() {
  local a=$1 host port=443
  if [[ -n $a ]]; then
    if [[ $a =~ ^\[(.+)\]:([0-9]+)$ ]]; then host=${BASH_REMATCH[1]} port=${BASH_REMATCH[2]}
    elif [[ $a =~ ^\[(.+)\]$ ]]; then host=${BASH_REMATCH[1]}
    elif [[ $a == *:*:* ]]; then host=$a
    elif [[ $a =~ ^([^:]+):([0-9]+)$ ]]; then host=${BASH_REMATCH[1]} port=${BASH_REMATCH[2]}
    else host=$a; fi
    echo "中转机 - $host $port"
  fi
  awk '{print $1, "-", $2, $3}' <<<"$BBR_LANDING_SITES"
}

bbr_landing() {
  local mem before relay res rtt loss ok
  mem=$(mem_mb)
  before=$(bbr_snapshot)
  read -rp " 中转机地址（可带端口，默认 443；回车跳过）: " relay || relay=
  relay=${relay//[[:space:]]/}
  info "测延迟..."
  res=$(bbr_landing_targets "$relay" | bbr_probe_all)
  # 只显示名称和延迟，不回显地址
  awk '{ printf "  %s %s", $1, ($3 == "-" ? "不通" : $3 "ms") } END { print "" }' <<<"$res"
  [[ -n $relay ]] && ! awk '$1 == "中转机" && $3 != "-" { f = 1 } END { exit !f }' <<<"$res" &&
    warn "中转机测不到（端口没开？），只按网站延迟算"
  read -r rtt loss ok <<<"$(bbr_rtt_summary <<<"$res")"
  if ((ok == 0)); then
    warn "测不到延迟，按 50ms 算"; rtt=50
  fi
  bbr_tune_apply landing "$mem" "$rtt" "$loss" "$before"
}

# ---- 初始拥塞窗口（initcwnd / initrwnd）
tpl_initcwnd_sh() {
  cat <<'__TPL__'
#@embed templates/initcwnd.sh
__TPL__
}
tpl_initcwnd_service() {
  cat <<'__TPL__'
#@embed templates/initcwnd.service
__TPL__
}
bbr_cwnd_unit() { tpl_render initcwnd_service SCRIPT="$CWND_SCRIPT"; }

# 当前默认路由上的 initcwnd，没设置时为空（内核默认 10）
bbr_cwnd_now() { { ip -4 route show default; ip -6 route show default; } 2>/dev/null | grep -o 'initcwnd [0-9]*' | awk 'NR == 1 {print $2}'; }

# 自动调优用的窗口：握手丢包严重时取小一点，免得新连接一开始的突发加重丢包
bbr_cwnd_pick() { if (($1 >= 20)); then echo 16; else echo 32; fi; }

bbr_cwnd_set() {  # 窗口
  local n=$1 before after
  before=$({ ip -4 route show default; ip -6 route show default; } 2>/dev/null | grep -c .)
  tpl_write "$CWND_SCRIPT" tpl_render initcwnd_sh WIN="$n" || return 1
  chmod 755 "$CWND_SCRIPT"
  "$CWND_SCRIPT" "$n" 2>&1 | sed 's/^/    /'
  after=$({ ip -4 route show default; ip -6 route show default; } 2>/dev/null | grep -c .)
  ((after == before)) || warn "默认路由数量变了（$before → $after），请检查 ip route"
  # 能改的默认路由都要设上（RA / nhid 路由由内核管理，脚本跳过）：一条都没设上就撤销，部分成功时提示
  local total set
  total=$({ ip -4 route show default; [[ -e $DV6_CONF ]] || ip -6 route show default; } 2>/dev/null | grep -v '^[[:space:]]' | grep -vcE ' proto ra | nhid ')
  set=$({ ip -4 route show default; ip -6 route show default; } 2>/dev/null | grep -c "initcwnd $n ")
  if ((total == 0)); then
    err "默认路由由 RA 管理，无法设置"; bbr_cwnd_off quiet; return 1
  fi
  if ((set == 0)); then
    err "设置失败（容器常见），已撤销"
    bbr_cwnd_off quiet; return 1
  fi
  ((set < total)) && warn "只设置成功 $set / $total 条路由"
  { ip -4 route show default; ip -6 route show default; } 2>/dev/null | grep -qE ' proto ra | nhid ' &&
    info "IPv6 路由由 RA 管理，已跳过"
  [[ -e $DV6_CONF ]] && info "IPv6 路由由 DynamicV6 管理，已跳过"
  if has_systemd; then
    tpl_write "$CWND_UNIT_FILE" bbr_cwnd_unit || return 1
    svc_daemon_reload; svc_enable "$CWND_UNIT"
  else
    mkdir -p "${CWND_LOCALD%/*}"
    printf '#!/bin/sh
# 由 v（server-harden） 生成
%s >/dev/null 2>&1 &
' "$CWND_SCRIPT" >"$CWND_LOCALD"
    chmod 755 "$CWND_LOCALD"
    svc_enable local default
  fi
  ok "初始窗口已设为 $n"
}

bbr_cwnd_off() {  # [quiet]
  [[ -x $CWND_SCRIPT ]] && "$CWND_SCRIPT" 0 &>/dev/null
  if [[ -f $CWND_UNIT_FILE ]]; then
    svc_disable_now "$CWND_UNIT"; rm -f "$CWND_UNIT_FILE"; svc_daemon_reload
  fi
  rm -f "$CWND_LOCALD" "$CWND_SCRIPT"
  [[ ${1:-} == quiet ]] || ok "初始窗口已恢复默认（10）"
}

bbr_cwnd_menu() {
  title "初始拥塞窗口"
  cat <<'EOF'
  新连接一开始能连发的包数（内核默认 10 个，约 14KB）。调大后网页、API 这类短连接起步更快；
  对代理的大流量下载影响很小。丢包严重的线路不宜过大。同时设置 initrwnd（初始接收窗口）。
EOF
  info "当前：$(bbr_cwnd_now || true)$([[ -z $(bbr_cwnd_now) ]] && echo "默认 10")"
  echo
  ui_item 1 "16（丢包多）"
  ui_item 2 "32（推荐）"
  ui_item 3 "64（干净大带宽）"
  ui_item 4 "恢复默认（10）"
  local c
  ui_prompt c
  case $c in
    1) bbr_cwnd_set 16 ;; 2) bbr_cwnd_set 32 ;; 3) bbr_cwnd_set 64 ;;
    4) bbr_cwnd_off ;;
  esac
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
  ui_item 1 "自动调优（推荐）"
  ui_item 2 "自动调优 BBRv3"
  ui_item 3 "标准 BBR"
  ui_item 4 "均衡优化"
  ui_item 5 "跨境高延迟"
  ui_item 6 "低延迟"
  ui_item 7 "按带宽定制"
  ui_item 8 "恢复默认"
  if [[ -n $(bbr_xm_pkgs) ]]; then
    ui_item 9 "卸载 BBRv3 内核"
  else
    ui_item 9 "安装 BBRv3 内核"
  fi
  ui_item 10 "初始拥塞窗口"
  ui_item 11 "落地机调优（按到中转机的延迟）"
  local c mem bw rtt
  ui_prompt c
  mem=$(mem_mb)
  case $c in
    [1-7]|11)
      grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || modprobe tcp_bbr &>/dev/null
      if ! grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
        if in_container; then err "容器无法开启 BBR，需服务商在宿主机开"
        else err "内核不支持 BBR（需 4.9+）"; fi
        return
      fi
      in_container && warn "容器可能改不了部分参数"
      ;;&
    1) bbr_auto v1 || return ;;
    2) bbr_auto v3 || return; bbr_is_xanmod || return ;;
    3) bbr_apply basic "$mem" ;;
    4) bbr_apply balanced "$mem" ;;
    5) bbr_apply longhaul "$mem" ;;
    6) bbr_apply lowlat "$mem" ;;
    7)
            bbr_read_num bw "带宽（Mbps）" 1 100000 || return
      bbr_read_num rtt "延迟（ms）" 1 1000 || return
      local buf cap
      buf=$(bbr_bdp_buf "$bw" "$rtt" "$mem") cap=$(bbr_buf_cap "$mem" big)
      info "缓冲区 $((buf >> 20)) MB"
      ((buf >= cap && bw * rtt * 250 > cap)) && warn "受内存限制只能 $((cap >> 20)) MB，跑不满该带宽"
      bbr_apply custom "$mem" "$bw" "$rtt" ;;
    8)
      bbr_restore_orig
      rm -f "$BBR_FILE" "$BBR_ORIG"
      bbr_cwnd_off quiet
      # 应用方案时注释掉的 sysctl.conf 同名设置，恢复回来（重启后生效）
      sed -i -E 's/^# server-harden: (net\.(core|ipv4)\.)/\1/' /etc/sysctl.conf 2>/dev/null
      ok "已恢复为 $(cc_now)，队列 $(sysctl -n net.core.default_qdisc 2>/dev/null)"
      return ;;
    9)
      if [[ -n $(bbr_xm_pkgs) ]]; then bbr_xanmod_remove; else bbr_xanmod_install; fi
      return ;;
    10) bbr_cwnd_menu; return ;;
    11) bbr_landing || return ;;
    *) return ;;
  esac
  if [[ $(cc_now) == bbr ]]; then
    ok "已应用：$(bbr_profile_name "$(bbr_profile)")"
    # 4.13 起 BBR 自带 pacing，不依赖 fq，已存在网卡的队列要等重启才换也没关系；更老的内核才需要提示
    bbr_kernel_ge 4 13 || info "旧内核需重启后完全生效"
  else
    err "开启失败，当前为 $(cc_now)"
  fi
}
