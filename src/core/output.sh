# ---------- 输出 ----------
if [[ -t 1 ]]; then
  C_R=$'\e[31m' C_G=$'\e[32m' C_Y=$'\e[33m' C_B=$'\e[36m' C_W=$'\e[1m' C_D=$'\e[2m' C_0=$'\e[0m'
else
  C_R="" C_G="" C_Y="" C_B="" C_W="" C_D="" C_0=""
fi
info() { echo " ${C_B}[*]${C_0} $*"; }
ok()   { echo " ${C_G}[✓]${C_0} $*"; }
warn() { echo " ${C_Y}[!]${C_0} $*"; }
err()  { echo " ${C_R}[✗]${C_0} $*" >&2; }
pause() { read -rp " ${C_D}按回车继续…${C_0}" _ || true; }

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
  # 2>/dev/null 写在 </dev/tty 前面：没有终端时「打不开 /dev/tty」的报错也一起丢掉
  s=$(stty size 2>/dev/null </dev/tty) && [[ ${s#* } =~ ^[0-9]+$ ]] && ((${s#* } > 0)) && { echo "${s#* }"; return; }
  echo "${COLUMNS:-80}"
}

# ---- 界面元素（主菜单、子菜单、各功能页共用一种风格）
# 内容宽度：主菜单显示过就跟它一致，否则取终端宽度，最多 64
ui_width() {
  if [[ -n ${MENU_WIDTH:-} ]]; then echo "$MENU_WIDTH"; return; fi
  local c
  c=$(term_cols)
  echo $((c - 2 < 64 ? c - 2 : 64))
}

# ui_split 文本：结尾的（说明）拆出来 → UI_T 主体、UI_D 说明（不含括号）
ui_split() {
  UI_T=$1 UI_D=""
  if [[ $UI_T == *） && $UI_T == *（* ]]; then
    UI_D=${UI_T##*（}; UI_D=${UI_D%）}; UI_T=${UI_T%（*}
  fi
}

# title 文本：空一行，青色粗体标题 + 暗色分隔线补满内容宽度；结尾的（说明）放到下一行暗色显示
title() {
  local rule="" n
  ui_split "$*"
  str_width "$UI_T"
  n=$(($(ui_width) - REPLY - 1))
  ((n < 3)) && n=3
  printf -v rule '%*s' "$n" ''
  echo
  echo " ${C_B}${C_W}${UI_T}${C_0} ${C_D}${rule// /─}${C_0}"
  [[ -z $UI_D ]] || echo " ${C_D}${UI_D}${C_0}"
}

# ui_item 编号 "标题（说明）"：菜单项。结尾的（说明）去掉括号，在标题后对齐成一列暗色显示（标题宽度 ≤ 22 时对齐）
ui_item() {
  local pad=""
  ui_split "$2"
  if [[ -n $UI_D ]]; then
    str_width "$UI_T"
    printf -v pad '%*s' $((REPLY < 22 ? 22 - REPLY + 2 : 3)) ''
  fi
  printf '   %s%2s%s  %s%s\n' "$C_D" "$1" "$C_0" "$UI_T" "${UI_D:+${pad}${C_D}${UI_D}${C_0}}"
}

# ui_group 名称：子菜单里的小分组标题
ui_group() { echo " ${C_B}$1${C_0}"; }

# ui_prompt 变量 [提示，默认「选择（回车返回）」]：菜单输入
ui_prompt() {
  echo
  read -rp " ${C_B}›${C_0} ${2:-选择（回车返回）}: " "$1"
}

# confirm "问题" [Y|N]  默认值为第二个参数
confirm() {
  local q=$1 def=${2:-N} hint ans
  [[ $def == Y ]] && hint="[Y/n]" || hint="[y/N]"
  read -rp "$q $hint: " ans || return 1
  ans=${ans:-$def}
  [[ $ans =~ ^[Yy] ]]
}

