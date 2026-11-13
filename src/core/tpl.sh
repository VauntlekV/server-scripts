# ---------- 模板 ----------
# 生成到服务器上的配置 / 服务文件放在 src/templates/，构建时经 #@embed 原样嵌进各模块的
# tpl_<名>() 函数（引号 heredoc，不做任何 shell 展开，模板里写 $ 和 \ 都不用转义）。
# tpl_render 名 KEY=值...：输出模板，把 @@KEY@@ 换成值（值可以是多行）。
#   一次扫描完成替换，值里即使含 @@X@@ 也原样输出，不会被再次替换；
#   整行只有一个占位符、且值为空时删掉这一行，用来写「有才出现」的行；
#   模板里有没给值的占位符视为错误（防止漏传参数把 @@X@@ 原样写进配置）
tpl_render() {
  local name=$1 t kv k rest out="" key
  local -A val=()
  declare -F "tpl_$name" >/dev/null || { err "没有模板：$name"; return 1; }
  # 末尾加个 . 再去掉：$(...) 会吃掉结尾换行，最后一行的占位符就删不掉了
  t=$("tpl_$name" && echo .) || { err "读取模板失败：$name"; return 1; }
  t=$'\n'${t%.}   # 前面补个换行，第一行的占位符也能整行删
  shift
  for kv; do
    k=${kv%%=*}
    val[$k]=${kv#*=}
    if [[ -z ${val[$k]} ]]; then
      # 循环删：相邻两行都是这个空占位符时，一次替换只能删掉一行
      while [[ $t == *$'\n'"@@$k@@"$'\n'* ]]; do t=${t//$'\n'"@@$k@@"$'\n'/$'\n'}; done
    fi
  done
  rest=$t
  while [[ $rest =~ @@([A-Z0-9_]+)@@ ]]; do
    key=${BASH_REMATCH[1]}
    [[ -v val[$key] ]] || { err "模板 $name 有未填的占位符：@@$key@@"; return 1; }
    out+=${rest%%"@@$key@@"*}${val[$key]}
    rest=${rest#*"@@$key@@"}
  done
  out+=$rest
  printf '%s' "${out#$'\n'}"
}

# tpl_write 文件 命令...：命令（如 ld_unit）的输出完整生成后才写入文件；
# 渲染失败时不动原文件，避免写出空的服务文件后照样重启服务
tpl_write() {
  local f=$1 content
  shift
  content=$("$@") && [[ -n $content ]] || { err "生成 $f 失败，未写入"; return 1; }
  printf '%s\n' "$content" >"$f"
}

