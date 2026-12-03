#!/bin/sh
# v — 快捷启动器：运行 https://sh.vauntlek.cc 上的最新版 v-core.sh，网络不通时用本地缓存
# v-launcher-version: 8
#
# 由 v-core.sh 自动安装到 /usr/local/bin/v（POSIX sh，Debian / Ubuntu / Alpine 通用，
# Alpine 上缺 bash 时自动 apk add bash）：
#   v [参数]          打开菜单，或直达，如 v --status、v --landing
#   v nat [--info]    落地机 / 直连节点，--info 只打印节点链接
#
# 每次下载的 v-core.sh 都用下面的发布公钥验签（ssh-keygen -Y verify），签名不对就丢弃、改用本地缓存；
# 比本地缓存还旧的版本也不用（防止被换回有漏洞的旧版）。

base=https://sh.vauntlek.cc
key='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBtR9/lKw1Acgbd7lwjQ717Qteu9CXIHRH7CTnwtlTZo v-release'
cache=/root/.server-harden
name=v-core.sh

fetch() {
  if command -v curl >/dev/null 2>&1; then curl -fsSL --max-time 10 -o "$2" "$1"
  else wget -q -T 10 -O "$2" "$1"; fi
}

# verify 文件 签名文件：0 签名正确，2 没有 ssh-keygen，其它为签名不对
verify() {
  command -v ssh-keygen >/dev/null 2>&1 || return 2
  printf 'v-release namespaces="v-release" %s\n' "$key" >"$dir/signers" || return 1
  ssh-keygen -Y verify -f "$dir/signers" -I v-release -n v-release -s "$2" <"$1" >/dev/null 2>&1
}
# ver_of 文件：脚本的版本号
ver_of() { sed -n 's/^readonly SCRIPT_VERSION="\(.*\)"$/\1/p' "$1" 2>/dev/null | head -n1; }
# older 甲 乙：版本号甲比乙旧（x.y.z 逐段比较；读不出版本号时算不旧）
older() {
  awk -v a="$1" -v b="$2" 'BEGIN {
    if (split(a, x, ".") != 3 || split(b, y, ".") != 3) exit 1
    for (i = 1; i <= 3; i++) { if (x[i] + 0 < y[i] + 0) exit 0; if (x[i] + 0 > y[i] + 0) exit 1 }
    exit 1 }'
}

if ! command -v bash >/dev/null 2>&1; then
  if [ -f /etc/alpine-release ]; then
    echo "[*] $name 需要 bash，正在安装：apk add bash" >&2
    apk add --no-cache -q bash >/dev/null 2>&1 || { echo "[✗] apk add bash 失败，请检查网络与 /etc/apk/repositories" >&2; exit 1; }
  else
    echo "[✗] $name 需要 bash" >&2; exit 1
  fi
fi

case ${1:-} in
  h|harden) shift ;;
  n|nat)
    shift
    case ${1:-} in --info) set -- --landing-info ;; *) set -- --landing ;; esac ;;
  -h|--help) sed -n '5,8p' "$0"; exit 0 ;;
esac

mkdir -p "$cache" && chmod 700 "$cache"
# 下载放进单独的临时目录：脚本和签名文件名都不可预测，不会被别人抢先建软链
dir=$(mktemp -d) || exit 1
why=""
if ! fetch "$base/$name" "$dir/$name" || ! fetch "$base/$name.sig" "$dir/$name.sig"; then
  why="无法获取最新版 $base/$name"
elif ! head -n1 "$dir/$name" | grep -q '^#!' || ! bash -n "$dir/$name" 2>/dev/null; then
  why="下载的 $name 不完整"
else
  verify "$dir/$name" "$dir/$name.sig"
  case $? in
    0)
      new=$(ver_of "$dir/$name") old=$(ver_of "$cache/$name")
      if older "$new" "$old"; then why="线上的 $name 是 v$new，比本地缓存的版本旧，已忽略"; fi ;;
    2) why="缺少 ssh-keygen，无法校验签名（Debian / Ubuntu：apt install openssh-client；Alpine：apk add openssh-keygen）" ;;
    *) why="签名校验失败：下载的 $name 不是发布者签名的版本，已丢弃（发布者换过密钥时，重新运行 bash <(curl -fsSL $base/$name) 更新启动器）" ;;
  esac
fi
if [ -z "$why" ]; then
  # 先写临时文件再改名：正在运行的旧版本不会读到被截断改写的文件
  cp -f "$dir/$name" "$cache/$name.new" && chmod 700 "$cache/$name.new" && mv -f "$cache/$name.new" "$cache/$name"
else
  if [ ! -s "$cache/$name" ]; then
    echo "[✗] $why；也没有本地缓存，请检查后重试" >&2
    rm -rf "$dir"; exit 1
  fi
  ver=$(ver_of "$cache/$name")
  when=$(date -r "$cache/$name" '+%Y-%m-%d %H:%M' 2>/dev/null)
  echo "[!] $why；本次使用本地缓存 v${ver:-?}${when:+（缓存于 $when）}，可能不是最新版" >&2
fi
rm -rf "$dir"
exec bash "$cache/$name" "$@"
