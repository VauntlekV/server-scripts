# ---------- 16. BBR ----------
# 方案写在 $BBR_FILE 里，第二行「# profile: 名称」标记当前方案。
# 首次应用前把要改的参数原值存到 $BBR_ORIG，「恢复默认」和切换方案时先还原，避免旧方案的参数残留。
# 缓冲区上限按内存定（留出内核保留内存余量：512M 机实测约 464M、2G 机约 1950M）：
#   <400M 16MB，<1800M 32MB，<3800M 64MB，≥3800M 128MB
#   同时按总内存 12%/16%/20% 设置 tcp_mem，避免小内存机默认 tcp_mem 过小在多并发高 BDP 下压扁发送缓冲。
# rmem_max ≥ 8MB 同时满足 Hysteria2（quic-go 需要约 7MB 的 UDP 接收缓冲）。
readonly BBR_ORIG=$STATE_DIR/bbr.orig
readonly BBR_KEYS="net.core.default_qdisc net.ipv4.tcp_congestion_control net.core.rmem_max net.core.wmem_max
net.ipv4.tcp_rmem net.ipv4.tcp_wmem net.ipv4.tcp_mem net.ipv4.tcp_notsent_lowat net.ipv4.tcp_slow_start_after_idle
net.ipv4.tcp_mtu_probing net.ipv4.tcp_fastopen net.core.netdev_max_backlog net.core.somaxconn net.ipv4.tcp_max_syn_backlog"
# BBRv3：装 XanMod LTS 内核（自带 BBRv3，名字仍是 bbr）。仓库按系统代号分 suite（旧的 releases suite 已停用）
readonly XM_LIST=/etc/apt/sources.list.d/xanmod-server-harden.list
readonly XM_KEY=/etc/apt/keyrings/xanmod-server-harden.asc
readonly XM_REPO=http://deb.xanmod.org
# 自动调优：到国内的延迟用 TcpQuality 作者维护的三网节点（getNodes），拉不到时用北京三网兜底；
# 本机带宽用 Cloudflare 测速上传（最多 6 秒 / 50MB，扣除握手耗时）。
readonly BBR_NODES_URL='https://tcpquality.ibsgss.uk/getNodes?format=tsv&scope=v4'
readonly BBR_PROBE_PROV="北京 上海 广东"
readonly BBR_PROBE_FALLBACK="北京 电信 106.37.68.13 80
北京 联通 221.222.185.232 80
北京 移动 211.136.25.153 80"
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
readonly CWND_NETWORKD_DIR=/etc/systemd/network
readonly CWND_DROPIN=50-server-harden-initcwnd.conf
readonly DV6_CONF=/etc/dynamicv6-next/guest.json  # 商家 DynamicV6 程序管理 IPv6 路由时不碰 IPv6 默认路由

cc_now() { sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null; }

# 默认路由网卡（去重）
bbr_default_devs() {
  { ip -4 route show default; ip -6 route show default; } 2>/dev/null |
    awk '{for (i = 1; i < NF; i++) if ($i == "dev") { if (!seen[$(i+1)]++) print $(i+1); break }}'
}

# 首行「根类型 句柄」，随后是 mq 的直接叶子「类型 parent」。
bbr_qdisc_tree() {
  tc qdisc show dev "$1" 2>/dev/null | awk '
    $1 == "qdisc" && $4 == "root" {root = $2; major = $3}
    $1 == "qdisc" && $4 == "parent" {parent[++n] = $5; leaf[n] = $2}
    END {
      if (root == "") exit
      print root, major
      if (root == "mq") for (i = 1; i <= n; i++) {
        p = parent[i]
        if (index(p, major) == 1 || (major == "0:" && p ~ /^:/)) print leaf[i], p
      }
    }'
}

