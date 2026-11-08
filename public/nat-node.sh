#!/bin/sh
# nat-node.sh — 低配 NAT VPS 一键节点：VLESS-Reality / AnyTLS / Hysteria2 / SS-2022（单个 sing-box 进程）
# 适用：Alpine 3.2x（LXC / KVM，OpenRC），128M 内存、1G 硬盘即可
#
# 用法（Alpine 默认没有 bash / curl，用自带的 wget + sh）：
#   wget -qO nat-node.sh https://sh.vauntlek.cc/nat-node.sh && sh nat-node.sh
#   之后输入 v 即可再次打开菜单（与 server-harden.sh 共用启动器）；v nat --info 只打印节点
#
# 设计要点：
#   - 所有协议共用一个 sing-box 进程（官方静态二进制，sha256 校验），OpenRC supervise-daemon 托管，
#     崩溃自动拉起；GOMEMLIMIT 限制 Go 堆，128M 机器上也不会被 OOM。
#   - NAT 机端口稀缺且常有内外端口映射：每个协议单独填「内网端口:公网端口」；
#     Hysteria2 走 UDP，可与 VLESS 共用同一个端口号；SS-2022 同一端口同时走 TCP + UDP。
#   - VLESS 用 Reality（无需域名证书）；AnyTLS / Hysteria2 用 sing-box 自签证书，
#     链接带 insecure=1，同时打印证书指纹供支持固定证书的客户端使用。
#   - 以专用无特权用户运行；日志级别 fatal，扫描流量不会把 1G 硬盘写满。

set -u

SCRIPT_VERSION="1.2.0"
SCRIPT_URL=https://sh.vauntlek.cc/nat-node.sh
SHORTCUT=/usr/local/bin/v
OLD_SHORTCUT=/usr/local/bin/nat-node
LAUNCHER_URL=https://sh.vauntlek.cc/v.sh
LAUNCHER_VER=2
V_CACHE=/root/.server-harden
REPO=SagerNet/sing-box
BIN=/usr/local/bin/sing-box
DIR=/etc/nat-node
CONF=$DIR/node.conf
JSON=$DIR/config.json
CERT=$DIR/cert.pem
KEY=$DIR/key.pem
LINKS=$DIR/links.txt
SVC=nat-node
INITD=/etc/init.d/$SVC
LOG=/var/log/$SVC.log
RUN_USER=natnode
MEMLIMIT=64MiB
SS_METHOD=2022-blake3-aes-128-gcm

# ---------- 输出 ----------
if [ -t 1 ]; then
  C_R=$(printf '\033[31m') C_G=$(printf '\033[32m') C_Y=$(printf '\033[33m')
  C_B=$(printf '\033[36m') C_W=$(printf '\033[1m') C_0=$(printf '\033[0m')
else
  C_R="" C_G="" C_Y="" C_B="" C_W="" C_0=""
fi
info() { echo "${C_B}[*]${C_0} $*"; }
ok()   { echo "${C_G}[✓]${C_0} $*"; }
warn() { echo "${C_Y}[!]${C_0} $*"; }
err()  { echo "${C_R}[✗]${C_0} $*" >&2; }
title() { echo; echo "${C_W}==== $* ====${C_0}"; }

# ask "提示" 默认值 → 结果在 $REPLY；从 /dev/tty 读，wget -O- | sh 也能交互
ask() {
  printf '%s [%s]: ' "$1" "$2"
  read -r REPLY </dev/tty || REPLY=""
  [ -n "$REPLY" ] || REPLY=$2
}
confirm() {
  printf '%s [%s]: ' "$1" "$([ "${2:-N}" = Y ] && echo Y/n || echo y/N)"
  read -r _a </dev/tty || _a=""
  case ${_a:-${2:-N}} in [Yy]*) return 0 ;; *) return 1 ;; esac
}

# ---------- 环境 ----------
require_env() {
  [ "$(id -u)" = 0 ] || { err "请以 root 运行"; exit 1; }
  [ -f /etc/alpine-release ] || warn "非 Alpine 系统（本脚本按 Alpine + OpenRC 编写），继续可能出错"
  command -v openrc-run >/dev/null 2>&1 || [ -x /sbin/openrc-run ] || { err "需要 OpenRC（apk add openrc）"; exit 1; }
}

