# ---------- 1. 修改 SSH 端口 ----------
change_ssh_port() {
  title "修改 SSH 端口"
  local cur new old
  cur=$(ssh_ports | paste -sd' ')
  info "当前端口：${cur:-未知}"
  while :; do
    read -rp "新端口（1024-65535，回车随机生成）: " new
    if [[ -z $new ]]; then
      new=$(shuf -i 20000-60999 -n1)
      port_used_by_other "$new" && continue
      info "随机端口：$new"
    fi
    [[ $new =~ ^[0-9]+$ ]] && ((new >= 1 && new <= 65535)) || { err "无效端口"; continue; }
    ((new < 1024 && new != 22)) && { confirm "$new 是特权端口，确定使用？" N || continue; }
    port_used_by_other "$new" && { err "端口 $new 已被其它进程占用"; continue; }
    break
  done
  [[ " $cur " == *" $new "* && $cur != *" "* ]] && { info "端口未变化"; return; }

  txn_begin
  comment_foreign_ports
  set_opt Port "$new"
  fw_allow_port "$new"
  warn "如果使用云厂商安全组 / 面板防火墙，请先在控制台放行 TCP $new"
  if txn_apply 1; then
    f2b_sync_port
    for old in $cur; do
      [[ $old != "$new" ]] || continue
      if (ufw_active || firewalld_active) && confirm "从防火墙删除旧端口 $old 的放行规则？" Y; then
        fw_remove_port "$old"
      fi
    done
  fi
}

# ---------- 2/3. 公钥 ----------
# 可用于 root 登录的公钥数：带 command= 的受限公钥（如 cloud-init 写的「Please login as ubuntu」）不算
keys_count_text() {
  local n=0
  [[ -n $1 ]] && n=$(grep -v 'command=' <<<"$1" | ssh-keygen -lf /dev/stdin 2>/dev/null | wc -l)
  echo "${n:-0}"
}
key_count() { keys_count_text "$(cat "$AUTH_KEYS" 2>/dev/null)"; }
# 去掉公钥行前面的选项（no-port-forwarding,command="..." 等），只留「类型 公钥 注释」
key_strip_opts() { sed -E 's/^.*[[:space:]]((ssh-[a-z0-9]+|ecdsa-sha2-[^[:space:]]+|sk-[^[:space:]]+)[[:space:]]+AAAA)/\1/'; }

fix_ssh_perms() {
  install -d -m 700 -o root -g root /root/.ssh
  touch "$AUTH_KEYS"
  chmod 600 "$AUTH_KEYS"; chown root:root "$AUTH_KEYS"
}

