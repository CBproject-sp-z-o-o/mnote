#!/bin/bash
# The M1 gate for documents, defaults, recovery and older files, run inside the app process.
# Nothing here touches the mouse, the keyboard or the user's documents.
#
# usage: gate.sh mac <mnote.app>
#        gate.sh sim <udid>          (the app must be installed)
# Env: KILLS (default 100), ONLY (space separated test names)
set -u
mode=$1
target=$2
bundle=org.cbproject.mnote
repo=$(cd "$(dirname "$0")/../../.." && pwd)
fixture=$repo/misc/file-tests/v0-14-2-test.rnote
work=$(mktemp -d "${TMPDIR:-/tmp}/mnote-gate.XXXXXX")
out=$work/out
stdout_path=$out
if [ "$mode" = sim ]; then
    # simctl resolves --stdout below the device's data folder.
    out=$HOME/Library/Developer/CoreSimulator/Devices/$target/data$stdout_path
    mkdir -p "$(dirname "$out")"
fi
failures=0
pid=

trap 'kill_app; rm -rf "$work" "$(dirname "$out")"' EXIT

# launch "<commands>" [args...]: start the app, output goes to $out. $stdin is fed to the app.
launch() {
    local commands=$1
    shift
    : >"$out"
    # Never let a recovery question block a run.
    [[ " $* " == *" -mnoteRecover "* ]] || set -- "$@" -mnoteRecover no
    if [ "$mode" = mac ]; then
        "$target/Contents/MacOS/mnote" -mnoteScript "$commands" "$@" <"${stdin:-/dev/null}" >"$out" 2>"$work/err" &
        pid=$!
    else
        xcrun simctl launch --terminate-running-process --stdout="$stdout_path" "$target" $bundle \
            -mnoteScript "$commands" "$@" >/dev/null
        pid=
    fi
}

# wait_for <extended regex> [seconds]
wait_for() {
    local i
    for ((i = 0; i < ${2:-60} * 20; i++)); do
        grep -Eq "$1" "$out" 2>/dev/null && return 0
        sleep 0.05
    done
    echo "  timeout waiting for '$1'; output:"
    sed 's/^/    /' "$out"
    return 1
}

kill_app() {
    [ -z "$pid" ] && pid=$(sed -n 's/^@ pid //p' "$out" 2>/dev/null | head -1)
    [ -n "$pid" ] && kill -9 "$pid" 2>/dev/null && wait "$pid" 2>/dev/null
    pid=
}

# run "<commands>" [args...]: run to the end, then kill. Prints what the app reported.
run() {
    launch "$@"
    wait_for '^@ END$' 180
    kill_app
    grep -E '^@ (report|hash|drafts|verify|error|windows|failed)' "$out" | sed 's/^/  /'
}

check() { # check "<description>" <command...>
    local what=$1
    shift
    if "$@"; then
        echo "  PASS $what"
    else
        echo "  FAIL $what"
        failures=$((failures + 1))
    fi
}

has() { grep -Eq "$1" "$out"; }
lacks() { ! grep -Eq "$1" "$out"; }
hash_of() { sed -n "s/^@ hash \([0-9a-f]*\) $1\$/\1/p" "$out" | head -1; }

# put <host file> <name in the app's temporary folder>
put() {
    if [ "$mode" = mac ]; then
        stdin=$1 run "stdin $2" >/dev/null
    else
        local data
        data=$(xcrun simctl get_app_container "$target" $bundle data)
        mkdir -p "$(dirname "$data/tmp/$2")" && cp "$1" "$data/tmp/$2"
    fi
}

fresh() { run "clearDrafts; resetDefaults; remove g; mkdir g" >/dev/null; }

test_save_reopen() {
    fresh
    run "new; draw 3; saveAs g/a.rnote; close; open g/a.rnote; report"
    check "3 strokes survive save and reopen" has 'report strokes=3 '
    run "open g/a.rnote; report"
    check "and a relaunch" has 'report strokes=3 '
}

test_defaults() {
    fresh
    # Two windows: the choice made in one is used by the next new document.
    local two="new; new; windows"
    [ "$mode" = sim ] && two="new"
    launch "setDefaults 0.20 0.70 grid; $two; report"
    wait_for '^@ ok report'
    kill_app
    grep -E '^@ (report|windows)' "$out" | sed 's/^/  /'
    check "defaults set" has 'pattern=grid bg=0.20,0.20,0.20 patternColor=0.70'
    run "new; report"
    check "new document matches after kill -9" has 'pattern=grid bg=0.20,0.20,0.20 patternColor=0.70'
    # Document A keeps grid; the defaults change; A's settings become the default again.
    run "new; saveAs g/a.rnote; setDefaults 0.90 0.10 lines; useAsDefault; new; report; setDefaults 0.50 0.50 none; open g/a.rnote; new; report"
    check "use this document's settings as default" has 'report strokes=0 pattern=grid bg=0.20'
    check "opening a document does not change the defaults" has 'report strokes=0 pattern=none bg=0.50'
    run "new; report"
    check "still there after relaunch" has 'pattern=none bg=0.50'
    run "resetDefaults; new; report"
    check "reset gives the built-in values" has 'pattern=dots bg=1.00,1.00,1.00'
}