sb_arch() {
  case $(uname -m) in
    x86_64) echo amd64 ;;
    aarch64) echo arm64 ;;
    armv7l) echo armv7 ;;
    i?86) echo 386 ;;
    riscv64) echo riscv64 ;;
    *) return 1 ;;
  esac
}

deps() {
  command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && [ -s /etc/ssl/certs/ca-certificates.crt ] && return 0
  info "安装依赖 curl jq ca-certificates ..."
  apk add --no-cache -q curl jq ca-certificates >/dev/null || { err "apk 安装失败（检查 /etc/apk/repositories 与网络）"; return 1; }
}

free_mb() { df -Pm "$1" 2>/dev/null | awk 'NR==2{print $4}'; }

installed() { [ -x "$BIN" ] && [ -s "$CONF" ]; }
running() { rc-service "$SVC" status >/dev/null 2>&1; }
sb_version() { "${1:-$BIN}" version 2>/dev/null | awk 'NR==1{print $3}'; }

# ---------- 配置 ----------
load() {
  VL_ON=0 VL_PORT="" VL_PUB="" VL_UUID="" VL_SNI="" VL_PRIV="" VL_PBK="" VL_SID=""
  AT_ON=0 AT_PORT="" AT_PUB="" AT_PASS=""
  HY_ON=0 HY_PORT="" HY_PUB="" HY_PASS=""
  SS_ON=0 SS_PORT="" SS_PUB="" SS_KEY=""
  ADDR="" CERT_CN="" NAME=""
  # shellcheck disable=SC1090
  [ -s "$CONF" ] && . "$CONF"
}

save() {
  (umask 077; cat >"$CONF" <<EOF
VL_ON=$VL_ON VL_PORT=$VL_PORT VL_PUB=$VL_PUB VL_UUID=$VL_UUID VL_SNI=$VL_SNI
VL_PRIV=$VL_PRIV VL_PBK=$VL_PBK VL_SID=$VL_SID
AT_ON=$AT_ON AT_PORT=$AT_PORT AT_PUB=$AT_PUB AT_PASS=$AT_PASS
HY_ON=$HY_ON HY_PORT=$HY_PORT HY_PUB=$HY_PUB HY_PASS=$HY_PASS
SS_ON=$SS_ON SS_PORT=$SS_PORT SS_PUB=$SS_PUB SS_KEY='$SS_KEY'
ADDR='$ADDR' CERT_CN=$CERT_CN NAME='$NAME'
EOF
  )
}

# 本机有 IPv6 才监听 ::（LXC 关了 IPv6 时绑定 :: 会失败）
listen_addr() { [ -s /proc/net/if_inet6 ] && echo "::" || echo "0.0.0.0"; }

gen_config() {
  _l=$(listen_addr) _in="" _sep=""
  if [ "$VL_ON" = 1 ]; then
    _in="$_in$_sep"'
    {"type": "vless", "tag": "vless-in", "listen": "'$_l'", "listen_port": '$VL_PORT',
     "users": [{"uuid": "'$VL_UUID'", "flow": "xtls-rprx-vision"}],
     "tls": {"enabled": true, "server_name": "'$VL_SNI'",
             "reality": {"enabled": true, "handshake": {"server": "'$VL_SNI'", "server_port": 443},
                         "private_key": "'$VL_PRIV'", "short_id": ["'$VL_SID'"]}}}'
    _sep=,
  fi
  if [ "$AT_ON" = 1 ]; then
    _in="$_in$_sep"'
    {"type": "anytls", "tag": "anytls-in", "listen": "'$_l'", "listen_port": '$AT_PORT',
     "users": [{"name": "user", "password": "'$AT_PASS'"}],
     "tls": {"enabled": true, "server_name": "'$CERT_CN'", "certificate_path": "'$CERT'", "key_path": "'$KEY'"}}'
    _sep=,
  fi
  if [ "$HY_ON" = 1 ]; then
    _in="$_in$_sep"'
    {"type": "hysteria2", "tag": "hy2-in", "listen": "'$_l'", "listen_port": '$HY_PORT',
     "users": [{"name": "user", "password": "'$HY_PASS'"}],
     "tls": {"enabled": true, "server_name": "'$CERT_CN'", "alpn": ["h3"],
             "certificate_path": "'$CERT'", "key_path": "'$KEY'"}}'
    _sep=,
  fi
  if [ "$SS_ON" = 1 ]; then
    # 不写 network：同一端口同时监听 TCP 与 UDP
    _in="$_in$_sep"'
    {"type": "shadowsocks", "tag": "ss-in", "listen": "'$_l'", "listen_port": '$SS_PORT',
     "method": "'$SS_METHOD'", "password": "'$SS_KEY'"}'
  fi
  cat <<EOF
{
  "log": {"level": "fatal", "timestamp": true},
  "dns": {"servers": [{"type": "local", "tag": "local"}], "strategy": "prefer_ipv4"},
  "inbounds": [$_in
  ],
  "outbounds": [{"type": "direct", "tag": "direct"}],
  "route": {
    "default_domain_resolver": {"server": "local", "strategy": "prefer_ipv4"},
    "rules": [
      {"action": "sniff"},
      {"protocol": ["bittorrent"], "action": "reject"},
      {"port": [25, 465, 587], "action": "reject"},
      {"ip_is_private": true, "action": "reject"}
    ],
    "final": "direct"
  }
}
EOF
}

