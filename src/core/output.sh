# ---------- 输出 ----------
if [[ -t 1 ]]; then
  C_R=$'\e[31m' C_G=$'\e[32m' C_Y=$'\e[33m' C_B=$'\e[36m' C_W=$'\e[1m' C_0=$'\e[0m'
else
  C_R="" C_G="" C_Y="" C_B="" C_W="" C_0=""
fi
info() { echo "${C_B}[*]${C_0} $*"; }
ok()   { echo "${C_G}[✓]${C_0} $*"; }
warn() { echo "${C_Y}[!]${C_0} $*"; }
err()  { echo "${C_R}[✗]${C_0} $*" >&2; }
title() { echo; echo "${C_W}==== $* ====${C_0}"; }
pause() { read -rp "按回车继续..." _ || true; }

# confirm "问题" [Y|N]  默认值为第二个参数
confirm() {
  local q=$1 def=${2:-N} hint ans
  [[ $def == Y ]] && hint="[Y/n]" || hint="[y/N]"
  read -rp "$q $hint: " ans || return 1
  ans=${ans:-$def}
  [[ $ans =~ ^[Yy] ]]
}