test_recovery() {
    fresh
    launch "new; draw 5; sleep 6; drafts; sleep 100"
    wait_for '^@ drafts'
    kill_app
    run "windows; report; drafts" -mnoteRecover yes
    check "idle: nothing lost" has 'report strokes=5 .*dirty=true'
    fresh
    launch "new; drawFor 50"
    wait_for '^@ drawn 45$' 90
    kill_app
    run "windows; report; drafts" -mnoteRecover yes
    local n
    n=$(sed -n 's/^@ report strokes=\([0-9]*\).*/\1/p' "$out")
    has 'windows documents=1 ' || [ "$mode" = sim ]
    check "only the recovered document opens" [ $? -eq 0 ]
    check "drawing without pause, killed after 45 s: ${n:-0} strokes back (at least 15)" [ "${n:-0}" -ge 15 ]
    fresh
    launch "new; saveAs g/s.rnote; draw 4; sleep 5; drafts; sleep 100"
    wait_for '^@ drafts'
    kill_app
    run "windows; report; drafts" -mnoteRecover yes
    check "saved document: unsaved strokes back" has 'report strokes=4 '
    run "clearDrafts; new; draw 2; sleep 5; saveAs g/t.rnote; drafts"
    check "draft removed after a confirmed save" has 'drafts \[\]'
}

test_kills() {
    fresh
    run "new; draw 1; saveAs g/n.rnote" >/dev/null
    local i bad=0 total=${KILLS:-100}
    for ((i = 1; i <= total; i++)); do
        launch "verify g; clearDrafts; open g/n.rnote; stress" -mnoteRecover no
        if ! wait_for '^@ ok open'; then bad=$((bad + 1)); fi
        grep -q "bad=\[\]" "$out" || { bad=$((bad + 1)); grep verify "$out"; }
        sleep "0.$((RANDOM % 9))$((RANDOM % 10))"
        kill_app
    done
    run "verify g"
    has 'bad=\[\]' || bad=$((bad + 1))
    run "open g/n.rnote; report"
    check "$total kills during saving, no corrupt file or draft ($bad bad)" [ $bad -eq 0 ]
}

test_older_file() {
    fresh
    put "$fixture" g/old.rnote
    run "hash g"
    local original
    original=$(hash_of old.rnote)
    launch "open g/old.rnote; report; draw 2; sleep 6; save; sleep 12; report; drafts; hash g; sleep 100"
    wait_for '^@ ok hash' 90
    grep -E '^@ (report|hash|drafts|failed)' "$out" | sed 's/^/  /'
    check "locked on open" has 'locked=true'
    check "unchanged while editing, saving and autosaving" [ "$(hash_of old.rnote)" = "$original" ]
    kill_app
    run "hash g"
    check "unchanged after kill -9" [ "$(hash_of old.rnote)" = "$original" ]
    run "report; save; close; hash g" -mnoteRecover yes
    check "unchanged after recovery and close" [ "$(hash_of old.rnote)" = "$original" ]
    run "clearDrafts; open g/old.rnote; draw 1; sleep 1; choose upgrade; report; hash g"
    check "upgrade rewrites the file" [ "$(hash_of old.rnote)" != "$original" ]
    check "and keeps a backup" has "@ hash $original .*backup"
    check "no longer locked" has 'locked=false'
    fresh
    put "$fixture" g/old.rnote
    run "open g/old.rnote; draw 1; sleep 1; choose copy g/copy.rnote; report; hash g"
    check "the window moves on to the copy, unlocked" has 'report .*locked=false'
    check "save a copy leaves the original" [ "$(hash_of old.rnote)" = "$original" ]
    check "and writes the copy" has ' copy.rnote$'
}

test_errors() {
    fresh
    head -c 4000 /dev/urandom >"$work/bad.rnote"
    put "$work/bad.rnote" g/bad.rnote
    run "hash g; open g/bad.rnote; hash g"
    check "malformed file gives an error" has 'failed open'
    check "and is left as it was" [ "$(grep -c "$(hash_of bad.rnote)" "$out")" -eq 2 ]
    run "mkdir g/ro; new; draw 1; saveAs g/ro/x.rnote; readonly g/ro 1; draw 1; save; sleep 5; drafts; hash g/ro; readonly g/ro 0"
    check "unwritable folder: save fails" has 'failed save'
    check "and the draft has both strokes" has 'drafts \[.*:2'
}

test_external() {
    fresh
    run "new; draw 1; saveAs g/a.rnote; close; new; draw 4; saveAs g/b.rnote; close; new; draw 2; saveAs g/c.rnote; close; \
open g/a.rnote; external g/a.rnote g/b.rnote; activate; sleep 3; report"
    check "clean document reloads an external change" has 'report strokes=4 .*dirty=false'
    run "open g/a.rnote; draw 1; sleep 1; external g/a.rnote g/c.rnote; activate; sleep 3; hash g; save; sleep 2; hash g; report"
    check "dirty document keeps its strokes" has 'report strokes=5 '
    check "and does not overwrite the other version" [ "$(grep -c "$(hash_of c.rnote) a.rnote" "$out")" -eq 2 ]
}

test_tabs() {
    [ "$mode" = mac ] || return 0
    fresh
    run "new; newTab; windows"
    check "new tab joins the window" has 'windows documents=2 tabs=2'
}

run "clearDrafts; clearAutosave" >/dev/null
for t in ${ONLY:-save_reopen defaults recovery older_file errors external tabs kills}; do
    echo "== $t ($mode)"
    "test_$t"
done
run "clearDrafts; resetDefaults; remove g" >/dev/null
echo "== failures: $failures"
exit $((failures > 0))
