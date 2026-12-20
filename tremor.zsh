# tremor: zsh helper for tremorkey. Load it from ~/.zshrc with
#   source ~/Documents/Jony/tremorkey/tremor.zsh      (use the path of your own clone)
#
#   tremor                        start tremorkey (same as `tremor run`)
#   tremor --dry-run --verbose    flags on their own go to run
#   tremor run [flags]            start tremorkey
#   tremor calibrate [--keys "space,{"]
#   tremor probe                  check sensors and permissions
#   tremor build                  compile the tremorkey binary next to this file
#   tremor help

# Folder this file lives in (the repo), so it works wherever the repo is cloned.
typeset -g TREMORKEY_DIR="${${(%):-%x}:A:h}"

# An older setup defined `tremor` as an alias; drop it so it cannot shadow the function.
unalias tremor 2>/dev/null

function tremor {
  local bin="$TREMORKEY_DIR/tremorkey"
  case "${1:-}" in
    build)
      swiftc -O -swift-version 5 "$TREMORKEY_DIR/tremorkey.swift" -o "$bin" && print "built $bin"
      return
      ;;
    help|-h|--help)
      print "tremor                       start tremorkey (same as: tremor run)"
      print "tremor --dry-run --verbose   flags on their own go to run"
      print "tremor run [flags]           start tremorkey"
      print "tremor calibrate [--keys \"space,{\"]"
      print "tremor probe                 check sensors and permissions"
      print "tremor build                 compile the tremorkey binary"
      return
      ;;
  esac
  if [[ ! -x "$bin" ]]; then
    print -u2 "tremor: $bin is not built yet. Run: tremor build"
    return 1
  fi
  case "${1:-}" in
    calibrate|probe|run) "$bin" "$@" ;;
    *)                   "$bin" run "$@" ;;
  esac
}
