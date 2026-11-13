# ---------- 输出 ----------
if [[ -t 1 ]]; then
  C_R=$'\e[31m' C_G=$'\e[32m' C_Y=$'\e[33m' C_B=$'\e[36m' C_W=$'\e[1m' C_D=$'\e[2m' C_0=$'\e[0m'
else
  C_R="" C_G="" C_Y="" C_B="" C_W="" C_D="" C_0=""
fi
info() { echo "${C_B}[*]${C_0} $*"; }
ok()   { echo "${C_G}[✓]${C_0} $*"; }
warn() { echo "${C_Y}[!]${C_0} $*"; }
err()  { echo "${C_R}[✗]${C_0} $*" >&2; }
title() { echo; echo "${C_W}==== $* ====${C_0}"; }
pause() { read -rp "按回车继续..." _ || true; }

# str_width 文本 → REPLY = 终端显示宽度：中日韩文字、全角符号、emoji 算 2 列，其余 1 列。
# 按 UTF-8 首字节判断，不依赖系统 locale（很多服务器是 C / POSIX）；文本里不能带颜色码
str_width() {
  local LC_ALL=C lead wide
  lead=${1//[$'\x80'-$'\xbf']/}                          # 去掉续字节，每个字符剩一个首字节
  wide=${lead//[^$'\xe3'-$'\xed'$'\xef'-$'\xf7']/}     # U+3000–U+DFFF、U+F000 起（含全角）、4 字节
  REPLY=$(( ${#lead} + ${#wide} ))
}

# 终端列数：tput 不一定有（Alpine 最小安装），用 stty；都拿不到时按 80
term_cols() {
  local s
  s=$(stty size </dev/tty 2>/dev/null) && [[ ${s#* } =~ ^[0-9]+$ ]] && ((${s#* } > 0)) && { echo "${s#* }"; return; }
  echo "${COLUMNS:-80}"
}

# confirm "问题" [Y|N]  默认值为第二个参数
confirm() {
  local q=$1 def=${2:-N} hint ans
  [[ $def == Y ]] && hint="[Y/n]" || hint="[y/N]"
  read -rp "$q $hint: " ans || return 1
  ans=${ans:-$def}
  [[ $ans =~ ^[Yy] ]]
}

