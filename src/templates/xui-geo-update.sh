#!/bin/sh
# 由 v（server-harden） 生成：更新 3x-ui 的规则库（geoip / geosite 及 chocolate4u 的 _IR 版，含恶意 / 钓鱼 / 挖矿列表）
# 定时器每天触发，距上次成功更新不足 6 天就跳过（即每周一次，错过了第二天补上）；手动更新加 --force。
# 新文件先和现有规则库一起用 xray -test 校验当前配置，通过才替换并重启 x-ui；下载或校验失败保留旧文件。
set -u
dir=@@DIR@@
xray=@@XRAY@@
notify=@@NOTIFY@@
stamp=@@STAMP@@

if [ "${1:-}" != --force ] && [ -f "$stamp" ] &&
  [ $(($(date +%s) - $(stat -c %Y "$stamp"))) -lt 518400 ]; then
  exit 0
fi

say() {  # loud|silent 标题 正文
  [ -x "$notify" ] && "$notify" msg "$1" "$2" "$3" >/dev/null 2>&1
  echo "$2：$3"
}

tmp=$(mktemp -d) || exit 1
trap 'rm -r -f "$tmp"' EXIT
mkdir "$tmp/assets"
for f in "$dir"/*.dat; do [ -e "$f" ] && ln -s "$f" "$tmp/assets/"; done

changed="" failed=""
for item in geoip:Loyalsoldier/v2ray-rules-dat:geoip geosite:Loyalsoldier/v2ray-rules-dat:geosite \
  geoip_IR:chocolate4u/Iran-v2ray-rules:geoip geosite_IR:chocolate4u/Iran-v2ray-rules:geosite; do
  name=${item%%:*}; rest=${item#*:}; repo=${rest%:*}; remote=${rest##*:}
  url="https://github.com/$repo/releases/latest/download/$remote.dat"
  if ! curl -fsSL --retry 2 --max-time 300 -o "$tmp/$name.dat" "$url" ||
    [ "$(wc -c <"$tmp/$name.dat")" -lt 100000 ]; then
    failed="$failed $name"; rm -f "$tmp/$name.dat"; continue
  fi
  if cmp -s "$tmp/$name.dat" "$dir/$name.dat"; then rm -f "$tmp/$name.dat"; continue; fi
  rm -f "$tmp/assets/$name.dat"
  cp "$tmp/$name.dat" "$tmp/assets/$name.dat"
  changed="$changed $name"
done

if [ -n "$failed" ] && [ -z "$changed" ]; then
  say loud "🟠 规则库更新失败" "❌ 下载失败：$failed
💡 GitHub 不通或限流，下次定时会重试，也可手动：$0 --force"
  exit 1
fi

if [ -n "$changed" ]; then
  if ! out=$(XRAY_LOCATION_ASSET="$tmp/assets" "$xray" run -test -c "$dir/config.json" 2>&1); then
    say loud "🟠 规则库更新失败" "⚠️ 新规则库校验未通过，未替换：$changed
📝 $(echo "$out" | tail -n 2 | cut -c1-200 | tr -d '`')"
    exit 1
  fi
  for name in $changed; do
    cp "$tmp/$name.dat" "$dir/.$name.dat.new" && mv -f "$dir/.$name.dat.new" "$dir/$name.dat"
  done
  @@RESTART@@
fi
touch "$stamp"
if [ -n "$changed" ]; then
  say silent "🌐 规则库已更新" "📦 已更新：$changed$([ -n "$failed" ] && echo "
❌ 下载失败：$failed")
🔄 x-ui 已重启"
else
  echo "规则库已是最新$([ -n "$failed" ] && echo "（下载失败：$failed）")"
fi