gen_initd() {
  cat <<EOF
#!/sbin/openrc-run
# 由 nat-node.sh 生成
name="nat-node"
description="sing-box VLESS-Reality / AnyTLS / Hysteria2 / SS-2022 (nat-node.sh)"
command="$BIN"
command_args="run -c $JSON"
command_user="$RUN_USER:$RUN_USER"
supervisor=supervise-daemon
supervise_daemon_args="--env GOMEMLIMIT=$MEMLIMIT"
respawn_delay=5
respawn_max=0
capabilities="^cap_net_bind_service"
output_log="$LOG"
error_log="$LOG"

depend() {
  after net firewall
}

start_pre() {
  checkpath -f -m 0640 -o $RUN_USER:$RUN_USER "$LOG"
  # 日志只有致命错误，仍防止无限增长
  [ \$(wc -c <"$LOG") -lt 1048576 ] || : >"$LOG"
  "$BIN" check -c "$JSON"
}
EOF
}

ensure_user() {
  id "$RUN_USER" >/dev/null 2>&1 && return 0
  addgroup -S "$RUN_USER" 2>/dev/null
  adduser -S -D -H -h /var/empty -s /sbin/nologin -G "$RUN_USER" "$RUN_USER" 2>/dev/null
}

gen_cert() {
  _out=$("$BIN" generate tls-keypair "$CERT_CN" -m 1200) || { err "生成自签证书失败"; return 1; }
  (umask 077
   printf '%s\n' "$_out" | sed -n '/BEGIN PRIVATE KEY/,/END PRIVATE KEY/p' >"$KEY"
   printf '%s\n' "$_out" | sed -n '/BEGIN CERTIFICATE/,/END CERTIFICATE/p' >"$CERT")
  [ -s "$KEY" ] && [ -s "$CERT" ] || { err "证书输出格式无法识别"; return 1; }
}

# 证书 DER 的 SHA256（Hysteria2 pinSHA256 / mihomo fingerprint）
cert_sha256() { sed '/-----/d' "$CERT" | base64 -d 2>/dev/null | sha256sum | awk '{print $1}'; }

apply() {
  mkdir -p "$DIR"
  ensure_user
  if [ "$AT_ON" = 1 ] || [ "$HY_ON" = 1 ]; then
    [ -s "$CERT" ] && [ -s "$KEY" ] || gen_cert || return 1
  fi
  (umask 077; gen_config >"$JSON.new")
  if ! "$BIN" check -c "$JSON.new" >/dev/null 2>&1; then
    err "配置校验失败，未应用："
    "$BIN" check -c "$JSON.new" 2>&1 | head -n 5 | sed 's/^/    /'
    rm -f "$JSON.new"; return 1
  fi
  mv -f "$JSON.new" "$JSON"
  chown -R "root:$RUN_USER" "$DIR"
  chmod 750 "$DIR"
  chmod 640 "$JSON" "$CERT" "$KEY" 2>/dev/null
  chmod 600 "$CONF"
  gen_initd >"$INITD" && chmod 755 "$INITD"
  rc-update add "$SVC" default >/dev/null 2>&1
  rc-service "$SVC" restart >/dev/null 2>&1 || rc-service "$SVC" start >/dev/null 2>&1
  sleep 2
  if running; then
    ok "sing-box $(sb_version) 已启动"
  else
    err "启动失败，最近日志："
    tail -n 20 "$LOG" 2>/dev/null | sed 's/^/    /'
    return 1
  fi
}