# 默认网卡实际生效的队列（拿不到时回退到 default_qdisc）
bbr_qdisc_now() {
  local dev tree q=""
  if command -v tc >/dev/null; then
    dev=$(bbr_default_devs | awk 'NR == 1 {print}')
    if [[ -n $dev ]] && tree=$(bbr_qdisc_tree "$dev"); then
      q=$(awk 'NR == 1 {root = $1} NR == 2 {leaf = $1} NR > 2 && $1 != leaf {mixed = 1}
        END {if (root != "") print root (leaf == "" ? "" : "/" (mixed ? "mixed" : leaf))}' <<<"$tree")
    fi
  fi
  [[ -n $q ]] && echo "$q" || sysctl -n net.core.default_qdisc 2>/dev/null
}

bbr_qdisc_dev() {  # 网卡 目标类型 [restore]
  local dev=$1 q=$2 tree root handle kind parent queue desired rc=0
  local -A orig_leaf=()
  tree=$(bbr_qdisc_tree "$dev") || return 1
  read -r root handle <<<"$tree"
  if [[ -n $root && $root != mq && $handle != 0: ]]; then
    # 旧版曾覆盖多队列根。删掉显式根后，内核可能会自动补回 mq。
    tc qdisc del dev "$dev" root 2>/dev/null || return 1
    tree=$(bbr_qdisc_tree "$dev") || return 1
    read -r root handle <<<"$tree"
  fi
  if [[ $root != mq ]]; then
    tc qdisc replace dev "$dev" root "$q" 2>/dev/null
    return
  fi
  if [[ $handle == 0: ]]; then
    tc qdisc replace dev "$dev" root handle 1: mq 2>/dev/null || return 1
    tree=$(bbr_qdisc_tree "$dev") || return 1
  fi
  if [[ ${3:-} == restore && -s $BBR_ORIG ]]; then
    while read -r queue kind; do
      orig_leaf[$queue]=$kind
    done < <(awk -v dev="$dev" '$1 == "#" && $2 == "qdisc:" && $3 == dev && NF == 5 {print $4, $5}' "$BBR_ORIG")
  fi
  while read -r kind parent; do
    [[ $parent == *:?* ]] || continue
    queue=${parent#*:}
    desired=${orig_leaf[$queue]:-$q}
    [[ $kind == "$desired" ]] || tc qdisc replace dev "$dev" parent "$parent" "$desired" 2>/dev/null || rc=1
  done <<<"$tree"
  return "$rc"
}

# 立即切换默认网卡的实时队列（无需重启；容器或无 tc 时跳过）
bbr_qdisc_apply() {
  local q=${1:-} dev
  [[ -n $q ]] && command -v tc >/dev/null || return 0
  while read -r dev; do
    bbr_qdisc_dev "$dev" "$q" "${2:-}" || true
  done < <(bbr_default_devs)
}

bbr_profile() { sed -n 's/^# profile: //p' "$BBR_FILE" 2>/dev/null | head -n1; }
bbr_profile_name() {
  case $1 in
    basic) echo "标准" ;; balanced) echo "均衡优化" ;; longhaul) echo "跨境高延迟" ;;
    lowlat) echo "低延迟" ;; custom*) echo "定制 ${1#custom }" ;; auto*) echo "自动 ${1#auto }" ;;
    landing*) echo "落地 ${1#landing }" ;; *) echo "$1" ;;
  esac
}

# 单连接缓冲区上限（字节）：bbr_buf_cap 内存MB
bbr_buf_cap() {
  local mem=$1 mb
  if ((mem < 400)); then mb=16; elif ((mem < 1800)); then mb=32; elif ((mem < 3800)); then mb=64; else mb=128; fi
  echo $((mb << 20))
}

# TCP 全局内存阈值（页数，总内存 12% / 16% / 20%）：bbr_tcp_mem 内存MB [页大小字节]
bbr_tcp_mem() {
  local ps=${2:-$(getconf PAGESIZE 2>/dev/null || echo 4096)} total
  ((ps > 0)) || ps=4096
  total=$(($1 * 1048576 / ps))
  echo "$((total * 12 / 100)) $((total * 16 / 100)) $((total * 20 / 100))"
}

