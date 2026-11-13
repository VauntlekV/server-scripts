# ---------- sshd 配置读写 ----------
sshd_bin() { command -v sshd 2>/dev/null || echo /usr/sbin/sshd; }

# 有效配置（小写键）
sshd_get() { "$(sshd_bin)" -T 2>/dev/null | awk -v k="${1,,}" '$1==k{$1="";sub(/^ /,"");print;exit}'; }
ssh_ports() { "$(sshd_bin)" -T 2>/dev/null | awk '$1=="port"{print $2}' | sort -un; }

ensure_include() {
  mkdir -p "$SSHD_DIR"
  if ! grep -Eqi '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SSHD_CONFIG"; then
    sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' "$SSHD_CONFIG"
    info "已在 sshd_config 顶部加入 Include sshd_config.d/*.conf"
  fi
  if [[ ! -f $SSHD_DROPIN ]]; then
    cat >"$SSHD_DROPIN" <<'EOF'
# 由 v（server-harden） 管理。sshd 同名选项首次出现生效，本文件优先于 50-cloud-init.conf 等。
EOF
    chmod 644 "$SSHD_DROPIN"
  fi
}

set_opt() {
  local key=$1 val=$2
  ensure_include
  if grep -Eqi "^[[:space:]]*${key}[[:space:]]" "$SSHD_DROPIN"; then
    sed -i -E "s|^[[:space:]]*${key}[[:space:]].*|${key} ${val}|I" "$SSHD_DROPIN"
  else
    echo "$key $val" >>"$SSHD_DROPIN"
  fi
}

del_opt() { [[ -f $SSHD_DROPIN ]] && sed -i -E "/^[[:space:]]*$1[[:space:]]/Id" "$SSHD_DROPIN"; }

# Port 是可累加选项，其它文件里的 Port 也会生效，需注释掉
comment_foreign_ports() {
  local f
  for f in "$SSHD_CONFIG" "$SSHD_DIR"/*.conf; do
    [[ -f $f && $f != "$SSHD_DROPIN" ]] || continue
    if grep -Eqi '^[[:space:]]*Port[[:space:]]' "$f"; then
      sed -i -E 's/^([[:space:]]*Port[[:space:]])/# server-harden: \1/I' "$f"
      info "已注释 $f 中的 Port 行"
    fi
  done
}