# 读入若干行，校验并追加；返回新增数量（stdout）
append_keys() {
  local added=0 line tmp blob
  tmp=$(mktemp)
  fix_ssh_perms
  # 保证文件末尾有换行
  [[ -s $AUTH_KEYS && $(tail -c1 "$AUTH_KEYS" | od -An -c | tr -d ' ') != '\n' ]] && echo >>"$AUTH_KEYS"
  while IFS= read -r line; do
    line=$(sed -E 's/^[[:space:]]+|[[:space:]]+$//g; s/\r$//' <<<"$line")
    [[ -z $line || $line == \#* ]] && continue
    if [[ $line == *"PRIVATE KEY"* ]]; then
      err "检测到私钥！请只粘贴 .pub 公钥，已忽略。私钥已暴露，建议重新生成" >&2; continue
    fi
    printf '%s\n' "$line" >"$tmp"
    if ! ssh-keygen -lf "$tmp" &>/dev/null; then
      err "无效公钥，已忽略：${line:0:40}..." >&2; continue
    fi
    blob=$(awk '{for(i=1;i<=NF;i++) if($i ~ /^(ssh-|ecdsa-|sk-)/){print $(i+1); exit}}' <<<"$line")
    if [[ -n $blob ]] && grep -v 'command=' "$AUTH_KEYS" 2>/dev/null | grep -qF "$blob"; then
      warn "已存在，跳过：$(ssh-keygen -lf "$tmp" | awk '{print $2, $NF}')" >&2; continue
    fi
    # 同一把钥匙只以 command= 受限形式存在（cloud-init）：删掉受限行，换成可用的
    if [[ -n $blob ]] && grep -F "$blob" "$AUTH_KEYS" 2>/dev/null | grep -q 'command='; then
      local kept
      kept=$(awk -v b="$blob" 'index($0, b) && /command=/ {next} {print}' "$AUTH_KEYS")
      printf '%s\n' "$kept" | sed '/^$/d' >"$AUTH_KEYS"
      warn "替换了该公钥的受限条目（command=，只能提示登录别的用户）" >&2
    fi
    printf '%s\n' "$line" >>"$AUTH_KEYS"
    ok "已添加：$(ssh-keygen -lf "$tmp")" >&2
    added=$((added + 1))
  done
  rm -f "$tmp"
  echo "$added"
}

add_pubkeys() {
  title "添加公钥"
  ui_item 1 "粘贴公钥（可多行）"
  ui_item 2 "从 GitHub 用户导入（https://github.com/<用户名>.keys）"
  local c n=0 u keys
  ui_prompt c "选择 [1]"
  case ${c:-1} in
    1)
      info "粘贴公钥，每行一个（ssh-ed25519 / ssh-rsa / ecdsa-...），输入空行结束："
      local buf="" line
      while IFS= read -r line && [[ -n $line ]]; do buf+="$line"$'\n'; done
      n=$(append_keys <<<"$buf") ;;
    2)
      read -rp "GitHub 用户名: " u
      [[ $u =~ ^[A-Za-z0-9-]{1,39}$ ]] || { err "用户名不合法"; return 1; }
      if command -v curl >/dev/null; then keys=$(curl -fsSL --max-time 15 "https://github.com/$u.keys")
      elif command -v wget >/dev/null; then keys=$(wget -qO- --timeout=15 "https://github.com/$u.keys")
      else pkg_install curl && keys=$(curl -fsSL --max-time 15 "https://github.com/$u.keys"); fi
      [[ -n ${keys:-} ]] || { err "获取失败或该用户没有公钥"; return 1; }
      n=$(append_keys <<<"$keys") ;;
    *) return 1 ;;
  esac
  info "本次新增 $n 个，当前共 $(key_count) 个有效公钥"
  [[ $(sshd_get pubkeyauthentication) == yes ]] || {
    txn_begin; set_opt PubkeyAuthentication yes; txn_apply 0; }
  ((n > 0))
}