# 2×BDP 加 2MiB 余量（接收窗口会预留空间），向上取 2 的幂，限制在 8MiB 到上限之间。
bbr_bdp_buf() {  # 带宽Mbps 延迟ms 内存MB
  local bdp=$(($1 * $2 * 125)) cap buf=$((8 << 20))
  cap=$(bbr_buf_cap "$3")
  while ((buf < bdp * 2 + (2 << 20) && buf < cap)); do buf=$((buf * 2)); done
  echo "$buf"
}

# 生成配置：bbr_conf 方案 内存MB [带宽Mbps 延迟ms]
bbr_conf() {
  local p=$1 mem=$2 buf tag=$1
  case $p in
    basic) ;;
    auto|landing) buf=$(bbr_bdp_buf "$3" "$4" "$mem"); tag="$p ${3}Mbps/${4}ms" ;;
    *) return 1 ;;
  esac
  printf '# 由 vkit 生成\n# profile: %s\n' "$tag"
  printf 'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n'
  [[ $p == basic ]] && return 0
  cat <<EOF
net.core.rmem_max = $buf
net.core.wmem_max = $buf
net.ipv4.tcp_rmem = 4096 131072 $buf
net.ipv4.tcp_wmem = 4096 16384 $buf
net.ipv4.tcp_mem = $(bbr_tcp_mem "$mem")
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.core.netdev_max_backlog = 16384
net.core.somaxconn = 4096
net.ipv4.tcp_max_syn_backlog = 8192
EOF
}

bbr_save_orig() {
  mkdir -p "$STATE_DIR"
  local k v dev
  if [[ ! -s $BBR_ORIG && ! -f $BBR_FILE ]] && command -v tc >/dev/null; then
    # 记录每个硬件队列的原类型，句柄的主编号在赋值后可能变化。
    while read -r dev; do
      bbr_qdisc_tree "$dev" | awk -v dev="$dev" 'NR > 1 {split($2, p, ":"); print "# qdisc:", dev, p[2], $1}'
    done < <(bbr_default_devs) >>"$BBR_ORIG"
  fi
  for k in $BBR_KEYS; do
    [[ -s $BBR_ORIG ]] && grep -q "^${k} =" "$BBR_ORIG" && continue
    v=$(sysctl -n "$k" 2>/dev/null) || continue
    # 旧版本已开过 BBR（有 $BBR_FILE 但没存原值）：当前值是我们改的，记为内核默认
    if [[ -f $BBR_FILE ]] && grep -q "^[[:space:]]*${k}[[:space:]]*=" "$BBR_FILE"; then
      case $k in
        net.ipv4.tcp_congestion_control) v=cubic ;;
        net.core.default_qdisc) v=fq_codel ;;
        net.ipv4.tcp_notsent_lowat) v=4294967295 ;;
      esac
    fi
    printf '%s = %s\n' "$k" "${v//$'\t'/ }" >>"$BBR_ORIG"
  done
}

