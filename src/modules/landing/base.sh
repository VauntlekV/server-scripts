# ---------- 20. 落地机 / 直连节点（sing-box） ----------
# 一个 sing-box 进程，四种入站可任选：
#   SS-2022：给中转机（3x-ui）的 Shadowsocks 出站连接，本机防火墙只放行中转机 IP；
#   VLESS-Reality / AnyTLS / Hysteria2：客户端直连，端口可填「内网端口:公网端口」适配 NAT 端口映射，
#   Hysteria2 走 UDP，可与 VLESS 共用端口号，可开端口跳跃（nftables 把一段 UDP 端口重定向过来，随服务加载 / 删除）；
#   AnyTLS 可选自签证书或 Reality（与 VLESS 共用密钥，mihomo 不支持），Hysteria2 用自签证书并给出指纹。
# WARP 出站：sing-box WireGuard 端点直连 Cloudflare WARP，节点流量（route.final）从 WARP 出去，不装 wireproxy。
# 本机作中转：粘贴上游落地机的 ss:// 链接，客户端入站的流量经 SS-2022 出站转给它（route.final = upstream）。
# 输出分享链接、mihomo、sing-box 客户端出站（内嵌自签证书）、base64 订阅，终端可看二维码。
# 二进制取自 SagerNet/sing-box Release（sha256 校验），可装指定版本回退；替换前先用新二进制
# 校验当前配置，不兼容则保留旧版（配置格式需 1.12+）。
# 配置由 $LD_CONF 生成，自签证书内嵌进配置；以固定系统用户 $LD_USER 运行，配置对它只读
# 传入（文件保持 root 600）。内存 ≤1G 的机器用 GOMEMLIMIT 限制 Go 堆。
# 出站默认只走 IPv4（IPv6 段与 IPv4 地区常不一致），屏蔽 BT、SMTP 与内网地址，不记访问日志。
# SS-2022 校验时间戳（误差 30 秒内），启用时顺带确认 NTP 同步。
readonly LD_REPO=SagerNet/sing-box
readonly LD_BIN=/usr/local/bin/sing-box-landing
readonly LD_LEGACY_XRAY=/usr/local/bin/xray-landing
readonly LD_DIR=/etc/landing
readonly LD_JSON=$LD_DIR/config.json
readonly LD_CONF=$STATE_DIR/landing.conf
readonly LD_UNIT=landing
readonly LD_UNIT_FILE=$( ((IS_ALPINE)) && echo /etc/init.d/landing || echo /etc/systemd/system/landing.service)
readonly LD_USER=landing   # 固定系统用户（容器里 DynamicUser / LoadCredential 不可靠）
readonly LD_METHOD=2022-blake3-aes-128-gcm
readonly LD_CERT=$LD_DIR/cert.pem
readonly LD_CERT_KEY=$LD_DIR/key.pem
readonly LD_LINKS=$LD_DIR/links.txt
# 排在 BBR（91-）之前加载：BBR 方案设了更大的缓冲时以 BBR 为准
readonly LD_SYSCTL=/etc/sysctl.d/89-server-harden-landing.conf
readonly LD_SYSCTL_OLD=/etc/sysctl.d/93-server-harden-landing.conf
# Hysteria2 端口跳跃：nftables 把一段 UDP 端口重定向到 Hy2 端口，随服务启停加载 / 删除
readonly LD_HOP_NFT=$LD_DIR/hop.nft
readonly LD_HOP_TABLE=landing_hop
# 旧 nat-node.sh 的部署（已并入本菜单，可一键迁移）
readonly NN_DIR=/etc/nat-node
readonly NN_INITD=/etc/init.d/nat-node
LD_OLD_PORTS=""
readonly LD_VARS=(LD_SS LD_PORT LD_SS_PUB LD_KEY LD_ALLOW LD_V6
  LD_VL LD_VL_PORT LD_VL_PUB LD_VL_UUID LD_VL_SNI LD_VL_PRIV LD_VL_PBK LD_VL_SID
  LD_AT LD_AT_PORT LD_AT_PUB LD_AT_PASS LD_AT_REALITY
  LD_HY LD_HY_PORT LD_HY_PUB LD_HY_PASS LD_HY_HOP
  LD_ADDR LD_CN LD_NAME
  LD_UP_ADDR LD_UP_PORT LD_UP_METHOD LD_UP_KEY LD_UP_NAME
  LD_WARP LD_WARP_PRIV LD_WARP_PEER LD_WARP_EP LD_WARP_PORT LD_WARP_V4 LD_WARP_V6 LD_WARP_RES LD_WARP_ID LD_WARP_TOKEN)