manage_keys() {
  title "管理已有公钥（$AUTH_KEYS）"
  [[ -s $AUTH_KEYS ]] || { warn "没有公钥"; return; }
  local lines=() i n tmp fp
  tmp=$(mktemp)
  mapfile -t lines < <(grep -nEv '^[[:space:]]*(#|$)' "$AUTH_KEYS")
  for i in "${!lines[@]}"; do
    printf '%s\n' "${lines[$i]#*:}" >"$tmp"
    fp=$(ssh-keygen -lf "$tmp" 2>/dev/null || echo "（无法解析）")
    ui_item $((i + 1)) "$fp"
  done
  rm -f "$tmp"
  read -rp "输入要删除的编号（空格分隔，回车返回）: " n
  [[ -n $n ]] || return
  local del=() k
  for k in $n; do
    [[ $k =~ ^[0-9]+$ ]] && ((k >= 1 && k <= ${#lines[@]})) || { err "忽略无效编号 $k"; continue; }
    del+=("${lines[$((k - 1))]%%:*}d")
  done
  ((${#del[@]})) || return
  local remain=$(( ${#lines[@]} - ${#del[@]} ))
  if ((remain < 1)) && [[ $(sshd_get passwordauthentication) == no ]]; then
    err "密码登录已关闭，不能删除全部公钥（会彻底锁死）"; return 1
  fi
  confirm "确认删除 ${#del[@]} 个公钥？" N || return
  cp -p "$AUTH_KEYS" "$STATE_DIR/authorized_keys.$(date +%Y%m%d-%H%M%S)"
  sed -i "$(IFS=';'; echo "${del[*]}")" "$AUTH_KEYS"
  ok "已删除，剩余 $(key_count) 个（原文件已备份到 $STATE_DIR）"
}

# ---------- 4/5. 密码登录 ----------
stage_disable_password() {
  set_opt PubkeyAuthentication yes
  set_opt PasswordAuthentication no
  set_opt KbdInteractiveAuthentication no
  set_opt PermitEmptyPasswords no
  set_opt PermitRootLogin prohibit-password
}

disable_password_login() {
  title "关闭密码登录"
  local akf
  akf=$(sshd_get authorizedkeysfile)
  [[ $akf == *".ssh/authorized_keys"* ]] || warn "AuthorizedKeysFile 被改为：$akf，请确认公钥位置"
  if (($(key_count) == 0)); then
    err "root 没有任何有效公钥，关闭密码登录会锁死服务器"
    confirm "现在添加公钥？" Y && add_pubkeys || return 1
    (($(key_count) > 0)) || return 1
  fi
  info "root 当前有 $(key_count) 个公钥"
  txn_begin
  stage_disable_password
  txn_apply 1
}

enable_password_login() {
  title "重新开启密码登录"
  warn "开启后务必确保 root 密码足够强，并建议配合 Fail2ban"
  confirm "确定开启 root 密码登录？" N || return
  txn_begin
  set_opt PasswordAuthentication yes
  set_opt KbdInteractiveAuthentication no
  set_opt PermitRootLogin yes
  txn_apply 1
}

# ---------- 6. SSH 加固 ----------
stage_ssh_hardening() {
  set_opt MaxAuthTries 4
  set_opt LoginGraceTime 30
  set_opt MaxStartups 10:30:60
  set_opt MaxSessions 10
  set_opt ClientAliveInterval 300
  set_opt ClientAliveCountMax 2
  set_opt X11Forwarding no
  set_opt PermitEmptyPasswords no
  set_opt PermitUserEnvironment no
  set_opt LogLevel VERBOSE
  ((IS_ALPINE)) || set_opt DebianBanner no   # Debian 补丁专有选项，其它 OpenSSH 不认
  set_opt UseDNS no
  # 去掉 SHA1 MAC、64 位 UMAC 与 2048 位 DH；"-" 前缀为在默认列表上剔除，兼容各版本 OpenSSH
  set_opt MACs -umac-64-etm@openssh.com,umac-64@openssh.com,hmac-sha1-etm@openssh.com,hmac-sha1
  set_opt KexAlgorithms -diffie-hellman-group14-sha256,diffie-hellman-group14-sha1
  if ! "$(sshd_bin)" -t &>/dev/null; then
    del_opt MACs; del_opt KexAlgorithms
    warn "当前 OpenSSH 不支持算法剔除语法，已跳过算法调整"
  fi
  # 删除 3072 位以下的 DH 模数
  if [[ -f /etc/ssh/moduli ]]; then
    [[ -f $STATE_DIR/moduli.orig ]] || cp -p /etc/ssh/moduli "$STATE_DIR/moduli.orig"
    local tmp; tmp=$(mktemp)
    awk '$5 >= 3071' /etc/ssh/moduli >"$tmp"
    if [[ -s $tmp ]]; then cat "$tmp" >/etc/ssh/moduli; fi
    rm -f "$tmp"
  fi
}

ssh_hardening() {
  title "SSH 加固"
  cat <<'EOF'
  将设置：MaxAuthTries 4、LoginGraceTime 30s、MaxStartups 10:30:60、
          空闲 10 分钟断开（ClientAlive 300×2）、禁用 X11 转发、禁止空密码、
          LogLevel VERBOSE（记录登录所用公钥指纹）、隐藏 Debian 版本号（Debian 系）、UseDNS no、
          剔除 SHA1 MAC / 小 DH 组、删除 <3072 位 DH 模数
  提示：本地 ssh-agent 里超过 4 把钥匙可能报 Too many authentication failures，
        可在客户端用 IdentitiesOnly=yes + IdentityFile 指定
EOF
  confirm "应用？" Y || return
  txn_begin
  stage_ssh_hardening
  txn_apply 1
}

# ---------- 7. root 密码 ----------
change_root_password() {
  title "修改 root 密码"
  ui_item 1 "手动输入"
  ui_item 2 "随机生成 24 位强密码"
  local c p1 p2
  ui_prompt c "选择 [2]"
  case ${c:-2} in
    1)
      while :; do
        read -rp "新密码: " p1
        read -rp "再次输入: " p2
        [[ $p1 == "$p2" ]] || { err "两次不一致"; continue; }
        [[ -n $p1 ]] || { err "密码不能为空"; continue; }
        ((${#p1} >= 12)) || { warn "建议至少 12 位"; confirm "仍然使用该密码？" N || continue; }
        break
      done ;;
    2)
      p1=$(LC_ALL=C tr -dc 'A-Za-z0-9@#%+=_' </dev/urandom 2>/dev/null | head -c 24) ;;
    *) return ;;
  esac
  if printf 'root:%s\n' "$p1" | chpasswd; then
    ok "root 密码已修改"
    [[ ${c:-2} == 2 ]] && echo "    新密码：${C_W}$p1${C_0}    ← 请立即存入密码管理器，不会再次显示"
    [[ $(sshd_get passwordauthentication) == no ]] && info "SSH 密码登录已关闭，该密码用于 VNC/控制台救援登录"
  else
    err "修改失败"
  fi
  unset p1 p2
}

