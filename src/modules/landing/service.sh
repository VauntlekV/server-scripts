# Hysteria2 端口跳跃的 nft 规则：先建再删再建，重复加载不报错；重定向发生在 prerouting，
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
    udp dport $LD_HY_HOP redirect to :$LD_HY_PORT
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
    { err "范围格式：起始-结束，如 20000-30000（1024 以上）"; return 1; }
  busy=$(ss -Hlnu 2>/dev/null | awk '{n = split($4, x, ":"); print x[n]}' | sort -un |
    awk -v a="$a" -v b="$b" -v h="$LD_HY_PORT" -v own="$LD_OLD_PORTS" \
      '$1 >= a && $1 <= b && $1 != h && index(own, " udp:" $1 " ") == 0' | paste -sd' ')
  ((LD_SS && LD_PORT >= a && LD_PORT <= b)) && busy+=" $LD_PORT(SS)"
  [[ -z ${busy// /} ]] || { err "范围内有其它 UDP 服务在用：$busy"; return 1; }
}

ld_unit() {
  local lim gc env="" nft=""
  lim=$(ld_memlimit) gc=$(ld_gogc)
  local rc_pre="" rc_post=""
  if ld_hop_on; then
    nft=$(command -v nft)
    rc_pre="  $nft -f $LD_HOP_NFT || return 1"$'\n'
    rc_post=$'\n'"stop_post() {"$'\n'"  $nft delete table inet $LD_HOP_TABLE 2>/dev/null || true"$'\n'"}"
  fi
  env="${lim:+--env GOMEMLIMIT=$lim}${gc:+ --env GOGC=$gc}"
  env=${env# }
  # 引号要写在变量里：heredoc 中 ${x:+"..."} 的引号会被吃掉
  [[ -n $env ]] && env="supervise_daemon_args=\"$env\""
  if ((IS_ALPINE)); then
    cat <<EOF
#!/sbin/openrc-run
# 由 v（server-harden） 生成
name="$LD_UNIT"
description="Landing / direct proxy sing-box (server-harden)"
command="$LD_BIN"
command_args="run -c $LD_JSON"
command_user="$LD_USER:$LD_USER"
supervisor=supervise-daemon
$env
respawn_delay=5
respawn_max=0
capabilities="^cap_net_bind_service"
rc_ulimit="-n 1048576"
output_log="/var/log/$LD_UNIT.log"
error_log="/var/log/$LD_UNIT.log"

depend() {
  need net
  after firewall
}

start_pre() {
  checkpath -f -m 0640 -o $LD_USER:$LD_USER "/var/log/$LD_UNIT.log"
  # 日志级别 warn，仍防止无限增长
  [ \$(wc -c <"/var/log/$LD_UNIT.log") -lt 1048576 ] || : >"/var/log/$LD_UNIT.log"
${rc_pre}  "$LD_BIN" check -c "$LD_JSON"
}
${rc_post}
EOF
    return
  fi
  cat <<EOF
# 由 v（server-harden） 生成
[Unit]
Description=Landing / direct proxy sing-box (server-harden)
After=network-online.target
Wants=network-online.target

[Service]
User=$LD_USER
Group=$LD_USER
${nft:+ExecStartPre=+$nft -f $LD_HOP_NFT
ExecStopPost=-+$nft delete table inet $LD_HOP_TABLE
}ExecStart=$LD_BIN run -c $LD_JSON
${lim:+Environment=GOMEMLIMIT=$lim
}${gc:+Environment=GOGC=$gc
}AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
Restart=always
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
}

# 生成配置 → 校验 → 写 unit → 重启
ld_apply() {
  ld_load
  [[ -n $LD_CN ]] || LD_CN=www.bing.com
  mkdir -p "$LD_DIR" && chmod 700 "$LD_DIR"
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
  ld_unit >"$LD_UNIT_FILE"
  ((IS_ALPINE)) && chmod 755 "$LD_UNIT_FILE"
  ld_udp_buf
  svc_enable_restart "$LD_UNIT"
  sleep 2
  if ld_active; then
    ok "sing-box $(ld_version) 已启动：$(ld_summary)"
  else
    err "启动失败，最近日志："
    svc_logs "$LD_UNIT" 20 | sed 's/^/    /'
    return 1
  fi
}

