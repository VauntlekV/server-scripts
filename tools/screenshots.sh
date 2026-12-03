#!/usr/bin/env bash
# 生成 README 里的界面截图（docs/images/*.svg）：用 dist/v-core.sh 的真实界面代码，
# 主机名、端口等换成演示值，不需要 root，不改本机。改了菜单后重新运行：tools/screenshots.sh
set -euo pipefail
cd "$(dirname "$0")/.."
./build.sh >/dev/null
mkdir -p docs/images

# demo 函数名：在演示环境里执行，输出带颜色码
demo() {
  V_CORE_NO_MAIN=1 bash -c '
    . dist/v-core.sh
    C_R=$'"'"'\e[31m'"'"' C_G=$'"'"'\e[32m'"'"' C_Y=$'"'"'\e[33m'"'"' C_B=$'"'"'\e[36m'"'"' C_W=$'"'"'\e[1m'"'"' C_D=$'"'"'\e[2m'"'"' C_0=$'"'"'\e[0m'"'"'
    OS_DESC="Debian GNU/Linux 13 (trixie)"
    hostname() { echo demo; }
    term_cols() { echo 100; }
    sshd_get() { case $1 in passwordauthentication) echo no ;; permitrootlogin) echo prohibit-password ;; esac; }
    key_count() { echo 2; }
    ssh_ports() { echo 22; }
    ensure_shortcut() { :; }
    v_cmd() { echo v; }
    clear() { :; }
    sleep() { :; }
    tz_current() { echo Etc/UTC; }
    "$1"' _ "$1"
}

# 主菜单：输入 0 退出；read 的提示符在非终端下不显示，补上
{ demo menu <<<0; printf ' \e[36m›\e[0m 请选择: \n'; } | python3 tools/ansi2svg.py 'root@demo: ~ — v' >docs/images/menu.svg
echo "tools/screenshots.sh: docs/images/menu.svg"
