# ---------- 26. 快捷命令 v ----------
# /usr/local/bin/v 是启动器（v.sh，POSIX sh）：每次运行拉取最新版本脚本，网络不通时用本地缓存；
# v nat 直达落地机 / 直连节点。
launcher_ok() { grep -Fx "# v-launcher-version: $LAUNCHER_VER" "${1:-$SHORTCUT}" >/dev/null 2>&1; }
launcher_ours() { grep -E 'server-harden.sh 安装|sh.vauntlek.cc 快捷启动器' "$SHORTCUT" >/dev/null 2>&1; }

# 首次进入菜单时自动安装；旧版启动器自动升级
ensure_shortcut() {
  [[ -f $SHORTCUT_DISABLED ]] && return 0
  launcher_ok && return 0
  if [[ -e $SHORTCUT ]] && ! launcher_ours; then
    warn "$SHORTCUT 已被其它程序占用，未安装快捷命令"; return 1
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
    rm -f "$tmp"; warn "快捷命令下载失败（$LAUNCHER_URL），下次进入菜单再试"; return 1
  fi
  ((fresh)) && ok "已安装快捷命令：以后在终端输入 ${C_W}v${C_0} 即可打开菜单（自动使用最新版；v nat 直达落地机 / 直连节点）"
  return 0
}

shortcut_menu() {
  title "快捷命令 v"
  if [[ -x $SHORTCUT ]] && launcher_ours; then
    ok "已安装：$SHORTCUT（$LAUNCHER_URL）"
    confirm "移除快捷命令？" N || return
    rm -f "$SHORTCUT" "$SCRIPT_CACHE" "$SCRIPT_CACHE_OLD" "$STATE_DIR/nat-node.sh"
    touch "$SHORTCUT_DISABLED"
    ok "已移除（之后不会再自动安装，可在此菜单重新安装）"
  else
    rm -f "$SHORTCUT_DISABLED"
    ensure_shortcut
  fi
}

