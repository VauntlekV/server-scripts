#!/usr/bin/env bash
# shellcheck disable=SC2034  # 设置的变量由 source 进来的被测函数读取
# 由 tests/run.sh 调用：bash tests/cases.sh <测试用 v-core.sh>，每个用例输出一行「PASS|FAIL|SKIP<TAB>名称<TAB>说明」
set -uo pipefail
V_CORE_NO_MAIN=1
# shellcheck disable=SC1090
source "$1"
set +e
# 安全阀：路径改写没生效（比如常量换了写法）时直接退出，绝不碰本机的 /etc/landing 等真实目录
if [[ -z ${TEST_TMP:-} || $LD_DIR != "$TEST_TMP"/* || $STATE_DIR != "$TEST_TMP"/* || $SSHD_CONFIG != "$TEST_TMP"/* || $SSHD_DIR != "$TEST_TMP"/* ]]; then
  printf 'FAIL\t测试路径没有改写到临时目录（LD_DIR=%s STATE_DIR=%s），已中止\t\n' "$LD_DIR" "$STATE_DIR"
  exit 1
fi
for path in "$BBR_FILE" "$CWND_SCRIPT" "$CWND_UNIT_FILE" "$CWND_LOCALD" "$CWND_NETWORKD_DIR"; do
  if [[ $path != "$TEST_TMP"/* ]]; then
    printf 'FAIL\tBBR 测试路径没有改写到临时目录（%s），已中止\t\n' "$path"
    exit 1
  fi
done

T() { printf 'PASS\t%s\t\n' "$1"; }
F() { printf 'FAIL\t%s\t%s\n' "$1" "${2//$'\n'/\\n}"; }
S() { printf 'SKIP\t%s\t\n' "$1"; }
# eq 名称 期望 实际（多行输出用 $(...; echo .) 保留结尾换行，期望值也带上 .）
eq() { if [[ $2 == "$3" ]]; then T "$1"; else F "$1" "期望：$2"$'\n'"实际：$3"; fi; }

# ---------- 模板渲染
tpl_t1() { printf 'a=@@A@@\n@@OPT@@\nb\n@@LAST@@\n'; }
eq "tpl_render：替换、空值整行删除（含最后一行）" $'a=1\nb\n.' "$(tpl_render t1 A=1 OPT= LAST=; echo .)" 2>/dev/null
eq "tpl_render：多行值、特殊字符原样" $'a=x & y\\z\nl1\nl2\nb\nend\n.' \
  "$(tpl_render t1 A='x & y\z' OPT=$'l1\nl2' LAST=end; echo .)"
tpl_t2() { printf '@@FIRST@@\nx\n'; }
eq "tpl_render：第一行占位符为空也删" $'x\n.' "$(tpl_render t2 FIRST=; echo .)"
out=$(tpl_render t1 A=1 OPT= 2>&1) && F "tpl_render：漏填占位符报错" "没有报错" ||
  { [[ $out == *"模板 t1 "*"@@LAST@@"* ]] && T "tpl_render：漏填占位符报错（报出模板名和占位符）" ||
    F "tpl_render：漏填占位符报错（报出模板名和占位符）" "$out"; }
tpl_t3() { printf 'a\n@@E@@\n@@E@@\nb=@@V@@\n'; }
eq "tpl_render：相邻两行空占位符都删" $'a\nb=1\n.' "$(tpl_render t3 E= V=1; echo .)"
eq "tpl_render：值里的 @@X@@ 不再被替换" $'a\nb=@@E@@\n.' "$(tpl_render t3 E= V=@@E@@; echo .)"
out=$(tpl_render no_such 2>&1) && F "tpl_render：模板不存在报错" "没有报错" ||
  { [[ $out == *"没有模板：no_such"* && $out != *"command not found"* ]] && T "tpl_render：模板不存在报错" ||
    F "tpl_render：模板不存在报错" "$out"; }
f=$TEST_TMP/unit.test
echo old >"$f"
tpl_write "$f" tpl_render no_such 2>/dev/null
eq "tpl_write：渲染失败不改原文件" "old" "$(<"$f")"
tpl_write "$f" tpl_render t1 A=1 OPT= LAST=
eq "tpl_write：正常写入" $'a=1\nb\n.' "$(cat "$f"; echo .)"

for marker in '# 由 vkit 生成' '# 由 vkit 安装（3x-ui）' '# 由 v（server-harden） 生成'; do
  printf '%s\n' "$marker" >"$f"
  svc_managed_by_vkit "$f" && T "识别服务所有权标记 $marker" || F "识别服务所有权标记 $marker" "应识别为 vkit 管理"
done
printf '%s\n' 'Description=Run vkit from a custom service' >"$f"
svc_managed_by_vkit "$f" && F "第三方服务不归 vkit 管理" "误认所有权" || T "第三方服务不归 vkit 管理"

# ---------- 校验
for v in 1.2.3.4 10.0.0.0/8 2001:db8::1 ::1; do valid_ip "$v" && T "valid_ip $v" || F "valid_ip $v" "应为合法"; done
for v in example.com a.b.example.co; do valid_domain "$v" && T "valid_domain $v" || F "valid_domain $v" "应为合法"; done
for v in "exa mple.com" "-a.com" localhost; do valid_domain "$v" && F "valid_domain '$v'" "应为非法" || T "valid_domain '$v' 拒绝"; done
for v in 1 443 65535; do ld_valid_port "$v" && T "端口 $v" || F "端口 $v" "应为合法"; done
for v in 0 65536 abc ""; do ld_valid_port "$v" && F "端口 '$v'" "应为非法" || T "端口 '$v' 拒绝"; done

# ---------- ss:// 解析
ld_load /dev/null
key=dm2veys0uHUBF/8EBh/u2Q==
ld_parse_ss "ss://2022-blake3-aes-128-gcm:$(ld_urlenc "$key")@1.2.3.4:8388#%E8%90%BD%E5%9C%B0"
eq "ss:// SIP002 明文" "2022-blake3-aes-128-gcm|$key|1.2.3.4|8388|落地" "$LD_UP_METHOD|$LD_UP_KEY|$LD_UP_ADDR|$LD_UP_PORT|$LD_UP_NAME"
ld_parse_ss "ss://$(printf '%s' "2022-blake3-aes-128-gcm:$key" | base64 -w0 | tr '+/' '-_' | tr -d '=')@[2001:db8::1]:443/?plugin=x#n"
eq "ss:// base64url + IPv6 + 查询串" "2022-blake3-aes-128-gcm|$key|2001:db8::1|443" "$LD_UP_METHOD|$LD_UP_KEY|$LD_UP_ADDR|$LD_UP_PORT"
ld_parse_ss "ss://$(printf '%s' 'aes-128-gcm:pw@example.com:443' | base64 -w0)#old"
eq "ss:// 旧式整段 base64" "aes-128-gcm|pw|example.com|443" "$LD_UP_METHOD|$LD_UP_KEY|$LD_UP_ADDR|$LD_UP_PORT"
for bad in "vless://x@1.2.3.4:1" "ss://garbage" "ss://bWV0aG9kOnB3@1.2.3.4:99999"; do
  ld_parse_ss "$bad" && F "ss:// 拒绝 $bad" "应拒绝" || T "ss:// 拒绝 $bad"
done

# ---------- UFW 按监听端口同步
eq "UFW 状态：IPv4 / IPv6 旧规则备注显示为 vkit" \
  $'status numbered\n[ 1] 22/tcp ALLOW IN Anywhere # SSH (vkit)\n[ 2] 22/tcp (v6) ALLOW IN Anywhere (v6) # SSH (vkit)\n[ 3] 443 ALLOW IN Anywhere # HTTPS' \
  "$(ufw() { printf '%s %s\n' "$1" "$2"; printf '%s\n' \
    '[ 1] 22/tcp ALLOW IN Anywhere # SSH (server-harden)' \
    '[ 2] 22/tcp (v6) ALLOW IN Anywhere (v6) # SSH (server-harden)' \
    '[ 3] 443 ALLOW IN Anywhere # HTTPS'; }; ufw_show_status numbered)"
ss_out='tcp   LISTEN 0      4096               *:443              *:*    users:(("xray-linux-amd6",pid=11,fd=3))
tcp   LISTEN 0      511          0.0.0.0:80         0.0.0.0:*    users:(("nginx",pid=12,fd=6))
tcp   LISTEN 0      511             [::]:80            [::]:*    users:(("nginx",pid=12,fd=7))
tcp   LISTEN 0      511          0.0.0.0:28443      0.0.0.0:*    users:(("nginx",pid=12,fd=8))
tcp   LISTEN 0      128          0.0.0.0:22         0.0.0.0:*    users:(("sshd",pid=1,fd=3))
tcp   LISTEN 0      4096       127.0.0.1:2053       0.0.0.0:*    users:(("x-ui",pid=9,fd=8))
tcp   LISTEN 0      4096               *:2096             *:*    users:(("x-ui",pid=9,fd=9))
tcp   LISTEN 0      4096               *:9999             *:*    users:(("x-ui",pid=9,fd=10))
tcp   LISTEN 0      4096           [::1]:62789          [::]:*    users:(("xray-linux-amd6",pid=11,fd=4))
tcp   LISTEN 0      4096               *:30001            *:*    users:(("sing-box",pid=20,fd=3))
udp   UNCONN 0      0                  *:30001            *:*    users:(("sing-box",pid=20,fd=4))
udp   UNCONN 0      0                  *:40004            *:*    users:(("sing-box",pid=20,fd=5))
udp   UNCONN 0      0                  *:45678            *:*    users:(("sing-box",pid=20,fd=6))
udp   UNCONN 0      0                  *:51820            *:*
udp   UNCONN 0      0      127.0.0.53%lo:53           0.0.0.0:*    users:(("systemd-resolve",pid=5,fd=13))
udp   UNCONN 0      0      0.0.0.0%eth0:68           0.0.0.0:*    users:(("systemd-network",pid=4,fd=15))
udp   UNCONN 0      0    [fe80::1%eth0]:546            [::]:*    users:(("systemd-network",pid=4,fd=16))
tcp   LISTEN 0      4096         0.0.0.0:111        0.0.0.0:*    users:(("rpcbind",pid=3,fd=4),("systemd",pid=1,fd=40))
tcp   LISTEN 0      4096         0.0.0.0:3306       0.0.0.0:*    users:(("mariadbd",pid=30,fd=20))
tcp   LISTEN 0      4096       10.144.0.1:8080      0.0.0.0:*    users:(("python3",pid=31,fd=3))'
eq "ufw_parse_ss：去掉回环、链路本地、跳过的地址，同端口只留一行" \
  "$(printf '%s\t%s\t%s\n' tcp 443 xray-linux-amd6 tcp 80 nginx tcp 28443 nginx tcp 22 sshd tcp 2096 x-ui tcp 9999 x-ui \
    tcp 30001 sing-box udp 30001 sing-box udp 40004 sing-box udp 45678 sing-box udp 51820 '?' udp 68 systemd-network \
    tcp 111 rpcbind tcp 3306 mariadbd)" \
  "$(ufw_parse_ss "10.144.0.1 1.1.1.1" <<<"$ss_out")"
added="Added user rules (see 'ufw status' for running firewall):
ufw allow 22/tcp comment 'SSH (vkit)'
ufw allow 80/tcp comment 'HTTP (vkit)'
ufw allow 443
ufw allow 8443/tcp
ufw allow 30001/tcp comment 'Landing proxy (vkit)'
ufw allow 50000:50100/udp
ufw allow from 203.0.113.0/24 to any port 7000 proto tcp comment 'Landing proxy (vkit)'
ufw allow from 198.51.100.1 to any port 3306 proto tcp
ufw limit 2222/tcp
ufw deny 9999
ufw allow in on easytier comment 'EasyTier (vkit)'
ufw allow OpenSSH
ufw route allow proto tcp from any to any port 8080
ufw allow out 53
ufw allow from 192.0.2.9
ufw allow 1000,2000/tcp"
eq "ufw_parse_rules：只取目标端口入站规则" \
  "$(printf '%s\t%s\t%s\t%s\t%s\n' allow 22 tcp 'allow 22/tcp' 'SSH (vkit)' allow 80 tcp 'allow 80/tcp' 'HTTP (vkit)' \
    allow 443 any 'allow 443' '' allow 8443 tcp 'allow 8443/tcp' '' allow 30001 tcp 'allow 30001/tcp' 'Landing proxy (vkit)' \
    allow 50000:50100 udp 'allow 50000:50100/udp' '' \
    allow 7000 tcp 'allow from 203.0.113.0/24 to any port 7000 proto tcp' 'Landing proxy (vkit)' \
    allow 3306 tcp 'allow from 198.51.100.1 to any port 3306 proto tcp' '' limit 2222 tcp 'limit 2222/tcp' '' \
    deny 9999 any 'deny 9999' '' allow 1000,2000 tcp 'allow 1000,2000/tcp' '')" \
  "$(ufw_parse_rules <<<"$added")"
ufw_parse_ss "10.144.0.1" <<<"$ss_out" >"$TEST_TMP/listen"
ufw_parse_rules <<<"$added" >"$TEST_TMP/rules"
eq "ufw_sync_plan：放行在用端口、删除无服务的放行规则" \
  "$(printf '%s\t%s\t%s\n' del 'allow 8443/tcp' '' del 'allow 50000:50100/udp' '' \
    del 'allow from 203.0.113.0/24 to any port 7000 proto tcp' 'Landing proxy (vkit)' del 'allow 1000,2000/tcp' '' \
    add 28443/tcp nginx add 2096/tcp x-ui add 30001/udp sing-box add 40004/udp sing-box add 51820/udp '?')" \
  "$(ufw_sync_plan "$TEST_TMP/listen" "$TEST_TMP/rules" "80 443 22" "40004 51820" 32768 60999 2096)"
: >"$TEST_TMP/empty"
eq "ufw_sync_plan：没有规则时只放行" "add	22/tcp	sshd" \
  "$(ufw_sync_plan <(printf 'tcp\t22\tsshd\n') "$TEST_TMP/empty" "22" "" 32768 60999 "")"
eq "ufw_sync_plan：没有监听时不删 80 / 443 / SSH" "del	allow 8443/tcp	" \
  "$(ufw_sync_plan "$TEST_TMP/empty" <(printf 'allow\t80\ttcp\tallow 80/tcp\t\nallow\t443\tany\tallow 443\t\nallow\t22\ttcp\tallow 22/tcp\t\nallow\t8443\ttcp\tallow 8443/tcp\t\n') "80 443 22" "" 32768 60999 "")"

# ---------- 菜单注册表
nums=() flags=() bad=""
while IFS='|' read -r num flag fn label help; do
  [[ $num == @* ]] && continue
  [[ -n $num ]] && nums+=("$num")
  [[ -n $flag ]] && flags+=("$flag")
  declare -F "$fn" >/dev/null || bad+=" $fn"
  [[ -n $label || -n $help ]] || bad+=" (${num:-$flag} 没有标题)"
done < <(menu_items)
eq "菜单：入口函数都存在" "" "$bad"
eq "菜单：编号不重复" "" "$(printf '%s\n' "${nums[@]}" | sort | uniq -d)"
eq "菜单：直达参数不重复" "" "$(printf '%s\n' "${flags[@]}" | sort | uniq -d)"
# 首页「直达参数」弹窗要和注册表一一对应（--reinstall-cancel 写在 --reinstall 的说明里）
eq "首页直达参数弹窗与菜单注册表一致" "$(printf '%s\n' "${flags[@]}" | sort | paste -sd' ')" \
  "$(sed -n '/<dl class="params">/,/<\/dl>/p' public/index.html | grep -oE '<(dt|code)>--[a-z0-9-]+' | sed 's/.*>//' | sort -u | paste -sd' ')"
eq "菜单：编号 1-28 连续" "$(seq 1 28 | paste -sd' ')" "$(printf '%s\n' "${nums[@]}" | sort -n | paste -sd' ')"
eq "menu_lookup 编号" "bbr_menu" "$(menu_lookup 16)"
eq "menu_lookup 参数" "cli_relay" "$(menu_lookup --relay)"
menu_lookup 99 >/dev/null && F "menu_lookup 未知编号" "应失败" || T "menu_lookup 未知编号"

# ---------- 主菜单排版
for pair in "abc:3" "修改 SSH 端口:13" "（安装）:8" "──:2" "v · x:5" "🎉ok:4"; do
  str_width "${pair%:*}"; eq "str_width ${pair%:*}" "${pair##*:}" "$REPLY"
done
bad=""
while IFS='|' read -r num flag fn label help; do
  [[ -n $num && $num != @* ]] || continue
  str_width "$label"; ((REPLY <= 22)) || bad+=" $num($REPLY)"
done < <(menu_items)
eq "菜单标题宽度 ≤ 22" "" "$bad"
for c in 120 80 60 40; do
  out=$(menu_render "$c" | sed 's/\x1b\[[0-9;]*m//g')
  over="" ends=()
  while IFS= read -r l; do
    str_width "$l"; ((REPLY <= c)) || over+=" $REPLY"
    # 每段分隔线结束的列：一列时应全部相同，两列时左右各一个
    m=$(sed 's/\(─\)\{1,\}/&\x01/g' <<<"$l") acc=""
    while [[ $m == *$'\x01'* ]]; do acc+=${m%%$'\x01'*}; m=${m#*$'\x01'}; str_width "$acc"; ends+=("$REPLY"); done
  done <<<"$out"
  cols_n=1; ((c >= 80)) && cols_n=2
  eq "菜单 ${c} 列：没有超宽的行" "" "$over"
  eq "菜单 ${c} 列：分组线右端对齐（${cols_n} 列）" "$cols_n" "$(printf '%s\n' "${ends[@]}" | sort -u | wc -l)"
  eq "菜单 ${c} 列：28 项都在" "28" "$(grep -oE '(^| )[0-9]{1,2}  [^ ]' <<<"$out" | wc -l)"
done

# ---------- 落地机：sing-box 配置、客户端输出、端口跳跃规则
# ld_fill 协议组合：固定测试数据
ld_fill() {
  ld_load /dev/null
  mem_mb() { echo 1024; }
  LD_SS=0 LD_VL=0 LD_AT=0 LD_HY=0 LD_V6=0
  LD_PORT=30001 LD_KEY=$key LD_VL_PORT=30002 LD_VL_UUID=b7b5da0c-45f8-4900-866d-ec20c6750024
  LD_VL_SNI=www.sony.jp LD_VL_PRIV=6Fq8Vf3yDvX8cL0k4G8YtR4Hs5oZ1nQmPq2rS7tU9Wg
  LD_VL_PBK=ZfLsKTCkuv64dNxfxwMZwj_IrbcGaqudh0ae6tUjEng LD_VL_SID=9776aaf33609b04f
  LD_AT_PORT=30003 LD_AT_PASS=atpass LD_HY_PORT=30004 LD_HY_PASS=hypass
  LD_ADDR=203.0.113.9 LD_CN=www.bing.com LD_NAME=test
  local c
  for c in $1; do
    case $c in
      ss) LD_SS=1 ;; vl) LD_VL=1 ;; at) LD_AT=1 ;; atr) LD_AT=1 LD_AT_REALITY=1 ;;
      hy) LD_HY=1 ;; hop) LD_HY=1 LD_HY_HOP=40000-40100 ;; v6) LD_V6=1 ;;
      up) LD_UP_ADDR=198.51.100.7 LD_UP_PORT=8388 LD_UP_METHOD=2022-blake3-aes-128-gcm LD_UP_KEY=$key ;;
      warp) LD_WARP=1 LD_WARP_PRIV=aGVsbG8gd29ybGQgdGhpcyBpcyAzMiBieXRlcyEhISE=
            LD_WARP_PEER=bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo= LD_WARP_EP=162.159.192.1 LD_WARP_PORT=2408
            LD_WARP_V4=172.16.0.2 LD_WARP_V6=2606:4700:110:8a36::1 LD_WARP_RES=12,34,56 ;;
    esac
  done
}

if [[ -n ${SB:-} && -x $SB ]]; then
  for combo in "ss" "vl" "at" "atr" "hy" "ss vl at hy" "vl atr hop v6" "vl hy up" "ss vl atr hop up" "vl warp" "vl hy warp v6"; do
    ld_fill "$combo"
    rm -f "$LD_CERT" "$LD_CERT_KEY"
    if ! ld_ensure_cert || ! ld_config >"$TEST_TMP/srv.json"; then F "sing-box 服务端配置 [$combo]" "生成失败"; continue; fi
    if out=$("$SB" check -c "$TEST_TMP/srv.json" 2>&1); then T "sing-box 服务端配置 [$combo]"; else F "sing-box 服务端配置 [$combo]" "$out"; fi
  done
  ld_fill "vl up"; ld_config >"$TEST_TMP/srv.json"
  eq "中转模式：final 走 upstream" "upstream|shadowsocks|198.51.100.7" \
    "$(jq -r '[.route.final, (.outbounds[] | select(.tag == "upstream") | .type, .server)] | join("|")' "$TEST_TMP/srv.json")"
  ld_fill "vl warp"; ld_config >"$TEST_TMP/srv.json"
  eq "WARP：final 走 warp，端点地址与 reserved" "warp|wireguard|172.16.0.2/32,2606:4700:110:8a36::1/128|12,34,56" \
    "$(jq -r '[.route.final, (.endpoints[0] | .type, (.address | join(",")), (.peers[0].reserved | map(tostring) | join(",")))] | join("|")' "$TEST_TMP/srv.json")"
  ld_fill "vl warp up"; ld_config >"$TEST_TMP/srv.json"
  eq "WARP + 中转：中转优先，不生成 WARP 端点" "upstream|0" "$(jq -r '"\(.route.final)|\(.endpoints | length)"' "$TEST_TMP/srv.json")"
  ld_fill "vl"; ld_config >"$TEST_TMP/srv.json"
  eq "未开 WARP：final 走 direct，无端点" "direct|0" "$(jq -r '"\(.route.final)|\(.endpoints | length)"' "$TEST_TMP/srv.json")"
  eq "直连：localhost 拦截、末尾解析后再拦内网" "reject|resolve,reject,reject" \
    "$(jq -r '.route.rules | "\((.[] | select(.domain_suffix == ["localhost"]) | .action))|\(.[-3:] | map(.action) | join(","))"' "$TEST_TMP/srv.json")"
  ld_fill "vl up"; ld_config >"$TEST_TMP/srv.json"
  eq "中转：不在本机解析（交给上游）" "0" "$(jq '[.route.rules[] | select(.action == "resolve")] | length' "$TEST_TMP/srv.json")"
  ld_fill "vl warp"; ld_config >"$TEST_TMP/srv.json"
  eq "WARP 默认出站：末尾不解析" "0" "$(jq '[.route.rules[] | select(.action == "resolve")] | length' "$TEST_TMP/srv.json")"
  ld_fill "vl atr"; ld_config >"$TEST_TMP/srv.json"
  eq "AnyTLS-Reality 与 VLESS 共用 Reality 配置" "true" \
    "$(jq '[.inbounds[] | .tls.reality] | (.[0] == .[1]) and (.[0].enabled == true)' "$TEST_TMP/srv.json")"
else
  S "sing-box 配置校验（没有 sing-box：设 SING_BOX=路径，或 ./tests/run.sh --fetch）"
fi

# 中转机 / 客户端共用的 ss:// 链接：SIP022 明文 userinfo，名称 = 前缀-ss，能被 v --relay 解析回来
ld_fill "ss"; LD_KEY='abc+/xyz=='; LD_NAME=Biglobe-Japan
eq "ss:// 链接：明文 userinfo + 前缀名称" \
  "ss://2022-blake3-aes-128-gcm:abc%2B%2Fxyz%3D%3D@203.0.113.9:${LD_PORT}#Biglobe-Japan-ss" "$(ld_ss_link)"
LD_UP_KEY="" LD_UP_PORT=""; ld_parse_ss "$(ld_ss_link)"
eq "ss:// 链接可被中转模式解析" "203.0.113.9|${LD_PORT}|abc+/xyz==" "$LD_UP_ADDR|$LD_UP_PORT|$LD_UP_KEY"

# Reality 目标：微软系域名禁用，其它不误伤
bad="" good=""
for d in www.microsoft.com learn.microsoft.com www.microsoftonline.com www.bing.com login.live.com www.office.com azure.com www.xbox.com; do
  ld_sni_banned "$d" || bad+=" $d"
done
for d in www.sony.jp www.chuo-u.ac.jp www.live.jp www.apple.com www.windowsforum.org; do
  ld_sni_banned "$d" && good+=" $d"
done
eq "微软系 Reality 目标被拒" "" "$bad"
eq "非微软域名不误伤" "" "$good"

# Reality 预设库：域名格式对、不含微软系、不重复
bad="" seen=" "
for d in "${LD_SNI_LONG[@]}" "${LD_SNI_US_WEST[@]}" "${LD_SNI_JP[@]}" "${LD_SNI_HK[@]}" "${LD_SNI_SG[@]}"; do
  { valid_domain "$d" && ! ld_sni_banned "$d" && [[ $seen != *" $d "* ]]; } || bad+=" $d"
  seen+="$d "
done
eq "Reality 预设库：域名有效、无微软系、无重复" "" "$bad"
# 地区判断：假的 Cloudflare trace
sni_region() { (L=$1 C=$2; curl() { printf 'fl=1\nloc=%s\ncolo=%s\n' "$L" "$C"; }; ld_sni_region); }
eq "Reality 地区：美西 / 美东 / 日本 / 韩国 / 香港 / 台湾 / 新加坡 / 马来西亚 / 德国" \
  "us-west||jp|jp|hk|hk|sg|sg|" \
  "$(sni_region US LAX)|$(sni_region US IAD)|$(sni_region JP NRT)|$(sni_region KR ICN)|$(sni_region HK HKG)|$(sni_region TW TPE)|$(sni_region SG SIN)|$(sni_region MY KUL)|$(sni_region DE FRA)"
eq "Reality 地区：trace 取不到时为空" "" "$( (curl() { return 7; }; ld_sni_region) )"
# 并发测速：只留可用的（H2 时要求协商到 HTTP/2），按延迟排序，同延迟按传入顺序
eq "Reality 测速排序" $'5 b.com\n5 e.com\n30 a.com' "$(
  ld_curl_h2() { return 0; }
  ld_sni_probe() { case $1 in a.com) echo "2 30" ;; b.com) echo "2 5" ;; d.com) echo "1.1 3" ;; e.com) echo "2 5" ;; *) return 1 ;; esac; }
  ld_sni_rank a.com b.com c.com d.com e.com)"
# 单独的目标测试：先测当前目标；输入的网址去掉协议、路径、端口，转小写；微软系和无效域名不测
eq "Reality 目标测试：当前目标 + 输入归一化" "check:www.sony.jp|check:www.ynu.ac.jp|check:a.com|" "$(
  title() { :; }; info() { :; }; err() { :; }; warn() { :; }
  ld_sni_auto() { :; }; ld_sni_suggest() { :; }
  ld_sni_check() { printf 'check:%s|' "$1"; }
  printf 'https://WWW.YNU.ac.jp/en/\nwww.bing.com\nbad domain\na.com:443\n\n' | ld_sni_test www.sony.jp 2>/dev/null)"

# 客户端输出（不依赖 sing-box：证书用假的）
ld_fill "ss vl atr hop"
LD_AT_REALITY=1
printf -- '-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n' >"$LD_CERT"
ld_cert_sha256() { echo deadbeef; }
out=$(ld_client_info </dev/null 2>&1)
grep -q 'mport=40000-40100' <<<"$out" && T "Hy2 链接带 mport" || F "Hy2 链接带 mport" "$out"
grep -q '    ports: 40000-40100' <<<"$out" && T "mihomo 带 ports" || F "mihomo 带 ports" "$out"
grep -q 'anytls://atpass@203.0.113.9:30003/?security=reality' <<<"$out" && T "AnyTLS-Reality 链接" || F "AnyTLS-Reality 链接" "$out"
grep -q 'name: test-anytls' <<<"$out" && F "mihomo 不列 AnyTLS-Reality" "列出了" || T "mihomo 不列 AnyTLS-Reality"
sub=$(grep -A2 ' 订阅 ─' <<<"$out" | tail -1 | sed 's/\x1b\[[0-9;]*m//g')
eq "base64 订阅含 4 条链接" "4" "$(base64 -d <<<"$sub" 2>/dev/null | grep -c '://')"
[[ $(stat -c %a "$LD_LINKS") == 600 ]] && T "links.txt 权限 600" || F "links.txt 权限 600" "$(stat -c %a "$LD_LINKS")"

if command -v unshare >/dev/null && command -v nft >/dev/null && unshare -rn true 2>/dev/null; then
  ld_fill "hop"
  if out=$(ld_hop_rules | unshare -rn nft -c -f - 2>&1); then T "端口跳跃 nft 规则可加载"; else F "端口跳跃 nft 规则可加载" "$out"; fi
else
  S "端口跳跃 nft 规则（需要 unshare -rn 与 nft）"
fi

# ---------- 分流规则
mkdir -p "$STATE_DIR" "$LD_DIR"
ld_route_parse 'name:流媒体 geosite:netflix,Disney suffix:.example.com,foo.org keyword:openai ip:1.2.3.0/24 geoip:JP exit:warp'
eq "分流：解析规则" 'domain_suffix=.example.com,foo.org|domain_keyword=openai|geosite=disney,netflix|geoip=jp|ip_cidr=1.2.3.0/24|流媒体|warp' \
  "$(jq -r 'to_entries | map(.key + "=" + (.value | join(","))) | join("|")' <<<"$R_MATCH")|$R_NAME|$R_EXIT"
ld_route_parse 'foo:bar' 2>/dev/null && F "分流：未知类型报错" "没有报错" || T "分流：未知类型报错"
ld_route_parse 'template:stream' 2>/dev/null && F "分流：不再接受 template" "没有报错" || T "分流：不再接受 template"
ld_route_parse 'domain:a;rm' 2>/dev/null && F "分流：非法字符报错" "没有报错" || T "分流：非法字符报错"
ld_route_parse 'exit:ss://x' 2>/dev/null && F "分流：exit 只收关键字" "没有报错" || T "分流：exit 只收关键字"
ld_route_parse 'name:x' 2>/dev/null && F "分流：没有规则报错" "没有报错" || T "分流：没有规则报错"

# 出口链接 → sing-box 出站
declare -A exits=(
  [ss]="ss://$(printf '2022-blake3-aes-128-gcm:%s' "$key" | base64 -w0)@198.51.100.7:8388#up"
  [socks]="socks5://u:p%40ss@198.51.100.8:1080"
  [http]="https://u:p@proxy.example.com:443"
  [vless]="vless://b7b5da0c-45f8-4900-866d-ec20c6750024@203.0.113.5:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=www.sony.jp&fp=chrome&pbk=ZfLsKTCkuv64dNxfxwMZwj_IrbcGaqudh0ae6tUjEng&sid=9776aaf33609b04f&type=tcp#v"
  [trojan]="trojan://pw@trojan.example.com:443?sni=trojan.example.com&allowInsecure=1"
  [hy2]="hysteria2://hypass@[2001:db8::1]:443/?sni=www.bing.com&alpn=h3&insecure=1&obfs=salamander&obfs-password=ob&mport=40000-40100#h"
  [anytls]="anytls://atpass@203.0.113.9:30003/?sni=www.bing.com&insecure=1#a"
)
declare -A want=(
  [ss]="shadowsocks|198.51.100.7|8388" [socks]="socks|198.51.100.8|1080|p@ss" [http]="http|proxy.example.com|443|true"
  [vless]="vless|203.0.113.5|443|ZfLsKTCkuv64dNxfxwMZwj_IrbcGaqudh0ae6tUjEng" [trojan]="trojan|trojan.example.com|443|true"
  [hy2]="hysteria2|2001:db8::1|443|40000:40100|salamander" [anytls]="anytls|203.0.113.9|30003|true"
)
declare -A pick=(
  [ss]='[.type, .server, .server_port]' [socks]='[.type, .server, .server_port, .password]'
  [http]='[.type, .server, .server_port, .tls.enabled]' [vless]='[.type, .server, .server_port, .tls.reality.public_key]'
  [trojan]='[.type, .server, .server_port, .tls.insecure]' [hy2]='[.type, .server, .server_port, .server_ports[0], .obfs.type]'
  [anytls]='[.type, .server, .server_port, .tls.insecure]'
)
outs="[]"
for k in ss socks http vless trojan hy2 anytls; do
  if o=$(ld_parse_exit "${exits[$k]}" 2>&1); then
    eq "出口链接解析：$k" "${want[$k]}" "$(jq -r "${pick[$k]} | map(tostring) | join(\"|\")" <<<"$o")"
    outs=$(jq --argjson o "$o" '. + [$o]' <<<"$outs")
  else
    F "出口链接解析：$k" "$o"
  fi
done
ld_parse_exit "vless://u@h.example.com:443?type=ws" &>/dev/null && F "出口：VLESS ws 拒绝" "没有报错" || T "出口：VLESS ws 拒绝"
ld_parse_exit "foo://bar" &>/dev/null && F "出口：未知协议拒绝" "没有报错" || T "出口：未知协议拒绝"

# 规则组 → 配置：每种出口各一组，外加 direct / warp / block
jq -n --argjson outs "$outs" '[($outs | to_entries[] | {name: ("g" + (.key | tostring)), match: {domain_suffix: ["e\(.key).com"]}, exit: .value}),
  {name: "gs", match: {geosite: ["netflix"]}, exit: "direct"},
  {name: "ai", match: {domain_keyword: ["openai"], ip_cidr: ["1.2.3.0/24"], geoip: ["jp"]}, exit: "warp"},
  {name: "ads", match: {domain: ["ads.example.com"]}, exit: "block"}]' >"$LD_ROUTES"
eq "规则组：用到 WARP" "0" "$(ld_routes_use_warp; echo $?)"
mkdir -p "$LD_RULES"
rj=$(ld_route_json ipv4_only)
eq "规则组：出站数（每个链接出口一个）" "7" "$(jq '.outbounds | length' <<<"$rj")"
eq "规则组：IP 规则前先 resolve" "resolve" "$(jq -r '[.rules[] | select(.action == "resolve")][0].action' <<<"$rj")"
eq "规则组：规则集 geosite / geoip" "geosite-netflix,geoip-jp" "$(jq -r '[.rule_set[].tag] | join(",")' <<<"$rj")"
printf 'cached\n' >"$LD_RULES/geosite-netflix.srs"
eq "规则组：同步时下载失败沿用旧文件" "0|cached" "$(
  ld_rules_fetch() { [[ $1 == geoip ]] && printf 'x\n' >"$LD_RULES/$1-$2.srs"; }
  ld_rules_sync force >/dev/null; printf '%s|' $?; cat "$LD_RULES/geosite-netflix.srs")"
eq "规则组：同步时下载失败且没有旧文件则报错" "1" "$(
  ld_rules_fetch() { [[ $1 == geoip ]] && printf 'x\n' >"$LD_RULES/$1-$2.srs"; }
  mv "$LD_RULES/geosite-netflix.srs" "$LD_RULES/.keep"; ld_rules_sync force >/dev/null; echo $?
  mv "$LD_RULES/.keep" "$LD_RULES/geosite-netflix.srs")"
eq "规则组：block 用 reject" "reject" "$(jq -r '.rules[] | select(.domain == ["ads.example.com"]) | .action' <<<"$rj")"
# 内网拦截不能被域名绕过：直连的域名规则前先解析再拦，链式出口的不在本机解析
rj=$(ld_route_json ipv4_only "$(ld_private_guard)")
eq "规则组：直连域名规则前先解析、拦内网" "resolve|reject|reject|direct" \
  "$(jq -r '.rules as $r | ($r | map(.rule_set != null and .outbound == "direct") | index(true)) as $i
            | [$r[$i-3:$i+1][] | .action // .outbound] | join("|")' <<<"$rj")"
eq "规则组：链式出口规则前不解析" "route-0" \
  "$(jq -r '.rules as $r | ($r | map(.domain_suffix == ["e0.com"]) | index(true)) as $i | if $i > 0 and $r[$i-1].action == "resolve" then "resolve" else $r[$i].outbound end' <<<"$rj")"
if [[ -n ${SB:-} && -x $SB ]]; then
  for t in geosite-netflix geoip-jp; do
    printf '%s\n' '{"version": 2, "rules": [{"domain_suffix": ["x.com"]}]}' >"$TEST_TMP/$t.json"
    "$SB" rule-set compile -o "$LD_RULES/$t.srs" "$TEST_TMP/$t.json" &>/dev/null
  done
  ld_fill "vl hy warp"
  rm -f "$LD_CERT" "$LD_CERT_KEY"; ld_ensure_cert && ld_config >"$TEST_TMP/srv.json"
  if out=$("$SB" check -c "$TEST_TMP/srv.json" 2>&1); then T "sing-box 配置：分流（7 种出口 + geosite / geoip + WARP）"
  else F "sing-box 配置：分流（7 种出口 + geosite / geoip + WARP）" "$out"; fi
  ld_fill "vl"   # WARP 未开为默认出站，但分流用到 warp：仍要有端点，final 仍是 direct
  LD_WARP_PRIV=aGVsbG8gd29ybGQgdGhpcyBpcyAzMiBieXRlcyEhISE= LD_WARP_PEER=bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=
  LD_WARP_EP=162.159.192.1 LD_WARP_PORT=2408 LD_WARP_V4=172.16.0.2 LD_WARP_RES=1,2,3
  ld_config >"$TEST_TMP/srv.json"
  eq "分流用 WARP、默认直连：有端点，final=direct" "direct|1" "$(jq -r '"\(.route.final)|\(.endpoints | length)"' "$TEST_TMP/srv.json")"
  if out=$("$SB" check -c "$TEST_TMP/srv.json" 2>&1); then T "sing-box 配置：分流用 WARP、默认直连"; else F "sing-box 配置：分流用 WARP、默认直连" "$out"; fi
else
  S "sing-box 配置：分流（没有 sing-box）"
fi
rm -f "$LD_ROUTES"

# 旧版站点模板迁移：去掉 template，只剩模板的组删除；没装节点时只改规则文件
jq -n '[{name: "a", match: {template: ["stream"], geosite: ["netflix"]}, exit: "warp"},
        {name: "b", match: {template: ["stream"]}, exit: "direct"},
        {name: "c", match: {domain: ["x.com"]}, exit: "block"}]' >"$LD_ROUTES"
out=$(ld_installed() { return 1; }; ld_routes_migrate 2>&1)
eq "分流迁移：去掉模板、删空组" 'a:{"geosite":["netflix"]}|c:{"domain":["x.com"]}' \
  "$(jq -r 'map(.name + ":" + (.match | tojson)) | join("|")' "$LD_ROUTES")"
eq "分流迁移：提示删了几组" "1" "$(grep -c '1 组只有模板' <<<"$out")"
eq "分流迁移：没有模板时不动" "" "$(ld_routes_migrate 2>&1)"
rm -f "$LD_ROUTES"

# 规则集每日更新脚本：用本地 file:// 源，验证「有变化才替换、校验失败恢复」
upd=$TEST_TMP/upd
mkdir -p "$upd/rules" "$upd/src/rules"
printf 'old\n' >"$upd/rules/geosite-netflix.srs"
printf 'same\n' >"$upd/rules/geoip-jp.srs"; printf 'same\n' >"$upd/src/geoip-jp.srs"
printf 'new\n' >"$upd/src/geosite-netflix.srs"
printf 'keep\n' >"$upd/rules/template-stream.json"
printf '#!/bin/sh\n[ -f %q ] || exit 0\nexit 1\n' "$upd/fail" >"$upd/sb"; chmod +x "$upd/sb"
tpl_render landing_rules_update RULES="$upd/rules" JSON=/dev/null BIN="$upd/sb" USER="$(id -gn)" \
  GEOSITE_URL="file://$upd/src" GEOIP_URL="file://$upd/src" \
  RESTART="touch $upd/restarted" >"$upd/run.sh"
out=$(sh "$upd/run.sh" 2>&1)
eq "规则更新：有变化替换并重启，不认识的文件不动" "new|same|keep|1" \
  "$(cat "$upd/rules/geosite-netflix.srs")|$(cat "$upd/rules/geoip-jp.srs")|$(cat "$upd/rules/template-stream.json")|$([[ -f $upd/restarted ]] && echo 1)"
rm -f "$upd/restarted"; out=$(sh "$upd/run.sh" 2>&1)
eq "规则更新：没变化不重启" "" "$([[ -f $upd/restarted ]] && echo 1)"
printf 'newer\n' >"$upd/src/geosite-netflix.srs"; touch "$upd/fail"
sh "$upd/run.sh" &>/dev/null
eq "规则更新：校验失败恢复旧文件、不重启" "new|" "$(cat "$upd/rules/geosite-netflix.srs")|$([[ -f $upd/restarted ]] && echo 1)"

# ---------- sysctl / BBR 方案
(
  sysctl() { printf '%s\n' "$*" >>"$TEST_TMP/sysctl.calls"; [[ $2 != kernel.hostname=* ]]; }
  out=$(sysctl_write "$BBR_FILE" 2>&1 <<'EOF'
# 由 vkit 生成
# profile: basic
  # kernel.hostname = 注释保留
kernel.ostype = Linux  test
  kernel.hostname  =  vkit-test
net.vkit_missing.fake = 1
EOF
  )
  eq "sysctl 只试写存在的活动键，且值去除外部空白" $'-qw kernel.ostype=Linux  test\n-qw kernel.hostname=vkit-test' "$(<"$TEST_TMP/sysctl.calls")"
  eq "sysctl 保留原注释并注释拒绝项" \
    $'# 由 vkit 生成\n# profile: basic\n  # kernel.hostname = 注释保留\nkernel.ostype = Linux  test\n# vkit 跳过（内核拒绝）:   kernel.hostname  =  vkit-test\n# vkit 跳过（内核拒绝）: net.vkit_missing.fake = 1' "$(<"$BBR_FILE")"
  [[ $out == *"内核拒绝 kernel.hostname = vkit-test"* && $out == *"内核拒绝 net.vkit_missing.fake = 1"* ]] &&
    T "sysctl 逐项提示内核拒绝" || F "sysctl 逐项提示内核拒绝" "$out"
  eq "sysctl 过滤后保留 BBR 方案标记" basic "$(bbr_profile)"
  mv() { return 1; }
  before=$(<"$BBR_FILE")
  if sysctl_write "$BBR_FILE" <<<'# new'; then F "sysctl 落盘失败保留原文件" "应失败"
  else eq "sysctl 落盘失败保留原文件" "$before" "$(<"$BBR_FILE")"; fi
  compgen -G "$BBR_FILE.*" >/dev/null && F "sysctl 落盘失败清理临时文件" "临时文件残留" || T "sysctl 落盘失败清理临时文件"
  rm -f "$BBR_FILE"
)
eq "bbr_buf_cap 小内存" $((16 << 20)) "$(bbr_buf_cap 256)"
eq "bbr_buf_cap 512M 套餐（实测 464M）" $((32 << 20)) "$(bbr_buf_cap 464)"
eq "bbr_buf_cap 2G 套餐（实测 1950M）" $((64 << 20)) "$(bbr_buf_cap 1950)"
eq "bbr_buf_cap 4G" $((128 << 20)) "$(bbr_buf_cap 4096)"
eq "bbr_tcp_mem 464M / 4KB 页" "14254 19005 23756" "$(bbr_tcp_mem 464 4096)"
eq "bbr_bdp_buf 低 BDP 取下限 8MB" $((8 << 20)) "$(bbr_bdp_buf 100 50 4096)"
eq "bbr_bdp_buf 1G×180ms → 64MB" $((64 << 20)) "$(bbr_bdp_buf 1000 180 4096)"
eq "bbr_bdp_buf 2MiB 余量跨过 8MiB 边界" $((16 << 20)) "$(bbr_bdp_buf 300 100 4096)"
eq "bbr_bdp_buf 2G×150ms 在 4G 机上可到 128MiB" $((128 << 20)) "$(bbr_bdp_buf 2000 150 4096)"
eq "bbr_bdp_buf 受内存限制" $((16 << 20)) "$(bbr_bdp_buf 1000 180 256)"
eq "bbr_conf basic" $'# 由 vkit 生成\n# profile: basic\nnet.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n.' "$(bbr_conf basic 1024; echo .)"
out=$(bbr_conf auto 2048 500 160)
[[ $out == *"# profile: auto 500Mbps/160ms"* && $out == *"tcp_rmem = 4096 131072 $((32 << 20))"* && $out == *"tcp_mem = "* && $out != *tcp_notsent_lowat* ]] &&
  T "bbr_conf auto 2G" || F "bbr_conf auto 2G" "$out"
bbr_conf nope 1024 >/dev/null && F "bbr_conf 未知方案" "应失败" || T "bbr_conf 未知方案"
for p in basic auto landing; do
  keys=$(bbr_conf "$p" 1024 1 1 | sed -n 's/^\([a-z0-9._]*\) = .*/\1/p')
  bad=$(for k in $keys; do [[ " ${BBR_KEYS//$'\n'/ } " == *" $k "* ]] || echo "$k"; done)
  [[ -z $bad ]] && T "bbr_conf $p 的参数都在 BBR_KEYS（可还原）" || F "bbr_conf $p 的参数都在 BBR_KEYS" "$bad"
done
eq "bbr_profile_name 兼容旧方案" "定制 500Mbps/160ms" "$(bbr_profile_name "custom 500Mbps/160ms")"
(
  mq=$'qdisc ingress ffff: parent ffff:fff1\nqdisc mq 0: root\nqdisc fq_codel 0: parent :a\nqdisc pfifo_fast 0: parent 0:b'
  tc_tree=$mq
  bbr_default_devs() { printf 'eth0\n'; }
  sysctl() { case "$*" in '-n net.core.default_qdisc') echo fq_codel ;; *) return 1 ;; esac; }
  tc() {
    case "$*" in
      'qdisc show dev eth0') printf '%s\n' "$tc_tree" ;;
      'qdisc replace dev eth0 root handle 1: mq')
        printf '%s\n' "$*"
        tc_tree=${tc_tree/0: root/1: root}; tc_tree=${tc_tree/parent :a/parent 1:a}; tc_tree=${tc_tree/parent 0:b/parent 1:b} ;;
      'qdisc del dev eth0 root') printf '%s\n' "$*"; tc_tree=$mq ;;
      *) printf '%s\n' "$*" ;;
    esac
  }
  eq "BBR 识别 mq 混合叶子，忽略 ingress" mq/mixed "$(bbr_qdisc_now)"
  expected=$'qdisc replace dev eth0 root handle 1: mq\nqdisc replace dev eth0 parent 1:a fq\nqdisc replace dev eth0 parent 1:b fq'
  eq "BBR 为默认 mq 赋句柄并替换叶子" "$expected" "$(bbr_qdisc_apply fq)"
  bbr_save_orig
  eq "BBR 原值记录不同叶子类型" $'# qdisc: eth0 a fq_codel\n# qdisc: eth0 b pfifo_fast\nnet.core.default_qdisc = fq_codel' "$(<"$BBR_ORIG")"
  tc_tree=$'qdisc mq a1: root\nqdisc fq 0: parent a1:a\nqdisc fq 0: parent a1:b\nqdisc ingress ffff: parent ffff:fff1'
  eq "BBR 识别已有句柄的 mq/fq" mq/fq "$(bbr_qdisc_now)"
  eq "BBR 恢复 mq 各叶子原类型" $'qdisc replace dev eth0 parent a1:a fq_codel\nqdisc replace dev eth0 parent a1:b pfifo_fast' "$(bbr_restore_orig)"
  printf 'net.core.default_qdisc = fq_codel\n' >"$BBR_ORIG"
  eq "BBR 兼容没有叶子记录的旧原值" $'qdisc replace dev eth0 parent a1:a fq_codel\nqdisc replace dev eth0 parent a1:b fq_codel' "$(bbr_restore_orig)"
  tc_tree='qdisc fq 8001: root'
  eq "BBR 删除旧根后保留内核补回的 mq" $'qdisc del dev eth0 root\n'"$expected" "$(bbr_qdisc_apply fq)"
  tc_tree='qdisc fq_codel 0: root'
  eq "BBR 普通单队列替换根" 'qdisc replace dev eth0 root fq' "$(bbr_qdisc_apply fq)"
  rm -f "$BBR_ORIG"
)
(
  printf 'net.ipv4.tcp_notsent_lowat = 131072\n' >"$BBR_FILE"
  sysctl() {
    case "$*" in
      '-n net.ipv4.tcp_notsent_lowat') echo 131072 ;;
      '-qw net.ipv4.tcp_notsent_lowat=4294967295') touch "$TEST_TMP/lowat-reset" ;;
      *) return 1 ;;
    esac
  }
  bbr_qdisc_apply() { :; }
  bbr_restore_orig
  [[ -e $TEST_TMP/lowat-reset ]] && T "BBR 无旧备份时还原发送队列阈值" || F "BBR 无旧备份时还原发送队列阈值" "未还原"
  bbr_save_orig
  eq "BBR 升级旧方案时保留待还原的发送队列阈值" 'net.ipv4.tcp_notsent_lowat = 4294967295' "$(<"$BBR_ORIG")"
  rm -f "$BBR_ORIG" "$BBR_FILE"
)
eq "bbr_psabi v1" 1 "$(bbr_psabi "fpu cx8 cmov mmx fxsr sse2 syscall lm")"
eq "bbr_psabi v3（EPYC 常见 flags）" 3 "$(bbr_psabi "fpu cx8 cmov mmx fxsr sse2 syscall lm cx16 lahf_lm popcnt sse4_1 sse4_2 ssse3 avx avx2 bmi1 bmi2 f16c fma abm movbe xsave")"
eq "bbr_psabi 缺 sse2" 0 "$(bbr_psabi "fpu cx8 cmov lm")"

