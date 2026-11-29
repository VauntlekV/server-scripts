#!/bin/sh
# 由 v（server-harden） 生成：给默认路由设置初始拥塞窗口 / 初始接收窗口（initcwnd / initrwnd）
# 用法：server-harden-initcwnd [窗口]；窗口为 0 时去掉设置（恢复内核默认 10）。开机或 networkd 重启由服务调用。
W=${1:-@@WIN@@}
# 开机或 systemd-networkd 重启时等接口路由落盘，避免刚设完就被异步覆盖（手动传参调用时不等）
if [ -z "${1:-}" ] && [ "$W" -gt 0 ]; then
  for _wo in /usr/lib/systemd/systemd-networkd-wait-online /lib/systemd/systemd-networkd-wait-online; do
    if [ -x "$_wo" ] && command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet systemd-networkd 2>/dev/null; then
      "$_wo" --any --quiet --timeout=10 2>/dev/null || true
      break
    fi
  done
fi
# 开机时网络可能还没拿到默认路由：最多等 30 秒
i=0
while [ -z "$(ip route show default 2>/dev/null)$(ip -6 route show default 2>/dev/null)" ] && [ $i -lt 30 ]; do
  sleep 1; i=$((i + 1))
done
for f in 4 6; do
  routes=$(ip -$f route show default 2>/dev/null)
  [ -n "$routes" ] || continue
  # 商家 DynamicV6 程序管理 IPv6 路由：默认路由带了 initcwnd 会被它当成冲突，地址同步全部失败；只设置时跳过，撤销照常
  if [ "$f" = 6 ] && [ "$W" -gt 0 ] && [ -e /etc/dynamicv6-next/guest.json ]; then
    echo "IPv6 路由由 DynamicV6 管理，跳过" >&2; continue
  fi
  # 多路径默认路由（nexthop 分多行）照原样改会丢掉路径，跳过
  case $routes in *nexthop*) echo "IPv$f 默认路由是多路径，跳过" >&2; continue ;; esac
  printf '%s\n' "$routes" | while read -r r; do
    # 路由通告（RA）学到的、用下一跳对象（nhid）的路由由内核管理：改不了原路由，只会多建一条不过期的，跳过
    case " $r " in *" proto ra "*|*" nhid "*) continue ;; esac
    # 去掉不能原样传回 ip route change 的字段
    r=$(printf '%s\n' "$r" | sed -E 's/ (initcwnd|initrwnd|expires) [^ ]+//g; :a; s/ (linkdown|dead|offload|trap|rt_offload|rt_trap)( |$)/\2/; ta')
    if [ "$W" -gt 0 ]; then
      # shellcheck disable=SC2086
      ip -$f route change $r initcwnd "$W" initrwnd "$W" || echo "IPv$f 默认路由设置失败：$r" >&2
    else
      # shellcheck disable=SC2086
      ip -$f route change $r || echo "IPv$f 默认路由还原失败：$r" >&2
    fi
  done
done
exit 0
