#!/usr/bin/env bash
# shellcheck disable=SC2034  # 设置的变量由 source 进来的被测函数读取
# 渲染各服务单元（landing / easytier / x-ui / s-ui），供 golden 对比。用法：render-units.sh <v-core.sh> <输出目录>
# 系统相关的探测（内存、nft 路径）都打桩成固定值，结果与本机无关
set -uo pipefail
lib=$1 out=$2
mkdir -p "$out"
# shellcheck disable=SC1090
V_CORE_NO_MAIN=1 source "$lib"
nft() { :; }   # command -v nft → "nft"
for alp in 0 1; do
  IS_ALPINE=$alp
  for mem in 128 512 2048; do
    mem_mb() { echo "$mem"; }
    for hop in "" 20000-30000; do
      LD_HY=1 LD_HY_HOP=$hop LD_HY_PORT=443
      ld_unit >"$out/landing-alpine$alp-mem$mem-hop$([[ -n $hop ]] && echo on || echo off)"
    done
  done
  et_unit >"$out/easytier-alpine$alp"
done
xui_initd >"$out/xui-openrc"
sui_initd >"$out/sui-openrc"
bbr_cwnd_unit >"$out/initcwnd-service"
tpl_render initcwnd_sh WIN=32 >"$out/initcwnd-sh"
