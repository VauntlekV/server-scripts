#!/usr/bin/env bash
# 发布：版本号 +1 → 写 CHANGELOG → 构建、测试 → dist/ 的结果签名后放进 public/ → 提交、打 tag、推送 → 等线上生效。
# 线上只发 public/ 里的 v-core.sh / v.sh（带 .sig 签名），平时 push 到 main 不会改动服务器上运行的脚本。
#   ./release.sh            末位 +1（1.16.0 → 1.16.1）
#   ./release.sh minor      中间位 +1（1.16.3 → 1.17.0）
#   ./release.sh major      首位 +1（1.16.3 → 2.0.0）
#   ./release.sh 2.0.0      指定版本号
#   ./release.sh --no-push  只在本地提交、打 tag（之后自己 git push origin main vX.Y.Z）
#
# 签名：默认交给 ssh-agent，用 release.pub 对应的私钥签（私钥放在 Bitwarden / 1Password 等密码管理器的
# SSH agent 里，签名时在桌面上确认）；也可以 V_RELEASE_KEY=私钥文件 直接用文件签（不能带密码）。
# 自建（fork）第一次发布前：在密码管理器里生成 Ed25519 SSH 密钥（或 ssh-keygen -t ed25519 后 ssh-add），
#   把公钥写进 release.pub，README 里的公钥和 SECURITY.md 里的指纹（ssh-keygen -lf release.pub）一起换掉再提交。
# 换密钥：同上换掉 release.pub、README、SECURITY.md 再发布；已装的旧启动器验签失败时会提示重新运行一键命令更新启动器。
set -euo pipefail
cd "$(dirname "$0")"

KEY=${V_RELEASE_KEY:-}
HEADER=src/core/header.sh
PUBLISHED=(v-core.sh v.sh)
die() { echo "release: $*" >&2; exit 1; }

bump=patch push=1 want=""
for a in "$@"; do
  case $a in
    patch|minor|major) bump=$a ;;
    --no-push) push=0 ;;
    -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
    [0-9]*) want=$a ;;
    *) die "未知参数：$a（./release.sh --help）" ;;
  esac
done
[[ -z $want || $want =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "版本号格式：X.Y.Z"

# 签名用的私钥要和 release.pub 是一对：ssh-agent 里有它，或 V_RELEASE_KEY 指定的私钥文件
want_pub=$(awk '{print $1, $2}' release.pub)
if [[ -n $KEY ]]; then
  [[ -r $KEY ]] || die "找不到私钥文件 $KEY"
  pub=$(ssh-keygen -y -f "$KEY" </dev/null 2>/dev/null) || die "读不了私钥 $KEY（不能带密码）"
  [[ $(awk '{print $1, $2}' <<<"$pub") == "$want_pub" ]] || die "私钥 $KEY 与 release.pub 不是一对"
else
  KEY=release.pub   # 给 ssh-keygen 公钥，私钥部分由 ssh-agent 签
  ssh-add -L 2>/dev/null | awk '{print $1, $2}' | grep -qxF "$want_pub" ||
    die "ssh-agent 里没有 release.pub 对应的私钥（SSH_AUTH_SOCK=${SSH_AUTH_SOCK:-未设置}），或用 V_RELEASE_KEY=私钥文件"
fi

# 只在干净的 main 上发布：发布的内容就是这个提交的源码
[[ -z $(git status --porcelain) ]] || die "工作区有未提交的改动，先提交"
[[ $(git symbolic-ref --short HEAD 2>/dev/null) == main ]] || die "只在 main 分支上发布"

cur=$(sed -n 's/^readonly SCRIPT_VERSION="\(.*\)"$/\1/p' "$HEADER")
[[ $cur =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || die "$HEADER 里的 SCRIPT_VERSION 读不出来"
if [[ -n $want ]]; then
  ver=$want
else
  ma=${BASH_REMATCH[1]} mi=${BASH_REMATCH[2]} pa=${BASH_REMATCH[3]}
  case $bump in
    major) ver=$((ma + 1)).0.0 ;;
    minor) ver=$ma.$((mi + 1)).0 ;;
    patch) ver=$ma.$mi.$((pa + 1)) ;;
  esac
fi
[[ $ver != "$cur" && $(printf '%s\n' "$cur" "$ver" | sort -V | tail -n1) == "$ver" ]] ||
  die "新版本号 $ver 要比当前的 $cur 大（服务器上的启动器不接受更旧的版本）"
tag=v$ver
! git rev-parse -q --verify "refs/tags/$tag" >/dev/null || die "tag $tag 已存在"

# 更新日志：上次发布以来改到脚本的提交（src/、build.sh、release.pub），不含发布提交本身
prev=$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)
log=$(git log --no-merges --invert-grep --grep='^发布 v[0-9]' --format='- %s' ${prev:+"$prev..HEAD"} -- src build.sh release.pub)
[[ -n $log ]] || die "${prev:-最初}以来脚本没有改动，不用发布"
echo "发布 $tag（当前 $cur${prev:+，上次发布 $prev}）"
echo "$log"
echo

