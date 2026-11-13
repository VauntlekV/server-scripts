# ---------- 18. EasyTier 私有组网 / 中继 ----------
# 二进制取自 GitHub Release，按 API 给出的 sha256 校验。菜单参数存 $ET_CONF，每次修改后
# 重新生成 $ET_TOML（easytier-core --check-config 校验）并重启服务。始终开启 private_mode：
# 只有网络名和密钥都相同的节点能连接，本机不会被其它网络当作公共中继。
et_installed() { [[ -x $ET_CORE && -x $ET_CLI ]]; }
et_version() { "$ET_CORE" --version 2>/dev/null | awk '{print $2}'; }
et_active() { svc_active "$ET_UNIT"; }
et_ipv6_ok() { [[ -e /proc/net/if_inet6 && $(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null) == 0 ]]; }
et_cli() { "$ET_CLI" -p "$ET_RPC" "$@"; }

et_arch() {
  case $(uname -m) in
    x86_64|aarch64|riscv64|loongarch64) uname -m ;;
    armv7l) echo armv7hf ;;
    *) return 1 ;;
  esac
}

et_load() {
  ET_NAME="" ET_SECRET="" ET_ROLE=node ET_IP=dhcp ET_PORT=11010 ET_PEERS="" ET_PROXY=""
  # shellcheck disable=SC1090
  [[ -s $ET_CONF ]] && . "$ET_CONF"
}

et_save() {
  (umask 077; printf 'ET_NAME=%q\nET_SECRET=%q\nET_ROLE=%q\nET_IP=%q\nET_PORT=%q\nET_PEERS=%q\nET_PROXY=%q\n' \
    "$ET_NAME" "$ET_SECRET" "$ET_ROLE" "$ET_IP" "$ET_PORT" "$ET_PEERS" "$ET_PROXY" >"$ET_CONF")
}

et_ready() {
  et_installed || { err "EasyTier 未安装，请先选 1"; return 1; }
  [[ -s $ET_CONF ]] || { err "尚未配置，请先选 2"; return 1; }
}

valid_cidr4() { [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]]; }

