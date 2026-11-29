# Hysteria2 端口跳跃的 nft 规则：先建再删再建，重复加载不报错；重定向发生在 prerouting，
# 只改发给本机的包（fib daddr type local）：Docker / EasyTier / VPN 转发的同端口段 UDP 不受影响；
# 之后 UFW / firewalld 看到的已是 Hy2 端口本身，不用另外放行整段
ld_hop_on() { ((LD_HY)) && [[ -n $LD_HY_HOP ]]; }
ld_hop_rules() {
  cat <<EOF
# 由 v（server-harden） 生成：Hysteria2 端口跳跃 udp $LD_HY_HOP → $LD_HY_PORT
table inet $LD_HOP_TABLE
delete table inet $LD_HOP_TABLE
table inet $LD_HOP_TABLE {
  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;
    iifname != "lo" fib daddr type local udp dport $LD_HY_HOP redirect to :$LD_HY_PORT
  }
}
EOF
}
ld_hop_off() {
  command -v nft >/dev/null && nft delete table inet "$LD_HOP_TABLE" &>/dev/null
  rm -f "$LD_HOP_NFT"
  return 0
}
# ld_valid_hop 范围：格式、不含其它 UDP 服务（重定向后它们收不到包）
ld_valid_hop() {
  local a=${1%%-*} b=${1#*-} busy
  [[ $1 =~ ^[0-9]+-[0-9]+$ ]] && ((a >= 1024 && b <= 65535 && a < b)) ||
    { err "范围格式如 20000-30000（≥1024）"; return 1; }
  busy=$(ss -Hlnu 2>/dev/null | awk '{n = split($4, x, ":"); print x[n]}' | sort -un |
    awk -v a="$a" -v b="$b" -v h="$LD_HY_PORT" -v own="$LD_OLD_PORTS" \
      '$1 >= a && $1 <= b && $1 != h && index(own, " udp:" $1 " ") == 0' | paste -sd' ')
  ((LD_SS && LD_PORT >= a && LD_PORT <= b)) && busy+=" $LD_PORT(SS)"
  [[ -z ${busy// /} ]] || { err "范围内端口被占用：$busy"; return 1; }
}

tpl_landing_service() {
  cat <<'__TPL__'
#@embed templates/landing.service
__TPL__
}
tpl_landing_openrc() {
  cat <<'__TPL__'
#@embed templates/landing.openrc
__TPL__
}

# 服务文件（systemd unit / OpenRC init 脚本）：内存调优的环境变量、端口跳跃规则的加载 / 删除按需出现
ld_unit() {
  local lim gc nft="" env_sd="" env_rc="" hop_sd="" hop_start="" hop_stop=""
  lim=$(ld_memlimit) gc=$(ld_gogc)
  if ld_hop_on; then
    nft=$(command -v nft)
    # systemd：+ 让这两条以 root 运行（服务本身是 $LD_USER），- 表示删不掉（表不存在）不算失败
    hop_sd="ExecStartPre=+$nft -f $LD_HOP_NFT"$'\n'"ExecStopPost=-+$nft delete table inet $LD_HOP_TABLE"
    hop_start="  $nft -f $LD_HOP_NFT || return 1"
    hop_stop=$'\n'"stop_post() {"$'\n'"  $nft delete table inet $LD_HOP_TABLE 2>/dev/null || true"$'\n'"}"
  fi
  env_sd="${lim:+Environment=GOMEMLIMIT=$lim}${lim:+${gc:+$'\n'}}${gc:+Environment=GOGC=$gc}"
  env_rc="${lim:+--env GOMEMLIMIT=$lim}${lim:+${gc:+ }}${gc:+--env GOGC=$gc}"
  [[ -n $env_rc ]] && env_rc="supervise_daemon_args=\"$env_rc\""
  if ((IS_ALPINE)); then
    tpl_render landing_openrc UNIT="$LD_UNIT" BIN="$LD_BIN" JSON="$LD_JSON" USER="$LD_USER" \
      ENV_OPENRC="$env_rc" HOP_START="$hop_start" HOP_STOP="$hop_stop"
  else
    tpl_render landing_service BIN="$LD_BIN" JSON="$LD_JSON" USER="$LD_USER" \
      ENV_SYSTEMD="$env_sd" HOP_SYSTEMD="$hop_sd"
  fi
}

# 生成配置 → 校验 → 写 unit → 重启
ld_apply() {
  ld_load
  [[ -n $LD_CN ]] || LD_CN=www.bing.com
  # 新建时先只给 root；已有目录不动权限（校验失败提前返回时不能把 landing 用户挡在外面）
  [[ -d $LD_DIR ]] || install -d -m 700 "$LD_DIR" || return 1
  ld_ensure_cert || return 1
  (umask 077; ld_config >"$LD_JSON.new") || { err "生成配置失败"; rm -f "$LD_JSON.new"; return 1; }
  if ! ld_test "$LD_BIN" "$LD_JSON.new"; then
    err "配置校验失败，未应用："
    "$LD_BIN" check -c "$LD_JSON.new" 2>&1 | head -n 5 | sed 's/^/    /'
    rm -f "$LD_JSON.new"; return 1
  fi
  mv -f "$LD_JSON.new" "$LD_JSON"
  # 固定系统用户运行，配置对它只读（不用 DynamicUser + LoadCredential：LXC/OpenVZ 等容器里
  # CREDENTIALS_DIRECTORY 可能为空，sing-box 会去读 /config.json）
  if ! id "$LD_USER" &>/dev/null; then
    if ((IS_ALPINE)); then
      addgroup -S "$LD_USER" 2>/dev/null
      adduser -S -D -H -h /var/empty -s /sbin/nologin -G "$LD_USER" "$LD_USER" 2>/dev/null
    else
      useradd --system --user-group --no-create-home --home-dir /nonexistent \
        --shell "$(command -v nologin || echo /usr/sbin/nologin)" "$LD_USER" 2>/dev/null
    fi
    id "$LD_USER" &>/dev/null || { err "创建系统用户 $LD_USER 失败"; return 1; }
  fi
  chown "root:$LD_USER" "$LD_DIR" "$LD_JSON" && chmod 750 "$LD_DIR" && chmod 640 "$LD_JSON"
  if ld_hop_on; then
    (umask 077; ld_hop_rules >"$LD_HOP_NFT")
  else
    ld_hop_off
  fi
  tpl_write "$LD_UNIT_FILE" ld_unit || return 1
  ((IS_ALPINE)) && chmod 755 "$LD_UNIT_FILE"
  ld_udp_buf
  svc_enable_restart "$LD_UNIT"
  sleep 2
  if ld_active; then
    ok "sing-box $(ld_version) 已启动：$(ld_summary)"
    ensure_sb
  else
    err "启动失败，最近日志："
    svc_logs "$LD_UNIT" 20 | sed 's/^/    /'
    return 1
  fi
}

