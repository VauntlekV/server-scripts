# ---------- 菜单 ----------
# 菜单注册表：主菜单、直达参数、--help 都由它生成，加功能只改这里。
# 每行「编号|直达参数|入口函数|菜单标题|参数说明」，@ 开头的行是分组标题：
#   编号为空 = 只有直达参数；直达参数为空 = 只在菜单里；参数说明为空时用菜单标题
#   菜单编号是对外约定（提示语里会写「菜单 16」），新增项往后排，不要重排
#   菜单标题尽量短（显示宽度 ≤ 22，一个汉字算 2），主菜单要排两列；细节放进子菜单
# 标题里可以写 $(...)：每次显示菜单时现算（如 Alpine 上的附注）
menu_items() {
  cat <<EOF
@SSH
1||change_ssh_port|修改 SSH 端口|
2||add_pubkeys|添加 root 公钥|
3||manage_keys|查看 / 删除公钥|
4||disable_password_login|关闭密码登录|
5||enable_password_login|开启密码登录|
6||ssh_hardening|SSH 加固|
@账户与防护
7||change_root_password|修改 root 密码|
8||setup_fail2ban|Fail2ban 防爆破|
9||f2b_manage|Fail2ban 管理|
10||setup_ufw|UFW 防火墙|
11||ufw_manage|UFW 规则管理|
12||setup_docker_ufw|Docker 与 UFW|
13||setup_auto_updates|自动安全更新|
14||setup_sysctl|内核参数加固|
15||notify_menu|Telegram 通知|
@网络
16||bbr_menu|BBR 拥塞控制|
17|--ipv6|ipv6_menu|IPv4 / IPv6 管理|IPv4 优先 / IPv6 管理
18|--easytier|easytier_menu|EasyTier 组网|EasyTier 私有组网 / 中继管理
19|--xui|xui_menu|Nginx + 3x-ui|Nginx + 3x-ui（Reality 伪装站 + 订阅）
20||landing_menu|落地 / 直连 / 中转节点|
|--landing|cli_landing||落地机 / 直连节点（SS-2022 / VLESS-Reality / AnyTLS / Hysteria2），同 v nat
|--landing-info|cli_landing_info||打印节点链接 / 中转机配置，同 v nat --info
|--relay|cli_relay||本机作中转：粘贴上游落地机 ss:// 链接，部署 sing-box 中转
|--route|cli_route||分流：v --route '规则'（在 sh.vauntlek.cc/route 生成），不带规则打开分流管理
@其它
21|--status|security_status|安全状态检查|仅输出安全状态
22||wizard|一键加固向导|
23|--rollback|rollback_menu|回滚 SSH 配置|
@系统
24|--reinstall|reinstall_debian13|重装 Debian 13$( ((IS_ALPINE)) && echo "（不可用）")|重装为 Debian 13（清空系统盘）
25|--reinstall-cancel|ri_cancel|撤销重装|撤销已准备的重装
26||shortcut_menu|快捷命令 v|
27|--swap|swap_menu|Swap 虚拟内存|Swap 虚拟内存（按内存与硬盘自动定大小）
28|--journald|jd_menu|日志大小上限|journald 日志占用上限（按硬盘大小自动设定）
EOF
}

# 主菜单里特别标出的项（新机器从这里开始）
readonly MENU_FEATURED=22

