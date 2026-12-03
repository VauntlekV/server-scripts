#!/usr/bin/env bash
# 把 src/ 拼成单文件 dist/v-core.sh（运行时仍是一次下载、版本一致、可整份缓存），
# 并由 src/launcher.sh 生成快捷命令 v 的启动器 dist/v.sh。dist/ 不进仓库；
# 线上发布的是 public/ 里的版本，只由 ./release.sh 签名后更新。
#   ./build.sh           构建到 dist/
#   ./build.sh --verify  检查 public/ 里已发布的 v-core.sh、v.sh 签名有效（pre-commit 钩子用）
# 规则：按下面 FILES 的顺序原样拼接；文件里单独一行的 `#@embed 路径` 换成 src/路径 的内容
# （模板放 src/templates/，嵌在引号 heredoc 里，内容原样输出，不做任何展开）；
# 其余行里的 @@BASE_URL@@ 换成下面的发布地址，@@RELEASE_KEY@@ 换成 release.pub 里的发布公钥。
set -euo pipefail
cd "$(dirname "$0")"

# 发布地址：脚本和启动器从这里下载自己。自建（fork）时改这一行，再改 wrangler.jsonc 的 routes；
# 网页和 Worker 按访问的域名自适应，不用改
BASE_URL=https://sh.vauntlek.cc
[[ $BASE_URL =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*[A-Za-z0-9._~-])?$ ]] ||
  { echo "build: BASE_URL 格式不对（https://域名[/路径]，结尾不带 /）：$BASE_URL" >&2; exit 1; }

# 发布公钥：自建时换成自己的（生成方法见 release.sh 开头）
RELEASE_KEY=$(<release.pub)
[[ $RELEASE_KEY =~ ^ssh-ed25519\ [A-Za-z0-9+/]+=*(\ [A-Za-z0-9._@-]+)?$ ]] ||
  { echo "build: release.pub 应为一行「ssh-ed25519 公钥 [备注]」" >&2; exit 1; }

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
LAUNCHER=src/launcher.sh
DIST=dist
PUBLISHED=(public/v-core.sh public/v.sh)   # 线上发布的文件，各带一个 .sig 签名

build() {
  local f
  for f in "${FILES[@]}"; do
    [[ -f src/$f ]] || { echo "build: 缺少源文件 src/$f" >&2; return 1; }
    awk -v base=src/ -v url="$BASE_URL" -v key="$RELEASE_KEY" '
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
      { gsub(/@@BASE_URL@@/, url); gsub(/@@RELEASE_KEY@@/, key); print }' "src/$f" ||
      return 1   # 在 || 里调用时 set -e 不生效，失败要显式返回
  done
}

build_launcher() { awk -v url="$BASE_URL" -v key="$RELEASE_KEY" '{ gsub(/@@BASE_URL@@/, url); gsub(/@@RELEASE_KEY@@/, key); print }' "$LAUNCHER"; }

# verify 文件：用 release.pub 验 文件.sig
verify() {
  [[ -s $1 && -s $1.sig ]] || { echo "build: 缺少 $1 或 $1.sig" >&2; return 1; }
  ssh-keygen -Y verify -f <(printf 'v-release namespaces="v-release" %s\n' "$RELEASE_KEY") \
    -I v-release -n v-release -s "$1.sig" <"$1" >/dev/null 2>&1 ||
    { echo "build: $1 的签名与 release.pub 对不上（发布文件只能由 ./release.sh 更新）" >&2; return 1; }
}

if [[ ${1:-} == --verify ]]; then
  rc=0
  for f in "${PUBLISHED[@]}"; do verify "$f" || rc=1; done
  exit "$rc"
fi

tmp=$(mktemp) tmpl=$(mktemp)
trap 'rm -f "$tmp" "$tmpl"' EXIT
build >"$tmp" || exit 1
bash -n "$tmp"
build_launcher >"$tmpl"
sh -n "$tmpl"
mkdir -p "$DIST"
cp "$tmp" "$DIST/v-core.sh"
cp "$tmpl" "$DIST/v.sh"
chmod 644 "$DIST/v-core.sh" "$DIST/v.sh"
echo "build: $DIST/v-core.sh（$(wc -l <"$DIST/v-core.sh") 行）、$DIST/v.sh"
