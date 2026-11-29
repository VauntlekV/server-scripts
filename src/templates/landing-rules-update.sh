#!/bin/sh
# 由 v（server-harden） 生成：每天更新分流规则集（geosite / geoip / 站点模板），有变化才校验并重启 sing-box
# 只更新 @@RULES@@ 里已有的文件；下载失败的保留旧文件；新配置校验不过则全部恢复
set -u
rules=@@RULES@@
json=@@JSON@@
bin=@@BIN@@
tmp=$(mktemp -d) || exit 1
trap 'rm -r -f "$tmp"' EXIT
changed=""
for f in "$rules"/*; do
  [ -e "$f" ] || continue
  name=${f##*/}
  case $name in
    geosite-*.srs) url=@@GEOSITE_URL@@/$name ;;
    geoip-*.srs) url=@@GEOIP_URL@@/$name ;;
    template-*.json) url=@@TPL_URL@@/${name#template-}; url=${url%.json}.txt ;;
    *) continue ;;
  esac
  curl -fsSL --retry 2 --max-time 60 -o "$tmp/dl" "$url" && [ -s "$tmp/dl" ] || { echo "下载失败：$url" >&2; continue; }
  case $name in
    template-*.json)
      tr -d '\r' <"$tmp/dl" | grep -E '^\.?[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*$' |
        jq -Rn '{version: 2, rules: [{domain_suffix: [inputs | ltrimstr(".")] | unique}]}' >"$tmp/new" || continue
      [ "$(jq '.rules[0].domain_suffix | length' "$tmp/new")" -gt 0 ] || continue ;;
    *) mv -f "$tmp/dl" "$tmp/new" ;;
  esac
  cmp -s "$tmp/new" "$f" && continue
  cp -p "$f" "$tmp/$name.bak"
  mv -f "$tmp/new" "$f"
  chown root:@@USER@@ "$f"; chmod 640 "$f"
  changed="$changed $name"
done
[ -n "$changed" ] || exit 0
if "$bin" check -c "$json" >/dev/null 2>&1; then
  @@RESTART@@
  echo "已更新：$changed"
else
  for name in $changed; do cp -p "$tmp/$name.bak" "$rules/$name"; done
  echo "新规则集校验失败，已恢复：$changed" >&2
  exit 1
fi
