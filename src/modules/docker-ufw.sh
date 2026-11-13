# ---------- 12. Docker 端口绕过 UFW ----------
# Docker 发布的端口经 nat 表 DNAT 后走 FORWARD 链，UFW 的 INPUT 规则管不到。
# 方案同 ufw-docker：在 DOCKER-USER 链先过 ufw-user-forward（ufw route 规则），
# 再拒绝对私有网段（即容器）新建的入站连接；源为私有网段的流量放行。
docker_ufw_enabled() { grep -qF "$UFW_DOCKER_BEGIN" /etc/ufw/after.rules 2>/dev/null; }

docker_ufw_block() {
  local v=$1 fwd=ufw-user-forward deny=ufw-docker-logging-deny nets n
  if [[ $v == 6 ]]; then
    fwd=ufw6-user-forward deny=ufw6-docker-logging-deny nets="fd00::/8"
  else
    nets="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16"
  fi
  echo "$UFW_DOCKER_BEGIN"
  echo "*filter"
  echo ":$fwd - [0:0]"
  echo ":$deny - [0:0]"
  echo ":DOCKER-USER - [0:0]"
  echo "-A DOCKER-USER -j $fwd"
  for n in $nets; do echo "-A DOCKER-USER -j RETURN -s $n"; done
  echo "-A DOCKER-USER -p udp -m udp --sport 53 --dport 1024:65535 -j RETURN"
  for n in $nets; do
    echo "-A DOCKER-USER -j $deny -p tcp -m tcp --tcp-flags FIN,SYN,RST,ACK SYN -d $n"
    echo "-A DOCKER-USER -j $deny -p udp -m udp --dport 0:32767 -d $n"
  done
  echo "-A DOCKER-USER -j RETURN"
  echo "-A $deny -m limit --limit 3/min --limit-burst 10 -j LOG --log-prefix \"[UFW DOCKER BLOCK] \""
  echo "-A $deny -j DROP"
  echo "COMMIT"
  echo "$UFW_DOCKER_END"
}

# 对公网发布的容器端口，输出 "容器名 容器端口/协议 宿主机端口"
docker_published() {
  command -v docker >/dev/null || return 0
  docker ps --format '{{.Names}}|{{.Ports}}' 2>/dev/null | while IFS='|' read -r name ports; do
    tr ',' '\n' <<<"$ports" | sed 's/^ *//' | grep -- '->' | grep -vE '^(127\.|\[::1\])' |
      sed -E 's/^.*:([0-9-]+)->([0-9-]+)\/(tcp|udp)$/\2\/\3 \1/' | awk -v n="$name" 'NF==2{print n, $1, $2}'
  done | sort -u
}

# docker_route_allow <容器端口/协议> [备注]
docker_route_allow() {
  local port=${1%/*} proto=${1#*/}
  ufw route allow proto "$proto" from any to any port "${port/-/:}" comment "docker${2:+ $2}" >/dev/null &&
    ok "已对公网开放容器端口 $1"
}

setup_docker_ufw() {
  title "Docker 端口绕过 UFW 修复"
  cat <<'EOF'
  问题：docker run -p 8080:80 发布的端口不经过 UFW 的入站规则，默认对公网全开。
  修复后：容器端口默认不对公网开放；需要公开的用 ufw route allow 放行，
          注意规则写的是「容器内端口」（-p 8080:80 里的 80），不是宿主机端口。
  不受影响：容器访问外网、容器之间互访、来自内网网段的访问、只绑 127.0.0.1 的端口。
  注意：本机若做 WireGuard 等转发，从公网转发到内网网段的入站连接也会被拦。
EOF
  local c
  if docker_ufw_enabled; then
    ok "当前状态：已修复"
    echo "  1) 开放容器端口"
    echo "  2) 查看 / 删除已开放的端口（UFW 规则管理）"
    echo "  3) 撤销修复"
    read -rp "选择（回车返回）: " c
    case $c in
      1) docker_allow_menu ;;
      2) ufw_manage ;;
      3)
        confirm "撤销后所有发布的容器端口将重新对公网开放，继续？" N || return
        sed -i "/^$UFW_DOCKER_BEGIN\$/,/^$UFW_DOCKER_END\$/d" /etc/ufw/after.rules /etc/ufw/after6.rules
        iptables -F DOCKER-USER &>/dev/null; ip6tables -F DOCKER-USER &>/dev/null
        ufw_active && ufw reload >/dev/null
        ok "已撤销" ;;
    esac
    return
  fi
  command -v docker >/dev/null || warn "当前未安装 Docker，修复会预先生效，安装 Docker 后自动起作用"
  if [[ $(docker info -f '{{.FirewallBackend.Driver}}' 2>/dev/null) == nftables ]]; then
    err "Docker 使用 nftables 防火墙后端，没有 DOCKER-USER 链，本方案不适用"; return 1
  fi
  confirm "应用修复？" Y || return
  pkg_install ufw || return 1
  local f ts
  ts=$(date +%Y%m%d-%H%M%S)
  for f in after.rules after6.rules; do
    cp -p "/etc/ufw/$f" "$STATE_DIR/$f.$ts"
  done
  { echo; docker_ufw_block 4; } >>/etc/ufw/after.rules
  { echo; docker_ufw_block 6; } >>/etc/ufw/after6.rules
  if ufw_active; then
    if ! ufw reload >/dev/null; then
      err "UFW 重载失败，正在还原..."
      for f in after.rules after6.rules; do cp -p "$STATE_DIR/$f.$ts" "/etc/ufw/$f"; done
      ufw reload >/dev/null; return 1
    fi
    if command -v docker >/dev/null && ! iptables -S FORWARD 2>/dev/null | grep -- '-j DOCKER-USER' >/dev/null; then
      warn "FORWARD 链里没有跳转到 DOCKER-USER，请重启 Docker 后再检查：$(has_systemd && echo systemctl restart docker || echo rc-service docker restart)"
    fi
    ok "已修复（原文件备份在 $STATE_DIR）"
  else
    ok "已写入规则，UFW 启用后生效"
  fi
  docker_allow_menu
}

docker_allow_menu() {
  local list=() i n k name cport hport
  mapfile -t list < <(docker_published)
  if ((${#list[@]})); then
    info "当前对外发布的容器端口："
    for i in "${!list[@]}"; do
      read -r name cport hport <<<"${list[$i]}"
      printf "  %2d) %-20s 宿主机 %-8s → 容器 %s\n" $((i + 1)) "$name" "$hport" "$cport"
    done
    read -rp "选择要对公网开放的编号（空格分隔，回车跳过）: " n
    for k in $n; do
      [[ $k =~ ^[0-9]+$ ]] && ((k >= 1 && k <= ${#list[@]})) || continue
      read -r name cport hport <<<"${list[$((k - 1))]}"
      docker_route_allow "$cport" "$name"
    done
  fi
  read -rp "手动开放容器端口（如 80/tcp 443/udp，空格分隔，回车跳过）: " n
  for k in $n; do
    [[ $k =~ ^[0-9]+(-[0-9]+)?/(tcp|udp)$ ]] || { err "格式应为 端口/协议，忽略：$k"; continue; }
    docker_route_allow "$k"
  done
}

