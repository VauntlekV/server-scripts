#!/usr/bin/env bash
# 回归测试：./tests/run.sh [--fetch]
#   构建到 dist/、已发布文件的签名、shellcheck、服务文件 golden 对比、纯函数用例（模板、校验、ss:// 解析、sing-box 配置、菜单注册表、启动器验签）。
#   依赖 jq；可选：shellcheck（或 SHELLCHECK=路径）、sing-box（SING_BOX=路径 / PATH / tests/.cache，
#   --fetch 时自动下载最新版到 tests/.cache）、unshare + nft（校验端口跳跃规则）。缺了就跳过对应用例。
# 不需要 root，不改动本机系统：被测函数里的路径都改写到临时目录。
set -uo pipefail
export TZ=UTC   # 被测函数按系统时区显示时间：固定成 UTC，结果不随本机时区变
cd "$(dirname "$0")/.." || exit 1
ROOT=$PWD
TMP=$(mktemp -d)
trap 'rm -r -f "$TMP"' EXIT

PASS=0 FAIL=0 SKIP=0
pass() { PASS=$((PASS + 1)); printf '  \033[32mok\033[0m   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; [[ -n ${2:-} ]] && printf '%s\n' "$2" | sed 's/^/       /'; }
skip() { SKIP=$((SKIP + 1)); printf '  \033[33mskip\033[0m %s\n' "$1"; }

command -v jq >/dev/null || { echo "需要 jq"; exit 1; }

# ---- sing-box（可选）
SB=${SING_BOX:-$(command -v sing-box || true)}
[[ -z $SB && -x tests/.cache/sing-box ]] && SB=$ROOT/tests/.cache/sing-box
if [[ -z $SB && ${1:-} == --fetch ]]; then
  mkdir -p tests/.cache
  case $(uname -m) in x86_64) a=amd64 ;; aarch64) a=arm64 ;; *) a="" ;; esac
  if [[ -n $a ]] && tag=$(curl -fsSL https://api.github.com/repos/SagerNet/sing-box/releases/latest | jq -r .tag_name); then
    curl -fsSL "https://github.com/SagerNet/sing-box/releases/download/$tag/sing-box-${tag#v}-linux-$a.tar.gz" |
      tar -xzO "sing-box-${tag#v}-linux-$a/sing-box" >tests/.cache/sing-box && chmod +x tests/.cache/sing-box &&
      SB=$ROOT/tests/.cache/sing-box
  fi
fi

echo "构建"
if out=$(./build.sh 2>&1); then pass "src/ 构建到 dist/"; else fail "src/ 构建失败" "$out"; exit 1; fi
# public/ 是线上发布的版本（只由 release.sh 更新），签名必须对得上 release.pub；还没发布过时跳过
last=$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)
if [[ ! -e public/v-core.sh.sig ]]; then skip "public/ 发布文件签名（还没发布过）"
elif [[ -n $last ]] && ! git diff --quiet "$last" -- release.pub 2>/dev/null; then
  skip "public/ 发布文件签名（release.pub 换过，下次发布时用新密钥重签）"
elif out=$(./build.sh --verify 2>&1); then pass "public/ 发布文件签名有效"; else fail "public/ 发布文件签名" "$out"; fi

