# shellcheck shell=bash
# The directory of the orchestrator's control files: pid, state, events and
# cursor of each pane, and the handoffs `next-<worker>.txt`. Sourced by every
# script that names one of them, so the place is written once.
#
# Private to its owner, and on disk.
CONTROL_DIR="$HOME/.local/state/orchestrate"
mkdir -p "$CONTROL_DIR" && chmod 700 "$CONTROL_DIR" || exit 1

# digits <value> — the value if it is a number, or else nothing.
digits() {
  case "$1" in
    '' | *[!0-9]*) ;;
    *) printf '%s' "$1" ;;
  esac
}

# live_pid <pid file> <command> — the pid in the file, if the command line of
# that process still ends in <command>. The files outlive a reboot, and by then
# the number can belong to any other process.
live_pid() {
  local pid
  pid=$(digits "$(cat "$1" 2>/dev/null)")
  [ -n "$pid" ] || return 1
  case "$(ps -ww -p "$pid" -o args= 2>/dev/null)" in
    *"$2") printf '%s' "$pid" ;;
    *) return 1 ;;
  esac
}
