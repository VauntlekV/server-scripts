#!/bin/sh
# v — sh.vauntlek.cc 快捷启动器：选择并运行最新版 server-harden.sh / nat-node.sh，网络不通时用本地缓存
# v-launcher-version: 2
#
# 由 server-harden.sh 或 nat-node.sh 自动安装到 /usr/local/bin/v（POSIX sh，Debian 与 Alpine 通用）：
#   v                 选择菜单（回车按系统默认：Alpine → NAT 节点，其它 → 服务器加固）
#   v h [参数]        直接打开服务器加固，如 v h --status（也兼容 v --status）
#   v nat [参数]      直接打开 NAT 节点，如 v nat --info

base=https://sh.vauntlek.cc
cache=/root/.server-harden

fetch() {
  if command -v curl >/dev/null 2>&1; then curl -fsSL --max-time 10 -o "$2" "$1"
  else wget -q -T 10 -O "$2" "$1"; fi
}

# run 脚本名 解释器 [参数...]
run() {
  _name=$1 _sh=$2
  shift 2
  command -v "$_sh" >/dev/null 2>&1 || { echo "[✗] $_name 需要 $_sh（服务器加固仅支持 Debian / Ubuntu）" >&2; exit 1; }
  mkdir -p "$cache" && chmod 700 "$cache"
  _tmp=$(mktemp) || exit 1
  if fetch "$base/$_name" "$_tmp" && head -n1 "$_tmp" | grep -q '^#!' && "$_sh" -n "$_tmp" 2>/dev/null; then
    cp -f "$_tmp" "$cache/$_name" && chmod 700 "$cache/$_name"
  else
    echo "[!] 无法获取最新版 $_name，使用本地缓存" >&2
  fi
  rm -f "$_tmp"
  [ -s "$cache/$_name" ] || { echo "[✗] 没有 $_name 的本地缓存，请检查网络后重试" >&2; exit 1; }
  exec "$_sh" "$cache/$_name" "$@"
}

harden() { run server-harden.sh bash "$@"; }
nat() { run nat-node.sh sh "$@"; }

case ${1:-} in
  h|harden) shift; harden "$@" ;;
  n|nat) shift; nat "$@" ;;
  -h|--help) sed -n '5,8p' "$0"; exit 0 ;;
  -*) harden "$@" ;;
  "") ;;
  *) echo "未知参数：$1（v / v h [参数] / v nat [参数]）" >&2; exit 1 ;;
esac

if [ -f /etc/alpine-release ]; then def=2; else def=1; fi
if [ -t 1 ]; then W=$(printf '\033[1m') B=$(printf '\033[36m') Z=$(printf '\033[0m'); else W="" B="" Z=""; fi
mark() { [ "$1" = "$def" ] && printf ' %s← 默认%s' "$B" "$Z"; }
cat <<EOF

${W}sh.vauntlek.cc${Z}
  1) 服务器加固（Debian / Ubuntu：SSH、防火墙、3x-ui、落地机、EasyTier 等）$(mark 1)
  2) NAT 机节点（Alpine：VLESS-Reality / AnyTLS / Hysteria2）$(mark 2)
  0) 退出
EOF
printf '请选择 [%s]: ' "$def"
read -r c </dev/tty || exit 0
case ${c:-$def} in
  1) harden ;;
  2) nat ;;
  *) exit 0 ;;
esac
