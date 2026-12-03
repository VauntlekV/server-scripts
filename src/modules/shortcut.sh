# ---------- 26. 快捷命令 v / sb ----------
# /usr/local/bin/v 是启动器（src/launcher.sh 构建成 v.sh，POSIX sh）：每次运行拉取最新版本脚本，网络不通时用本地缓存；
# v nat 直达落地机 / 直连节点。部署节点后另装 sb（= v nat）。
launcher_ok() { grep -Fx "# v-launcher-version: $LAUNCHER_VER" "${1:-$SHORTCUT}" >/dev/null 2>&1; }
# 自家启动器：带版本标记行；后两个是更早版本里的说明文字
launcher_ours() { grep -E '^# v-launcher-version: [0-9]+$|server-harden.sh 安装|sh.vauntlek.cc 快捷启动器' "$SHORTCUT" >/dev/null 2>&1; }

# sb：本地生成的小启动器，有 v 时等于 v nat，没有 v 时直接跑本地缓存（认第 2 行的说明文字，新旧版本都有这一段）
sb_ours() { grep -F '快捷命令 sb：直达 sing-box 节点管理' "$SB_SHORTCUT" >/dev/null 2>&1; }
sb_script() {
  cat <<EOF
#!/bin/sh
# sb — v 快捷命令 sb：直达 sing-box 节点管理（= v nat），由 v-core.sh 安装
#   sb          节点管理菜单
#   sb --info   节点链接与客户端配置
[ -x $SHORTCUT ] && exec $SHORTCUT nat "\$@"
case \${1:-} in --info) set -- --landing-info ;; *) set -- --landing ;; esac
[ -s $SCRIPT_CACHE ] || { echo "[✗] 找不到 $SHORTCUT 和 $SCRIPT_CACHE，请重新运行 bash <(curl -fsSL $SCRIPT_URL)" >&2; exit 1; }
exec bash $SCRIPT_CACHE "\$@"
EOF
}
# 已部署 sing-box 节点时安装 / 更新 sb；被其它程序（如别家 sing-box 脚本）占用时不动
ensure_sb() {
  [[ -f $SHORTCUT_DISABLED ]] && return 0
  ld_installed || return 0
  [[ -x $SB_SHORTCUT ]] && sb_ours && [[ $(<"$SB_SHORTCUT") == "$(sb_script)" ]] && return 0
  if [[ -e $SB_SHORTCUT ]] && ! sb_ours; then
    [[ ${1:-} == quiet ]] || warn "sb 已被占用，改用 v nat"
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
  ensure_sb quiet
  launcher_ok && return 0
  if [[ -e $SHORTCUT ]] && ! launcher_ours; then
    warn "v 已被其它程序占用"; return 1
  fi
  command -v curl >/dev/null || pkg_install curl || return 1
  local tmp fresh=1
  [[ -e $SHORTCUT ]] && fresh=0
  tmp=$(mktemp)
  if curl -fsSL --max-time 10 "$LAUNCHER_URL" -o "$tmp" && launcher_ok "$tmp" && sh -n "$tmp"; then
    install -m 755 "$tmp" "$SHORTCUT"; rm -f "$tmp"
    # 改名前的缓存：新缓存还没有时改名接上（保证升级后断网仍能用），否则直接删
    if [[ -s $SCRIPT_CACHE ]]; then rm -f "$SCRIPT_CACHE_OLD"; else mv -f "$SCRIPT_CACHE_OLD" "$SCRIPT_CACHE" 2>/dev/null; fi
  else
    rm -f "$tmp"; warn "快捷命令下载失败，下次再试"; return 1
  fi
  ((fresh)) && ok "已安装快捷命令 ${C_W}v${C_0}"
  return 0
}

shortcut_menu() {
  title "快捷命令 v"
  if [[ -x $SHORTCUT ]] && launcher_ours; then
    ok "已安装：$SHORTCUT"
    sb_ours && ok "已安装：$SB_SHORTCUT"
    confirm "移除快捷命令？" N || return
    sb_remove
    rm -f "$SHORTCUT" "$SCRIPT_CACHE" "$SCRIPT_CACHE_OLD" "$STATE_DIR/nat-node.sh"
    touch "$SHORTCUT_DISABLED"
    ok "已移除"
  else
    rm -f "$SHORTCUT_DISABLED"
    ensure_shortcut
  fi
}

