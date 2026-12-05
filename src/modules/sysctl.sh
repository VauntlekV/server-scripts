# ---------- 14. sysctl ----------
# Alpine 开机由 OpenRC 的 sysctl 服务加载 /etc/sysctl.d，部分镜像（尤其 LXC）没加进 boot 运行级别
sysctl_persist() {
  ((IS_ALPINE)) || return 0
  rc-service --exists sysctl 2>/dev/null && ! svc_enabled sysctl && svc_enable sysctl boot
  return 0
}

# 逐项试写 stdin 的配置，只把完整且已过滤的文件交给开机加载。
sysctl_write() (
  local file=$1 tmp line key value
  local assignment='^[[:space:]]*([[:alnum:]_.-]+)[[:space:]]*=[[:space:]]*(.*[^[:space:]])?[[:space:]]*$'
  mkdir -p "${file%/*}" || return 1
  tmp=$(mktemp "$file.XXXXXX") || return 1
  trap 'rm -f "$tmp"' EXIT
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line =~ $assignment ]]; then
      key=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
      if [[ ! -e /proc/sys/${key//./\/} ]] || ! sysctl -qw "$key=$value" 2>/dev/null; then
        warn "内核拒绝 $key = $value，已注释" >&2
        line="# vkit 跳过（内核拒绝）: $line"
      fi
    fi
    printf '%s\n' "$line" || return 1
  done >"$tmp" || return 1
  chmod 644 "$tmp" && mv -f "$tmp" "$file"
)

setup_sysctl() {
  title "内核网络参数加固"
  echo "  防 SYN 洪水、ICMP 重定向等，不影响代理和 Docker"
  confirm "应用？" Y || return
  sysctl_write "$SYSCTL_FILE" <<'__TPL__' || { err "写入 $SYSCTL_FILE 失败"; return 1; }
#@embed templates/sysctl-harden.conf
__TPL__
  sysctl_persist
  ok "已写入 $SYSCTL_FILE"
}