ld_installed() { [[ -x $LD_BIN ]]; }
ld_version() { "${1:-$LD_BIN}" version 2>/dev/null | awk 'NR==1{print $3}'; }
ld_active() { svc_active "$LD_UNIT"; }
ld_test() { "$1" check -c "$2" &>/dev/null; }
ld_any() { ((LD_SS + LD_VL + LD_AT + LD_HY > 0)); }
# SS 不限来源时也给客户端直连用（NAT 小鸡）；限了中转机 IP 就只作落地出口
ld_ss_client() { ((LD_SS)) && [[ -z $LD_ALLOW ]]; }
ld_direct() { ((LD_VL + LD_AT + LD_HY > 0)) || ld_ss_client; }
# 自签证书：自签模式的 AnyTLS 与 Hysteria2；Reality：VLESS 与 Reality 模式的 AnyTLS（共用一套密钥与目标网站）
ld_tls() { (((LD_AT && !LD_AT_REALITY) || LD_HY)); }
ld_reality() { ((LD_VL || (LD_AT && LD_AT_REALITY))); }
# 本机作中转：客户端入站的流量经 SS-2022 转给上游落地机
ld_upstream() { [[ -n $LD_UP_ADDR ]]; }

ld_arch() {
  case $(uname -m) in
    x86_64) echo amd64 ;;
    aarch64) echo arm64 ;;
    armv7l) echo armv7 ;;
    riscv64) echo riscv64 ;;
    loongarch64) echo loong64 ;;
    *) return 1 ;;
  esac
}

# ld_load [文件]：默认 $LD_CONF
ld_load() {
  local v f=${1:-$LD_CONF}
  for v in "${LD_VARS[@]}"; do printf -v "$v" '%s' ''; done
  # shellcheck disable=SC1090
  [[ -r $f ]] && . "$f"
  # 旧版配置只有 SS-2022
  [[ -n $LD_SS ]] || { [[ -n $LD_PORT && -n $LD_KEY ]] && LD_SS=1 || LD_SS=0; }
  : "${LD_V6:=0}" "${LD_VL:=0}" "${LD_AT:=0}" "${LD_HY:=0}" "${LD_AT_REALITY:=0}" "${LD_WARP:=0}"
}

ld_save() {
  local v
  (umask 077; for v in "${LD_VARS[@]}"; do printf '%s=%q\n' "$v" "${!v}"; done >"$LD_CONF")
}

ld_ready() {
  ld_installed && [[ -s $LD_CONF ]] && ld_load && ld_any || { err "尚未部署，请先选 1"; return 1; }
}

ld_gen_key() { head -c 16 /dev/urandom | base64; }
ld_rand() { "$LD_BIN" generate rand --hex "$1"; }
ld_gen_reality() {
  local kp
  kp=$("$LD_BIN" generate reality-keypair) || return 1
  LD_VL_PRIV=$(awk '/PrivateKey/{print $2}' <<<"$kp")
  LD_VL_PBK=$(awk '/PublicKey/{print $2}' <<<"$kp")
}

ld_valid_port() { [[ $1 =~ ^[0-9]+$ ]] && (($1 >= 1 && $1 <= 65535)); }
# 内网端口 / 公网端口不同时显示 内→公
ld_pp() { if [[ -n $2 && $2 != "$1" ]]; then echo "$1→$2"; else echo "$1"; fi; }
# 本机实际监听的端口，形如 tcp:443 udp:443
ld_ports_list() {
  ((LD_SS)) && printf 'tcp:%s udp:%s ' "$LD_PORT" "$LD_PORT"
  ((LD_VL)) && printf 'tcp:%s ' "$LD_VL_PORT"
  ((LD_AT)) && printf 'tcp:%s ' "$LD_AT_PORT"
  ((LD_HY)) && printf 'udp:%s ' "$LD_HY_PORT"
  return 0
}
ld_summary() {
  local s=() out
  ((LD_SS)) && s+=("SS-2022 $(ld_pp "$LD_PORT" "$LD_SS_PUB")")
  ((LD_VL)) && s+=("VLESS-Reality $(ld_pp "$LD_VL_PORT" "$LD_VL_PUB")")
  ((LD_AT)) && s+=("AnyTLS$( ((LD_AT_REALITY)) && echo -Reality) $(ld_pp "$LD_AT_PORT" "$LD_AT_PUB")")
  ((LD_HY)) && s+=("Hysteria2 $(ld_pp "$LD_HY_PORT" "$LD_HY_PUB")/udp${LD_HY_HOP:+（跳跃 $LD_HY_HOP）}")
  out=$(printf '%s，' "${s[@]}")
  echo "${out%，}"
}