# install_bin [tag]：不给 tag 装最新正式版；已有配置时先用新版校验，不兼容不替换
install_bin() {
  _want=${1:-}
  _arch=$(sb_arch) || { err "sing-box 不支持该架构：$(uname -m)"; return 1; }
  deps || return 1
  _rel=$(curl -fsSL --max-time 20 "https://api.github.com/repos/$REPO/releases/${_want:+tags/}${_want:-latest}") ||
    { err "获取版本信息失败（GitHub API）"; return 1; }
  _tag=$(printf '%s' "$_rel" | jq -r .tag_name)
  # Alpine 用 musl 静态版（1.14 起普通版依赖 glibc）；旧版本没有 musl 包时退回普通版
  for _asset in "sing-box-${_tag#v}-linux-$_arch-musl.tar.gz" "sing-box-${_tag#v}-linux-$_arch.tar.gz"; do
    _url=$(printf '%s' "$_rel" | jq -r --arg n "$_asset" '.assets[] | select(.name == $n) | .browser_download_url')
    [ -n "$_url" ] && break
  done
  _sha=$(printf '%s' "$_rel" | jq -r --arg n "$_asset" '.assets[] | select(.name == $n) | .digest // empty')
  [ -n "$_url" ] || { err "$_tag 中没有 linux-$_arch 安装包"; return 1; }
  _cur=""
  if [ -x "$BIN" ]; then
    _cur=$(sb_version)
    [ "$_cur" = "${_tag#v}" ] && { ok "已是最新版 sing-box $_cur"; return 0; }
    info "当前 sing-box $_cur，目标 $_tag"
  fi

  # 安装包约 32M，解出的二进制约 90M（只解 sing-box 一个文件）
  _tmp=$(mktemp -d)
  _need=160
  if [ "$(free_mb "$_tmp")" -lt "$_need" ] 2>/dev/null; then
    err "磁盘剩余 $(free_mb "$_tmp")M，至少需要 ${_need}M"; rm -rf "$_tmp"; return 1
  fi
  info "下载 sing-box $_tag ..."
  curl -fsSL --retry 3 --max-time 600 -o "$_tmp/pkg" "$_url" || { err "下载失败"; rm -rf "$_tmp"; return 1; }
  case $_sha in
    sha256:*)
      echo "${_sha#sha256:}  $_tmp/pkg" | sha256sum -c -s - || { err "SHA256 校验失败"; rm -rf "$_tmp"; return 1; }
      ok "SHA256 校验通过" ;;
    *) warn "GitHub 未提供该文件的校验值"; confirm "仍然安装？" N || { rm -rf "$_tmp"; return 1; } ;;
  esac
  tar -xzOf "$_tmp/pkg" "${_asset%.tar.gz}/sing-box" >"$_tmp/sing-box" 2>/dev/null
  rm -f "$_tmp/pkg"
  chmod 755 "$_tmp/sing-box"
  "$_tmp/sing-box" version >/dev/null 2>&1 || { err "解压失败或二进制无法运行"; rm -rf "$_tmp"; return 1; }
  if [ -s "$JSON" ] && ! "$_tmp/sing-box" check -c "$JSON" >/dev/null 2>&1; then
    err "sing-box $_tag 无法加载当前配置，未替换，仍为 ${_cur:-旧版}"; rm -rf "$_tmp"; return 1
  fi
  mv -f "$_tmp/sing-box" "$BIN"
  rm -rf "$_tmp"
  ok "已安装 sing-box $(sb_version)"
}

