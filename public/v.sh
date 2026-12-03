#!/bin/sh
# v — 快捷启动器：运行 https://sh.vauntlek.cc 上的最新版 v-core.sh，网络不通时用本地缓存
# v-launcher-version: 6
#
# 由 v-core.sh 自动安装到 /usr/local/bin/v（POSIX sh，Debian / Ubuntu / Alpine 通用，
# Alpine 上缺 bash 时自动 apk add bash）：
#   v [参数]          打开菜单，或直达，如 v --status、v --landing
#   v nat [--info]    落地机 / 直连节点，--info 只打印节点链接

base=https://sh.vauntlek.cc
cache=/root/.server-harden
name=v-core.sh

fetch() {
  if command -v curl >/dev/null 2>&1; then curl -fsSL --max-time 10 -o "$2" "$1"
  else wget -q -T 10 -O "$2" "$1"; fi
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
tmp=$(mktemp) || exit 1
if fetch "$base/$name" "$tmp" && head -n1 "$tmp" | grep -q '^#!' && bash -n "$tmp" 2>/dev/null; then
  # 先写临时文件再改名：正在运行的旧版本不会读到被截断改写的文件
  cp -f "$tmp" "$cache/$name.new" && chmod 700 "$cache/$name.new" && mv -f "$cache/$name.new" "$cache/$name"
else
  rm -f "$tmp"
  [ -s "$cache/$name" ] || { echo "[✗] 无法获取 $base/$name，也没有本地缓存，请检查网络后重试" >&2; exit 1; }
  ver=$(sed -n 's/^readonly SCRIPT_VERSION="\(.*\)"$/\1/p' "$cache/$name" | head -n1)
  when=$(date -r "$cache/$name" '+%Y-%m-%d %H:%M' 2>/dev/null)
  echo "[!] 无法获取最新版 $base/$name，本次使用本地缓存 v${ver:-?}${when:+（缓存于 $when）}，可能不是最新版" >&2
fi
rm -f "$tmp"
exec bash "$cache/$name" "$@"