echo "shellcheck"
SC=${SHELLCHECK:-$(command -v shellcheck || true)}
if [[ -n $SC ]]; then
  if out=$("$SC" -S warning dist/v-core.sh 2>&1); then pass "v-core.sh"; else fail "v-core.sh" "$out"; fi
  if out=$("$SC" -S warning dist/v.sh 2>&1); then pass "v.sh"; else fail "v.sh" "$out"; fi
  if out=$("$SC" -S warning build.sh release.sh tests/*.sh tools/*.sh .githooks/pre-commit 2>&1); then pass "构建 / 发布 / 测试 / 工具脚本"; else fail "构建 / 发布 / 测试 / 工具脚本" "$out"; fi
  # 通知脚本模板：CONF / STATE 等由生成器写在前面；S[...] 关联数组下标在算术里 shellcheck 解析不了（SC1102 等）
  if out=$("$SC" -s bash -S warning -e SC2154,SC1102,SC1105,SC2211,SC2288 src/templates/notify-agent.sh 2>&1); then
    pass "templates/notify-agent.sh"
  else fail "templates/notify-agent.sh" "$out"; fi
  # 占位符换成合法值再检查（@@X@@ 本身不是合法 shell）
  if out=$(sed 's/@@[A-Z_]*@@/x/g' src/templates/landing-rules-update.sh | "$SC" -s sh -S warning - 2>&1); then
    pass "templates/landing-rules-update.sh"
  else fail "templates/landing-rules-update.sh" "$out"; fi
  if out=$(sed 's/@@[A-Z_]*@@/32/g' src/templates/initcwnd.sh | "$SC" -s sh -S warning - 2>&1); then
    pass "templates/initcwnd.sh"
  else fail "templates/initcwnd.sh" "$out"; fi
else
  skip "没有 shellcheck（pip install shellcheck-py 或设 SHELLCHECK=路径）"
fi

echo "服务文件（与 tests/golden 对比；有意修改后用 tests/render-units.sh dist/v-core.sh tests/golden 更新）"
bash tests/render-units.sh dist/v-core.sh "$TMP/units" 2>"$TMP/units.err"
for g in tests/golden/*; do
  n=${g##*/}
  if d=$(diff -u "$g" "$TMP/units/$n" 2>&1); then pass "$n"; else fail "$n" "$d"; fi
done

echo "函数用例"
# 测试用副本：状态 / 落地机目录改到临时目录，sing-box 用找到的那个
# （值用 printf %q 转义，仓库路径带空格也没问题；改写是否生效由 tests/cases.sh 开头再检查一遍）
sed -e "s#^readonly STATE_DIR=.*#readonly STATE_DIR=$(printf %q "$TMP/state")#" \
    -e "s#^readonly LD_DIR=.*#readonly LD_DIR=$(printf %q "$TMP/landing")#" \
    -e "s#^readonly BBR_FILE=.*#readonly BBR_FILE=$(printf %q "$TMP/bbr.conf")#" \
    -e "s#^readonly CWND_SCRIPT=.*#readonly CWND_SCRIPT=$(printf %q "$TMP/initcwnd")#" \
    -e "s#^readonly CWND_UNIT_FILE=.*#readonly CWND_UNIT_FILE=$(printf %q "$TMP/initcwnd.service")#" \
    -e "s#^readonly CWND_LOCALD=.*#readonly CWND_LOCALD=$(printf %q "$TMP/local.d/initcwnd.start")#" \
    -e "s#^readonly CWND_NETWORKD_DIR=.*#readonly CWND_NETWORKD_DIR=$(printf %q "$TMP/networkd")#" \
    -e "s#^readonly SSHD_CONFIG=.*#readonly SSHD_CONFIG=$(printf %q "$TMP/ssh/sshd_config")#" \
    -e "s#^readonly SSHD_DIR=.*#readonly SSHD_DIR=$(printf %q "$TMP/ssh/sshd_config.d")#" \
    -e "s#^readonly LD_BIN=.*#readonly LD_BIN=$(printf %q "${SB:-/nonexistent/sing-box}")#" dist/v-core.sh >"$TMP/lib.sh"
mkdir -p "$TMP/state" "$TMP/landing" "$TMP/ssh"
while IFS=$'\t' read -r st name detail; do
  case $st in
    PASS) pass "$name" ;;
    SKIP) skip "$name" ;;
    *) fail "$name" "$(printf '%b' "$detail")" ;;
  esac
done < <(TEST_TMP=$TMP SB=$SB bash tests/cases.sh "$TMP/lib.sh" 2>&1 | grep -E $'^(PASS|FAIL|SKIP)\t' ||
  printf 'FAIL\ttests/cases.sh 没有输出\t\n')

echo
echo "通过 $PASS，失败 $FAIL，跳过 $SKIP"
((FAIL == 0))
