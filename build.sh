#!/usr/bin/env bash
# 把 src/ 拼成发布用的单文件 public/v-core.sh（运行时仍是一次下载、版本一致、可整份缓存），
# 并由 src/launcher.sh 生成快捷命令 v 的启动器 public/v.sh。
#   ./build.sh          构建并写入 public/v-core.sh、public/v.sh
#   ./build.sh --check  只检查这两个文件是否与 src/ 一致（pre-commit 钩子用）
# 规则：按下面 FILES 的顺序原样拼接；文件里单独一行的 `#@embed 路径` 换成 src/路径 的内容
# （模板放 src/templates/，嵌在引号 heredoc 里，内容原样输出，不做任何展开）；
# 其余行里的 @@BASE_URL@@ 换成下面的发布地址。
set -euo pipefail
cd "$(dirname "$0")"

# 发布地址：脚本和启动器从这里下载自己。自建（fork）时改这一行，再改 wrangler.jsonc 的 routes；
# 网页和 Worker 按访问的域名自适应，不用改
BASE_URL=https://sh.vauntlek.cc
[[ $BASE_URL =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*[A-Za-z0-9._~-])?$ ]] ||
  { echo "build: BASE_URL 格式不对（https://域名[/路径]，结尾不带 /）：$BASE_URL" >&2; exit 1; }

FILES=(
  core/header.sh      # shebang、用法说明、全局常量
  core/output.sh      # 颜色、info / ok / warn / err、confirm
  core/env.sh         # 系统检测、包管理
  core/svc.sh         # systemd / OpenRC 通用服务操作
  core/cron.sh
  core/log.sh
  core/sshd.sh
  core/txn.sh         # 备份 / 事务 / SSH 定时回滚
  core/fw.sh
  core/tpl.sh         # 模板渲染
  modules/ssh.sh
  modules/fail2ban.sh
  modules/ufw.sh
  modules/docker-ufw.sh
  modules/autoupdate.sh
  modules/sysctl.sh
  modules/notify.sh
  modules/bbr.sh
  modules/ipv6.sh
  modules/easytier.sh
  modules/xui.sh
  modules/landing/base.sh
  modules/landing/install.sh
  modules/landing/config.sh
  modules/landing/service.sh
  modules/landing/net.sh
  modules/landing/deploy.sh
  modules/landing/output.sh
  modules/landing/relay.sh
  modules/landing/warp.sh
  modules/landing/route.sh
  modules/landing/manage.sh
  modules/landing/natnode.sh
  modules/landing/menu.sh
  modules/status.sh
  modules/wizard.sh
  modules/reinstall.sh
  modules/shortcut.sh
  modules/swap.sh
  modules/journald.sh
  menu.sh             # 菜单注册表、主菜单、直达参数
  main.sh
)
OUT=public/v-core.sh
LAUNCHER=src/launcher.sh
LAUNCHER_OUT=public/v.sh

build() {
  local f
  for f in "${FILES[@]}"; do
    [[ -f src/$f ]] || { echo "build: 缺少源文件 src/$f" >&2; return 1; }
    awk -v base=src/ -v url="$BASE_URL" '
      /^#@embed / {
        p = base $2; n = 0
        while ((getline line < p) > 0) {
          # 模板嵌在以 __TPL__ 结尾的 heredoc 里，出现同名行会提前结束 heredoc
          if (line == "__TPL__") { print "build: 模板里不能有单独一行 __TPL__：" p > "/dev/stderr"; exit 1 }
          print line; n++
        }
        close(p)
        if (n == 0) { print "build: 模板为空或不存在：" p > "/dev/stderr"; exit 1 }
        next
      }
      { gsub(/@@BASE_URL@@/, url); print }' "src/$f" || return 1   # 在 || 里调用时 set -e 不生效，失败要显式返回
  done
}

build_launcher() { awk -v url="$BASE_URL" '{ gsub(/@@BASE_URL@@/, url); print }' "$LAUNCHER"; }

tmp=$(mktemp) tmpl=$(mktemp)
trap 'rm -f "$tmp" "$tmpl"' EXIT
build >"$tmp" || exit 1
bash -n "$tmp"
build_launcher >"$tmpl"
sh -n "$tmpl"

if [[ ${1:-} == --check ]]; then
  rc=0
  cmp -s "$tmp" "$OUT" || { echo "build: $OUT 与 src/ 不一致，请运行 ./build.sh 后再提交" >&2; rc=1; }
  cmp -s "$tmpl" "$LAUNCHER_OUT" || { echo "build: $LAUNCHER_OUT 与 $LAUNCHER 不一致，请运行 ./build.sh 后再提交" >&2; rc=1; }
  exit "$rc"
fi
cp "$tmp" "$OUT"
cp "$tmpl" "$LAUNCHER_OUT"
chmod 644 "$OUT" "$LAUNCHER_OUT"
echo "build: $OUT（$(wc -l <"$OUT") 行）、$LAUNCHER_OUT"
