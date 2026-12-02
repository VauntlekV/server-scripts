main() {
  require_root
  check_os
  tz_ensure
  tz_migrate_timers
  notify_sync
  ld_routes_migrate
  local fn
  case ${1:-} in
    "") menu ;;
    -h|--help) menu_help ;;
    --*)
      fn=$(menu_lookup "$1") || { err "未知参数：$1（v --help 查看）"; exit 1; }
      "$fn" "${@:2}"
      ;;
    *) err "未知参数：$1（v --help 查看）"; exit 1 ;;
  esac
}

# 测试时 source 本文件只加载函数，不进入菜单
[[ ${V_CORE_NO_MAIN:-0} == 1 ]] || main "$@"
