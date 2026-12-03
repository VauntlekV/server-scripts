#!/usr/bin/env bash
# 打印 CHANGELOG.md 里某个版本的一节（不含标题），给 GitHub Release 当说明：tools/release-notes.sh v1.18.0
# 找不到这一节时返回 1。
set -euo pipefail
cd "$(dirname "$0")/.."
tag=${1:?用法：tools/release-notes.sh vX.Y.Z}
awk -v t="$tag" '
  /^## / { if (on) exit; on = ($2 == t || index($2, t "（") == 1); next }
  on { buf[++n] = $0 }
  END {
    s = 1; while (s <= n && buf[s] == "") s++
    e = n; while (e >= s && buf[e] == "") e--
    if (s > e) exit 1
    for (i = s; i <= e; i++) print buf[i]
  }' CHANGELOG.md