# ---------- 交互 ----------
valid_port() { case $1 in ''|*[!0-9]*) return 1 ;; esac; [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

# ask_port "名称" 协议(tcp|udp|tcp+udp) 当前内 当前外 → P_IN P_PUB
ask_port() {
  _def=$3; [ -n "$4" ] && [ "$4" != "$3" ] && _def="$3:$4"
  while :; do
    ask "$1 端口（内网端口:公网端口，相同只写一个）" "$_def"
    P_IN=${REPLY%%:*} P_PUB=${REPLY#*:}
    valid_port "$P_IN" && valid_port "$P_PUB" || { err "端口无效"; continue; }
    if [ "$P_IN" != "$3" ] || ! running; then
      _busy=""
      for _pr in $(echo "$2" | tr '+' ' '); do
        _f=-ltn; [ "$_pr" = udp ] && _f=-lun
        netstat $_f 2>/dev/null | awk '{print $4}' | grep -q "[:.]$P_IN\$" && _busy="$_busy $_pr"
      done
      [ -z "$_busy" ] || { err "${_busy# } 端口 $P_IN 已被占用"; continue; }
    fi
    return 0
  done
}

rand_port() { echo $(( $(od -An -N2 -tu2 /dev/urandom | tr -d ' ') % 20000 + 20000 )); }

detect_ip() {
  _ip=$(curl -4 -fsS --max-time 5 https://api.ipify.org 2>/dev/null || curl -4 -fsS --max-time 5 https://ipv4.icanhazip.com 2>/dev/null)
  [ -n "$_ip" ] || _ip=$(curl -6 -fsS --max-time 5 https://api64.ipify.org 2>/dev/null || curl -6 -fsS --max-time 5 https://ipv6.icanhazip.com 2>/dev/null)
  printf '%s' "$_ip" | tr -d ' \r\n'
}

deploy() {
  title "部署 / 重新配置节点"
  require_env
  deps || return 1
  _fm=$(free_mb /)
  [ -x "$BIN" ] || [ "${_fm:-0}" -ge 160 ] || { err "磁盘剩余 ${_fm}M，至少需要 160M"; return 1; }
  load
  cat <<'EOF'
  所有协议共用一个 sing-box 进程。NAT 机请先在商家面板确认端口转发（内网端口 → 公网端口），
  VLESS / AnyTLS 用 TCP，Hysteria2 用 UDP（可与 VLESS 共用同一个端口号），
  SS-2022 同一端口 TCP + UDP 都要转发（无伪装，适合中转机出站或不过墙的直连）。
  以下各项回车使用 [] 中的值。
EOF
  _sel=""
  [ "$VL_ON" = 1 ] && _sel="${_sel}1"; [ "$AT_ON" = 1 ] && _sel="${_sel}2"; [ "$HY_ON" = 1 ] && _sel="${_sel}3"
  [ "$SS_ON" = 1 ] && _sel="${_sel}4"
  ask "启用协议：1=VLESS-Reality 2=AnyTLS 3=Hysteria2 4=SS-2022，可多选" "${_sel:-123}"
  case $REPLY in *1*) VL_ON=1 ;; *) VL_ON=0 ;; esac
  case $REPLY in *2*) AT_ON=1 ;; *) AT_ON=0 ;; esac
  case $REPLY in *3*) HY_ON=1 ;; *) HY_ON=0 ;; esac
  case $REPLY in *4*) SS_ON=1 ;; *) SS_ON=0 ;; esac
  [ $((VL_ON + AT_ON + HY_ON + SS_ON)) -gt 0 ] || { err "至少选一个协议"; return 1; }

  [ -x "$BIN" ] || install_bin || return 1

  if [ "$VL_ON" = 1 ]; then
    ask_port "VLESS-Reality (TCP)" tcp "${VL_PORT:-$(rand_port)}" "$VL_PUB"; VL_PORT=$P_IN VL_PUB=$P_PUB
    ask "Reality 目标网站（需支持 TLS1.3 + H2，国外大站即可）" "${VL_SNI:-www.microsoft.com}"
    VL_SNI=$REPLY
    [ -n "$VL_UUID" ] || VL_UUID=$("$BIN" generate uuid)
    if [ -z "$VL_PRIV" ]; then
      _kp=$("$BIN" generate reality-keypair)
      VL_PRIV=$(printf '%s\n' "$_kp" | awk '/PrivateKey/{print $2}')
      VL_PBK=$(printf '%s\n' "$_kp" | awk '/PublicKey/{print $2}')
    fi
    [ -n "$VL_SID" ] || VL_SID=$("$BIN" generate rand --hex 8)
  fi
  if [ "$AT_ON" = 1 ]; then
    ask_port "AnyTLS (TCP)" tcp "${AT_PORT:-$(rand_port)}" "$AT_PUB"; AT_PORT=$P_IN AT_PUB=$P_PUB
    if [ "$VL_ON" = 1 ] && [ "$AT_PORT" = "$VL_PORT" ]; then err "AnyTLS 与 VLESS 都是 TCP，端口不能相同"; return 1; fi
    [ -n "$AT_PASS" ] || AT_PASS=$("$BIN" generate rand --hex 16)
  fi
  if [ "$HY_ON" = 1 ]; then
    ask_port "Hysteria2 (UDP)" udp "${HY_PORT:-${VL_PORT:-${AT_PORT:-$(rand_port)}}}" "${HY_PUB:-${VL_PUB:-$AT_PUB}}"
    HY_PORT=$P_IN HY_PUB=$P_PUB
    [ -n "$HY_PASS" ] || HY_PASS=$("$BIN" generate rand --hex 16)
  fi
  if [ "$SS_ON" = 1 ]; then
    ask_port "SS-2022 (TCP+UDP)" tcp+udp "${SS_PORT:-$(rand_port)}" "$SS_PUB"; SS_PORT=$P_IN SS_PUB=$P_PUB
    if { [ "$VL_ON" = 1 ] && [ "$SS_PORT" = "$VL_PORT" ]; } || { [ "$AT_ON" = 1 ] && [ "$SS_PORT" = "$AT_PORT" ]; }; then
      err "SS-2022 的 TCP 端口与 VLESS / AnyTLS 冲突"; return 1
    fi
    if [ "$HY_ON" = 1 ] && [ "$SS_PORT" = "$HY_PORT" ]; then err "SS-2022 的 UDP 端口与 Hysteria2 冲突"; return 1; fi
    [ -n "$SS_KEY" ] || SS_KEY=$("$BIN" generate rand --base64 16)
  fi
  if [ "$AT_ON" = 1 ] || [ "$HY_ON" = 1 ]; then
    [ -n "$CERT_CN" ] || CERT_CN=www.bing.com
  fi

  [ -n "$ADDR" ] || { info "探测公网地址 ..."; ADDR=$(detect_ip); }
  ask "节点地址（NAT 公网 IP 或商家给的域名）" "${ADDR:-请填写}"
  ADDR=$REPLY
  [ -n "$ADDR" ] && [ "$ADDR" != 请填写 ] || { err "必须填写节点地址"; return 1; }
  ask "节点名称前缀" "${NAME:-$(hostname)}"
  NAME=$(printf '%s' "$REPLY" | tr -d "'\" ")

  echo
  [ "$VL_ON" = 1 ] && info "VLESS-Reality  TCP $VL_PORT → 公网 $VL_PUB，目标 $VL_SNI"
  [ "$AT_ON" = 1 ] && info "AnyTLS         TCP $AT_PORT → 公网 $AT_PUB"
  [ "$HY_ON" = 1 ] && info "Hysteria2      UDP $HY_PORT → 公网 $HY_PUB"
  [ "$SS_ON" = 1 ] && info "SS-2022        TCP+UDP $SS_PORT → 公网 $SS_PUB（$SS_METHOD）"
  info "节点地址 $ADDR"
  confirm "应用？" Y || return 0

  mkdir -p "$DIR"
  save
  apply || return 1
  install_shortcut
  show_info
}

