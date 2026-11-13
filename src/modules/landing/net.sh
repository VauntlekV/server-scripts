# ld_fw <allow|delete> <端口> <来源列表> [协议，默认 "tcp udp"]：来源为空则对所有来源开放；
# 无 UFW / firewalld 时返回 1
ld_fw() {
  local act=$1 port=$2 protos=${4:-tcp udp} src proto fam
  if ufw_active; then
    for proto in $protos; do
      if [[ -z $3 ]]; then
        if [[ $act == allow ]]; then ufw allow "$port/$proto" comment 'Landing proxy (server-harden)' >/dev/null
        else ufw delete allow "$port/$proto" &>/dev/null; fi
      else
        for src in $3; do
          if [[ $act == allow ]]; then
            ufw allow from "$src" to any port "$port" proto "$proto" comment 'Landing proxy (server-harden)' >/dev/null
          else ufw delete allow from "$src" to any port "$port" proto "$proto" &>/dev/null; fi
        done
      fi
    done
  elif firewalld_active; then
    local op=--add; [[ $act == delete ]] && op=--remove
    if [[ -z $3 ]]; then
      for proto in $protos; do firewall-cmd -q --permanent "$op-port=$port/$proto" &>/dev/null; done
    else
      for src in $3; do
        [[ $src == *:* ]] && fam=ipv6 || fam=ipv4
        for proto in $protos; do
          firewall-cmd -q --permanent "$op-rich-rule=rule family=$fam source address=$src port port=$port protocol=$proto accept" &>/dev/null
        done
      done
    fi
    firewall-cmd -q --reload
  else
    return 1
  fi
}

# 按当前 LD_* 放行 / 删除全部入站端口
ld_fw_all() {
  local rc=0
  ((LD_SS)) && { ld_fw "$1" "$LD_PORT" "$LD_ALLOW" || rc=1; }
  ((LD_VL)) && { ld_fw "$1" "$LD_VL_PORT" "" tcp || rc=1; }
  ((LD_AT)) && { ld_fw "$1" "$LD_AT_PORT" "" tcp || rc=1; }
  ((LD_HY)) && { ld_fw "$1" "$LD_HY_PORT" "" udp || rc=1; }
  return $rc
}

ld_ensure_ntp() {
  [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null) == yes ]] && { ok "系统时间已同步"; return 0; }
  if in_container; then
    warn "容器虚拟化无法自行校时，请确认宿主机时间准确（SS-2022 要求误差 30 秒内）"; return 0
  fi
  if ((IS_ALPINE)); then
    pidof chronyd ntpd &>/dev/null && { ok "NTP 时间同步服务运行中"; return 0; }
    pkg_install chrony || return 1
    svc_enable chronyd
    svc_start chronyd
    ok "已开启 chrony 时间同步（SS-2022 要求两端时间误差在 30 秒内）"
    return 0
  fi
  if ! systemctl is-active --quiet chrony 2>/dev/null; then
    pkg_install systemd-timesyncd || return 1
    timedatectl set-ntp true 2>/dev/null
  fi
  ok "已开启 NTP 时间同步（SS-2022 要求两端时间误差在 30 秒内）"
}

# ld_ask_port 名称 tcp|udp 当前内网 当前公网 → P_IN P_PUB；$LD_OLD_PORTS 中的端口是本服务自己的，不算占用
ld_ask_port() {
  local def=$3 v
  [[ -n $4 && $4 != "$3" ]] && def="$3:$4"
  read -rp "$1 端口（NAT 映射填 内网端口:公网端口，相同只写一个）[$def]: " v
  v=${v:-$def}
  P_IN=${v%%:*} P_PUB=${v#*:}
  ld_valid_port "$P_IN" && ld_valid_port "$P_PUB" || { err "端口无效：$v"; return 1; }
  ld_port_busy "$2" "$P_IN" && { err "$2 端口 $P_IN 已被占用"; return 1; }
  return 0
}
ld_port_busy() { [[ $LD_OLD_PORTS != *" $1:$2 "* && -n $(ss -Hln "--$1" "sport = :$2" 2>/dev/null) ]]; }

# 同一协议（TCP / UDP）内端口不能重复
ld_port_conflict() {
  local d
  d=$(ld_ports_list | tr ' ' '\n' | grep . | sort | uniq -d)
  # SS 自己的 tcp/udp 同端口是正常的，上面已各计一次；只有真重复才会出现
  [[ -n $d ]] && { err "端口冲突：$(echo $d)（同为 TCP 或同为 UDP 的入站不能共用端口）"; return 0; }
  return 1
}

