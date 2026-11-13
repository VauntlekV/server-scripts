# ld_install_bin [tag]：不给 tag 装最新正式版
ld_install_bin() {
  local want=${1:-} arch rel tag asset url sha tmp new cur=""
  arch=$(ld_arch) || { err "sing-box 不支持该架构：$(uname -m)"; return 1; }
  pkg_install curl jq || return 1
  rel=$(curl -fsSL --max-time 20 "https://api.github.com/repos/$LD_REPO/releases/${want:+tags/}${want:-latest}")
  [[ -n $rel ]] || { err "获取版本信息失败（GitHub API）"; return 1; }
  tag=$(jq -r .tag_name <<<"$rel")
  # Alpine 用 musl 静态版（1.14 起普通版依赖 glibc）；旧版本没有 musl 包时退回普通版
  local cand=("sing-box-${tag#v}-linux-$arch.tar.gz")
  ((IS_ALPINE)) && cand=("sing-box-${tag#v}-linux-$arch-musl.tar.gz" "${cand[@]}")
  for asset in "${cand[@]}"; do
    url=$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .browser_download_url' <<<"$rel")
    [[ -n $url ]] && break
  done
  sha=$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .digest // empty' <<<"$rel")
  [[ -n $url ]] || { err "$tag 中没有 $asset"; return 1; }
  if ld_installed; then
    cur=$(ld_version)
    info "当前 sing-box $cur，目标 $tag"
    [[ $cur == "${tag#v}" ]] && { confirm "已是该版本，仍要重新安装？" N || return 0; }
  fi
  # 安装包约 32M、二进制约 90M：临时目录放 /var/tmp（小内存机器的 /tmp 可能在内存里），只解出 sing-box
  tmp=$(mktemp -d -p /var/tmp 2>/dev/null || mktemp -d)
  if (($(df -Pm "$tmp" | awk 'NR==2{print $4}') < 160)); then
    err "临时目录所在分区剩余空间不足 160M"; rm -rf "$tmp"; return 1
  fi
  info "下载 sing-box $tag ..."
  if ! curl -fsSL --retry 3 --max-time 300 -o "$tmp/pkg" "$url"; then
    err "下载失败"; rm -rf "$tmp"; return 1
  fi
  if [[ $sha == sha256:* ]]; then
    if ! sha256sum -c --quiet - <<<"${sha#sha256:}  $tmp/pkg"; then
      err "SHA256 校验失败"; rm -rf "$tmp"; return 1
    fi
    ok "SHA256 校验通过"
  else
    warn "GitHub 未提供该文件的校验值（较早的版本常见）"
    confirm "仍然安装？" N || { rm -rf "$tmp"; return 1; }
  fi
  new=$tmp/sing-box
  tar -xzOf "$tmp/pkg" "${asset%.tar.gz}/sing-box" >"$new" 2>/dev/null
  rm -f "$tmp/pkg"
  chmod 755 "$new"
  "$new" version &>/dev/null || { err "解压失败或二进制无法运行"; rm -rf "$tmp"; return 1; }

  # 已有配置时先用新二进制校验，不兼容就不替换
  if [[ -s $LD_JSON ]] && ! ld_test "$new" "$LD_JSON"; then
    err "sing-box $tag 无法加载当前配置（版本过旧或配置格式已变），未替换，仍为 ${cur:-旧版}"
    rm -rf "$tmp"; return 1
  fi
  # 同一分区内 mv 是原子替换，不多占一份空间；替换运行中的二进制也不会 Text file busy
  mv -f "$new" "$LD_BIN" || { err "安装失败"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
  ok "已安装 sing-box $(ld_version)"
}

# 列出最近的正式版供选择，装指定版本（回退）
ld_pick_version() {
  ld_ready || return 1
  local tags v
  pkg_install curl jq || return 1
  mapfile -t tags < <(curl -fsSL --max-time 20 "https://api.github.com/repos/$LD_REPO/releases?per_page=40" |
    jq -r '.[] | select(.prerelease | not) | .tag_name' | head -n 10)
  ((${#tags[@]})) || { err "获取版本列表失败（GitHub API）"; return 1; }
  title "sing-box 版本（当前 $(ld_version)）"
  for v in "${!tags[@]}"; do echo "  $((v + 1))) ${tags[v]}"; done
  read -rp "选择编号或直接输入 tag（回车返回）: " v
  [[ -n $v ]] || return
  if [[ $v =~ ^[0-9]+$ ]]; then
    ((v >= 1 && v <= ${#tags[@]})) || { err "编号无效"; return 1; }
    v=${tags[v-1]}
  fi
  [[ $v =~ ^v?[0-9][0-9A-Za-z.+-]*$ ]] || { err "tag 格式不对"; return 1; }
  [[ $v == v* ]] || v="v$v"
  ld_install_bin "$v" && ld_apply
}