# ---------- 3x-ui 三种部署模式：Reality 目标 / SNI / nginx 监听
xm() { (XUI_SITE=$1 XUI_DOMAIN=$2 XUI_TARGET=$3 XUI_TLS_PORT=8443; echo "$(xui_mode)|$(xui_target)|$(xui_sni)"); }
eq "3x-ui 模式 1：回落本机 nginx，SNI 是自己的域名" "1|127.0.0.1:8443|my.example.com" "$(xm 1 my.example.com "")"
eq "3x-ui 模式 2：目标是别人的网站" "2|www.sony.jp:443|www.sony.jp" "$(xm 0 www.sony.jp "")"
eq "3x-ui 模式 3：目标借别人的，订阅用自己的域名" "3|www.sony.jp:443|www.sony.jp" "$(xm 1 my.example.com www.sony.jp)"
xn() { (XUI_SITE=1 XUI_DOMAIN=my.example.com XUI_TARGET=$1 XUI_TLS_PORT=8443 XUI_SUB_PUB=34567 XUI_SUB_PATH=/s/ XUI_SUB_PORT=2096
  xui_cert() { echo "$TEST_TMP/cert"; }; nginx() { echo "nginx version: nginx/1.26.0" >&2; }; et_ipv6_ok() { return 1; }
  mkdir -p "$TEST_TMP/cert"; echo x >"$TEST_TMP/cert/fullchain.pem"; xui_nginx_conf | grep -cE 'listen (127\.0\.0\.1:8443|34567) ssl' | tr '\n' ' '
  xui_nginx_conf | grep -c 'listen 127.0.0.1:8443'); }
