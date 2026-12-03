# ---------- 26. 快捷命令 v / sb ----------
# /usr/local/bin/v 是启动器（src/launcher.sh 构建成 v.sh，POSIX sh）：每次运行拉取最新版本脚本，网络不通时用本地缓存；
# v nat 直达落地机 / 直连节点。部署节点后另装 sb（= v nat）。
# v 被别的程序占用（如 V 语言的 v）时，启动器装成 /usr/local/bin/vkit，用法完全一样。
# 启动器是当前版本、内置的发布公钥也是当前的（换密钥后旧启动器会被换掉）
launcher_ok() { grep -Fxq "# v-launcher-version: $LAUNCHER_VER" "${1:-$SHORTCUT}" && grep -Fq "$RELEASE_KEY" "${1:-$SHORTCUT}"; } 2>/dev/null

# release_verify 文件 签名文件：用发布公钥验签（ssh-keygen -Y verify，命名空间 v-release）
release_verify() {
  local s rc
  command -v ssh-keygen >/dev/null || return 1
  s=$(mktemp) || return 1
  printf 'v-release namespaces="v-release" %s\n' "$RELEASE_KEY" >"$s"
  ssh-keygen -Y verify -f "$s" -I v-release -n v-release -s "$2" <"$1" &>/dev/null
  rc=$?
  rm -f "$s"
  return "$rc"
}
# launcher_fetch 目录：下载启动器到「目录/v」并验签
launcher_fetch() {
  curl -fsSL --max-time 15 "$LAUNCHER_URL" -o "$1/v" && curl -fsSL --max-time 15 "$LAUNCHER_URL.sig" -o "$1/v.sig" &&
    release_verify "$1/v" "$1/v.sig" && launcher_ok "$1/v" && sh -n "$1/v"
}
# launcher_ours [文件]：是自家启动器（带版本标记行；后两个是更早版本里的说明文字）
launcher_ours() { grep -E '^# v-launcher-version: [0-9]+$|server-harden.sh 安装|sh.vauntlek.cc 快捷启动器' "${1:-$SHORTCUT}" >/dev/null 2>&1; }

# 快捷命令装在哪：已装过的优先；否则 v 空着用 v，被别的程序占了用 vkit；两个都被占时返回 1
shortcut_path() {
  local p
  for p in "$SHORTCUT" "$SHORTCUT_ALT"; do launcher_ours "$p" && { echo "$p"; return 0; }; done
  for p in "$SHORTCUT" "$SHORTCUT_ALT"; do [[ -e $p ]] || { echo "$p"; return 0; }; done
  return 1
}
# 提示语里的命令名：v，或 v 被占用时的 vkit
v_cmd() { local p; p=$(shortcut_path) || p=$SHORTCUT; echo "${p##*/}"; }

# sb：本地生成的小启动器，有 v 时等于 v nat，没有 v 时直接跑本地缓存（认第 2 行的说明文字，新旧版本都有这一段）
sb_ours() { grep -F '快捷命令 sb：直达 sing-box 节点管理' "$SB_SHORTCUT" >/dev/null 2>&1; }
sb_script() {
  local v
  v=$(shortcut_path) || v=$SHORTCUT
  cat <<EOF
#!/bin/sh
# sb — v 快捷命令 sb：直达 sing-box 节点管理（= v nat），由 v-core.sh 安装
#   sb          节点管理菜单
#   sb --info   节点链接与客户端配置
[ -x $v ] && exec $v nat "\$@"
case \${1:-} in --info) set -- --landing-info ;; *) set -- --landing ;; esac
[ -s $SCRIPT_CACHE ] || { echo "[✗] 找不到 $v 和 $SCRIPT_CACHE，请重新运行 bash <(curl -fsSL $SCRIPT_URL)" >&2; exit 1; }
exec bash $SCRIPT_CACHE "\$@"
EOF
}
# 已部署 sing-box 节点时安装 / 更新 sb；被其它程序（如别家 sing-box 脚本）占用时不动
ensure_sb() {
  [[ -f $SHORTCUT_DISABLED ]] && return 0
  ld_installed || return 0
  [[ -x $SB_SHORTCUT ]] && sb_ours && [[ $(<"$SB_SHORTCUT") == "$(sb_script)" ]] && return 0
  if [[ -e $SB_SHORTCUT ]] && ! sb_ours; then
    [[ ${1:-} == quiet ]] || warn "sb 已被占用，改用 $(v_cmd) nat"
    return 0
  fi
  local fresh=1
  [[ -e $SB_SHORTCUT ]] && fresh=0
  if ! (umask 022; sb_script >"$SB_SHORTCUT") || ! chmod 755 "$SB_SHORTCUT"; then
    warn "安装快捷命令 sb 失败"; return 0
  fi
  ((fresh)) && ok "已安装快捷命令 ${C_W}sb${C_0}（节点管理）"
  return 0
}
sb_remove() { sb_ours && rm -f "$SB_SHORTCUT"; return 0; }

# 首次进入菜单时自动安装；旧版启动器自动升级
ensure_shortcut() {
  [[ -f $SHORTCUT_DISABLED ]] && return 0
  local dst tmp fresh=1
  dst=$(shortcut_path) || { ensure_sb quiet; warn "v 和 vkit 都被其它程序占用，没装快捷命令"; return 1; }
  launcher_ok "$dst" && { ensure_sb quiet; return 0; }
  command -v curl >/dev/null || pkg_install curl || return 1
  [[ -e $dst ]] && fresh=0
  tmp=$(mktemp -d)
  if launcher_fetch "$tmp"; then
    install -m 755 "$tmp/v" "$dst"; rm -rf "$tmp"
    # 改名前的缓存：新缓存还没有时改名接上（保证升级后断网仍能用），否则直接删
    if [[ -s $SCRIPT_CACHE ]]; then rm -f "$SCRIPT_CACHE_OLD"; else mv -f "$SCRIPT_CACHE_OLD" "$SCRIPT_CACHE" 2>/dev/null; fi
  else
    rm -rf "$tmp"; ensure_sb quiet; warn "快捷命令下载失败或签名不对，下次再试"; return 1
  fi
  if ((fresh)); then
    if [[ $dst == "$SHORTCUT" ]]; then ok "已安装快捷命令 ${C_W}v${C_0}"
    else ok "v 已被其它程序占用（如 V 语言），快捷命令装成 ${C_W}${dst##*/}${C_0}，用法和 v 一样"; fi
  fi
  ensure_sb quiet   # sb 指向装好的快捷命令
  return 0
}

shortcut_menu() {
  title "快捷命令 v"
  local p have=()
  for p in "$SHORTCUT" "$SHORTCUT_ALT"; do [[ -x $p ]] && launcher_ours "$p" && have+=("$p"); done
  if ((${#have[@]})); then
    for p in "${have[@]}"; do ok "已安装：$p"; done
    sb_ours && ok "已安装：$SB_SHORTCUT"
    confirm "移除快捷命令？" N || return
    sb_remove
    rm -f "${have[@]}" "$SCRIPT_CACHE" "$SCRIPT_CACHE_OLD" "$STATE_DIR/nat-node.sh"
    touch "$SHORTCUT_DISABLED"
    ok "已移除"
  else
    rm -f "$SHORTCUT_DISABLED"
    ensure_shortcut
  fi
}