# 对等节点地址：省略协议时补 tcp://；不允许空白、引号、反斜杠（直接写进 TOML 字符串）
et_norm_peer() {
  local p=$1
  [[ $p == *://* ]] || p="tcp://$p"
  [[ $p =~ ^(tcp|udp|ws|wss|wg|quic|faketcp)://[^[:space:]\"\\]+:[0-9]+(/[^[:space:]\"\\]*)?$ ]] ||
    { err "地址格式不对，忽略：$1"; return 1; }
  echo "$p"
}

et_toml() {
  local p l
  echo "# 由 v（server-harden） 生成，请用菜单修改（手改会被覆盖）"
  printf 'hostname = "%s"\ninstance_name = "default"\n' "$(hostname -s)"
  if [[ $ET_ROLE == relay ]]; then echo 'dhcp = false'
  elif [[ $ET_IP == dhcp ]]; then echo 'dhcp = true'
  else printf 'dhcp = false\nipv4 = "%s"\n' "$ET_IP"; fi
  l="\"tcp://0.0.0.0:$ET_PORT\", \"udp://0.0.0.0:$ET_PORT\""
  et_ipv6_ok && l+=", \"tcp://[::]:$ET_PORT\", \"udp://[::]:$ET_PORT\""
  echo "listeners = [$l]"
  printf '\n[network_identity]\nnetwork_name = "%s"\nnetwork_secret = "%s"\n' "$ET_NAME" "$ET_SECRET"
  for p in $ET_PEERS; do printf '\n[[peer]]\nuri = "%s"\n' "$p"; done
  [[ $ET_ROLE == node ]] && for p in $ET_PROXY; do printf '\n[[proxy_network]]\ncidr = "%s"\n' "$p"; done
  printf '\n[flags]\nprivate_mode = true\ndev_name = "%s"\n' "$ET_DEV"
  [[ $ET_ROLE == relay ]] && echo 'no_tun = true'
  return 0
}

et_unit() {
  if ((IS_ALPINE)); then
    cat <<EOF
#!/sbin/openrc-run
# 由 v（server-harden） 生成
name="easytier"
description="EasyTier (server-harden)"
command="$ET_CORE"
command_args="-c $ET_TOML --rpc-portal $ET_RPC"
directory="$ET_DIR"
supervisor=supervise-daemon
respawn_delay=5
respawn_max=0
rc_ulimit="-n 1048576"
output_log="/var/log/$ET_UNIT.log"
error_log="/var/log/$ET_UNIT.log"

depend() {
  need net
  after firewall
}

start_pre() {
  modprobe tun 2>/dev/null
  checkpath -f -m 0600 "/var/log/$ET_UNIT.log"
  # 日志超过 5M 时清空（只在启动时检查）
  [ \$(wc -c <"/var/log/$ET_UNIT.log") -lt 5242880 ] || : >"/var/log/$ET_UNIT.log"
}
EOF
    return
  fi
  cat <<EOF
# 由 v（server-harden） 生成
[Unit]
Description=EasyTier (server-harden)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=$ET_CORE -c $ET_TOML --rpc-portal $ET_RPC
WorkingDirectory=$ET_DIR
Restart=always
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
}

# 生成配置 → 校验 → 写 unit → 重启
et_apply() {
  mkdir -p "$ET_DIR" && chmod 700 "$ET_DIR"
  (umask 077; et_toml >"$ET_TOML.new")
  # 校验失败时 easytier 会在当前目录写 panic 日志，放进 $ET_DIR
  if ! (cd "$ET_DIR" && "$ET_CORE" -c "$ET_TOML.new" --check-config &>/dev/null); then
    err "配置校验失败，未应用"; rm -f "$ET_TOML.new"; return 1
  fi
  mv -f "$ET_TOML.new" "$ET_TOML"
  et_unit >"$ET_UNIT_FILE"
  ((IS_ALPINE)) && chmod 755 "$ET_UNIT_FILE"
  svc_enable_restart "$ET_UNIT"
  sleep 2
  if et_active; then
    ok "EasyTier 已启动"
  else
    err "启动失败，最近日志："
    svc_logs "$ET_UNIT" 20 | sed 's/^/    /'
    return 1
  fi
}

et_fw_open() {
  local p=$1
  if ufw_active; then
    ufw allow "$p/tcp" comment 'EasyTier (server-harden)' >/dev/null &&
      ufw allow "$p/udp" comment 'EasyTier (server-harden)' >/dev/null && ok "UFW 已放行 $p/tcp、$p/udp"
  elif firewalld_active; then
    firewall-cmd -q --permanent --add-port="$p/tcp" --add-port="$p/udp" && firewall-cmd -q --reload &&
      ok "firewalld 已放行 $p/tcp、$p/udp"
  elif command -v nft >/dev/null && nft list ruleset 2>/dev/null | grep 'hook input.*policy drop' >/dev/null; then
    warn "检测到自定义 nftables 默认丢弃策略，请自行放行 TCP/UDP $p"
  fi
  warn "如有云厂商安全组，请放行 TCP + UDP $p"
}

et_fw_close() {
  local p=$1
  if ufw_active; then
    ufw delete allow "$p/tcp" &>/dev/null; ufw delete allow "$p/udp" &>/dev/null
  elif firewalld_active; then
    firewall-cmd -q --permanent --remove-port="$p/tcp" --remove-port="$p/udp" &>/dev/null; firewall-cmd -q --reload
  fi
}

# 信任虚拟网卡：同网络节点可访问本机所有端口（UFW 默认拒绝入站，否则虚拟 IP 上也不通）
et_fw_trusted() {
  if ufw_active; then ufw status 2>/dev/null | grep -F " on $ET_DEV" >/dev/null
  elif firewalld_active; then [[ $(firewall-cmd --get-zone-of-interface="$ET_DEV" 2>/dev/null) == trusted ]]
  else return 0; fi
}

et_fw_trust() {
  if ufw_active; then
    ufw allow in on "$ET_DEV" comment 'EasyTier (server-harden)' >/dev/null && ok "UFW 已信任网卡 $ET_DEV"
  elif firewalld_active; then
    firewall-cmd -q --permanent --zone=trusted --add-interface="$ET_DEV" && firewall-cmd -q --reload &&
      ok "firewalld 已将 $ET_DEV 加入 trusted 区域"
  fi
}

et_fw_untrust() {
  if ufw_active; then
    ufw delete allow in on "$ET_DEV" &>/dev/null
  elif firewalld_active; then
    firewall-cmd -q --permanent --zone=trusted --remove-interface="$ET_DEV" &>/dev/null; firewall-cmd -q --reload
  fi
}

et_install() {
  title "安装 / 升级 EasyTier"
  has_init || { err "需要 systemd 或 OpenRC"; return 1; }
  local arch rel tag asset url sha tmp dir
  arch=$(et_arch) || { err "不支持的架构：$(uname -m)"; return 1; }
  pkg_install curl unzip jq || return 1
  rel=$(curl -fsSL --max-time 20 "https://api.github.com/repos/$ET_REPO/releases/latest") ||
    { err "获取最新版本失败（GitHub API）"; return 1; }
  tag=$(jq -r .tag_name <<<"$rel")
  asset="easytier-linux-$arch-$tag.zip"
  url=$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .browser_download_url' <<<"$rel")
  sha=$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .digest // empty' <<<"$rel")
  [[ -n $url ]] || { err "$tag 中没有 $asset"; return 1; }
  if ((IS_ALPINE)) && [[ ! -c /dev/net/tun ]]; then
    modprobe tun 2>/dev/null
    grep -qx tun /etc/modules 2>/dev/null || echo tun >>/etc/modules   # 开机加载
  fi
  if et_installed; then
    info "当前版本 $(et_version)，最新 $tag"
    [[ $(et_version) == "${tag#v}-"* ]] && { confirm "已是最新版，仍要重新安装？" N || return 0; }
  fi

  tmp=$(mktemp -d)
  dir=$tmp/easytier-linux-$arch
  info "下载 $asset ..."
  if ! curl -fsSL --retry 3 --max-time 300 -o "$tmp/et.zip" "$url"; then
    err "下载失败"; rm -rf "$tmp"; return 1
  fi
  if [[ $sha == sha256:* ]]; then
    if ! sha256sum -c --quiet - <<<"${sha#sha256:}  $tmp/et.zip"; then
      err "SHA256 校验失败"; rm -rf "$tmp"; return 1
    fi
    ok "SHA256 校验通过"
  else
    warn "GitHub 未提供该文件的校验值"
    confirm "仍然安装？" N || { rm -rf "$tmp"; return 1; }
  fi
  if ! unzip -q -o "$tmp/et.zip" -d "$tmp" || ! "$dir/easytier-core" --version &>/dev/null; then
    err "解压失败或二进制无法运行"; rm -rf "$tmp"; return 1
  fi
  # 先写临时文件再 rename，替换运行中的二进制不会 Text file busy
  install -m 755 "$dir/easytier-core" "$ET_CORE.new" && mv -f "$ET_CORE.new" "$ET_CORE"
  install -m 755 "$dir/easytier-cli" "$ET_CLI.new" && mv -f "$ET_CLI.new" "$ET_CLI"
  rm -rf "$tmp"
  ok "已安装 EasyTier $(et_version)（仅 easytier-core / easytier-cli，无 GUI / Web）"

  if [[ -s $ET_CONF ]]; then
    et_load; et_apply
  else
    confirm "现在配置网络？" Y && et_configure
  fi
}

et_configure() {
  title "EasyTier 配置"
  et_installed || { err "EasyTier 未安装，请先选 1"; return 1; }
  if [[ -f $ET_UNIT_FILE ]] && ! grep -F 'server-harden' "$ET_UNIT_FILE" >/dev/null; then
    err "$ET_UNIT_FILE 不是本脚本创建的，请先移除原有的 EasyTier 服务"; return 1
  fi
  et_load
  local old_port="" v p peers=() proxy=()
  [[ -s $ET_CONF ]] && old_port=$ET_PORT
  cat <<'EOF'
  角色：
    1) 组网节点：分配虚拟 IP，与同网络节点互通，可把本机所在内网共享出去
    2) 纯中继：不建虚拟网卡，只为同网络节点转发流量 / 协助打洞
  始终开启 private_mode：网络名和密钥都相同的节点才能连接或借用本机中继。
  以下各项回车保留 [] 中的当前值。
EOF
  read -rp "角色 [$([[ $ET_ROLE == relay ]] && echo 2 || echo 1)]: " v
  case ${v:-$([[ $ET_ROLE == relay ]] && echo 2 || echo 1)} in
    1) ET_ROLE=node ;; 2) ET_ROLE=relay ;; *) err "无效选择"; return 1 ;;
  esac

  [[ -n $ET_NAME ]] || ET_NAME="net-$(LC_ALL=C tr -dc 'a-z0-9' </dev/urandom | head -c 8)"
  read -rp "网络名（所有节点相同）[$ET_NAME]: " v
  ET_NAME=${v:-$ET_NAME}
  [[ $ET_NAME =~ ^[A-Za-z0-9._-]{1,64}$ ]] || { err "网络名只能用字母数字 . _ -，最长 64"; return 1; }

  [[ -n $ET_SECRET ]] || ET_SECRET=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 32)
  read -rp "网络密钥（所有节点相同，首个节点可直接回车用随机值）[$ET_SECRET]: " v
  ET_SECRET=${v:-$ET_SECRET}
  [[ $ET_SECRET =~ ^[[:graph:]]{8,128}$ && $ET_SECRET != *[\"\\]* ]] ||
    { err "密钥需 8-128 位可见字符，不含引号和反斜杠"; return 1; }

  if [[ $ET_ROLE == node ]]; then
    [[ -c /dev/net/tun ]] || warn "没有 /dev/net/tun（容器虚拟化需在面板开启 TUN），组网节点可能无法启动"
    read -rp "本机虚拟 IPv4（如 10.126.126.1/24，dhcp=自动分配）[$ET_IP]: " v
    v=${v:-$ET_IP}
    [[ $v == dhcp || $v == */* ]] || v="$v/24"
    [[ $v == dhcp ]] || valid_cidr4 "$v" || { err "IP 格式不对"; return 1; }
    ET_IP=$v
  fi

  read -rp "监听端口（TCP + UDP）[$ET_PORT]: " v
  v=${v:-$ET_PORT}
  [[ $v =~ ^[0-9]+$ ]] && ((v >= 1 && v <= 65535)) || { err "端口无效"; return 1; }
  if [[ $v != "$old_port" ]] && [[ -n $(ss -Htuln "sport = :$v" 2>/dev/null) ]]; then
    err "端口 $v 已被占用"; return 1
  fi
  ET_PORT=$v

  echo "对等节点：本机启动后主动连接的其它节点，如 tcp://1.2.3.4:11010（省略协议默认 tcp）"
  echo "         网络里的第一个节点留空即可，其它节点填它的地址"
  read -rp "对等节点，空格分隔（- 清空）[${ET_PEERS:-无}]: " v
  if [[ $v == - ]]; then ET_PEERS=""
  elif [[ -n $v ]]; then
    for p in $v; do p=$(et_norm_peer "$p") && peers+=("$p"); done
    ET_PEERS="${peers[*]}"
  fi

  if [[ $ET_ROLE == node ]]; then
    read -rp "共享本机所在内网（子网代理，如 192.168.1.0/24，空格分隔，- 清空）[${ET_PROXY:-无}]: " v
    if [[ $v == - ]]; then ET_PROXY=""
    elif [[ -n $v ]]; then
      for p in $v; do valid_cidr4 "$p" && proxy+=("$p") || err "网段格式不对，忽略：$p"; done
      ET_PROXY="${proxy[*]}"
    fi
  fi

  echo
  info "角色 $([[ $ET_ROLE == relay ]] && echo 纯中继 || echo 组网节点)，网络 $ET_NAME，端口 $ET_PORT"
  [[ $ET_ROLE == node ]] && info "虚拟 IP $ET_IP，子网代理 ${ET_PROXY:-无}"
  info "对等节点 ${ET_PEERS:-无}"
  confirm "应用？" Y || return

  et_save
  et_apply || return 1
  if [[ $old_port != "$ET_PORT" ]]; then
    [[ -n $old_port ]] && et_fw_close "$old_port"
    et_fw_open "$ET_PORT"
  fi
  if [[ $ET_ROLE == relay ]]; then
    et_fw_untrust
  elif ! et_fw_trusted && confirm "信任虚拟网卡 $ET_DEV（同网络节点可访问本机所有端口）？" Y; then
    et_fw_trust
  fi
  et_join_info
}

et_peers() {
  title "EasyTier 对等节点"
  et_ready || return 1
  et_load
  local -a peers
  local v i p
  read -ra peers <<<"$ET_PEERS"
  if ((${#peers[@]})); then
    for i in "${!peers[@]}"; do echo "  $((i + 1))) ${peers[i]}"; done
  else
    info "当前没有对等节点"
  fi
  read -rp "输入地址添加（空格分隔），或输入编号删除（回车返回）: " v
  [[ -n $v ]] || return
  if [[ $v =~ ^[0-9]+$ ]]; then
    ((v >= 1 && v <= ${#peers[@]})) || { err "编号无效"; return 1; }
    unset 'peers[v-1]'
  else
    for p in $v; do p=$(et_norm_peer "$p") && peers+=("$p"); done
  fi
  ET_PEERS="${peers[*]}"
  et_save
  et_apply
}

et_status() {
  title "EasyTier 状态"
  et_ready || return 1
  et_active || { err "服务未运行，请查看日志"; return 1; }
  et_cli node info
  echo "${C_W}节点${C_0}"
  et_cli peer
  echo "${C_W}路由${C_0}"
  et_cli route
}

et_join_info() {
  et_load
  local ip4 ip6
  ip4=$(local_ip4)
  et_ipv6_ok && ip6=$(ip -6 route get 2606:4700:4700::1111 2>/dev/null |
    awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}')
  title "接入信息"
  echo "  网络名：$ET_NAME"
  echo "  密钥：  $ET_SECRET"
  [[ -n $ip4 ]] && echo "  地址：  tcp://$ip4:$ET_PORT   udp://$ip4:$ET_PORT"
  [[ -n ${ip6:-} ]] && echo "          tcp://[$ip6]:$ET_PORT"
  [[ $ip4 =~ ^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]] &&
    warn "出口地址是内网地址（NAT 机器），请换成公网 IP 和映射后的端口"
  cat <<EOF
  其它服务器：运行本脚本 → EasyTier → 配置，填同样的网络名和密钥，对等节点填上面的地址
  其它设备（命令行）：
    easytier-core --network-name $ET_NAME --network-secret '$ET_SECRET' -d \\
      -p tcp://${ip4:-<本机IP>}:$ET_PORT --private-mode true
EOF
}

et_uninstall() {
  title "卸载 EasyTier"
  et_installed || [[ -f $ET_UNIT_FILE ]] || { info "未安装"; return 0; }
  confirm "停止服务并删除 EasyTier 程序、配置与防火墙规则？" N || return
  et_load
  if [[ -f $ET_UNIT_FILE ]] && grep -F 'server-harden' "$ET_UNIT_FILE" >/dev/null; then
    svc_disable_now "$ET_UNIT"
    rm -f "$ET_UNIT_FILE" "/var/log/$ET_UNIT.log"
    svc_daemon_reload
  fi
  [[ -s $ET_CONF ]] && et_fw_close "$ET_PORT"
  et_fw_untrust
  rm -rf "$ET_CORE" "$ET_CLI" "$ET_DIR" "$ET_CONF"
  ok "已卸载"
}

easytier_menu() {
  title "EasyTier 私有组网 / 中继"
  et_load
  if et_installed; then
    info "版本 $(et_version)，服务$(et_active && echo 运行中 || echo 未运行)"
    if [[ -s $ET_CONF ]]; then
      info "网络 $ET_NAME，$([[ $ET_ROLE == relay ]] && echo 纯中继 || echo "组网节点 $ET_IP")，监听 TCP/UDP $ET_PORT，对等节点 $(wc -w <<<"$ET_PEERS") 个"
    fi
  else
    info "未安装"
  fi
  echo "  1) 安装 / 升级到最新版"
  echo "  2) 配置（角色、网络名、密钥、虚拟 IP、端口、对等节点）"
  echo "  3) 添加 / 删除对等节点"
  echo "  4) 查看节点与路由"
  echo "  5) 显示接入信息（给其它节点用）"
  echo "  6) 重启服务"
  echo "  7) 最近日志"
  echo "  8) 卸载"
  local c
  read -rp "选择（回车返回）: " c
  case $c in
    1) et_install ;;
    2) et_configure ;;
    3) et_peers ;;
    4) et_status ;;
    5) et_ready && et_join_info ;;
    6) et_ready && svc_restart "$ET_UNIT" && sleep 2 && et_active && ok "已重启" ;;
    7) svc_logs "$ET_UNIT" 50 ;;
    8) et_uninstall ;;
  esac
}