eq "3x-ui nginx 模式 1：听本机回落端口和订阅端口" "4 2" "$(xn "")"
eq "3x-ui nginx 模式 3：本机回落端口保留（给手动加的入站）" "4 2" "$(xn www.sony.jp)"
eq "3x-ui 模式 4：SNI 分流，入站只听本机" "4|www.sony.jp:443|www.sony.jp|127.0.0.1:24443" \
  "$(XUI_SITE=1 XUI_DOMAIN=my.example.com XUI_TARGET=www.sony.jp XUI_SPLIT=1 XUI_XRAY_PORT=24443
     echo "$(xui_mode)|$(xui_target)|$(xui_sni)|$(xui_in_listen):$(xui_in_port)")"
eq "3x-ui 模式 4 缺目标时按模式 1 处理" "1|443|" \
  "$(XUI_SITE=1 XUI_DOMAIN=my.example.com XUI_TARGET="" XUI_SPLIT=1 XUI_XRAY_PORT=24443 XUI_TLS_PORT=8443
     echo "$(xui_mode)|$(xui_in_port)|$(xui_in_listen)")"
xs() { (XUI_SITE=1 XUI_SPLIT=1 XUI_DOMAIN=my.example.com XUI_TARGET=www.sony.jp XUI_TLS_PORT=8443 XUI_SUB_PUB="" \
  XUI_XRAY_PORT=24443 XUI_PP_PORT=25443 XUI_SUB_PATH=/s/ XUI_SUB_PORT=2096
  xui_cert() { echo "$TEST_TMP/cert"; }; nginx() { echo "nginx version: nginx/1.26.0" >&2; }; et_ipv6_ok() { return 1; }
  mkdir -p "$TEST_TMP/cert"; echo x >"$TEST_TMP/cert/fullchain.pem"; "$@"); }