bbr_restore_orig() {
  local orig_q=fq_codel
  if [[ -s $BBR_ORIG ]]; then
    sysctl -p "$BBR_ORIG" &>/dev/null
    orig_q=$(sed -n 's/^net\.core\.default_qdisc = //p' "$BBR_ORIG" 2>/dev/null | head -n1)
  else  # 旧版本开启的 BBR 没有存原值
    sysctl -qw net.ipv4.tcp_congestion_control=cubic net.core.default_qdisc=fq_codel &>/dev/null
  fi
  if grep -qE '^[[:space:]]*net\.ipv4\.tcp_notsent_lowat[[:space:]]*=' "$BBR_FILE" 2>/dev/null &&
      ! grep -q '^net\.ipv4\.tcp_notsent_lowat =' "$BBR_ORIG" 2>/dev/null; then
    sysctl -qw net.ipv4.tcp_notsent_lowat=4294967295 &>/dev/null
  fi
  bbr_qdisc_apply "${orig_q:-fq_codel}" restore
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
  local conf out keys
  conf=$(bbr_conf "$@") || return 1
  bbr_save_orig
  bbr_restore_orig
  modprobe tcp_bbr &>/dev/null
  sysctl_write "$BBR_FILE" <<<"$conf" || { err "写入 $BBR_FILE 失败"; return 1; }
  # 注释掉 sysctl.conf 里仍由本方案设置的键，解开旧版发送队列阈值的注释。
  keys=$(sed -n 's/^\([a-z0-9._]*\) = .*/\1/p' "$BBR_FILE" | paste -sd'|' | sed 's/\./\\./g')
  sed -i -E "${keys:+/^[[:space:]]*($keys)[[:space:]]*=/s/^/# server-harden: /;}s/^# server-harden: ([[:space:]]*net\.ipv4\.tcp_notsent_lowat[[:space:]]*=)/\1/" /etc/sysctl.conf 2>/dev/null
  bbr_qdisc_apply fq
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
  info "当前 $(cc_now) + $(bbr_qdisc_now)，方案：$([[ -n $p ]] && bbr_profile_name "$p" || echo 未设置)"
  info "单连接缓冲上限 读 $(($(sysctl -n net.core.rmem_max 2>/dev/null || echo 0) >> 10)) KB / 写 $(($(sysctl -n net.core.wmem_max 2>/dev/null || echo 0) >> 10)) KB"
  info "初始拥塞窗口：$(bbr_cwnd_now || true)$([[ -z $(bbr_cwnd_now) ]] && echo "默认 10")"
}

# x86-64 psABI 等级（同 XanMod 的 check_x86-64_psabi.sh）：bbr_psabi [CPU flags]，不支持 x86-64 输出 0
# shellcheck disable=SC2120  # CPU flags 参数只在测试里传，平时读 /proc/cpuinfo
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
# TCP 握手耗时（ms），计时放在子进程内去掉 fork 开销；连不上返回 1
bbr_tcp_ms() {
  timeout 2 bash -c 't0=$(date +%s%N); exec 3<>/dev/tcp/"$1"/"$2" 2>/dev/null || exit 1; t1=$(date +%s%N); echo $(((t1 - t0) / 1000000))' _ "$1" "$2" 2>/dev/null
}

# 探测点：每行「省份 运营商 IP 端口 [备用IP 备用端口]」
bbr_probe_targets() {
  local r
  r=$(curl -fsS --retry 1 --connect-timeout 5 --max-time 10 "$BBR_NODES_URL" 2>/dev/null) &&
    awk -F'\t' -v want=" $BBR_PROBE_PROV " 'function ip4(x) { return x ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ }
      function pt(x) { return x ~ /^[0-9]+$/ && x + 0 >= 1 && x + 0 <= 65535 }
      $1 == "cdn" && $2 == 4 && ip4($6) && index(want, " " $3 " ") && $3 !~ /[[:space:]]/ && $4 !~ /[[:space:]]/ {
      p = ($7 ? $7 : 80); bp = ($11 ? $11 : 80)
      if (!pt(p)) next; if ($10 != "" && (!ip4($10) || !pt(bp))) $10 = ""
      if ($10 != "" && ($10 != $6 || bp != p)) print $3, $4, $6, p, $10, bp
      else print $3, $4, $6, p }' <<<"$r" | grep . && return 0
  echo "$BBR_PROBE_FALLBACK"
}

