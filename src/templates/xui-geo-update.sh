#!/bin/sh
# 由 v（server-harden） 生成：下载 3x-ui 的规则库（面板「Use standard sources」同款：Loyalsoldier 的 geoip / geosite、
# chocolate4u 的 _IR 版（含恶意 / 钓鱼 / 挖矿列表）、runetfreedom 的 _RU 版）。
# 开启拦截规则时跑一次（Xray 的 Geodata Auto-Update 只更新已存在的文件），之后由 Xray 每天自己更新；也可手动 --force。
# 新文件先和现有规则库一起用 xray -test 校验当前配置，通过才替换并重启 x-ui；下载或校验失败保留旧文件。
set -u
dir=@@DIR@@
xray=@@XRAY@@
notify=@@NOTIFY@@
stamp=@@STAMP@@

say() {  # loud|silent 标题 正文
  [ -x "$notify" ] && "$notify" msg "$1" "$2" "$3" >/dev/null 2>&1
  echo "$2：$3"
}

# 临时目录放在规则库同一个盘上：/tmp 常是内存盘（Debian 13 默认 tmpfs），小内存机放不下约 160 MB；同盘替换也只是改名
# 上次被强杀留下的临时目录
find "$dir" -maxdepth 1 -name '.geo-update.*' -mmin +60 -exec rm -r -f {} + 2>/dev/null
tmp=$(mktemp -d "$dir/.geo-update.XXXXXX") || exit 1
trap 'rm -r -f "$tmp"' EXIT
mkdir "$tmp/assets"
for f in "$dir"/*.dat; do [ -e "$f" ] && ln -s "$f" "$tmp/assets/"; done

changed="" failed=""
for item in geoip:Loyalsoldier/v2ray-rules-dat:geoip geosite:Loyalsoldier/v2ray-rules-dat:geosite \
  geoip_IR:chocolate4u/Iran-v2ray-rules:geoip geosite_IR:chocolate4u/Iran-v2ray-rules:geosite \
  geoip_RU:runetfreedom/russia-v2ray-rules-dat:geoip geosite_RU:runetfreedom/russia-v2ray-rules-dat:geosite; do
  name=${item%%:*}; rest=${item#*:}; repo=${rest%:*}; remote=${rest##*:}
  url="https://github.com/$repo/releases/latest/download/$remote.dat"
  if ! curl -fsSL --retry 2 --max-time 300 -o "$tmp/$name.dat" "$url" ||
    [ "$(wc -c <"$tmp/$name.dat")" -lt 100000 ]; then
    failed="$failed $name"; rm -f "$tmp/$name.dat"; continue
  fi
  if cmp -s "$tmp/$name.dat" "$dir/$name.dat"; then rm -f "$tmp/$name.dat"; continue; fi
  ln -sf "$tmp/$name.dat" "$tmp/assets/$name.dat"
  changed="$changed $name"
done

if [ -n "$failed" ] && [ -z "$changed" ]; then
  say loud "🟠 规则库更新失败" "❌ 下载失败：$failed
💡 GitHub 不通或限流，稍后手动：$0 --force"
  exit 1
fi

if [ -n "$changed" ]; then
  if ! out=$(XRAY_LOCATION_ASSET="$tmp/assets" "$xray" run -test -c "$dir/config.json" 2>&1); then
    say loud "🟠 规则库更新失败" "⚠️ 新规则库校验未通过，未替换：$changed
📝 $(echo "$out" | tail -n 2 | cut -c1-200 | tr -d '`')"
    exit 1
  fi
  for name in $changed; do mv -f "$tmp/$name.dat" "$dir/$name.dat"; done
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