eq "3x-ui nginx 模式 4：伪装站另听带 PROXY 协议的本机端口，不开公网订阅端口" "2 2 0" \
  "$(xs xui_nginx_conf | grep -c 'listen 127.0.0.1:25443 ssl proxy_protocol' | tr '\n' ' '
     xs xui_nginx_conf | grep -c 'listen 127.0.0.1:8443 ssl' | tr '\n' ' '
     xs xui_nginx_conf | grep -cE 'listen ([0-9]+|\[::\]:[0-9]+) ssl')"
eq "3x-ui 模式 4 stream：按 SNI 分给伪装站 / Xray，带 PROXY 协议" \
  "my.example.com 127.0.0.1:25443;|www.sony.jp 127.0.0.1:24443;|default 127.0.0.1:25443;|listen 443;|proxy_protocol on;" \
  "$(xs xui_stream_conf | grep -E '127\.0\.0\.1:|listen|proxy_protocol' | sed 's/^ *//' | paste -sd'|')"
eq "3x-ui 模式 4：订阅地址走 443，externalProxy 写自己的域名" "https://my.example.com|my.example.com:443:same" \
  "$(xs xui_sub_base)|$(xs xui_ext_proxy | jq -r '.[0] | "\(.dest):\(.port):\(.forceTls)"')"
eq "3x-ui 非模式 4：externalProxy 为空" "[]" "$(XUI_SITE=1 XUI_SPLIT=0 XUI_TARGET=www.sony.jp xui_ext_proxy)"
eq "3x-ui 旗帜：国家代码转旗帜（大小写都行）" "🇺🇸|🇯🇵|🇭🇰|🇸🇬|🇿🇦" \
  "$(xui_flag US)|$(xui_flag jp)|$(xui_flag HK)|$(xui_flag SG)|$(xui_flag ZA)"
eq "3x-ui 旗帜：无效代码输出空" "||||" "$(xui_flag "")|$(xui_flag XX)|$(xui_flag T1)|$(xui_flag USA)|$(xui_flag 'U ')"
eq "3x-ui 订阅名：旗帜 + 入站备注" "🇯🇵 {{INBOUND}}" \
  "$(ld_cf_trace() { printf 'ip=1.2.3.4\nloc=JP\ncolo=NRT\n'; }; xui_remark_tpl)"
eq "3x-ui 订阅名：测不出地区只用入站备注" "{{INBOUND}}" \
  "$(ld_cf_trace() { return 1; }; xui_remark_tpl 2>/dev/null)"