# 单个探测点 3 次握手：bbr_probe_host 主机/IP 端口 → 「最小ms 丢包次数」（无有效样本时最小值为 -）
# 域名先解析一次去掉 DNS 耗时；握手 ≥1 秒说明 SYN 丢了靠重传才连上，记为丢包、不算进延迟
bbr_probe_host() {
  local host=$1 port=$2 min="" lost=0 v _ r
  if [[ $host != *:* && ! $host =~ ^[0-9.]+$ ]] && command -v getent >/dev/null; then
    r=$(getent ahosts "$host" 2>/dev/null | awk 'NR == 1 {print $1}')
    [[ -n $r ]] && host=$r
  fi
  for _ in 1 2 3; do
    if v=$(bbr_tcp_ms "$host" "$port"); then
      if ((v >= 1000)); then lost=$((lost + 1)); continue; fi
      [[ -z $min ]] || ((v < min)) && min=$v
    else
      lost=$((lost + 1))
    fi
  done
  echo "${min:--} $lost"
}

# 并行探测：stdin 探测点 → stdout「省份 运营商 最小ms 丢包次数」；主节点全不通且有备用点时自动回退备用点
bbr_probe_all() {
  local prov isp ip port bip bport d i=0
  d=$(mktemp -d)
  while read -r prov isp ip port bip bport; do
    [[ -n $ip && -n $port ]] || continue
    i=$((i + 1))
    (
      local min lost
      read -r min lost <<<"$(bbr_probe_host "$ip" "$port")"
      if [[ $min == - && -n ${bip:-} && -n ${bport:-} ]]; then
        read -r min lost <<<"$(bbr_probe_host "$bip" "$bport")"
      fi
      echo "$prov $isp $min $lost" >"$d/$i"
    ) &
  done
  wait
  cat "$d"/* 2>/dev/null
  rm -r -f "$d"
}

# 汇总：stdin 为 bbr_probe_all 的输出 → 「延迟ms 丢包% 成功点数」
# 延迟取各点最小值里最大的（最远的也要跑满）；丢包率只按有响应的点算，避免个别死节点误拉高丢包
bbr_rtt_summary() {
  awk '{ n++; if ($3 != "-") { ok++; lost += $4; if ($3 > rtt) rtt = $3 } }
    END { printf "%d %d %d\n", rtt, ok ? lost * 100 / (ok * 3) : (n ? 100 : 0), ok }'
}

# 根据 curl 计时与上传字节算纯传输带宽（Mbps，扣除 DNS/TCP/TLS 握手耗时）
bbr_upload_calc() {  # pretransfer秒 total秒 bytes
  LC_ALL=C awk -v pre="${1:-0}" -v tot="${2:-0}" -v sz="${3:-0}" 'BEGIN {
    t = tot - pre; if (t <= 0.01) t = tot
    if (t > 0 && sz > 0) { m = int(sz * 8 / t / 1000000); if (m >= 1) print m }
  }'
}

# 本机上传带宽（Mbps），失败输出空；遇 CF 偶发 100-continue / 尾部卡死时重试一次取较高值
bbr_upload_mbps() {
  local _ out rc code pre tot sz m best=0
  for _ in 1 2; do
    out=$(head -c 50000000 /dev/zero | curl -s -o /dev/null --max-time 6 \
      -w '%{http_code} %{time_pretransfer} %{time_total} %{size_upload}' \
      -T - -X POST "$BBR_UP_URL" 2>/dev/null)
    rc=$?
    read -r code pre tot sz <<<"$out"
    m=$(bbr_upload_calc "${pre:-0}" "${tot:-0}" "${sz:-0}")
    [[ -n $m ]] && ((m > best)) && best=$m
    # 正常完成（200），或慢速线路正常跑满 6 秒（≤25MB 且非 100 卡死）无需重试
    if ((rc == 0)) && [[ ${code:-} == 200 ]]; then break; fi
    if ((rc == 28)) && [[ ${code:-} != 100 && ${sz:-0} -gt 0 && ${sz:-0} -le 25000000 ]]; then break; fi
  done
  ((best >= 1)) && echo "$best"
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
  local p v ps
  p=$(bbr_profile)
  echo "方案|$([[ -n $p ]] && bbr_profile_name "$p" || echo 未设置)"
  echo "拥塞控制|$(cc_now)"
  echo "队列|$(bbr_qdisc_now)"
  echo "单连接读缓冲上限|$(bbr_hbytes "$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null | awk '{print $3}')")"
  echo "单连接写缓冲上限|$(bbr_hbytes "$(sysctl -n net.ipv4.tcp_wmem 2>/dev/null | awk '{print $3}')")"
  echo "rmem_max / wmem_max|$(bbr_hbytes "$(sysctl -n net.core.rmem_max 2>/dev/null)") / $(bbr_hbytes "$(sysctl -n net.core.wmem_max 2>/dev/null)")"
  v=$(sysctl -n net.ipv4.tcp_mem 2>/dev/null | awk '{print $3}')
  ps=$(getconf PAGESIZE 2>/dev/null || echo 4096)
  echo "TCP 全局内存上限|$([[ $v =~ ^[0-9]+$ ]] && bbr_hbytes $((v * ps)) || echo "?")"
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
    err "当前是 BBRv3 内核，要用 v1 请先卸载（选 5）"; return 1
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
  local p=$1 mem=$2 rtt=$3 loss=$4 before=$5 bw cur_wmem
  # 全新机器若仍是 cubic 或默认小缓冲，先保存原值再临时开 BBR + 16MB 写缓冲测速，避免旧参数压低带宽
  bbr_save_orig
  cur_wmem=$(sysctl -n net.core.wmem_max 2>/dev/null || echo 0)
  if [[ $(cc_now) != bbr ]] || ((cur_wmem < (16 << 20))); then
    modprobe tcp_bbr &>/dev/null
    sysctl -qw net.core.default_qdisc=fq net.ipv4.tcp_congestion_control=bbr \
      net.core.wmem_max=$((16 << 20)) net.ipv4.tcp_wmem="4096 16384 $((16 << 20))" 2>/dev/null
    bbr_qdisc_apply fq
  fi
  info "测上传带宽..."
  bw=$(bbr_upload_mbps)
  if [[ -z $bw ]]; then
    warn "测速失败，按 1000Mbps 算"; bw=1000
  fi
  ((bw > 100000)) && bw=100000
  info "带宽 ${bw}Mbps，延迟 ${rtt}ms → 缓冲 $(($(bbr_bdp_buf "$bw" "$rtt" "$mem") >> 20)) MB"
  bbr_apply "$p" "$mem" "$bw" "$rtt" || { bbr_restore_orig; return 1; }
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

# DHCP 续租时由 networkd 设置 IPv4 窗口，其它路由仍由开机脚本处理。
bbr_cwnd_dropins() {  # 窗口（0 清理）
  local n=$1 ver dev status nf f tmp changed=0
  local -A keep=()
  if ((n > 0)) && svc_active systemd-networkd; then
    ver=$(systemctl --version 2>/dev/null | awk 'NR == 1 {print $2+0}')
    if ((${ver:-0} >= 255)); then
      while read -r dev; do
        # status 先完整读取，避免提前退出的 grep 在 pipefail 下触发 SIGPIPE。
        status=$(LC_ALL=C networkctl --no-pager status "$dev" 2>/dev/null) || continue
        grep -Eq 'State: [a-z-]+ \((configured|configuring)\)' <<<"$status" || continue
        nf=$(awk '/^[[:space:]]*Network File:/ {sub(/^[[:space:]]*Network File:[[:space:]]*/, ""); print; exit}' <<<"$status")
        [[ $nf == /*.network && -f $nf ]] || continue
        f=$CWND_NETWORKD_DIR/${nf##*/}.d/$CWND_DROPIN
        [[ ${keep[$f]:-} ]] && continue
        keep[$f]=1
        if mkdir -p "${f%/*}" && tmp=$(mktemp "$f.XXXXXX"); then
          if printf '# 由 vkit 生成\n[DHCPv4]\nInitialCongestionWindow=%s\nInitialAdvertisedReceiveWindow=%s\n' "$n" "$n" >"$tmp" &&
              chmod 644 "$tmp" && mv -f "$tmp" "$f"; then
            changed=1; continue
          fi
          rm -f "$tmp"
        fi
        warn "写入 $f 失败"
      done < <(ip -4 route show default 2>/dev/null | awk '
        $1 == "default" {
          dev = ""; dhcp = 0
          for (i = 1; i < NF; i++) {
            if ($i == "dev") dev = $(i+1)
            if ($i == "proto" && $(i+1) == "dhcp") dhcp = 1
          }
          if (dhcp && dev != "" && !seen[dev]++) print dev
        }')
    fi
  fi
  for f in "$CWND_NETWORKD_DIR"/*.network.d/"$CWND_DROPIN"; do
    [[ -e $f || -L $f ]] || continue
    [[ ${keep[$f]:-} ]] && continue
    if rm -f "$f"; then
      rmdir "${f%/*}" 2>/dev/null || true  # 保留含有其它 drop-in 的目录
      changed=1
    else
      warn "删除 $f 失败"
    fi
  done
  ((changed == 0)) || info "networkd 将在下次启动时读取窗口配置"
}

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
  set=$({ ip -4 route show default; ip -6 route show default; } 2>/dev/null | grep -cE "initcwnd $n( |$)")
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
    svc_daemon_reload
    systemctl reenable "$CWND_UNIT" &>/dev/null || svc_enable "$CWND_UNIT"
    svc_restart "$CWND_UNIT" &>/dev/null || true
  else
    mkdir -p "${CWND_LOCALD%/*}"
    printf '#!/bin/sh
# 由 vkit 生成
%s >/dev/null 2>&1 &
' "$CWND_SCRIPT" >"$CWND_LOCALD"
    chmod 755 "$CWND_LOCALD"
    svc_enable local default
  fi
  bbr_cwnd_dropins "$n"
  ok "初始窗口已设为 $n"
}

bbr_cwnd_off() {  # [quiet]
  [[ -x $CWND_SCRIPT ]] && "$CWND_SCRIPT" 0 &>/dev/null
  if [[ -f $CWND_UNIT_FILE ]]; then
    svc_disable_now "$CWND_UNIT"; rm -f "$CWND_UNIT_FILE"; svc_daemon_reload
  fi
  rm -f "$CWND_LOCALD" "$CWND_SCRIPT"
  bbr_cwnd_dropins 0
  [[ ${1:-} == quiet ]] || ok "初始窗口已恢复默认（10）"
}

bbr_menu() {
  title "BBR 拥塞控制"
  bbr_show
  echo
  ui_item 1 "自动调优（推荐）"
  ui_item 2 "自动调优 BBRv3"
  ui_item 3 "落地机调优（按到中转机的延迟）"
  ui_item 4 "恢复默认"
  if [[ -n $(bbr_xm_pkgs) ]]; then
    ui_item 5 "卸载 BBRv3 内核"
  else
    ui_item 5 "安装 BBRv3 内核"
  fi
  local c
  ui_prompt c
  case $c in
    1|2|3)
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
    3) bbr_landing || return ;;
    4)
      bbr_restore_orig
      rm -f "$BBR_FILE" "$BBR_ORIG"
      bbr_cwnd_off quiet
      # 应用方案时注释掉的 sysctl.conf 同名设置，恢复回来（重启后生效）
      sed -i -E 's/^# server-harden: (net\.(core|ipv4)\.)/\1/' /etc/sysctl.conf 2>/dev/null
      ok "已恢复为 $(cc_now)，队列 $(bbr_qdisc_now)"
      return ;;
    5)
      if [[ -n $(bbr_xm_pkgs) ]]; then bbr_xanmod_remove; else bbr_xanmod_install; fi
      return ;;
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
