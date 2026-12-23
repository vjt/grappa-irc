#!/usr/bin/env bats
#
# .claude/skills/orchestrate/lib/ — where the control files live (pid, state,
# events, cursor) and what a script accepts from them.
#
# One directory, only for its owner, that no script spells by itself; and a
# number read from the state file is a number or it is not there.
#
# HOME is the case's own directory, so nothing here meets a live daemon. tmux
# is a stub that shows one idle pane.

load ../bats_helpers

setup() {
    LIB="$BATS_TEST_DIRNAME/../../.claude/skills/orchestrate/lib"
    export HOME="$BATS_TEST_TMPDIR/home"
    DIR="$HOME/.local/state/orchestrate"
    mkdir -p "$HOME" "$BATS_TEST_TMPDIR/bin"
    cat > "$BATS_TEST_TMPDIR/bin/tmux" <<'STUB'
#!/bin/sh
[ "$1" = capture-pane ] && printf 'done\n🧠 12%%\n'
exit 0
STUB
    chmod +x "$BATS_TEST_TMPDIR/bin/tmux"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

state_file_with() {
    mkdir -p "$DIR"
    printf 'state=idle\nbucket=10\nlast_emit=%s\nlast_state_change=%s\n' "$1" "$1" > "$DIR/state-7.json"
}

@test "a sample of a pane is kept in a directory of its owner alone" {
    run "$LIB/wakeup-tick.sh" %7
    [ "$status" -eq 0 ]
    [ -f "$DIR/state-7.json" ]
    [ "$(mode_of "$DIR")" = 700 ]
}

@test "a directory that others can read is closed again" {
    mkdir -p "$DIR"
    chmod 755 "$DIR"
    run "$LIB/resume-check.sh" %7
    [ "$output" = FRESH ]
    [ "$(mode_of "$DIR")" = 700 ]
}

@test "no script of the library spells the shared temporary directory" {
    run grep -rn '/tmp' "$LIB"
    [ "$status" -eq 1 ]
}

@test "resume-check reads a time, and takes anything else as absent" {
    state_file_with "$(date +%s)"
    run "$LIB/resume-check.sh" %7
    [[ "$output" == "RESUMING age="*"s daemon=stopped" ]]

    state_file_with now
    run "$LIB/resume-check.sh" %7
    [ "$output" = FRESH ]
}

@test "state.sh gives no age for a time that is not a number" {
    state_file_with "$(date +%s)"
    run "$LIB/state.sh" %7
    [[ "$output" == *"last_emit_age="* && "$output" == *"state_age="* ]]

    state_file_with now
    run "$LIB/state.sh" %7
    [ "$status" -eq 0 ]
    [[ "$output" != *"last_emit_age="* && "$output" != *"state_age="* ]]
}

@test "a sample replaces a time that is not a number with its own" {
    state_file_with now
    run "$LIB/wakeup-tick.sh" %7
    [ "$status" -eq 0 ]
    run grep -cE '^last_(emit|state_change)=[0-9]+$' "$DIR/state-7.json"
    [ "$output" = 2 ]
}

@test "wait-for-event starts from the beginning when its cursor is not a number" {
    mkdir -p "$DIR"
    echo 'IDLE ctx=12%' > "$DIR/events-7.log"
    echo now > "$DIR/cursor-7"
    run timeout 10 "$LIB/wait-for-event.sh" %7
    [ "$status" -eq 0 ]
    [ "$output" = 'IDLE ctx=12%' ]
    [ "$(cat "$DIR/cursor-7")" -gt 0 ]
}

@test "a pid file whose number now belongs to another process is not a running daemon" {
    sleep 60 &
    other=$!
    state_file_with "$(date +%s)"
    echo "$other" > "$DIR/daemon-7.pid"

    run "$LIB/resume-check.sh" %7
    [[ "$output" == *"daemon=stopped" ]]
    run "$LIB/state.sh" %7
    [[ "$output" == *"daemon=stopped" ]]
    run "$LIB/daemon.sh" stop %7
    [ "$output" = "daemon not running" ]
    kill -0 "$other"
    kill "$other"
}

@test "the daemon starts, is seen as running, and stops" {
    cat > "$BATS_TEST_TMPDIR/bin/tmux" <<'STUB'
#!/bin/sh
case "$1" in
list-panes) echo %7 ;;
capture-pane) printf 'done\n🧠 12%%\n' ;;
esac
STUB
    run "$LIB/daemon.sh" start %7
    [[ "$output" == "daemon started pid="* ]]
    run "$LIB/daemon.sh" status %7
    [ "$status" -eq 0 ]
    run "$LIB/daemon.sh" stop %7
    [[ "$output" == "daemon stopped pid="* ]]
    run "$LIB/daemon.sh" status %7
    [ "$status" -eq 1 ]
}