# 直达参数的入口：落地机相关的都顺带装好快捷命令 v
cli_landing() { ensure_shortcut; landing_menu cli; }
cli_landing_info() { ensure_shortcut; ld_ready && ld_show_info; }
cli_relay() { ensure_shortcut; ld_relay_setup; }
cli_route() { ensure_shortcut; if (($#)); then ld_route_add "$*"; else ld_route_menu; fi; }

# menu_rule 宽度：一条暗色分隔线
menu_rule() {
  local line
  printf -v line '%*s' "$1" ''
  echo "${C_D}${line// /─}${C_0}"
}

# menu_render [终端列数]：分组排成两列（放不下时一列），每组标题后接一条分隔线。
# 先算出每行的显示宽度再补空格对齐（中文占 2 列，不能用 printf 的 %-Ns）
menu_render() {
  local cols=${1:-$(term_cols)}
  local num flag fn label help
  local -a g_name=() g_items=() rows=() widths=()
  local g=-1 item_w=0 colw gap=4 two=0 i n w

  # 1. 读注册表，按组收集「编号<TAB>标题」，顺便求最宽的一项
  while IFS='|' read -r num flag fn label help; do
    if [[ $num == @* ]]; then
      g=$((g + 1)); g_name[g]=${num#@}; g_items[g]=""
    elif [[ -n $num ]]; then
      g_items[g]+="$num"$'\t'"$label"$'\n'
      str_width "$label"; ((REPLY + 6 > item_w)) && item_w=$((REPLY + 6))
    fi
  done < <(menu_items)

  # 2. 列宽：两列放得下就两列（左右各留 1 列边距）
  colw=$((item_w + 2))
  # 一列时分组线与头部分隔线同宽（menu 里一列时头部宽 58，窄终端取终端宽）
  if ((2 * colw + gap + 2 <= cols)); then two=1; else colw=$((cols - 2 < 58 ? cols - 2 : 58)); fi

  # 3. 每组渲染成若干行（彩色文本 + 显示宽度），组与组之间空一行
  local -a gl_start=() gl_len=()
  for ((i = 0; i <= g; i++)); do
    gl_start[i]=${#rows[@]}
    str_width "${g_name[i]}"; w=$REPLY
    local rule=""
    ((colw - w - 1 > 0)) && { printf -v rule '%*s' $((colw - w - 1)) ''; rule=${rule// /─}; }
    rows+=("${C_B}${C_W}${g_name[i]}${C_0} ${C_D}${rule}${C_0}"); widths+=("$((w + 1 + ${#rule}))")
    while IFS=$'\t' read -r num label; do
      [[ -n $num ]] || continue
      str_width "$label"; w=$((REPLY + 6))
      if [[ $num == "$MENU_FEATURED" ]]; then
        rows+=("  ${C_Y}$(printf '%2s' "$num")  ${C_W}${label}${C_0}")
      else
        rows+=("  ${C_D}$(printf '%2s' "$num")${C_0}  ${label}")
      fi
      widths+=("$w")
    done <<<"${g_items[i]}"
    gl_len[i]=$((${#rows[@]} - gl_start[i]))
  done

  # 4. 一列：逐组输出
  if ((!two)); then
    for ((i = 0; i <= g; i++)); do
      ((i)) && echo
      for ((n = gl_start[i]; n < gl_start[i] + gl_len[i]; n++)); do echo " ${rows[n]}"; done
    done
    return
  fi

  # 5. 两列：找一个分界组，让左右两列行数（含组间空行）最接近
  local total=0 best=1 bestdiff=999999 left=0 right d
  for ((i = 0; i <= g; i++)); do total=$((total + gl_len[i] + 1)); done
  for ((i = 0; i < g; i++)); do
    left=$((left + gl_len[i] + 1)); right=$((total - left))
    d=$((left - right)); ((d < 0)) && d=$((-d))
    ((d < bestdiff)) && { bestdiff=$d; best=$((i + 1)); }
  done
  # 两列各自的行（空串表示空行）
  local -a L=() LW=() R=() RW=()
  for ((i = 0; i <= g; i++)); do
    for ((n = gl_start[i]; n < gl_start[i] + gl_len[i]; n++)); do
      if ((i < best)); then L+=("${rows[n]}"); LW+=("${widths[n]}"); else R+=("${rows[n]}"); RW+=("${widths[n]}"); fi
    done
    if ((i < best - 1)); then L+=(""); LW+=(0); elif ((i >= best && i < g)); then R+=(""); RW+=(0); fi
  done
  local max=$((${#L[@]} > ${#R[@]} ? ${#L[@]} : ${#R[@]})) pad
  for ((n = 0; n < max; n++)); do
    printf -v pad '%*s' $((colw - ${LW[n]:-0} + gap)) ''
    if [[ -n ${R[n]:-} ]]; then echo " ${L[n]:-}${pad}${R[n]}"; else echo " ${L[n]:-}"; fi
  done
}

# menu_status 变量1 变量2：SSH 状态行（按安全程度上色）；比 $MENU_WIDTH 宽时拆成两行，第二行放变量2
menu_status() {
  local pa pr keys ports p1 p2 w1 w2
  case $(sshd_get passwordauthentication) in
    no) pa="${C_G}关${C_0}" ;; yes) pa="${C_Y}开${C_0}" ;; *) pa="${C_D}未知${C_0}" ;;
  esac
  case $(sshd_get permitrootlogin) in
    no) pr="${C_G}禁止${C_0}" ;;
    prohibit-password|without-password) pr="${C_G}仅密钥${C_0}" ;;
    forced-commands-only) pr="${C_G}仅限命令${C_0}" ;;
    yes) pr="${C_Y}允许密码${C_0}" ;;
    *) pr="${C_D}未知${C_0}" ;;
  esac
  keys=$(key_count)
  ((keys > 0)) && keys="${C_G}${keys}${C_0}" || keys="${C_R}0${C_0}"
  ports=$(ssh_ports | paste -sd' ')
  p1="${C_D}SSH 端口${C_0} ${C_W}${ports}${C_0}   ${C_D}密码登录${C_0} $pa"
  p2="${C_D}root 登录${C_0} $pr   ${C_D}公钥${C_0} $keys"
  str_width "$(menu_strip "$p1")"; w1=$REPLY
  str_width "$(menu_strip "$p2")"; w2=$REPLY
  if ((w1 + 3 + w2 <= ${MENU_WIDTH:-80})); then
    printf -v "$1" '%s' "$p1   $p2"; printf -v "$2" '%s' ""
  else
    printf -v "$1" '%s' "$p1"; printf -v "$2" '%s' "$p2"
  fi
}

# 去掉颜色码（量宽度用）
menu_strip() { sed 's/\x1b\[[0-9;]*m//g' <<<"$1"; }

# 菜单头：标题 + 主机 / 系统，SSH 状态按安全程度上色
menu_header() {
  local cols=${1:-$(term_cols)} width=$2
  local left right lw rw pad host
  host=$(hostname 2>/dev/null || echo "?")
  left="${C_W}v${C_0} ${C_B}服务器工具箱${C_0} ${C_D}${SCRIPT_VERSION}${C_0}"
  str_width "v 服务器工具箱 $SCRIPT_VERSION"; lw=$REPLY
  right="${C_D}${host} · ${OS_DESC}${C_0}"
  str_width "$host · $OS_DESC"; rw=$REPLY
  if ((lw + rw + 3 <= width)); then
    printf -v pad '%*s' $((width - lw - rw)) ''
    echo " ${left}${pad}${right}"
  else
    echo " ${left}"; echo " ${right}"
  fi
  echo " $(menu_rule "$width")"

  local a b
  menu_status a b
  if [[ -n $b ]]; then echo " $a"; echo " $b"; else echo " $a"; fi
  [[ -e $RI_GRUB ]] && echo " ${C_R}已准备重装：下次重启将清空系统盘（菜单 25 撤销）${C_0}"
  return 0
}

# menu_lookup 编号|直达参数 → 入口函数名
menu_lookup() {
  local num flag fn label help
  while IFS='|' read -r num flag fn label help; do
    [[ $num == @* ]] && continue
    if [[ $1 == --* && $flag == "$1" ]] || [[ $1 != --* && -n $num && $num == "$1" ]]; then
      echo "$fn"; return 0
    fi
  done < <(menu_items)
  return 1
}

menu_help() {
  local num flag fn label help
  echo "用法：bash v-core.sh [选项]，或 v [选项]（Debian / Ubuntu / Alpine）"
  echo "  （无参数）           交互菜单"
  while IFS='|' read -r num flag fn label help; do
    [[ -n $flag ]] && printf '  %-20s %s\n' "$flag" "${help:-$label}"
  done < <(menu_items)
  return 0
}

menu() {
  ensure_shortcut && sleep 1
  local c fn cols body width
  while :; do
    clear 2>/dev/null || true
    cols=$(term_cols)
    body=$(menu_render "$cols")
    # 头部、状态行和分隔线与菜单主体同宽（量最宽的一行）；一列时放宽到状态行能排一行的宽度，但不超过终端
    width=$(menu_strip "$body" | while IFS= read -r l; do str_width "$l"; echo "$REPLY"; done | sort -n | tail -1)
    width=$((width - 1))
    ((width < 58)) && width=58
    ((width > cols - 2)) && width=$((cols - 2))
    MENU_WIDTH=$width
    menu_header "$cols" "$width"
    echo
    echo "$body"
    echo
    echo " $(menu_rule "$width")"
    echo "   ${C_D} 0${C_0}  退出      ${C_D}直达参数：v --help${C_0}"
    read -rp " ${C_B}›${C_0} 请选择: " c || exit 0
    case $c in
      0|q) exit 0 ;;
      "") continue ;;
    esac
    # 提示符里只认编号（直达参数走命令行）
    [[ $c =~ ^[0-9]+$ ]] && fn=$(menu_lookup "$c") || continue
    # 自带循环的子菜单（设 MENU_SUBLOOP=1）退出时已经停过，不再多按一次回车
    MENU_SUBLOOP=0
    "$fn"
    ((MENU_SUBLOOP)) || pause
  done
}
