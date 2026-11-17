#!/usr/bin/env bash
# 把 src/ 拼成发布用的单文件 public/v-core.sh（运行时仍是一次下载、版本一致、可整份缓存）。
#   ./build.sh          构建并写入 public/v-core.sh
#   ./build.sh --check  只检查 public/v-core.sh 是否与 src/ 一致（pre-commit 钩子用）
# 规则：按下面 FILES 的顺序原样拼接；文件里单独一行的 `#@embed 路径` 换成 src/路径 的内容
# （模板放 src/templates/，嵌在引号 heredoc 里，内容原样输出，不做任何展开）。
set -euo pipefail
cd "$(dirname "$0")"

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
  modules/sui.sh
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

build() {
  local f
  for f in "${FILES[@]}"; do
    [[ -f src/$f ]] || { echo "build: 缺少源文件 src/$f" >&2; return 1; }
    awk -v base=src/ '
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
      { print }' "src/$f" || return 1   # 在 || 里调用时 set -e 不生效，失败要显式返回
  done
}

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
build >"$tmp" || exit 1
bash -n "$tmp"

if [[ ${1:-} == --check ]]; then
  if ! cmp -s "$tmp" "$OUT"; then
    echo "build: $OUT 与 src/ 不一致，请运行 ./build.sh 后再提交" >&2
    exit 1
  fi
  exit 0
fi
cp "$tmp" "$OUT"
chmod 644 "$OUT"
echo "build: $OUT（$(wc -l <"$OUT") 行）"