if command -v sqlite3 >/dev/null; then
  # 进出模式 4：主入站在 443 ↔ 127.0.0.1:24443 之间挪，手动加的 1443 入站不动
  sdb=$TEST_TMP/sync.db
  sqlite3 "$sdb" "CREATE TABLE inbounds (id integer PRIMARY KEY, port integer, listen text, tag text, stream_settings text);
    INSERT INTO inbounds VALUES (1, 443, '', 'in-443-tcp', '{\"security\":\"reality\",\"externalProxy\":[],\"realitySettings\":{\"target\":\"www.sony.jp:443\",\"serverNames\":[\"www.sony.jp\"]},\"tcpSettings\":{\"acceptProxyProtocol\":false}}');
    INSERT INTO inbounds VALUES (2, 1443, '', 'in-1443-tcp', '{\"security\":\"reality\",\"realitySettings\":{\"target\":\"127.0.0.1:8443\",\"serverNames\":[\"my.example.com\"]}}');"
  ys() { (xui_sql() { sqlite3 -separator $'\t' "$sdb" "$1"; }; warn() { :; }
    XUI_SITE=1 XUI_DOMAIN=my.example.com XUI_TARGET=www.sony.jp XUI_XRAY_PORT=24443 XUI_TLS_PORT=8443 XUI_SPLIT=$1
    XUI_OLD_TARGET=www.sony.jp:443; xui_sync_inbound
    sqlite3 "$sdb" "SELECT id, port, listen, tag, json_extract(stream_settings, '\$.tcpSettings.acceptProxyProtocol'),
      json_extract(stream_settings, '\$.externalProxy[0].dest') || ':' || json_extract(stream_settings, '\$.externalProxy[0].port'),
      json_extract(stream_settings, '\$.realitySettings.target') FROM inbounds ORDER BY id;" | paste -sd' '); }
  eq "3x-ui 同步：进模式 4，入站挪到本机端口" \
    "1|24443|127.0.0.1|in-24443-tcp|1|my.example.com:443|www.sony.jp:443 2|1443||in-1443-tcp|||127.0.0.1:8443" "$(ys 1)"
  eq "3x-ui 同步：模式 4 重复部署不变" "0" \
    "$(xui_sql() { sqlite3 "$sdb" "$1"; }; warn() { echo changed; }
       XUI_SITE=1 XUI_DOMAIN=my.example.com XUI_TARGET=www.sony.jp XUI_XRAY_PORT=24443 XUI_SPLIT=1 XUI_OLD_TARGET=www.sony.jp:443
       xui_sync_inbound | grep -c changed)"
  eq "3x-ui 同步：回到模式 3，入站回 443，去掉 PROXY 协议和 externalProxy" \
    "1|443||in-443-tcp|0||www.sony.jp:443 2|1443||in-1443-tcp|||127.0.0.1:8443" "$(ys 0)"
else
  S "3x-ui 同步进出模式 4（没有 sqlite3）"
fi

# ---------- 3x-ui 拦截规则 + Geodata Auto-Update（XUI_RULES_JQ）
xr_geo=$(xui_geodata_sources)
xr_jq() { jq -c --argjson new "$1" --argjson geo "$xr_geo" --arg cron "$XUI_GEO_CRON" "$XUI_RULES_JQ" <<<"$2"; }
tpl0='{"routing":{"rules":[{"type":"field","inboundTag":["api"],"outboundTag":"api"}]},"outbounds":[{"tag":"direct","protocol":"freedom"}]}'
on=$(xr_jq "$(xui_block_rules)" "$tpl0")
eq "3x-ui 拦截：开启后标准源 6 个、默认 cron、IPIfNonMatch、规则在 api 之后" \
  "6|0 4 * * *|IPIfNonMatch|api,server-harden-private" \
  "$(jq -r '"\(.geodata.assets | length)|\(.geodata.cron)|\(.routing.domainStrategy)|\([.routing.rules[0:2][] | .ruleTag // .outboundTag] | join(","))"' <<<"$on")"
eq "3x-ui 拦截：重复开启不重复添加" "$on" "$(xr_jq "$(xui_block_rules)" "$on")"
custom=$(jq -c '.geodata = {assets: [{url: "https://x.example/a.dat", file: "a.dat"}, {url: "https://x.example/geoip.dat", file: "geoip.dat"}], cron: "0 5 * * *"}' <<<"$tpl0")
eq "3x-ui 拦截：保留面板里加的文件和 cron，同名文件不重复" "7|0 5 * * *|https://x.example/geoip.dat" \
  "$(xr_jq "$(xui_block_rules)" "$custom" | jq -r '"\(.geodata.assets | length)|\(.geodata.cron)|\(.geodata.assets[] | select(.file == "geoip.dat") | .url)"')"
eq "3x-ui 拦截：关闭后删掉规则和 geodata（无自定义文件）" "false|0" \
  "$(xr_jq '[]' "$on" | jq -r '"\(has("geodata"))|\([.routing.rules[] | select((.ruleTag // "") | startswith("server-harden-"))] | length)"')"
eq "3x-ui 拦截：关闭只删标准源，保留自定义文件" "a.dat" \
  "$(xr_jq '[]' "$(xr_jq "$(xui_block_rules)" "$custom")" | jq -r '[.geodata.assets[].file] | join(",")')"
eq "3x-ui 规则库：下载脚本与标准源文件一致" "$(xui_geodata_sources | jq -r '[.[].file | rtrimstr(".dat")] | sort | join(" ")')" \
  "$(grep -oE '\b(geoip|geosite)(_[A-Z]{2})?:[A-Za-z0-9]+/' src/templates/xui-geo-update.sh | cut -d: -f1 | sort | paste -sd' ')"

# 规则库下载脚本：临时文件放在规则库目录（不占 /tmp），校验通过才替换，不留临时目录
gu=$TEST_TMP/geo-upd; mkdir -p "$gu/bin" "$gu/fake"
echo '{}' >"$gu/bin/config.json"; head -c 200000 /dev/zero >"$gu/bin/geoip.dat"
printf '#!/bin/sh\nexit 0\n' >"$gu/xray"
printf '#!/bin/sh\nwhile [ $# -gt 0 ]; do [ "$1" = -o ] && { head -c 200001 /dev/zero >"$2"; exit 0; }; shift; done\n' >"$gu/fake/curl"
chmod +x "$gu/xray" "$gu/fake/curl"
tpl_render xui_geo_update DIR="$gu/bin" XRAY="$gu/xray" NOTIFY=/nonexistent STAMP="$gu/stamp" RESTART="touch $gu/restarted" >"$gu/upd.sh"
PATH=$gu/fake:$PATH TMPDIR=/nonexistent sh "$gu/upd.sh" --force >/dev/null 2>&1
eq "3x-ui 规则库下载：6 个文件到位、重启、无临时目录残留" "6|200001|1|0" \
  "$(ls "$gu/bin"/*.dat | wc -l)|$(wc -c <"$gu/bin/geosite_RU.dat")|$([[ -f $gu/restarted ]] && echo 1)|$(find "$gu/bin" -name '.geo-update.*' | wc -l)"
printf '#!/bin/sh\nexit 1\n' >"$gu/xray"; rm -f "$gu/restarted"; head -c 200000 /dev/zero >"$gu/bin/geoip.dat"
PATH=$gu/fake:$PATH sh "$gu/upd.sh" --force >/dev/null 2>&1
eq "3x-ui 规则库下载：校验失败不替换、不重启" "200000|" "$(wc -c <"$gu/bin/geoip.dat")|$([[ -f $gu/restarted ]] && echo 1)"

# 超额断连看门狗：渲染、新旧 3x-ui schema 查询、ss -K 截断、去重与告警入队
if command -v python3 >/dev/null && command -v sqlite3 >/dev/null; then
  wd=$TEST_TMP/xui-wd; mkdir -p "$wd/fake" "$wd/alerts"
  printf 'TG_TOKEN=123:abc\nTG_CHAT=456\nTG_ALIAS=TEST-NODE\n' >"$wd/notify.conf"
  printf '#!/bin/sh\necho "ESTAB 0 0 127.0.0.1:443 1.2.3.4:55555"\necho "$*" >>"%s/ss.log"\n' "$wd" >"$wd/fake/ss"
  chmod +x "$wd/fake/ss"
  tpl_render xui_quota_watchdog XUI_DB="$wd/v3.db" NOTIFY_CONF="$wd/notify.conf" >"$wd/wd.py"
  sqlite3 "$wd/v3.db" "
    CREATE TABLE inbounds(id INT, enable INT, port INT, node_id INT);
    CREATE TABLE clients(id INT, email TEXT, enable INT, total_gb INT);
    CREATE TABLE client_inbounds(client_id INT, inbound_id INT);
    CREATE TABLE client_traffics(email TEXT, up INT, down INT, total INT);
    CREATE TABLE inbound_client_ips(client_email TEXT, ips TEXT);
    INSERT INTO inbounds VALUES (1,1,443,0),(2,1,8443,2);
    INSERT INTO clients VALUES (1,'over',0,1073741824),(2,'ok',1,1073741824);
    INSERT INTO client_inbounds VALUES (1,1),(1,2),(2,1);
    INSERT INTO client_traffics VALUES ('over',500000000,600000000,1073741824);
    INSERT INTO inbound_client_ips VALUES ('over','[\"1.2.3.4\"]');
  "
  out1=$(PATH=$wd/fake:$PATH XUI_WATCHDOG_STATE=$wd/state.json XUI_WATCHDOG_LOCK=$wd/lock XUI_WATCHDOG_ALERT_DIR=$wd/alerts python3 "$wd/wd.py")
  out2=$(PATH=$wd/fake:$PATH XUI_WATCHDOG_STATE=$wd/state.json XUI_WATCHDOG_LOCK=$wd/lock XUI_WATCHDOG_ALERT_DIR=$wd/alerts python3 "$wd/wd.py")
  eq "3x-ui 看门狗：v3 schema 截断本机端口、去重并写入告警队列" "1|0|1|1" \
    "$(grep -c '\[kick\] email=over ports=443 ' <<<"$out1")|$(grep -c '\[kick\]' <<<"$out2")|$(find "$wd/alerts" -name '*.ready' | wc -l)|$(grep -c 'TEST-NODE' "$wd/alerts"/*.ready)"
  # 旧版 3x-ui schema（无 clients 表、无 node_id 列）
  tpl_render xui_quota_watchdog XUI_DB="$wd/v2.db" NOTIFY_CONF="$wd/notify.conf" >"$wd/wd2.py"
  sqlite3 "$wd/v2.db" "
    CREATE TABLE inbounds(id INT, enable INT, port INT);
    CREATE TABLE client_traffics(inbound_id INT, email TEXT, enable INT, total INT, up INT, down INT);
    CREATE TABLE inbound_client_ips(client_email TEXT, ips TEXT);
    INSERT INTO inbounds VALUES (1,1,443);
    INSERT INTO client_traffics VALUES (1,'legacy',0,3145728,1048576,2097152);
    INSERT INTO inbound_client_ips VALUES ('legacy','[{\"ip\":\"2001:db8::1\"}]');
  "
  out3=$(PATH=$wd/fake:$PATH XUI_WATCHDOG_STATE=$wd/state2.json XUI_WATCHDOG_LOCK=$wd/lock2 XUI_WATCHDOG_ALERT_DIR=$wd/alerts2 python3 "$wd/wd2.py")
  eq "3x-ui 看门狗：兼容旧 schema 与 IPv6 截断" "1" "$(grep -c '\[kick\] email=legacy ports=443 ' <<<"$out3")"
  sqlite3 "$wd/v3.db" "
    UPDATE client_traffics SET up=0;
    CREATE TABLE client_global_traffics(email TEXT, up INT, down INT, updated_at INT);
    INSERT INTO client_global_traffics VALUES ('over',1073741824,0,0);
  "
  wd_check() {
    PATH=$wd/fake:$PATH XUI_WATCHDOG_STATE=$wd/state.json XUI_WATCHDOG_LOCK=$wd/lock XUI_WATCHDOG_ALERT_DIR=$wd/alerts python3 "$wd/wd.py"
  }
  : >"$wd/ss.log"
  wd_check
  eq "未超额且跨面板计数已过期：不截断" "0" "$(wc -l <"$wd/ss.log")"
  sqlite3 "$wd/v3.db" "UPDATE client_global_traffics SET updated_at=strftime('%s','now')*1000;"
  sed -i '2i case "$*" in *::ffff:*) exit 1;; esac' "$wd/fake/ss"
  wd_check >/dev/null
  eq "跨面板超额、部分截断失败：保留下轮重试" "1|[]" "$(wc -l <"$wd/ss.log")|$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["handled"])' "$wd/state.json")"
  sed -i '2d' "$wd/fake/ss"
  out4=$(wd_check)
  eq "下一轮重试成功" "1" "$(grep -c '\[kick\] email=over' <<<"$out4")"

fi

# ---------- 定时任务按系统时区
eq "cron_daily_at：HH:MM → 分 时（去前导零）" "5 4 * * * /x y|0 17 * * * /z" "$(cron_daily_at 04:05 "/x y")|$(cron_daily_at 17:00 /z)"

# ---------- 公钥计数（pipefail 下不能输出 "0\n0"；command= 受限公钥不算）
if command -v ssh-keygen >/dev/null; then
  ssh-keygen -q -t ed25519 -N '' -C t@x -f "$TEST_TMP/k" </dev/null >/dev/null
  pub=$(<"$TEST_TMP/k.pub")
  eq "keys_count_text 只有注释" 0 "$(keys_count_text "# only comment")"
  eq "keys_count_text 空" 0 "$(keys_count_text "")"
  eq "keys_count_text 一把" 1 "$(keys_count_text "$pub")"
  restricted="no-port-forwarding,command=\"echo 'Please login as the user \\\"ubuntu\\\"';exit 142\" $pub"
  eq "keys_count_text 受限公钥不算" 0 "$(keys_count_text "$restricted")"
  eq "key_strip_opts 去掉选项" "$pub" "$(key_strip_opts <<<"$restricted")"
  eq "key_strip_opts 普通公钥不变" "$pub" "$(key_strip_opts <<<"$pub")"
  # manage_keys：密码登录关闭时，删完只剩受限公钥 / 重复输入编号都要拦住
  ssh-keygen -q -t ed25519 -N '' -C t2@x -f "$TEST_TMP/k2" </dev/null >/dev/null
  # AUTH_KEYS / STATE_DIR 是 readonly：另起 bash，载入改了路径的副本
  sed -e "s|^readonly AUTH_KEYS=.*|readonly AUTH_KEYS=$TEST_TMP/ak|" -e "s|^readonly STATE_DIR=.*|readonly STATE_DIR=$TEST_TMP|" "$1" >"$TEST_TMP/lib-keys.sh"
  mk_case() {
    printf '%s\n' "$pub" "$restricted" "$(<"$TEST_TMP/k2.pub")" >"$TEST_TMP/ak"
    V_CORE_NO_MAIN=1 bash -c '. "$1"; sshd_get() { echo no; }; confirm() { return 0; }
      manage_keys <<<"$2" >/dev/null 2>&1; echo "$?:$(key_count)"' _ "$TEST_TMP/lib-keys.sh" "$1"
  }
  eq "manage_keys：删光可登录公钥（只剩受限公钥）被拒" "1:2" "$(mk_case "1 3")"
  eq "manage_keys：重复编号只算一次，留一把可以删" "0:1" "$(mk_case "1 1")"
  eq "manage_keys：删受限公钥不受影响" "0:2" "$(mk_case "2")"
  # 重装沿用公钥：cloud-init 受限条目去掉选项，巡检 / 备份等其它受限公钥不沿用（去掉限制就成了完整 root 钥）
  k2pub=$(<"$TEST_TMP/k2.pub")
  dgline="restrict,command=\"/usr/local/sbin/server-harden-notify digest\" ${k2pub% *} server-harden-digest"
  eq "ri_reuse_keys：沿用普通 + cloud-init，丢掉巡检受限公钥" "from=\"1.2.3.4\" $pub|$pub" \
    "$(printf '%s\n' "# c" "from=\"1.2.3.4\" $pub" "$restricted" "$dgline" | ri_reuse_keys | paste -sd'|')"
  # 巡检 / 备份公钥按 root 受限条目的指纹认：普通公钥起同名备注不算
  { echo 'ak_ok() { [[ -f $1 && ! -L $1 && -r $1 ]]; }'
    awk '/^dg_auto_fps\(\) \{/{f=1} f{print} f&&/^}/{f=0}' src/templates/notify-agent.sh |
      sed "s|/root/.ssh/authorized_keys|$TEST_TMP/ak-root|"; } >"$TEST_TMP/dgfps.sh"
  printf '%s\n' "${pub% *} server-harden-digest" "$dgline" >"$TEST_TMP/ak-root"
  eq "dg_auto_fps：只认受限条目，不认同名备注" \
    "$(ssh-keygen -lf "$TEST_TMP/k2.pub" | awk '{print $2}')|" \
    "$(bash -c '. "$1"; dg_auto_fps digest; echo "|$(dg_auto_fps xui-backup)"' _ "$TEST_TMP/dgfps.sh" | paste -sd '')"
  ln -sf /dev/null "$TEST_TMP/ak-root-link"
  sed -i "s|$TEST_TMP/ak-root|$TEST_TMP/ak-root-link|" "$TEST_TMP/dgfps.sh"
  eq "dg_auto_fps：软链的 authorized_keys 不读" "" "$(bash -c '. "$1"; dg_auto_fps digest' _ "$TEST_TMP/dgfps.sh")"
else
  S "公钥计数（没有 ssh-keygen）"
fi

# ---------- 系统时区：首次运行问一次，回车 = 新加坡，答过不再问
# STATE_DIR 是 readonly：另起 bash，载入改了路径的副本；读写系统时区、判断终端都换成桩
sed -e "s|^readonly STATE_DIR=.*|readonly STATE_DIR=$TEST_TMP/tz|" "$1" >"$TEST_TMP/lib-tz.sh"
# tz_run 当前时区 终端(0/1) 输入 → 「设成的时区（没设为 -）|记下的时区」
tz_run() {
  V_CORE_NO_MAIN=1 bash -c '. "$1"; CUR=$2 TTY=$3; tz_current() { echo "$CUR"; }; tz_interactive() { ((TTY)); }
    tz_valid() { [[ ($1 == */* || $1 == UTC) && $1 != Bad/* ]]; }
    SET=-; tz_set() { SET=$1; }
    tz_ensure <<<"$4" >/dev/null 2>&1; echo "$SET|$(cat "$TZ_MARK" 2>/dev/null)"' _ "$TEST_TMP/lib-tz.sh" "$@"
}
# tz_case 当前时区 跑过旧版(0/1) 终端(0/1) 输入：从空的状态目录开始
tz_case() {
  mkdir -p "$TEST_TMP/tz" && find "$TEST_TMP/tz" -mindepth 1 -delete && mkdir "$TEST_TMP/tz/backups"
  (($2)) && touch "$TEST_TMP/tz/notify.conf"
  tz_run "$1" "$3" "$4"
}
eq "时区：回车 = 新加坡" "Asia/Singapore|Asia/Singapore" "$(tz_case UTC 0 1 "")"
eq "时区：选编号" "Asia/Shanghai|Asia/Shanghai" "$(tz_case UTC 0 1 2)"
eq "时区：答过以后不再问" "-|Asia/Shanghai" "$(tz_run UTC 1 "")"
eq "时区：保持当前不改系统" "-|UTC" "$(tz_case UTC 0 1 9)"
eq "时区：直接输入时区名" "Europe/Paris|Europe/Paris" "$(tz_case UTC 0 1 Europe/Paris)"
eq "时区：没有的时区重新问" "Asia/Hong_Kong|Asia/Hong_Kong" "$(tz_case UTC 0 1 $'Bad/Zone\n3')"
eq "时区：编号越界当时区名，重新问" "Asia/Tokyo|Asia/Tokyo" "$(tz_case UTC 0 1 $'10\n4')"
eq "时区：非交互运行不问也不记" "-|" "$(tz_case UTC 0 0 "")"
eq "时区：旧版设好新加坡的机器直接记下" "-|Asia/Singapore" "$(tz_case Asia/Singapore 1 1 2)"
eq "时区：新机器本来就是新加坡也要问" "Asia/Shanghai|Asia/Shanghai" "$(tz_case Asia/Singapore 0 1 2)"
eq "时区：旧版机器不是新加坡也要问" "Asia/Singapore|Asia/Singapore" "$(tz_case UTC 1 1 "")"

# ---------- 直达参数：--help 不要 root、不动系统；未知参数在检查 root 之前报错
out=$(bash "$1" --help 2>&1); rc=$?
eq "--help：不要 root 直接打印用法" "0:1" "$rc:$([[ $out == 用法：* && $out == *--status* ]] && echo 1)"
out=$(bash "$1" --no-such 2>&1); rc=$?
eq "未知参数：先报参数错误" "1:1" "$rc:$([[ $out == *"未知参数：--no-such"* ]] && echo 1)"

# ---------- 发布地址：build.sh 填入，脚本和启动器用同一个
eq "BASE_URL 已填入，下载地址由它生成" "1" \
  "$([[ $BASE_URL =~ ^https://[A-Za-z0-9.-]+ && $SCRIPT_URL == "$BASE_URL/v-core.sh" && $LAUNCHER_URL == "$BASE_URL/v.sh" && $LD_ROUTE_WEB == "$BASE_URL/route" ]] && echo 1)"
eq "启动器的下载地址与脚本一致" "base=$BASE_URL" "$(grep '^base=' dist/v.sh)"
eq "构建结果里没有漏填的占位符" "0" "$(cat "$1" dist/v.sh | grep -cE '@@(BASE_URL|RELEASE_KEY)@@')"
eq "发布公钥已填入脚本和启动器" "$(<release.pub)|key='$(<release.pub)'" "$RELEASE_KEY|$(grep '^key=' dist/v.sh)"
eq "README 里手动验签用的公钥与 release.pub 一致" "1" "$(grep -qF "namespaces=\"v-release\" $(<release.pub)'" README.md && echo 1)"
eq "SECURITY.md 里的公钥指纹与 release.pub 一致" "1" "$(grep -qF "$(ssh-keygen -lf release.pub | awk '{print $2}')" SECURITY.md && echo 1)"
eq "启动器的版本标记与 LAUNCHER_VER 一致" "# v-launcher-version: $LAUNCHER_VER" "$(grep '^# v-launcher-version:' dist/v.sh)"

# ---------- 快捷命令装在哪：已装过的优先；v 被别的程序占用（如 V 语言）时装成 vkit
sed -e "s|^readonly SHORTCUT=.*|readonly SHORTCUT=$TEST_TMP/sc/v|" -e "s|^readonly SHORTCUT_ALT=.*|readonly SHORTCUT_ALT=$TEST_TMP/sc/vkit|" \
  "$1" >"$TEST_TMP/lib-sc.sh"
# sc_case v的内容 vkit的内容 [命令]：空 = 不存在，ours = 自家启动器，其它 = 别的程序；默认输出 shortcut_path 的文件名
sc_case() {
  mkdir -p "$TEST_TMP/sc" && find "$TEST_TMP/sc" -mindepth 1 -delete
  local f c
  for f in v vkit; do
    c=$1; shift
    case $c in
      "") ;;
      ours) printf '#!/bin/sh\n# v-launcher-version: 7\n' >"$TEST_TMP/sc/$f" ;;
      *) echo "$c" >"$TEST_TMP/sc/$f" ;;
    esac
  done
  local cmd='p=$(shortcut_path) && echo "${p##*/}" || echo none'
  V_CORE_NO_MAIN=1 bash -c '. "$1"; eval "$2"' _ "$TEST_TMP/lib-sc.sh" "${1:-$cmd}"
}
eq "快捷命令：都空着装 v" "v" "$(sc_case "" "")"
eq "快捷命令：v 是自家的用 v" "v" "$(sc_case ours "")"
eq "快捷命令：v 被 V 语言占用装 vkit" "vkit" "$(sc_case "V 0.4.8" "")"
eq "快捷命令：v 被占、vkit 已装用 vkit" "vkit" "$(sc_case "V 0.4.8" ours)"
eq "快捷命令：已装 vkit 后 v 空出来也继续用 vkit" "vkit" "$(sc_case "" ours)"
eq "快捷命令：v、vkit 都被占用时不装" "none" "$(sc_case "V 0.4.8" "other")"
eq "快捷命令：提示语和 sb 用实际的命令名" "vkit|1" \
  "$(sc_case "V 0.4.8" "" 'echo "$(v_cmd)|$(sb_script | grep -c "exec $SHORTCUT_ALT nat")"')"

# ---------- 发布签名：启动器只运行验签通过的 v-core.sh，验不过用缓存；脚本装启动器前也验签
if command -v ssh-keygen >/dev/null && command -v curl >/dev/null; then
  ssh-keygen -q -t ed25519 -N '' -C t-release -f "$TEST_TMP/rk" </dev/null >/dev/null
  ssh-keygen -q -t ed25519 -N '' -C t-other -f "$TEST_TMP/rk2" </dev/null >/dev/null
  site=$TEST_TMP/site lcache=$TEST_TMP/lcache
  mkdir -p "$site"
  # 测试用启动器：下载地址改成本地目录（curl file://），公钥换成测试密钥，缓存放临时目录
  sed -e "s|^base=.*|base=file://$site|" -e "s|^key=.*|key='$(<"$TEST_TMP/rk.pub")'|" -e "s|^cache=.*|cache=$lcache|" \
    dist/v.sh >"$TEST_TMP/launcher"
  # pub_core 名字 [密钥] [版本号]：发布一个只打印名字的 v-core.sh 并签名（版本号默认 1.0.0）
  pub_core() {
    printf '#!/bin/bash\necho "%s $*"\nreadonly SCRIPT_VERSION="%s"\n' "$1" "${3:-1.0.0}" >"$site/v-core.sh"
    rm -f "$site/v-core.sh.sig"
    ssh-keygen -Y sign -f "${2:-$TEST_TMP/rk}" -n v-release "$site/v-core.sh" </dev/null >/dev/null 2>&1
  }
  run_l() { sh "$TEST_TMP/launcher" --x 2>&1; }
  pub_core new
  eq "启动器：签名正确，运行新版" "new --x" "$(run_l)"
  echo 'echo injected' >>"$site/v-core.sh"
  out=$(run_l)
  eq "启动器：内容被改，丢弃并用缓存" "1:new" "$([[ $out == *签名校验失败* && $out == *"new --x"* && $out != *injected* ]] && echo 1):$(sed -n 2p "$lcache/v-core.sh" | cut -d'"' -f2 | cut -d' ' -f1)"
  pub_core evil "$TEST_TMP/rk2"
  out=$(run_l)
  eq "启动器：别的密钥签名也拒绝" "1" "$([[ $out == *签名校验失败* && $out == *"new --x"* && $out != *evil* ]] && echo 1)"
  pub_core newer
  rm -f "$site/v-core.sh.sig"
  out=$(run_l)
  eq "启动器：没有签名文件按取不到处理" "1" "$([[ $out == *无法获取最新版* && $out == *"new --x"* ]] && echo 1)"
  pub_core newer "" 1.1.0
  eq "启动器：新版本照常运行" "newer --x" "$(run_l)"
  pub_core same "" 1.1.0
  eq "启动器：版本号相同也照常运行" "same --x" "$(run_l)"
  pub_core old "" 1.0.9
  out=$(run_l)
  eq "启动器：比缓存旧的版本不用（防回退）" "1" "$([[ $out == *比本地缓存的版本旧* && $out == *"same --x"* && $out != *"old --x"* ]] && echo 1)"
  pub_core old2 "" 0.9.10
  eq "启动器：版本号逐段按数字比较" "1" "$([[ $(run_l) == *比本地缓存的版本旧* ]] && echo 1)"
  rm -f "$lcache/v-core.sh"
  pub_core evil "$TEST_TMP/rk2"
  run_l >/dev/null; rc=$?
  eq "启动器：没有缓存又验签失败时退出，不运行" "1:" "$rc:$(ls "$lcache")"
  # 脚本里的 release_verify / launcher_ok：公钥换成测试密钥的副本
  sed "s|^readonly RELEASE_KEY=.*|readonly RELEASE_KEY='$(<"$TEST_TMP/rk.pub")'|" "$1" >"$TEST_TMP/lib-sig.sh"
  pub_core good
  cp "$TEST_TMP/launcher" "$TEST_TMP/launcher-other"
  sed -i "s|^key=.*|key='$(<"$TEST_TMP/rk2.pub")'|" "$TEST_TMP/launcher-other"
  eq "release_verify：签名对 / 被改 / 启动器版本与公钥" "0 1 0 1" "$(V_CORE_NO_MAIN=1 bash -c '. "$1"; s=$2
    release_verify "$s/v-core.sh" "$s/v-core.sh.sig"; a=$?
    cp "$s/v-core.sh" "$s/x"; echo x >>"$s/x"; release_verify "$s/x" "$s/v-core.sh.sig"; b=$?
    launcher_ok "$3"; c=$?; launcher_ok "$4"; d=$?
    echo "$a $((b != 0)) $c $((d != 0))"' _ "$TEST_TMP/lib-sig.sh" "$site" "$TEST_TMP/launcher" "$TEST_TMP/launcher-other")"
else
  S "发布签名（没有 ssh-keygen 或 curl）"
fi

# ---------- 调用到的函数都有定义（防止 shortcut_wrapper 这类漏定义）
# 行首形如 xx_yy 的词：排除 nginx 指令（行尾 ;）、jq 内置函数、Python 模板，以及只在模板里定义的函数（文件里有「名字()」）
undef=$(awk '
  /<<'\''__TPL__'\''/ { in_tpl = 1; is_py = 0; next }
  in_tpl && /^__TPL__$/ { in_tpl = 0; is_py = 0; next }
  in_tpl && /^#!.*python/ { is_py = 1; next }
  in_tpl && is_py { next }
  /^[[:space:]]+[a-z][a-z0-9]*_[a-z0-9_]+( |$)/ && !/;[[:space:]]*$/ { print $1 }
' "$1" | sort -u |
  while read -r fn; do
    [[ $fn == to_entries ]] && continue
    declare -F "$fn" >/dev/null || command -v "$fn" >/dev/null || grep -q "^[[:space:]]*$fn()" "$1" || echo "$fn"
  done)
eq "被调用的 xx_yy 形式函数都有定义" "" "$undef"

# ---------- BBR 自动调优
eq "bbr_rtt_summary 取最远点、算丢包" "109 11 9" "$(printf '%s\n' '北京 电信 94 1' '北京 联通 88 0' '北京 移动 61 1' '上海 电信 47 0' '上海 联通 63 1' '上海 移动 40 0' '广东 电信 100 0' '广东 联通 89 0' '广东 移动 109 0' | bbr_rtt_summary)"
eq "bbr_rtt_summary 全不通" "0 100 0" "$(printf '%s\n' '北京 电信 - 3' '北京 联通 - 3' | bbr_rtt_summary)"
out=$(bbr_conf auto 464 560 109)
[[ $out == *"# profile: auto 560Mbps/109ms"* && $out == *"rmem_max = $((32 << 20))"* ]] && T "bbr_conf auto" || F "bbr_conf auto" "$out"
eq "bbr_profile_name auto" "自动 560Mbps/109ms" "$(bbr_profile_name "auto 560Mbps/109ms")"
out=$(bbr_conf landing 1024 448 2)
[[ $out == *"# profile: landing 448Mbps/2ms"* && $out == *"rmem_max = $((8 << 20))"* ]] && T "bbr_conf landing 短延迟取 8MB 下限" || F "bbr_conf landing" "$out"
eq "bbr_profile_name landing" "落地 448Mbps/2ms" "$(bbr_profile_name "landing 448Mbps/2ms")"
eq "bbr_landing_targets 地址解析" "relay.example.com 443|relay.example.com 8443|2001:db8::1 443|2001:db8::1 8443|192.0.2.1 22" \
  "$(for a in relay.example.com relay.example.com:8443 2001:db8::1 '[2001:db8::1]:8443' 192.0.2.1:22; do bbr_landing_targets "$a" | awk '$1 == "中转机" {print $3, $4}'; done | paste -sd'|')"
eq "bbr_landing_targets 不填中转机只测网站" "3 0" "$(bbr_landing_targets "" | grep -c ' 443$') $(bbr_landing_targets "" | grep -c '^中转机')"
eq "bbr_cwnd_pick 低丢包" 32 "$(bbr_cwnd_pick 11)"
eq "bbr_cwnd_pick 高丢包" 16 "$(bbr_cwnd_pick 29)"
(
  fx=$TEST_TMP/cwnd-fixture
  mkdir -p "$fx"
  export PATH="$fx:$PATH" VKIT_TEST_ROUTES="$fx/routes"
  cat >"$fx/ip" <<'EOF'
#!/bin/sh
case "$*" in
  'route show default'|'-4 route show default') cat "$VKIT_TEST_ROUTES" ;;
  '-6 route show default') : ;;
  '-4 route change '*) shift 3; printf '%s\n' "$*" >"$VKIT_TEST_ROUTES" ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$fx/ip"
  has_systemd() { return 0; }
  systemctl() {
    printf '%s\n' "$*" >>"$fx/systemctl.calls"
    if [[ $1 == --version ]]; then printf 'systemd %s\n' "$version"; fi
  }
  networkctl() {
    printf '%s\n' "$3" >>"$fx/networkctl.calls"
    case $3 in
      eth0) printf ' State: routable (configuring)\n Network File: %s/wan.network\n' "$fx" ;;
      eth1) printf ' State: routable (unmanaged)\n Network File: %s/wan.network\n' "$fx" ;;
      eth2) printf ' State: routable (configured)\n Network File: %s/missing.network\n' "$fx" ;;
    esac
    awk 'BEGIN {for (i = 0; i < 12000; i++) print "networkctl log line after link state"}'
  }
  touch "$fx/wan.network"
  route='default via 192.0.2.1 dev eth0 proto dhcp metric 100'
  printf '%s\n' "$route" >"$VKIT_TEST_ROUTES"
  dropin=$CWND_NETWORKD_DIR/wan.network.d/$CWND_DROPIN
  version=254
  bbr_cwnd_dropins 32
  [[ ! -e $dropin && ! -e $fx/networkctl.calls ]] && T "旧 systemd 跳过 DHCP drop-in" || F "旧 systemd 跳过 DHCP drop-in" "探测了 networkctl 或创建了配置"
  version=255
  printf '%s\n' 'default via 192.0.2.1 dev eth0 proto static' 'default via 192.0.2.1 dev eth1 proto dhcp' \
    'default via 192.0.2.1 dev eth2 proto dhcp' >"$VKIT_TEST_ROUTES"
  bbr_cwnd_dropins 32
  eq "DHCP drop-in 只探测 DHCP 路由网卡" $'eth1\neth2' "$(<"$fx/networkctl.calls")"
  [[ ! -d $CWND_NETWORKD_DIR ]] && T "非 networkd 管理或找不到 .network 时跳过" || F "非 networkd 管理或找不到 .network 时跳过" "创建了配置目录"
  printf '%s\n' "$route" >"$VKIT_TEST_ROUTES"
  bbr_cwnd_set 32 >/dev/null
  eq "初始窗口立即写入路由" "$route initcwnd 32 initrwnd 32" "$(<"$VKIT_TEST_ROUTES")"
  eq "新建 networkd DHCPv4 drop-in" $'# 由 vkit 生成\n[DHCPv4]\nInitialCongestionWindow=32\nInitialAdvertisedReceiveWindow=32' "$(cat "$dropin" 2>/dev/null)"
  [[ -f $CWND_UNIT_FILE ]] && T "写 drop-in 时保留开机服务" || F "写 drop-in 时保留开机服务" "单元文件缺失"
  old=$CWND_NETWORKD_DIR/old.network.d
  empty=$CWND_NETWORKD_DIR/empty.network.d
  mkdir -p "$old" "$empty"
  touch "$old/40-user.conf" "$old/$CWND_DROPIN" "$empty/$CWND_DROPIN"
  bbr_cwnd_set 16 >/dev/null
  eq "重新设置窗口更新 drop-in" $'# 由 vkit 生成\n[DHCPv4]\nInitialCongestionWindow=16\nInitialAdvertisedReceiveWindow=16' "$(cat "$dropin" 2>/dev/null)"
  [[ -e $old/40-user.conf && ! -e $old/$CWND_DROPIN && ! -d $empty ]] &&
    T "重新设置窗口清理旧 drop-in 和空目录" || F "重新设置窗口清理旧 drop-in 和空目录" "旧配置清理不完整"
  bbr_cwnd_off >/dev/null
  eq "撤销窗口恢复运行时路由" "$route" "$(<"$VKIT_TEST_ROUTES")"
  [[ ! -d ${dropin%/*} && ! -e $CWND_UNIT_FILE && ! -e $CWND_SCRIPT && -e $old/40-user.conf ]] &&
    T "撤销窗口清理 drop-in 和开机服务" || F "撤销窗口清理 drop-in 和开机服务" "撤销清理不完整"
  grep -Eq '^(reload|restart|reload-or-restart) .*systemd-networkd' "$fx/systemctl.calls" &&
    F "设置和撤销窗口时不重载 networkd" "执行了重载" || T "设置和撤销窗口时不重载 networkd"
)
eq "bbr_rtt_summary 无有效样本的点不参与延迟和丢包" "94 0 1" "$(printf '%s\n' '北京 电信 94 0' '北京 移动 - 3' | bbr_rtt_summary)"
eq "bbr_upload_calc 扣除握手耗时" "800" "$(bbr_upload_calc 0.25 0.75 50000000)"
eq "bbr_upload_calc 极短总时间回退 total" "800" "$(bbr_upload_calc 0.50 0.50 50000000)"
eq "bbr_upload_calc 0 字节输出空" "" "$(bbr_upload_calc 0.1 1.0 0)"
for v in 4.13.0 5.10.0-30-amd64 6.12.117+deb13-amd64 6.18.63-x64v3-xanmod1; do bbr_kernel_ge 4 13 "$v" && T "bbr_kernel_ge 4.13：$v" || F "bbr_kernel_ge 4.13：$v" "应为真"; done
for v in 4.9.0-19-amd64 4.12.14 3.10.0-1160.el7.x86_64; do bbr_kernel_ge 4 13 "$v" && F "bbr_kernel_ge 4.13：$v" "应为假" || T "bbr_kernel_ge 4.13：$v 拒绝"; done
eq "bbr_hbytes" "16MB|6.5MB|208KB|不限|?" "$(bbr_hbytes 16777216)|$(bbr_hbytes 6815744)|$(bbr_hbytes 212992)|$(bbr_hbytes 不限)|$(bbr_hbytes "")"
out=$(bbr_diff_show $'方案|未设置\n拥塞控制|bbr' $'方案|自动 553Mbps/95ms\n拥塞控制|bbr' | sed 's/\x1b\[[0-9;]*m//g')
[[ $out == *"方案"*"未设置"*"→ 自动 553Mbps/95ms"* && $out == *"拥塞控制"*"（不变）"* && $out == *"共 1 项有变化"* ]] &&
  T "bbr_diff_show" || F "bbr_diff_show" "$out"

# ---------- 代理用户滥用监控（notify-agent 的 xr_* 函数，单独从模板取出来测）
xr_lib=$TEST_TMP/xr-lib.sh
{ sed -n "/^readonly XR_AWK='/,/^'\$/p" src/templates/notify-agent.sh
  awk '/^(xr_[a-z_]+|chk_xray|al_[a-z_]+|dg_clean)\(\) \{/{f=1} f{print} f&&/^}/{f=0}' src/templates/notify-agent.sh; } >"$xr_lib"
# xr_run 函数调用...：子 shell 里跑，S（状态数组）与本文件的 S()（SKIP）同名，先去掉函数
# shellcheck disable=SC1090
xr_run() ( unset -f S; declare -A S=(); NOW=1700000000 XR_COOL=21600 XR_HOUR=3600 XR_STALE=900 XR_MAXREAD=33554432 XR_SB_UNIT=none; . "$xr_lib"; "$@" )
xr_line() { printf '2026/11/16 18:18:37.1 from %s accepted %s [in >> %s] email: %s\n' "$@"; }
xr_f() { awk -F'\037' -v f="$1" '{print $f}'; }   # 取 xr_scan 输出的第 f 列

al_t() { al_save k1 u1 t1; NOW=1700000100; al_save k2 u2 't2 `x`'; al_list 1700000000; }
out=$(AL_DIR=$TEST_TMP/al xr_run al_t 2>&1 | grep -v '^以下')
eq "al_save / al_list：只列起点之后的告警，去掉反引号" $'@@ ALERT 1700000100\nuser: u2\nt2 x' "$out"
al_t2() { al_user_ok 'a;b' && echo y; al_user_ok 'a b' && echo y; al_user_ok '用户_1@x' && echo ok; }
out=$(xr_run al_t2)
eq "al_user_ok：拒绝分号、空格，接受中文" ok "$out"
# 目标里夹带 " email: 别人" 不能冒充 / 隐藏用户；控制字符（\037 分隔符）不能串列
out=$({ xr_line 1.2.3.4:5 'tcp:x.com email: admin :443' direct eve; xr_line 1.2.3.4:5 $'tcp:a\037b`c.com:443' direct bob; } |
  xr_run xr_scan | awk -F'\037' '{print $1, NF}' | sort | paste -sd'|')
eq "xr_scan：用户取行尾 email，目标里的分隔符不串列" "bob 20|eve 20" "$out"
out=$({ xr_line 1.2.3.4:5 'tcp:x.com email: admin :443' direct eve; xr_line 1.2.3.4:5 tcp:b.com:443 direct $'bo\037b'; } |
  xr_run xr_scan | awk -F'\037' '{print $1}' | sort | paste -sd'|')
eq "xr_scan：用户名里的控制字符换成 ?" "bo?b|eve" "$out"
out=$(for i in $(seq 25); do xr_line '[2001:db8::1]:5555' "tcp:9.9.9.9:$((1000 + i))" blocked u; done | xr_run xr_scan | xr_f 7)
eq "xr_scan：IPv6 来源也能认出拦截出站" 25 "$out"
out=$(for i in $(seq 250); do xr_line 1.2.3.4:5 tcp:[2001:DB8::9]:38028 direct u; done | TG_XR_TRUST="2001:db8::9" xr_run xr_scan | xr_f 15)
eq "xr_scan：不监控的目标不分大小写" 0 "$out"
out=$(for i in $(seq 250); do xr_line 1.2.3.4:5 tcp:Proxy.Example.com:8443 direct u; done | TG_XR_TRUST="proxy.example.com" xr_run xr_scan | xr_f 15)
eq "xr_scan：不监控的目标可以是域名" 0 "$out"
out=$({ xr_line 1.2.3.4:5 tcp:9.9.9.9:443 direct u; xr_line 5.6.7.8:5 tcp:9.9.9.9:443 direct u
  xr_line '[2001:db8::1]:5' tcp:9.9.9.9:443 direct u; xr_line '[2400:cb00::1]:5' tcp:9.9.9.9:443 direct u; } | xr_run xr_scan | xr_f 4)
eq "xr_scan：双栈的来源网段按 v4 / v6 较大者计" 2 "$out"
out=$(for i in $(seq 60); do xr_line 1.2.3.4:5 "udp:10.0.$i.1:3478" direct u; xr_line 1.2.3.4:5 "udp:9.9.9.9:$((50000 + i))" direct u; done | xr_run xr_scan | awk -F'\037' '{print $11, $13}')
eq "xr_scan：STUN 扫多台、临时端口连一串不算扫描" "1 1" "$out"
out=$(for i in $(seq 250); do xr_line 1.2.3.4:5 udp:162.159.207.0:3478 direct u; done | xr_run xr_scan | xr_f 15)
eq "xr_scan：STUN 单目标连接按 1/5 折算" 50 "$out"
xr_dup() {
  local -A msg=() kinds=() srcs=()
  for i in $(seq 25); do xr_line 1.2.3.4:5 "tcp:9.9.9.9:$i" direct u; done | xr_scan 5m >"$TEST_TMP/xr5"
  xr_eval 5m <"$TEST_TMP/xr5"; xr_eval 1h <"$TEST_TMP/xr5"
  printf '%s' "${msg[u]:-}" | grep -c '单目标多端口'
}
eq "xr_eval：5m 和 1h 同时超标只报一次" 1 "$(xr_run xr_dup)"
eq "xr_eval：阈值 0 不查、前导零不报错" "0 0" "$(TG_XR_VPORTS=0 xr_run xr_dup) $(TG_XR_VPORTS=030 xr_run xr_dup 2>&1)"
xr_stale() {
  local log=$TEST_TMP/xr-access.log
  TG_XR_LOG=$log TG_XR_GB=0; : >"$log"
  send() { echo SENT; }; host() { echo h; }; fmt_time() { echo t; }
  local o=$TEST_TMP/xr-sent
  S[xr_tts]=$((NOW - 300)); chk_xray >"$o"; echo -n "a$(grep -c SENT "$o") "   # 首次：只记位置
  for i in $(seq 400); do xr_line 1.2.3.4:5 tcp:9.9.9.9:22 direct u; done >>"$log"
  NOW=$((NOW + 3 * 3600)); chk_xray >"$o"; echo -n "b$(grep -c SENT "$o") "    # 停了 3 小时：不评估
  for i in $(seq 250); do xr_line 1.2.3.4:5 tcp:9.9.9.9:22 direct u; done >>"$log"
  NOW=$((NOW + 300)); chk_xray >"$o"; echo -n "c$(grep -c SENT "$o")"          # 恢复正常：新增 250 行照常报
}
eq "chk_xray：停过很久后不把积压日志当 5 分钟算" "a0 b0 c1" "$(xr_run xr_stale 2>&1)"
xr_keys() { local a b c; xr_key 张三 a; xr_key 李四 b; xr_key alice c; echo "$([[ $a != "$b" ]] && echo diff) $c"; }
eq "xr_key：中文用户名不撞键，ASCII 原样" "diff alice" "$(xr_run xr_keys)"
xr_hits() { for t in abc -5 1.5 4; do xr_hit 9 "$t" && echo -n "yes" || echo -n "no "; done; }
eq "xr_hit：非法阈值当不查、不中止" "no no no yes" "$(xr_run xr_hits)"
xr_scan_cool() {
  local -A msg=() kinds=() srcs=()
  S[xra_vscan_u]=$NOW   # 单目标多端口还在冷却
  for i in $(seq 150); do xr_line 1.2.3.4:5 "tcp:9.9.9.9:$i" direct u; done | xr_scan 5m >"$TEST_TMP/xr5"
  xr_eval 5m <"$TEST_TMP/xr5"; echo "[${kinds[u]:-}]"
}
eq "xr_eval：单目标多端口冷却中不改报疑似扫描" "[]" "$(xr_run xr_scan_cool)"
xr_gb() {
  local o=$TEST_TMP/xr-sent
  TG_XR_LOG=$TEST_TMP/none; send() { echo SENT; }; host() { echo h; }; fmt_time() { echo t; }; fmt_gb() { echo "$1"; }
  xr_skip_list() { :; }
  sqlite3() { cat "$TEST_TMP/xr-traffic"; }
  XUI_DB=$TEST_TMP/xr.db; : >"$XUI_DB"
  printf 'u\t0\n' >"$TEST_TMP/xr-traffic"; TG_XR_GB=10; S[xr_tts]=$((NOW - 300)); chk_xray >"$o"   # 首次：只记基准
  TG_XR_GB=0; for d in 1 2 3; do NOW=$((NOW + 300)); chk_xray >"$o"; done                      # 关了流量项
  printf 'u\t%s\n' $((170 * 10 ** 9)) >"$TEST_TMP/xr-traffic"
  TG_XR_GB=10; NOW=$((NOW + 300)); chk_xray >"$o"; echo -n "a$(grep -c SENT "$o") "           # 再打开：不报
  printf 'u\t%s\n' $((185 * 10 ** 9)) >"$TEST_TMP/xr-traffic"
  NOW=$((NOW + 300)); chk_xray >"$o"; echo -n "b$(grep -c SENT "$o")"                          # 5 分钟 15GB：报
}
# 新开 bash 跑：这里 source 的 v-core 把 XUI_DB 设成了只读
xr_fresh() {
  bash -c "$(declare -f "$1" xr_line); declare -A S=(); NOW=1700000000 XR_COOL=21600 XR_HOUR=3600 XR_STALE=900
    XR_MAXREAD=33554432 XR_SB_UNIT=none TEST_TMP=$(printf %q "$TEST_TMP"); . $(printf %q "$xr_lib"); $1"
}
eq "chk_xray：流量项关过再开不把期间累计当 5 分钟" "a0 b1" "$(xr_fresh xr_gb 2>&1)"
xr_sbp() {
  journalctl() { printf '%s\n' \
    'INFO [111 0ms] inbound/vless[in]: inbound connection from 1.2.3.4:5' \
    'INFO [111 1ms] inbound/vless[in]: [alice] inbound connection to 9.9.9.9:443' \
    'INFO [222 0ms] inbound/vless[in]: inbound connection from [2001:db8::1]:5' \
    'INFO [222 1ms] inbound/vless[in]: [bob] inbound packet connection to 8.8.8.8:53'; }
  xr_sb_src 0
}
eq "xr_sb_src：TCP、UDP（packet）会话都取到来源" $'@sb alice 1.2.3.4\n@sb bob 2001:db8::1\n.' "$(xr_run xr_sbp; echo .)"

# ---------- 租用 IPv6 监控（notify-agent 的 chk_v6，单独从模板取出来测）
v6_lib=$TEST_TMP/v6-lib.sh
awk '/^(v6_[a-z_]+|chk_v6)\(\) \{/{f=1} f{print} f&&/^}/{f=0}' src/templates/notify-agent.sh >"$v6_lib"
# v6_sim 步骤...：子 shell 里依次跑 chk_v6，每步「ADDRS|DOWN|ALL|BINDS|SENDOK」，输出每步发出的消息标题（无则 -）
# shellcheck disable=SC1090,SC2329
v6_sim() (
  unset -f S; declare -A S=(); NOW=1700000000 TG_V6_FAIL=${FAIL:-3}
  . "$v6_lib"
  host() { echo h; }; fmt_time() { echo t; }; fmt_dur() { echo "$(($1 / 60))m"; }
  v6_addrs() { printf '%s\n' $ADDRS; }
  v6_probe() { [[ -z ${1:-} || " $DOWN " != *" $1 "* ]]; }
  v6_binds() { printf '%s\n' $BINDS; }
  ip() { local a; for a in $ALL; do echo "2: eth0 inet6 $a/128 scope global"; done; }
  send() { out+="${1%%$'\n'*}"; local l; while read -r l; do [[ $l == [➖➕❌🌐]* ]] && out+=" ${l//\`/}"; done <<<"$1"; [[ $SENDOK == 1 ]]; }
  local step out
  for step in "$@"; do
    IFS='|' read -r ADDRS DOWN ALL BINDS SENDOK <<<"$step"
    : "${ALL:=$ADDRS}" "${SENDOK:=1}"
    out=""; chk_v6; echo "${out:--}"; NOW=$((NOW + 300))
  done
)
A=2001:db8::a B=2001:db8::b C=2001:db8::c
eq "chk_v6：首次只记下地址；变化连续 2 次一致才报" \
  $'-\n-\n🔄 租用 IPv6 变化 · h ➖ '"$B"' ➕ '"$C"$'\n-' \
  "$(v6_sim "$A $B" "$A $C" "$A $C" "$A $C")"
eq "chk_v6：变化中途又变回去不报" $'-\n-\n-\n-' "$(v6_sim "$A $B" "$A $C" "$A $B" "$A $B")"
eq "chk_v6：连续 3 次不通才报，只报一次，恢复时报" \
  $'-\n-\n🔴 租用 IPv6 出不了网 · h 🌐 '"$A"$' ❌ 连续 3 次探测失败\n-\n✅ 租用 IPv6 恢复出网 · h 🌐 '"$A"'　中断约 20m' \
  "$(v6_sim "$A|$A" "$A|$A" "$A|$A" "$A|$A" "$A")"
eq "chk_v6：中间通一次计数清零" $'-\n-\n-\n-' "$(v6_sim "$A|$A" "$A|$A" "$A" "$A|$A")"
r="🔴 租用 IPv6 出不了网 · h 🌐 $A ❌ 连续 2 次探测失败"
eq "chk_v6：发送失败下次重发，成功后不再发" $'-\n'"$r"$'\n'"$r"$'\n'"$r"$'\n-' \
  "$(FAIL=2 v6_sim "$A|$A" "$A|$A|||0" "$A|$A|||0" "$A|$A" "$A|$A")"
eq "chk_v6：TG_V6_FAIL=0 不探测" $'-\n-\n-' "$(FAIL=0 v6_sim "$A|$A" "$A|$A" "$A|$A")"
eq "chk_v6：x-ui 出站绑的地址不在本机报一次，回来报恢复" \
  $'🟠 x-ui 出站绑定失效 · h ❌ att-2 → '"$C"$' 不在本机\n-\n✅ x-ui 出站绑定恢复 · h' \
  "$(v6_sim "$A||$A|att-1@$A att-2@$C" "$A||$A|att-1@$A att-2@$C" "$A||$A $C|att-1@$A att-2@$C")"

# ---------- 每周 IP 送中检测（notify-agent 的 chk_geo）
geo_lib=$TEST_TMP/geo-lib.sh
{ grep '^readonly GEO_INT=' src/templates/notify-agent.sh
  awk '/^(geo_[a-z_]+|chk_geo)\(\) \{/{f=1} f{print} f&&/^}/{f=0}' src/templates/notify-agent.sh; } >"$geo_lib"
# shellcheck disable=SC1090,SC2329
geo_sim() (
  unset -f S; declare -A S=(); NOW=1700000000
  . "$geo_lib"
  host() { echo h; }; fmt_time() { echo t; }; sleep() { :; }
  geo_targets() { printf 'IPv4 (1.2.3.4)\t-4\t\n租用 IPv6 (%s)\t-6\t%s\n' "$A" "$A"; }
  local seq=("$@") out="" idxf=$TEST_TMP/geo-idx
  echo 0 >"$idxf"
  geo_probe_once() { local i; i=$(<"$idxf"); echo $((i + 1)) >"$idxf"; echo "${seq[i]:-ok:US}"; }
  send() { out+="${1%%$'\n'*}"; }
  chk_geo; echo "${out:--}"
  out=""; NOW=$((NOW + 300)); chk_geo; echo "${out:--}"          # 未满 7 天跳过
  out=""; NOW=$((NOW + 604800)); chk_geo; echo "${out:--}"       # 满 7 天再查
)
eq "chk_geo：正常时完全静默不通知" $'-\n-\n-' "$(geo_sim ok:US ok:US ok:US ok:US)"
eq "chk_geo：偶发一次 CN 二次复测恢复不误报" $'-\n-\n-' "$(geo_sim cn:CN ok:US ok:US ok:US ok:US)"
eq "chk_geo：连续两次确认送中才报，7 天内不重复报" \
  $'🚨 IP 疑似被 Google 送中 · h\n-\n-' \
  "$(geo_sim ok:US cn:CN cn:CN ok:US ok:US)"

# ---------- SSH 登录合并（notify-agent 的 login_push，单独从模板取出来测）
login_lib=$TEST_TMP/login-lib.sh
{ grep '^readonly LOGIN_' src/templates/notify-agent.sh
  awk '/^login_(push|msg)\(\) \{/{f=1} f{print} f&&/^}/{f=0}' src/templates/notify-agent.sh; } >"$login_lib"
# login_sim 步骤...：子 shell 里依次跑 login_push，每步「秒数偏移 tty known pwd [key] [EDITOK]」，
# 输出每步的动作：send/edit + 标题 + 会话行（静音 send 记作 send~）
# shellcheck disable=SC1090,SC2329
login_sim() (
  STATE=$(mktemp -d "$TEST_TMP/login.XXXXXX"); TG_QUIET_KNOWN=1
  . "$login_lib"
  host() { echo h; }; fmt_time() { echo t; }
  mids=100
  pick() { local l; out+="${1%%$'\n'*}"; while read -r l; do [[ $l == 💻* || $l == ⏮* ]] && out+=" ${l%%　*}${l#*　}"; done <<<"$1"; }
  send() { out+="send${2:+~} "; pick "$1"; TG_MID=$((++mids)); }
  edit() { [[ $EDITOK == 1 ]] || { out+="edit✗ "; return 22; }; out+="edit#$1 "; pick "$2"; }
  local step off tty known pwd key out
  for step in "$@"; do
    read -r off tty known pwd key EDITOK <<<"$step"
    : "${key:=root|1.2.3.4|SHA256:x}" "${EDITOK:=1}"
    out=""; login_push "$key" root 1.2.3.4 公钥 "$tty" "$known" "$pwd" $((1700000000 + off)); echo "$out"
  done
)
eq "login_push：连续登录合并成一条，后续改写次数" \
  $'send 🔐 SSH 登录 · h 💻 会话无终端（sftp / scp / 远程命令）\nedit#101 🔐 SSH 登录 ×2 · h 💻 会话无终端 ×2 ⏮ 首次22:13:20\nedit#101 🔐 SSH 登录 ×3 · h 💻 会话交互终端 ×1 · 无终端 ×2 ⏮ 首次22:13:20' \
  "$(login_sim "0 0 0 0" "10 0 1 0" "20 1 1 0")"
eq "login_push：常用来源首条静音；间隔超过 1 小时另起一条" \
  $'send~ 🔐 SSH 登录 · h 💻 会话无终端（sftp / scp / 远程命令）\nsend~ 🔐 SSH 登录 · h 💻 会话无终端（sftp / scp / 远程命令）' \
  "$(login_sim "0 0 1 0" "3601 0 1 0")"
eq "login_push：不同公钥 / 来源分开；密码登录每次单独发、响铃" \
  $'send~ 🔐 SSH 登录 · h 💻 会话无终端（sftp / scp / 远程命令）\nsend~ 🔐 SSH 登录 · h 💻 会话无终端（sftp / scp / 远程命令）\nsend 🚨 SSH 密码登录 · h 💻 会话交互终端\nsend 🚨 SSH 密码登录 · h 💻 会话交互终端\nedit#101 🔐 SSH 登录 ×2 · h 💻 会话无终端 ×2 ⏮ 首次22:13:20' \
  "$(login_sim "0 0 1 0" "1 0 1 0 root|1.2.3.4|SHA256:y" "2 1 1 1 root|1.2.3.4|password" "3 1 1 1 root|1.2.3.4|password" "4 0 1 0")"
eq "login_push：改写失败（消息被删）另发一条，从 1 重新计数" \
  $'send 🔐 SSH 登录 · h 💻 会话无终端（sftp / scp / 远程命令）\nedit✗ send~ 🔐 SSH 登录 · h 💻 会话无终端（sftp / scp / 远程命令）\nedit#102 🔐 SSH 登录 ×2 · h 💻 会话无终端 ×2 ⏮ 首次22:13:30' \
  "$(login_sim "0 0 0 0" "10 0 1 0 root|1.2.3.4|SHA256:x 0" "20 0 1 0")"
eq "login_push：同一条最多合并 6 小时" \
  $'send~ 🔐 SSH 登录 · h 💻 会话无终端（sftp / scp / 远程命令）\nedit#101 🔐 SSH 登录 ×2 · h 💻 会话无终端 ×2 ⏮ 首次22:13:20\nsend~ 🔐 SSH 登录 · h 💻 会话无终端（sftp / scp / 远程命令）' \
  "$(login_sim "0 0 1 0" "3000 0 1 0" "21601 0 1 0")"

# ---------- sshd_config 的 Include
inc_case() { printf "$1" >"$SSHD_CONFIG"; ensure_include >/dev/null 2>&1; cat "$SSHD_CONFIG"; echo .; }
eq "ensure_include：镜像把密码选项写在 Include 前，Include 移到顶部且不重复" \
  $'Include /etc/ssh/sshd_config.d/*.conf\nPasswordAuthentication yes\n# x\nPort 22\n.' \
  "$(inc_case 'PasswordAuthentication yes\n# x\nInclude /etc/ssh/sshd_config.d/*.conf\nPort 22\n')"
eq "ensure_include：Include 已是第一条指令时不动" $'# c\n\ninclude /etc/ssh/sshd_config.d/*.conf\nPort 22\n.' \
  "$(inc_case '# c\n\ninclude /etc/ssh/sshd_config.d/*.conf\nPort 22\n')"
eq "ensure_include：没有 Include 时加到顶部" $'Include /etc/ssh/sshd_config.d/*.conf\nPort 22\n.' "$(inc_case 'Port 22\n')"


# ---------- 巡检摘要（notify-agent 的 dg_* 函数）
dg_lib=$TEST_TMP/dg-lib.sh
awk '/^dg_(diff|clean)\(\) \{/{f=1} f{print} f&&/^}/{f=0}' src/templates/notify-agent.sh >"$dg_lib"
printf '公钥\t/root SHA256:aa me\t无限制\n定时任务\t/etc/crontab\t#111\nSSH 配置\tpasswordauthentication\tno\n开机自启\tfoo.service\t-\n' >"$TEST_TMP/dg-old"
printf '公钥\t/root SHA256:aa me\t无限制\n公钥\t/root SHA256:bb x\t无限制\n定时任务\t/etc/crontab\t#222\nSSH 配置\tpasswordauthentication\tyes\n' >"$TEST_TMP/dg-new"
# shellcheck disable=SC1090
out=$(. "$dg_lib"; dg_diff "$TEST_TMP/dg-old" "$TEST_TMP/dg-new" | paste -sd'|')
eq "dg_diff：增 / 删 / 改值 / 改内容" "- 删除 开机自启：foo.service|~ 改动 SSH 配置：passwordauthentication（no → yes）|~ 改动 定时任务：/etc/crontab（内容有改动）|+ 新增 公钥：/root SHA256:bb x（无限制）" "$out"
# shellcheck disable=SC1090
out=$(. "$dg_lib"; printf '%s\n' "a\`b<c>\$d" "$(printf '中%.0s' {1..200})" | dg_clean | { read -r a; read -r b; echo "$a ${#b}"; })
eq "dg_clean：去掉反引号 / 尖括号，截断不留半个汉字" "abcd 133" "$out"