# ---------- 节点信息 ----------
urlenc() { printf '%s' "$1" | jq -sRr @uri; }

show_info() {
  installed || { err "尚未部署"; return 1; }
  load
  _h=$ADDR; case $_h in *:*) _h="[$_h]" ;; esac
  _fp=""; [ -s "$CERT" ] && _fp=$(cert_sha256)
  {
    title "节点链接（v2rayN / NekoBox / Shadowrocket / Karing 等可直接导入）"
    if [ "$VL_ON" = 1 ]; then
      echo "vless://$VL_UUID@$_h:$VL_PUB?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$VL_SNI&fp=chrome&pbk=$VL_PBK&sid=$VL_SID&type=tcp#$(urlenc "$NAME-vless")"
      echo
    fi
    if [ "$AT_ON" = 1 ]; then
      echo "anytls://$AT_PASS@$_h:$AT_PUB/?sni=$CERT_CN&insecure=1#$(urlenc "$NAME-anytls")"
      echo
    fi
    if [ "$HY_ON" = 1 ]; then
      echo "hysteria2://$HY_PASS@$_h:$HY_PUB/?sni=$CERT_CN&alpn=h3&insecure=1&pinSHA256=$_fp#$(urlenc "$NAME-hy2")"
      echo
    fi
    if [ "$SS_ON" = 1 ]; then
      # SIP002：2022 系列的 userinfo 用 URL 编码明文（不用 base64）
      echo "ss://$SS_METHOD:$(urlenc "$SS_KEY")@$_h:$SS_PUB#$(urlenc "$NAME-ss")"
      echo
    fi
    title "mihomo / Clash Meta（proxies 段）"
    if [ "$VL_ON" = 1 ]; then cat <<EOF
  - name: $NAME-vless
    type: vless
    server: $ADDR
    port: $VL_PUB
    uuid: $VL_UUID
    network: tcp
    udp: true
    tls: true
    flow: xtls-rprx-vision
    servername: $VL_SNI
    client-fingerprint: chrome
    reality-opts:
      public-key: $VL_PBK
      short-id: $VL_SID
EOF
    fi
    if [ "$AT_ON" = 1 ]; then cat <<EOF
  - name: $NAME-anytls
    type: anytls
    server: $ADDR
    port: $AT_PUB
    password: $AT_PASS
    udp: true
    sni: $CERT_CN
    skip-cert-verify: true
    fingerprint: $_fp
EOF
    fi
    if [ "$HY_ON" = 1 ]; then cat <<EOF
  - name: $NAME-hy2
    type: hysteria2
    server: $ADDR
    port: $HY_PUB
    password: $HY_PASS
    sni: $CERT_CN
    alpn: [h3]
    skip-cert-verify: true
    fingerprint: $_fp
EOF
    fi
    if [ "$SS_ON" = 1 ]; then cat <<EOF
  - name: $NAME-ss
    type: ss
    server: $ADDR
    port: $SS_PUB
    cipher: $SS_METHOD
    password: "$SS_KEY"
    udp: true
EOF
    fi
    echo
    [ -n "$_fp" ] && echo "自签证书 SHA256：$_fp（客户端支持固定证书时填上，比单纯跳过验证安全）"
  } | tee "$LINKS"
  chmod 600 "$LINKS"
  echo "以上内容已保存到 $LINKS，随时 v nat --info 再次查看"
}