# 中途失败就把改过的文件还原（开始时工作区是干净的）
finished=0
trap '((finished)) || { git checkout -q -- "$HEADER" CHANGELOG.md public docs/images; git clean -fq -- public docs/images; }' EXIT

sed -i "s/^readonly SCRIPT_VERSION=\".*\"$/readonly SCRIPT_VERSION=\"$ver\"/" "$HEADER"
# 新版本插在第一个「## 」小节之前
SEC="## $tag（$(date +%F)）" LOG=$log awk '
  !d && /^## / { print ENVIRON["SEC"]; print ""; print ENVIRON["LOG"]; print ""; d = 1 }
  { print }
  END { if (!d) { print ""; print ENVIRON["SEC"]; print ""; print ENVIRON["LOG"] } }' CHANGELOG.md >CHANGELOG.md.new
mv CHANGELOG.md.new CHANGELOG.md
# 首页终端示意和 README 截图里的版本号
sed -i "s|<span class=\"d\" data-ver>[^<]*</span>|<span class=\"d\" data-ver>$ver</span>|" public/index.html
./tools/screenshots.sh >/dev/null

echo "测试 ..."
mkdir -p dist
./tests/run.sh >dist/release-test.log 2>&1 || { tail -n 40 dist/release-test.log; die "测试没通过，已还原"; }
tail -n 1 dist/release-test.log

signed=()
for f in "${PUBLISHED[@]}"; do
  cp "dist/$f" "public/$f"
  chmod 644 "public/$f"
  rm -f "public/$f.sig"   # ssh-keygen 遇到已有的 .sig 会停下来问要不要覆盖
  signed+=("public/$f")
done
[[ $KEY == release.pub ]] && echo "签名（用 ssh-agent，密码管理器可能弹窗要求确认）..."
out=$(ssh-keygen -Y sign -f "$KEY" -n v-release "${signed[@]}" </dev/null 2>&1) || die "签名失败：$out"
./build.sh --verify || die "签名校验没通过"

files=("$HEADER" CHANGELOG.md public/index.html docs/images)
for f in "${PUBLISHED[@]}"; do files+=("public/$f" "public/$f.sig"); done
git add "${files[@]}"
git commit -q -m "发布 $tag" -m "$log"
git tag -a "$tag" -m "$tag" -m "$log"
# shellcheck disable=SC2034  # 在上面的 EXIT trap 里用
finished=1
echo "已提交并打 tag $tag"
if ((!push)); then
  echo "没有推送；推送：git push origin main $tag"
  exit 0
fi
git push -q origin main "$tag"

# 等 Cloudflare 部署完：线上的脚本和签名都与本地一致才算生效
base=$(sed -n 's/^BASE_URL=//p' build.sh)
echo "已推送，等待线上生效（$base）..."
for _ in $(seq 60); do
  live=1
  for f in "${PUBLISHED[@]}" "${PUBLISHED[@]/%/.sig}"; do
    curl -fsS --max-time 10 "$base/$f?r=$RANDOM" 2>/dev/null | cmp -s - "public/$f" || { live=0; break; }
  done
  if ((live)); then echo "$tag 已上线：$base/v-core.sh"; exit 0; fi
  sleep 10
done
die "10 分钟内没看到线上更新，检查 Cloudflare 部署"
