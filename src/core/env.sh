# ---------- 环境检查 ----------
require_root() {
  [[ $EUID -eq 0 ]] || { err "请以 root 运行"; exit 1; }
}

check_os() {
  [[ -r /etc/os-release ]] || { err "无法识别系统"; exit 1; }
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_DESC="${PRETTY_NAME:-$ID}"
  if ((IS_ALPINE)); then
    has_openrc || { err "Alpine 需要 OpenRC（apk add openrc）"; exit 1; }
    alpine_base || exit 1
  else
    case "${ID:-}:${VERSION_ID:-}" in
      debian:12|debian:13|ubuntu:24.04|ubuntu:26.04) ;;
      *)
        if [[ "${ID:-} ${ID_LIKE:-}" == *debian* || "${ID:-} ${ID_LIKE:-}" == *ubuntu* ]]; then
          warn "当前系统 $OS_DESC 未经测试，功能大概率可用"
          confirm "继续？" N || exit 1
        else
          err "仅支持 Debian / Ubuntu 系与 Alpine（当前：$OS_DESC）"; exit 1
        fi ;;
    esac
  fi
  if ! command -v sshd >/dev/null && [[ ! -x /usr/sbin/sshd ]]; then
    if ((IS_ALPINE)); then
      err "未安装 OpenSSH 服务端（本脚本只管理 OpenSSH）。若当前用 dropbear，请在控制台执行："
      echo "      apk add openssh && rc-update add sshd default && rc-service sshd start"
      echo "      确认 OpenSSH 能登录后再：rc-update del dropbear; rc-service dropbear stop"
    else
      err "未安装 openssh-server"
    fi
    exit 1
  fi
  mkdir -p "$BACKUP_DIR" /run/sshd /usr/local/sbin /usr/local/bin
  chmod 700 "$STATE_DIR"
}

# Alpine 自带 busybox 工具功能不全（date -d、df -x、ps --sort、ss 等），首次运行补齐 GNU 版本
readonly ALPINE_BASE=(bash coreutils findutils grep sed iproute2 procps util-linux curl ca-certificates
  tzdata openssl)
alpine_base() {
  local p need=() have
  have=" $(apk info -e "${ALPINE_BASE[@]}" 2>/dev/null | tr '\n' ' ') "
  for p in "${ALPINE_BASE[@]}"; do [[ $have == *" $p "* ]] || need+=("$p"); done
  ((${#need[@]})) || return 0
  info "Alpine：安装基础工具 ${need[*]} ..."
  apk add --no-cache -q "${need[@]}" >/dev/null ||
    { err "apk 安装失败（检查 /etc/apk/repositories 与网络）"; return 1; }
  hash -r
}

# Alpine 的 community 仓库（ufw、certbot 等在里面）在很多 VPS 镜像里默认注释掉
apk_enable_community() {
  local f=/etc/apk/repositories main
  grep -Eq '^[[:space:]]*[^#].*/community[[:space:]]*$' "$f" 2>/dev/null && return 0
  if grep -Eq '^[[:space:]]*#.*/v[0-9.]+/community[[:space:]]*$|^[[:space:]]*#.*/edge/community[[:space:]]*$' "$f"; then
    main=$(grep -E '^[[:space:]]*[^#].*/main[[:space:]]*$' "$f" | head -n1 | grep -o '/v[0-9.]*/\|/edge/')
    # 只取消注释与 main 同版本的那一行
    sed -i -E "s|^[[:space:]]*#[[:space:]]*(.*${main:-/v}.*community[[:space:]]*)$|\1|" "$f"
  fi
  if ! grep -Eq '^[[:space:]]*[^#].*/community[[:space:]]*$' "$f"; then
    main=$(grep -E '^[[:space:]]*[^#].*/main[[:space:]]*$' "$f" | head -n1)
    [[ -n $main ]] || return 1
    echo "${main%/main}/community" >>"$f"
  fi
  info "已启用 Alpine community 仓库"
  APT_UPDATED=0
}

# pkg_install 包名...：按 Debian 包名写，Alpine 上自动换名 / 跳过不需要的
pkg_install() {
  local pkgs=() p
  if ((IS_ALPINE)); then
    for p in "$@"; do
      case $p in
        python3-systemd|unattended-upgrades) continue ;;
        sqlite3) p=sqlite ;;
        systemd-timesyncd) p=chrony ;;
        qrencode) p=libqrencode-tools ;;
      esac
      apk info -e "$p" &>/dev/null || pkgs+=("$p")
    done
    ((${#pkgs[@]})) || return 0
    if ((!APT_UPDATED)); then
      apk_enable_community
      apk update -q &>/dev/null || { err "apk update 失败"; return 1; }
      APT_UPDATED=1
    fi
    info "安装：${pkgs[*]}"
    apk add -q "${pkgs[@]}" >/dev/null || { err "安装 ${pkgs[*]} 失败"; return 1; }
    hash -r
    return 0
  fi
  for p in "$@"; do dpkg -s "$p" &>/dev/null || pkgs+=("$p"); done
  ((${#pkgs[@]})) || return 0
  if ((!APT_UPDATED)); then
    info "apt-get update ..."
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || { err "apt-get update 失败"; return 1; }
    APT_UPDATED=1
  fi
  info "安装：${pkgs[*]}"
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkgs[@]}" >/dev/null ||
    { err "安装 ${pkgs[*]} 失败"; return 1; }
}

has_systemd() { [[ -d /run/systemd/system ]]; }
has_openrc() { command -v openrc-run >/dev/null 2>&1 || [[ -x /sbin/openrc-run ]]; }
# 能托管常驻服务（systemd 或 Alpine OpenRC）
has_init() { has_systemd || { ((IS_ALPINE)) && has_openrc; }; }

# 容器虚拟化（LXC / OpenVZ / Docker）
in_container() {
  if command -v systemd-detect-virt >/dev/null; then systemd-detect-virt -cq 2>/dev/null; return; fi
  [[ -f /.dockerenv || -f /run/.containerenv ]] && return 0
  [[ -d /proc/vz && ! -d /proc/bc ]] && return 0
  tr '\0' '\n' </proc/1/environ 2>/dev/null | grep -q '^container='
}