status_line() {
  if installed; then
    load
    _p=""
    [ "$VL_ON" = 1 ] && _p="$_p VLESS:$VL_PUB"
    [ "$AT_ON" = 1 ] && _p="$_p AnyTLS:$AT_PUB"
    [ "$HY_ON" = 1 ] && _p="$_p Hy2:$HY_PUB/udp"
    [ "$SS_ON" = 1 ] && _p="$_p SS:$SS_PUB"
    if running; then
      _pid=$(pidof sing-box 2>/dev/null | awk '{print $1}')
      _rss=$([ -n "$_pid" ] && awk '/^RssAnon/{printf "%dM", $2/1024}' "/proc/$_pid/status" 2>/dev/null)
      ok "sing-box $(sb_version) 运行中${_rss:+，内存 ${_rss}}，$_p"
    else
      warn "已部署但未运行（rc-service $SVC start；日志 $LOG）"
    fi
  else
    info "未部署"
  fi
}

upgrade() {
  require_env
  installed || { err "尚未部署"; return 1; }
  _old=$(sb_version)
  install_bin || return 1
  [ "$(sb_version)" = "$_old" ] || { rc-service "$SVC" restart >/dev/null 2>&1; sleep 2; status_line; }
}

reset_keys() {
  installed || { err "尚未部署"; return 1; }
  warn "将重新生成 UUID / 密码 / Reality 密钥 / 自签证书，旧链接全部失效"
  confirm "继续？" N || return 0
  load
  VL_UUID=$("$BIN" generate uuid)
  _kp=$("$BIN" generate reality-keypair)
  VL_PRIV=$(printf '%s\n' "$_kp" | awk '/PrivateKey/{print $2}')
  VL_PBK=$(printf '%s\n' "$_kp" | awk '/PublicKey/{print $2}')
  VL_SID=$("$BIN" generate rand --hex 8)
  AT_PASS=$("$BIN" generate rand --hex 16)
  HY_PASS=$("$BIN" generate rand --hex 16)
  SS_KEY=$("$BIN" generate rand --base64 16)
  rm -f "$CERT" "$KEY"
  save
  apply && show_info
}

