# ---------- 24/25. 重装为 Debian 13 ----------
# 用 Debian 官方网络安装器 + preseed 全自动重装（原理见文件头）。全部在子 shell 中运行，
# 变量不污染主脚本，ri_die 只退出重装流程。
readonly RI_SUITE=trixie
readonly RI_WORK=/boot/debian13-reinstall
# 必须排在 10_linux 之后：排在前面会成为 GRUB 默认项（GRUB_DEFAULT=0），安装器失败后每次重启都再进安装器
readonly RI_GRUB=/etc/grub.d/45_debian13_reinstall
readonly RI_GRUB_OLD=/etc/grub.d/09_debian13_reinstall
readonly RI_ENTRY=debian13-reinstall
readonly RI_KEYRING=/usr/share/keyrings/debian-archive-keyring.gpg

ri_die() { err "$*"; exit 1; }

# ri_ask 变量名 "提示" 默认值
ri_ask() {
  local __v
  read -rp "$2${3:+ [$3]}: " __v || true
  printf -v "$1" '%s' "${__v:-${3:-}}"
}

ARCH="" OS_ID=""

ri_preflight() {
  [[ $EUID -eq 0 ]] || ri_die "请以 root 运行"
  # shellcheck disable=SC1091
  OS_ID=$(. /etc/os-release 2>/dev/null && echo "${ID:-}")
  [[ $OS_ID == debian || $OS_ID == ubuntu ]] ||
    ri_die "当前系统需为 Debian / Ubuntu（依赖 update-grub / grub-reboot 与 debian-archive-keyring）；Alpine 请用商家面板重装"
  ARCH=$(dpkg --print-architecture)
  [[ $ARCH == amd64 || $ARCH == arm64 ]] || ri_die "不支持的架构：$ARCH"
  if systemd-detect-virt -cq 2>/dev/null || [[ -d /proc/vz && ! -d /proc/bc ]]; then
    ri_die "容器虚拟化（OpenVZ / LXC）无法重装系统"
  fi
  command -v update-grub >/dev/null && command -v grub-reboot >/dev/null && [[ -f /boot/grub/grub.cfg ]] ||
    ri_die "未检测到 GRUB（update-grub / grub-reboot / /boot/grub/grub.cfg），无法使用本方式"
  if [[ $OS_ID != debian ]] && command -v mokutil >/dev/null && mokutil --sb-state 2>/dev/null | grep -i enabled >/dev/null; then
    ri_die "已开启 Secure Boot：Ubuntu 的 shim 不信任 Debian 内核签名，请先在面板关闭 Secure Boot"
  fi
  local mem avail
  avail=$(df -BM --output=avail /boot | tail -n1 | tr -dc 0-9)
  ((avail >= 200)) || ri_die "/boot 剩余 ${avail}M，至少需要 200M 存放安装器"
  mem=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)
  ((mem >= 768)) || warn "内存 ${mem}M 偏小，低于 512M 可能失败"

  local need=() p
  command -v curl >/dev/null || need+=(curl)
  command -v cpio >/dev/null || need+=(cpio)
  command -v gpgv >/dev/null || need+=(gpgv)
  command -v openssl >/dev/null || need+=(openssl)
  command -v ssh-keygen >/dev/null || need+=(openssh-client)
  [[ -f $RI_KEYRING ]] || need+=(debian-archive-keyring)
  if ((${#need[@]})); then
    info "安装依赖：${need[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get update -qq &&
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${need[@]}" >/dev/null ||
      ri_die "安装依赖失败"
  fi
  for p in curl cpio gpgv openssl; do command -v $p >/dev/null || ri_die "缺少 $p"; done
  [[ -f $RI_KEYRING ]] || ri_die "缺少 $RI_KEYRING，无法验证安装器签名"
}

IFACE="" MAC="" ADDR4="" GW4="" DYN4=0 ADDR6="" GW6="" NIC_COUNT=0
DISK="" CUR_PORT=22 CUR_TZ=UTC

ri_detect() {
  IFACE=$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
  [[ -n $IFACE ]] || ri_die "没有 IPv4 默认路由（纯 IPv6 机器暂不支持）"
  MAC=$(<"/sys/class/net/$IFACE/address")
  GW4=$(ip -4 route show default dev "$IFACE" | awk '{print $3; exit}')
  ADDR4=$(ip -4 -o addr show dev "$IFACE" scope global | awk '{print $4; exit}')
  ip -4 -o addr show dev "$IFACE" scope global | grep dynamic >/dev/null && DYN4=1
  # 只迁移静态 IPv6；SLAAC / DHCPv6 地址新系统会自动获取
  ADDR6=$(ip -6 -o addr show dev "$IFACE" scope global | grep -vE 'dynamic|temporary|mngtmpaddr' | awk '{print $4; exit}')
  GW6=$(ip -6 route show default dev "$IFACE" 2>/dev/null | awk '{print $3; exit}')
  local n
  for n in /sys/class/net/*; do [[ -e $n/device ]] && NIC_COUNT=$((NIC_COUNT + 1)); done

  local src
  src=$(findmnt -nvo SOURCE /)
  # -l 列表格式，避免 -s 反向树输出带 "└─" 前缀
  DISK=$(lsblk -lnpso NAME,TYPE "$src" 2>/dev/null | awk '$2=="disk"{d=$1} END{print d}')
  [[ -n $DISK ]] || DISK=$(lsblk -dnpo NAME,TYPE | awk '$2=="disk" && $1!~/zram/{print $1; exit}')
  [[ -b $DISK ]] || ri_die "无法识别系统盘（得到：${DISK:-空}）"

  CUR_PORT=$( (sshd -T 2>/dev/null || /usr/sbin/sshd -T 2>/dev/null) | awk '$1=="port"{print $2; exit}')
  CUR_PORT=${CUR_PORT:-22}
  CUR_TZ=$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null)
  CUR_TZ=${CUR_TZ:-UTC}
}

ri_prefix2mask() {
  local p=$1 m="" i o
  for i in 1 2 3 4; do
    if ((p >= 8)); then o=255 p=$((p - 8)); else o=$(( (256 - (1 << (8 - p))) & 255 )) p=0; fi
    m+=${m:+.}$o
  done
  echo "$m"
}

ri_ip2int() { local IFS=. a b c d; read -r a b c d <<<"$1"; echo $(( (a << 24) | (b << 16) | (c << 8) | d )); }

# ri_gw_in_subnet IP/前缀 网关
ri_gw_in_subnet() {
  local ip=${1%/*} p=${1#*/} mask
  mask=$(( p == 0 ? 0 : (0xFFFFFFFF << (32 - p)) & 0xFFFFFFFF ))
  (( ($(ri_ip2int "$ip") & mask) == ($(ri_ip2int "$2") & mask) ))
}

HOST="" NET_MODE="" DNS="" ROOT_PW="" ROOT_HASH="" KEYS="" SSH_PORT="" PW_AUTH=yes TZ_NEW="" MIRROR="" BBR=1

ri_key_count_text() { keys_count_text "$1"; }
# 要沿用的 root 公钥（stdin → stdout）：普通公钥原样保留（from= 等限制照旧）；cloud-init 的「Please login as …」
# 受限条目去掉选项，新系统里直接登录 root；其它带 command= 的受限公钥（巡检 / 备份等）不沿用，去掉限制就成了完整 root 钥
ri_reuse_keys() {
  local line
  while IFS= read -r line; do
    [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
    if [[ $line != *command=* ]]; then printf '%s\n' "$line"
    elif [[ $line == *'Please login as'* ]]; then key_strip_opts <<<"$line"
    fi
  done
}

ri_collect() {
  title "当前环境"
  printf "    %-12s %s\n" "系统盘" "$DISK（$(lsblk -dno SIZE "$DISK" | tr -d ' ')）" \
    "网卡" "$IFACE（$MAC）" \
    "IPv4" "$ADDR4 网关 $GW4（$( ((DYN4)) && echo DHCP || echo 静态)）" \
    "IPv6" "${ADDR6:-无静态地址}${ADDR6:+${GW6:+ 网关 $GW6}}" \
    "SSH 端口" "$CUR_PORT"
  local others
  others=$(lsblk -dnpo NAME,TYPE | awk -v d="$DISK" '$2=="disk" && $1!=d && $1!~/zram/{print $1}' | paste -sd' ')
  [[ -n $others ]] && warn "还有其它磁盘：$others（不会动）"

  title "新系统配置"
  ri_ask HOST "主机名" "$(hostname -s)"
  [[ $HOST =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || ri_die "主机名不合法"

  local def=1
  ((DYN4)) || def=2
  echo "  网络：1) DHCP  2) 静态（$ADDR4）"
  ri_ask NET_MODE "选择" "$def"
  if [[ $NET_MODE == 2 ]]; then
    NET_MODE=static
    ri_gw_in_subnet "$ADDR4" "$GW4" ||
      warn "网关不在子网内，静态配置可能失败，建议选 1"
    ri_ask DNS "DNS（空格分隔）" "1.1.1.1 8.8.8.8"
  else
    NET_MODE=dhcp
  fi

  echo "  root 密码：1) 随机  2) 手动"
  local c p2
  ri_ask c "选择" 1
  if [[ $c == 2 ]]; then
    read -rsp "root 密码: " ROOT_PW; echo
    read -rsp "再次输入: " p2; echo
    [[ $ROOT_PW == "$p2" && ${#ROOT_PW} -ge 8 ]] || ri_die "两次不一致或少于 8 位"
  else
    ROOT_PW=$(LC_ALL=C tr -dc 'A-Za-z0-9@#%+=_' </dev/urandom | head -c 20)
  fi
  ROOT_HASH=$(openssl passwd -6 -stdin <<<"$ROOT_PW") || ri_die "生成密码哈希失败"

  local reuse skipped
  reuse=$(ri_reuse_keys </root/.ssh/authorized_keys 2>/dev/null)
  if (($(ri_key_count_text "$reuse") > 0)); then
    ssh-keygen -lf /dev/stdin <<<"$reuse" 2>/dev/null | sed 's/^/      - /'
    skipped=$(grep -c 'command=' /root/.ssh/authorized_keys 2>/dev/null)
    ((skipped -= $(grep -c 'Please login as' /root/.ssh/authorized_keys 2>/dev/null)))
    ((skipped > 0)) && info "另有 $skipped 把受限公钥（巡检 / 备份等）不沿用，新系统里重新添加"
    confirm "沿用当前 root 的这些公钥？" Y && KEYS=$reuse
  fi
  if [[ -z $KEYS ]] || confirm "再添加公钥？" N; then
    local line gh
    ui_item 1 "粘贴公钥"
    ui_item 2 "从 GitHub 导入"
    ri_ask c "选择（回车跳过）" ""
    if [[ $c == 1 ]]; then
      info "每行一个，空行结束："
      while IFS= read -r line && [[ -n $line ]]; do KEYS+=${KEYS:+$'\n'}$line; done
    elif [[ $c == 2 ]]; then
      ri_ask gh "GitHub 用户名" ""
      [[ $gh =~ ^[A-Za-z0-9-]{1,39}$ ]] && KEYS+=${KEYS:+$'\n'}$(curl -fsSL --max-time 15 "https://github.com/$gh.keys")
    fi
  fi
  KEYS=$(grep -v 'PRIVATE KEY' <<<"$KEYS" | sed '/^[[:space:]]*$/d')
  local nkeys
  nkeys=$(ri_key_count_text "$KEYS")
  [[ -n $KEYS ]] && ((nkeys == 0)) && ri_die "公钥无效"

  ri_ask SSH_PORT "新系统 SSH 端口" "$CUR_PORT"
  [[ $SSH_PORT =~ ^[1-9][0-9]*$ ]] && ((SSH_PORT >= 1 && SSH_PORT <= 65535)) || ri_die "端口无效"
  if ((nkeys > 0)); then
    confirm "关闭 SSH 密码登录（仅密钥）？" Y && PW_AUTH=no
  else
    warn "没有公钥，新系统保留 root 密码登录"
  fi

  ri_ask TZ_NEW "时区" "$CUR_TZ"
  [[ -f /usr/share/zoneinfo/$TZ_NEW ]] || ri_die "时区不存在：$TZ_NEW"
  ri_ask MIRROR "Debian 镜像" "deb.debian.org"
  [[ $MIRROR =~ ^[A-Za-z0-9.-]+$ ]] || ri_die "镜像主机名不合法"
  confirm "开启 BBR（fq + bbr）？" Y || BBR=0

  title "确认"
  printf "    %-14s %s\n" "安装" "Debian 13 ($RI_SUITE) $ARCH，最小系统 + SSH" \
    "清空磁盘" "${C_R}$DISK${C_0}" \
    "主机名" "$HOST" \
    "网络" "$([[ $NET_MODE == static ]] && echo "静态 $ADDR4 网关 $GW4 DNS $DNS" || echo DHCP)${ADDR6:+；IPv6 $ADDR6}" \
    "SSH" "端口 $SSH_PORT，公钥 $nkeys 个，密码登录 $PW_AUTH" \
    "时区 / 镜像" "$TZ_NEW / $MIRROR" \
    "BBR" "$( ((BBR)) && echo 开启 || echo 不变)"
  echo
  echo "    root 密码：${C_W}$ROOT_PW${C_0}    ← 先保存好"
  [[ $SSH_PORT != "$CUR_PORT" ]] && warn "SSH 端口变了，安全组记得放行 TCP $SSH_PORT"
  echo
  local yes
  read -rp "确认清空 $DISK 并重装，请输入大写 YES: " yes
  [[ $yes == YES ]] || ri_die "已取消"
}

ri_fetch() { curl -fsSL --retry 3 --max-time 300 -o "$2" "$1" || ri_die "下载失败：$1"; }

ri_download_installer() {
  local base="https://$MIRROR/debian/dists/$RI_SUITE" img="main/installer-$ARCH/current/images"
  local nb="./netboot/debian-installer/$ARCH" d=$RI_WORK/dl sums_sha f want got
  rm -rf "$RI_WORK" && install -d -m 700 "$RI_WORK" "$d"
  info "下载并验证 $RI_SUITE 安装器（$MIRROR）..."
  ri_fetch "$base/InRelease" "$d/InRelease"
  # 同 apt：InRelease 由几把归档密钥同时签名，本机 keyring 缺其中一把时 gpgv 返回非 0，所以不看退出码，看状态行：
  # 至少一个 GOODSIG（过期 / 吊销的密钥或过期签名报 EXPKEYSIG / REVKEYSIG / EXPSIG，不算），且没有 BADSIG
  gpgv --status-fd 3 --keyring "$RI_KEYRING" --output "$d/Release" "$d/InRelease" 3>"$d/gpg.status" 2>/dev/null
  grep -q '^\[GNUPG:\] GOODSIG' "$d/gpg.status" && ! grep -q '^\[GNUPG:\] BADSIG' "$d/gpg.status" ||
    ri_die "InRelease 签名验证失败（镜像被篡改，或本机 debian-archive-keyring 太旧）"
  # 防降级：签名有效的旧版 Release 被放到 trixie 路径下
  grep -qx "Codename: $RI_SUITE" "$d/Release" || ri_die "InRelease 不是 $RI_SUITE 的（镜像异常）"
  sums_sha=$(awk -v p="$img/SHA256SUMS" '/^SHA256:/{f=1;next} /^[^ ]/{f=0} f && $3==p{print $1}' "$d/Release")
  [[ -n $sums_sha ]] || ri_die "Release 中找不到 $img/SHA256SUMS"
  ri_fetch "$base/$img/SHA256SUMS" "$d/SHA256SUMS"
  [[ $(sha256sum "$d/SHA256SUMS" | awk '{print $1}') == "$sums_sha" ]] || ri_die "SHA256SUMS 校验失败"
  for f in linux initrd.gz; do
    ri_fetch "$base/$img/${nb#./}/$f" "$d/$f"
    want=$(awk -v p="$nb/$f" '$2==p{print $1}' "$d/SHA256SUMS")
    got=$(sha256sum "$d/$f" | awk '{print $1}')
    [[ -n $want && $want == "$got" ]] || ri_die "$f 校验失败"
  done
  ok "签名与哈希校验通过"
}

ri_write_preseed() {
  local x=$1 mask iface_q
  # 单网卡用 auto，多网卡按当前名称指定（安装器与已装系统的网卡命名规则一致）
  ((NIC_COUNT > 1)) && iface_q=$IFACE || iface_q=auto
  {
    cat <<EOF
# 由 reinstall-debian13.sh 生成
d-i debian-installer/locale string en_US.UTF-8
d-i debian-installer/language string en
d-i debian-installer/country string US
d-i keyboard-configuration/xkb-keymap select us
d-i hw-detect/load_firmware boolean true

d-i netcfg/choose_interface select $iface_q
d-i netcfg/get_hostname string $HOST
d-i netcfg/get_domain string
d-i netcfg/hostname string $HOST
d-i netcfg/dhcp_timeout string 60
EOF
    if [[ $NET_MODE == static ]]; then
      mask=$(ri_prefix2mask "${ADDR4#*/}")
      cat <<EOF
d-i netcfg/disable_autoconfig boolean true
d-i netcfg/get_ipaddress string ${ADDR4%/*}
d-i netcfg/get_netmask string $mask
d-i netcfg/get_gateway string $GW4
d-i netcfg/get_nameservers string $DNS
d-i netcfg/confirm_static boolean true
EOF
    fi
    cat <<EOF

d-i mirror/country string manual
d-i mirror/protocol string http
d-i mirror/http/hostname string $MIRROR
d-i mirror/http/directory string /debian
d-i mirror/http/proxy string
d-i mirror/suite string $RI_SUITE

d-i passwd/root-login boolean true
d-i passwd/make-user boolean false
d-i passwd/root-password-crypted password $ROOT_HASH

d-i clock-setup/utc boolean true
d-i time/zone string $TZ_NEW
d-i clock-setup/ntp boolean true

# 系统盘名称在安装器中不存在时退回第一块磁盘
d-i partman/early_command string d=$DISK; [ -b "\$d" ] || d=\$(list-devices disk | head -n1); debconf-set partman-auto/disk "\$d"; debconf-set grub-installer/bootdev "\$d"
d-i partman-auto/disk string $DISK
d-i partman-auto/method string regular
d-i partman-auto/choose_recipe select atomic
d-i partman-auto/purge_lvm_from_device boolean true
d-i partman-lvm/device_remove_lvm boolean true
d-i partman-md/device_remove_md boolean true
d-i partman-lvm/confirm boolean true
d-i partman-lvm/confirm_nooverwrite boolean true
d-i partman-partitioning/confirm_write_new_label boolean true
d-i partman/choose_partition select finish
d-i partman/confirm boolean true
d-i partman/confirm_nooverwrite boolean true
d-i partman-efi/non_efi_system boolean true
d-i partman/mount_style select uuid

d-i base-installer/kernel/image string linux-image-$ARCH
d-i apt-setup/cdrom/set-first boolean false
d-i apt-setup/non-free-firmware boolean true
d-i apt-setup/contrib boolean false
d-i apt-setup/services-select multiselect security, updates
EOF
    if [[ $MIRROR != deb.debian.org ]]; then
      echo "d-i apt-setup/security_host string $MIRROR"
      echo "d-i apt-setup/security_path string /debian-security"
    fi
    cat <<EOF
tasksel tasksel/first multiselect ssh-server, standard
d-i pkgsel/include string curl wget ca-certificates
d-i pkgsel/upgrade select full-upgrade
d-i pkgsel/update-policy select none
popularity-contest popularity-contest/participate boolean false

d-i grub-installer/only_debian boolean true
d-i grub-installer/with_other_os boolean false
d-i grub-installer/bootdev string $DISK
# 部分 VPS 的 UEFI 变量不持久，额外写一份到默认路径 EFI/BOOT
d-i grub-installer/force-efi-extra-removable boolean true

d-i preseed/late_command string sh /server-reinstall/late.sh
d-i finish-install/reboot_in_progress note
EOF
  } >"$x/preseed.cfg"
}

ri_write_extra_files() {
  local s=$1/server-reinstall
  mkdir -p "$s"
  [[ -n $KEYS ]] && printf '%s\n' "$KEYS" >"$s/authorized_keys"
  {
    echo "# 由 reinstall-debian13.sh 生成，与 v（server-harden）共用此文件"
    echo "Port $SSH_PORT"
    if [[ $PW_AUTH == no ]]; then
      echo "PermitRootLogin prohibit-password"
      echo "PasswordAuthentication no"
    else
      echo "PermitRootLogin yes"
      echo "PasswordAuthentication yes"
    fi
    echo "KbdInteractiveAuthentication no"
  } >"$s/sshd.conf"
  ((BBR)) && printf '# 由 v（server-harden） 生成\n# profile: basic\nnet.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n' >"$s/bbr.conf"
  if [[ -n $ADDR6 ]]; then
    {
      printf '\niface @IFACE@ inet6 static\n    address %s\n' "$ADDR6"
      [[ -n $GW6 ]] && printf '    gateway %s\n' "$GW6"
    } >"$s/ipv6"
  fi
  # 新系统直接可用快捷命令 v：下载启动器（下载失败就不装，新系统里再运行一键脚本即可）
  curl -fsSL --max-time 15 "$LAUNCHER_URL" -o "$s/v" 2>/dev/null && launcher_ok "$s/v" || rm -f "$s/v"
  cat >"$s/late.sh" <<EOF
#!/bin/sh
# 在 debian-installer 的 preseed/late_command 中执行（busybox sh）
S=/server-reinstall
T=/target
mkdir -p \$T/root/.ssh && chmod 700 \$T/root/.ssh
if [ -s \$S/authorized_keys ]; then
  cp \$S/authorized_keys \$T/root/.ssh/authorized_keys && chmod 600 \$T/root/.ssh/authorized_keys
fi
mkdir -p \$T/etc/ssh/sshd_config.d
cp \$S/sshd.conf \$T/etc/ssh/sshd_config.d/00-server-harden.conf
chmod 644 \$T/etc/ssh/sshd_config.d/00-server-harden.conf
[ -s \$S/bbr.conf ] && cp \$S/bbr.conf \$T/etc/sysctl.d/91-server-harden-bbr.conf
# 新系统直接可用快捷命令 v（pkgsel 已装 curl）
[ -s \$S/v ] && mkdir -p \$T/usr/local/bin && cp \$S/v \$T/usr/local/bin/v && chmod 755 \$T/usr/local/bin/v
if [ -s \$S/ipv6 ] && [ -f \$T/etc/network/interfaces ]; then
  for d in /sys/class/net/*; do
    if [ "\$(cat \$d/address 2>/dev/null)" = "$MAC" ]; then
      sed "s/@IFACE@/\${d##*/}/" \$S/ipv6 >>\$T/etc/network/interfaces
    fi
  done
fi
exit 0
EOF
}

ri_build_initrd() {
  local x=$RI_WORK/extra
  install -d -m 700 "$x"
  ri_write_preseed "$x"
  ri_write_extra_files "$x"
  (cd "$x" && find . | cpio -o -H newc -R 0:0 --quiet | gzip -9) >"$RI_WORK/extra.cpio.gz" || ri_die "打包 preseed 失败"
  # 内核支持多个 cpio 归档首尾相接，后者的文件叠加到 initrd 根目录
  cat "$RI_WORK/dl/initrd.gz" "$RI_WORK/extra.cpio.gz" >"$RI_WORK/initrd.gz"
  cp "$RI_WORK/dl/linux" "$RI_WORK/linux"
  rm -rf "$x" "$RI_WORK/extra.cpio.gz" "$RI_WORK/dl"
  chmod 600 "$RI_WORK/linux" "$RI_WORK/initrd.gz"
}

ri_add_grub_entry() {
  local rel uuid fs pm abs m mods=""
  rel=$(grub-mkrelpath "$RI_WORK") || ri_die "grub-mkrelpath 失败"
  uuid=$(grub-probe --target=fs_uuid "$RI_WORK") || ri_die "grub-probe 失败"
  fs=$(grub-probe --target=fs "$RI_WORK")
  pm=$(grub-probe --target=partmap "$RI_WORK" 2>/dev/null | head -n1)
  abs=$(grub-probe --target=abstraction "$RI_WORK" 2>/dev/null)
  for m in gzio ${pm:+part_$pm} $abs $fs; do mods+="  insmod $m"$'\n'; done
  rm -f "$RI_GRUB_OLD"
  cat >"$RI_GRUB" <<EOF
#!/bin/sh
exec tail -n +3 \$0
menuentry 'Debian 13 Installer (reinstall-debian13.sh)' --id $RI_ENTRY {
${mods}  search --no-floppy --fs-uuid --set=root $uuid
  echo 'Loading Debian 13 installer ...'
  linux $rel/linux auto=true priority=critical
  initrd $rel/initrd.gz
}
EOF
  chmod 755 "$RI_GRUB"
  update-grub &>/dev/null || { rm -f "$RI_GRUB"; ri_die "update-grub 失败"; }
  grep -F -- "--id $RI_ENTRY" /boot/grub/grub.cfg >/dev/null || { rm -f "$RI_GRUB"; update-grub &>/dev/null; ri_die "GRUB 启动项未生成"; }
  grub-reboot "$RI_ENTRY" || ri_die "grub-reboot 失败"
  grub-editenv list 2>/dev/null | grep "next_entry=$RI_ENTRY" >/dev/null || ri_die "设置下次启动项失败"
  ok "已设置下次启动进入安装器"
}

ri_cancel() {
  title "撤销重装"
  [[ -e $RI_GRUB || -e $RI_GRUB_OLD || -d $RI_WORK ]] || { info "没有待执行的重装"; return; }
  rm -f "$RI_GRUB" "$RI_GRUB_OLD"
  rm -rf "$RI_WORK"
  grub-editenv - unset next_entry 2>/dev/null
  update-grub &>/dev/null
  ok "已撤销重装"
}

reinstall_debian13() (
  title "重装为 Debian 13（清空系统盘）"
  ri_preflight
  ri_detect
  ri_collect
  ri_download_installer
  ri_build_initrd
  ri_add_grub_entry
  cat <<EOF

  重启后将自动安装，通常 10～20 分钟（取决于镜像速度），完成后会自动再重启进入新系统。
  过程可在云厂商 VNC 控制台查看；安装器卡在某个问题时也只能在 VNC 里处理。
  新系统登录：ssh -p $SSH_PORT root@<服务器地址>，之后再运行本脚本继续加固。
  若改主意：菜单「撤销重装」或加参数 --reinstall-cancel
EOF
  confirm "现在重启开始重装？" N && { sync; systemctl reboot; }
)

