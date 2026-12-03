main() {
  local fn=""
  case ${1:-} in
    "") ;;
    -h|--help) menu_help; return 0 ;;   # 只打印用法：不需要 root，不动系统
    --*) fn=$(menu_lookup "$1") || { err "未知参数：$1（$(v_cmd) --help 查看）"; exit 1; } ;;
    *) err "未知参数：$1（$(v_cmd) --help 查看）"; exit 1 ;;
  esac
  require_root
  check_os
  # 只读的直达命令（安全状态）不改系统；其余先问时区（只问一次）、迁移旧版配置
  if [[ $fn != security_status ]]; then
    tz_ensure
    tz_migrate_timers
    notify_sync
    ld_routes_migrate
  fi
  if [[ -n $fn ]]; then "$fn" "${@:2}"; else menu; fi
}

# 测试时 source 本文件只加载函数，不进入菜单
[[ ${V_CORE_NO_MAIN:-0} == 1 ]] || main "$@"