uninstall() {
  title "卸载"
  [ -e "$BIN" ] || [ -e "$DIR" ] || [ -e "$INITD" ] || { info "未安装"; return 0; }
  confirm "停止服务并删除 sing-box、配置、节点信息？" N || return 0
  if [ -f "$INITD" ] && grep -q 'nat-node.sh' "$INITD"; then
    rc-service "$SVC" stop >/dev/null 2>&1
    rc-update del "$SVC" default >/dev/null 2>&1
    rm -f "$INITD"
  fi
  rm -rf "$BIN" "$DIR" "$LOG" "$OLD_SHORTCUT" "$V_CACHE/nat-node.sh"
  # 共用启动器 v：本机没有服务器加固脚本缓存时一并删除
  [ -s "$V_CACHE/server-harden.sh" ] || { launcher_ours && rm -f "$SHORTCUT"; rmdir "$V_CACHE" 2>/dev/null; }
  deluser "$RUN_USER" >/dev/null 2>&1
  delgroup "$RUN_USER" >/dev/null 2>&1
  ok "已卸载（curl / jq 保留）"
}

# 快捷命令 v：与 server-harden.sh 共用的启动器（v.sh），可选择服务器加固或 NAT 节点，每次运行拉取最新版
launcher_ours() { grep -qE 'server-harden.sh 安装|sh.vauntlek.cc 快捷启动器' "$SHORTCUT" 2>/dev/null; }
install_shortcut() {
  # 旧版快捷命令 nat-node 是脚本副本，换成 v
  [ -f "$OLD_SHORTCUT" ] && grep -q 'nat-node.sh' "$OLD_SHORTCUT" 2>/dev/null && rm -f "$OLD_SHORTCUT"
  [ -f "$V_CACHE/no-shortcut" ] && return 0
  grep -qx "# v-launcher-version: $LAUNCHER_VER" "$SHORTCUT" 2>/dev/null && return 0
  if [ -e "$SHORTCUT" ] && ! launcher_ours; then warn "$SHORTCUT 已被其它程序占用，未安装快捷命令"; return 1; fi
  _fresh=1; [ -e "$SHORTCUT" ] && _fresh=0
  _t=$(mktemp) || return 1
  if curl -fsSL --max-time 20 -o "$_t" "$LAUNCHER_URL" && grep -qx "# v-launcher-version: $LAUNCHER_VER" "$_t" && sh -n "$_t"; then
    mkdir -p "${SHORTCUT%/*}" && cp -f "$_t" "$SHORTCUT" && chmod 755 "$SHORTCUT"
    [ "$_fresh" = 1 ] && ok "已安装快捷命令：以后输入 ${C_W}v${C_0} 即可打开菜单"
  else
    warn "快捷命令下载失败（$LAUNCHER_URL），下次打开菜单再试"
  fi
  rm -f "$_t"
  return 0
}

menu() {
  install_shortcut
  while :; do
    title "NAT 节点 v$SCRIPT_VERSION（VLESS-Reality / AnyTLS / Hysteria2 / SS-2022）"
    status_line
    cat <<'EOF'
  1) 部署 / 重新配置（改端口、协议、地址）
  2) 查看节点链接
  3) 升级 sing-box
  4) 重置密钥（旧链接失效）
  5) 重启服务
  6) 卸载
  0) 退出
EOF
    printf '选择: '; read -r _c </dev/tty || exit 0
    case $_c in
      1) deploy ;;
      2) show_info ;;
      3) upgrade ;;
      4) reset_keys ;;
      5) rc-service "$SVC" restart >/dev/null 2>&1; sleep 2; status_line ;;
      6) uninstall ;;
      0|q|"") exit 0 ;;
      *) err "无效选择" ;;
    esac
  done
}

case ${1:-} in
  --info) show_info ;;
  --deploy) deploy ;;
  --upgrade) upgrade ;;
  --uninstall) require_env; uninstall ;;
  --status) status_line ;;
  -h|--help) sed -n '2,8p' "$0" 2>/dev/null || echo "用法见 $SCRIPT_URL" ;;
  "") require_env; if installed; then menu; else deploy; fi ;;
  *) err "未知参数：$1（可用 --info --deploy --upgrade --uninstall --status）"; exit 1 ;;
esac
