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
    grep -E '^@ (report|hash|drafts|verify|error|windows|failed|prompt|strokes|all|second|name|versions|canvases)' "$out" | sed 's/^/  /'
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
# nth <kind> <n>: the n-th line the app printed for that command.
nth() { grep -E "^@ $1 " "$out" | sed -n "$2p"; }
is() { [[ "$(nth "$1" "$2")" =~ $3 ]]; }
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

fresh() {
    local documents=
    [ "$mode" = sim ] && documents="; clearDocuments"
    run "lockDrafts 0; clearDrafts; resetDefaults; remove g; mkdir g$documents" >/dev/null
}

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
    run "clearDrafts; open g/old.rnote; draw 1; sleep 1; save; click Save as 0.15; sleep 2; report; hash g"
    check "upgrade rewrites the file" [ "$(hash_of old.rnote)" != "$original" ]
    check "and keeps a backup" has "@ hash $original .*backup"
    check "no longer locked" has 'locked=false'
    fresh
    put "$fixture" g/old.rnote
    run "open g/old.rnote; draw 1; sleep 1; save; panel g/copy.rnote; click Save a Copy…; sleep 2; report; hash g"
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
    # Zeros: a small file which decompresses to 6 GB.
    head -c 6000000000 /dev/zero | gzip -1 >"$work/large.rnote"
    put "$work/large.rnote" g/large.rnote
    rm "$work/large.rnote"
    run "hash g; open g/large.rnote; prompt; click Cancel; hash g"
    check "a document needing much memory asks first" has '^@ prompt Open .*anyway'
    check "and Cancel leaves it as it was" [ "$(grep -c "$(hash_of large.rnote)" "$out")" -eq 2 ]
    run "mkdir g/ro; new; draw 1; saveAs g/ro/x.rnote; readonly g/ro 1; draw 1; save; sleep 5; drafts; strokes g/ro/x.rnote; readonly g/ro 0"
    check "unwritable folder: save fails" has 'strokes x.rnote 1$'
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

# a.rnote with 1 stroke, b.rnote with 7.
two_files() {
    fresh
    run "new; draw 1; saveAs g/a.rnote; close; new; draw 7; saveAs g/b.rnote; close" >/dev/null
}

# Another application writes through a file coordinator while we have the file open.
test_coordinated() {
    local kind ext
    for kind in write replace merge; do
        ext="external g/a.rnote g/b.rnote $kind; sleep 3"
        two_files
        run "open g/a.rnote; $ext; prompt; report"
        check "$kind, clean: theirs is loaded without a question" is report 1 'strokes=7 .*dirty=false'
        check "$kind, clean: no question" has '^@ prompt none'
        two_files
        run "open g/a.rnote; draw 3; $ext; prompt; report; strokes g/a.rnote; drafts; click Keep Mine; sleep 2; report; strokes g/a.rnote; drafts"
        check "$kind, dirty: asks" is prompt 1 'changed by another application'
        check "$kind, dirty: ours in memory, theirs in the file" is report 1 'strokes=4 .*status=conflict'
        check "$kind, dirty: theirs untouched" is strokes 1 ' 7$'
        check "$kind, dirty: ours in a draft" is drafts 1 ':4"\]'
        check "$kind, Keep Mine: ours in the file" is strokes 2 ' 4$'
        check "$kind, Keep Mine: draft gone" is drafts 2 '\[\]'
        two_files
        run "open g/a.rnote; draw 3; $ext; click Reload; sleep 2; report; strokes g/a.rnote; drafts"
        check "$kind, Reload: theirs" is report 1 'strokes=7 .*dirty=false'
        check "$kind, Reload: draft gone" is drafts 1 '\[\]'
        two_files
        run "open g/a.rnote; draw 3; $ext; panel g/copy.rnote; click Save a Copy…; sleep 2; strokes g/copy.rnote; strokes g/a.rnote; report; drafts"
        check "$kind, Save a Copy: ours in the copy" is strokes 1 'copy.rnote 4$'
        check "$kind, Save a Copy: theirs stays" is strokes 2 ' 7$'
        check "$kind, Save a Copy: nothing left over" is drafts 1 '\[\]'
        two_files
        if [ "$mode" = sim ]; then
            # The back button does not ask: the draft stays and becomes a file at the next open.
            run "open g/a.rnote; draw 3; $ext; click Cancel; save; prompt; click Cancel; close; strokes g/a.rnote; drafts; open g/a.rnote; report; error; strokes ../Documents/a (recovered).rnote; drafts"
            check "$kind, Save asks again" is prompt 1 'changed by another application'
            check "$kind, cancelled and closed: theirs untouched" is strokes 1 ' 7$'
            check "$kind, cancelled and closed: draft kept" is drafts 1 ':4"\]'
            check "$kind, opened again: theirs shown" is report 1 'strokes=7 '
            check "$kind, opened again: ours kept as a file" is strokes 2 'recovered\).rnote 4$'
            check "$kind, opened again: says so" is error 1 'kept as'
            continue
        fi
        # Cancel the question, cancel the panel, cancel again at close: nothing may get lost.
        run "open g/a.rnote; draw 3; $ext; click Cancel; save; prompt; click Save a Copy…; sleep 1; close; prompt; click Cancel; report; strokes g/a.rnote; drafts"
        check "$kind, Save asks again" is prompt 1 'changed by another application'
        check "$kind, close asks" is prompt 2 'changed by another application'
        check "$kind, cancelled: ours still there" is report 1 'strokes=4 .*status=conflict'
        check "$kind, cancelled: theirs untouched" is strokes 1 ' 7$'
        check "$kind, cancelled: draft kept" is drafts 1 ':4"\]'
        run "all; strokes g/a.rnote" -mnoteRecover yes
        check "$kind, after a kill: ours recovered" has '^@ all strokes=4 '
        check "$kind, after a kill: theirs untouched" is strokes 1 ' 7$'
    done
}

# The close button and Save, with the questions they raise.
test_closing() {
    two_files
    if [ "$mode" = mac ]; then
        run "open g/a.rnote; draw 2; close; windows; strokes g/a.rnote; drafts"
        check "closing a saved document saves it" is strokes 1 ' 3$'
        check "and closes it" is windows 1 'documents=0'
        run "new; draw 1; close; prompt; click Cancel; windows; close; click Delete; windows; drafts"
        check "closing an untitled document asks" is prompt 1 'Do you want to keep'
        check "Cancel keeps it open" is windows 1 'documents=1'
        check "Delete closes it" is windows 2 'documents=0'
        check "and removes its draft" is drafts 1 '\[\]'
        run "new; draw 2; close; panel g/n.rnote; click Save…; sleep 2; windows; strokes g/n.rnote; drafts"
        check "Save… writes the file and closes" is strokes 1 ' 2$'
        check "with no window left" is windows 1 'documents=0'
        put "$fixture" g/old.rnote
        run "open g/old.rnote; draw 1; sleep 1; close; prompt; click Cancel; report; close; click Discard Changes; windows; strokes g/old.rnote; drafts"
        check "closing an older file asks" is prompt 1 'made with rnote'
        check "Cancel keeps the stroke" is report 1 'strokes=410 '
        check "Discard Changes closes" is windows 1 'documents=0'
        check "leaving the original" is strokes 1 ' 409$'
        check "and no draft" is drafts 1 '\[\]'
    else
        put "$fixture" g/old.rnote
        run "open g/old.rnote; draw 1; sleep 1; close; strokes g/old.rnote; open g/old.rnote; report; close; open g/old.rnote; report"
        check "older file: the original stays" is strokes 1 ' 409$'
        check "older file: strokes back when opened again" is report 1 'strokes=410 '
        check "and once more" is report 2 'strokes=410 '
        run "open g/a.rnote; draw 2; close; strokes g/a.rnote; open g/a.rnote; report"
        check "closing a saved document saves it" is strokes 1 ' 3$'
    fi
}

test_drafts() {
    two_files
    # Two drafts of one file: recovering keeps both.
    if [ "$mode" = mac ]; then
        launch "open g/a.rnote; draw 1; sleep 5; drafts; sleep 100"
        wait_for '^@ drafts'
        kill_app
        launch "open g/a.rnote; draw 3; sleep 5; drafts; sleep 100"
        wait_for '^@ drafts'
        kill_app
        run "all; windows; drafts" -mnoteRecover yes
        check "two drafts of one file: the first is back" has '^@ all strokes=2 '
        check "and the second" has '^@ all strokes=4 '
    else
        # Opening restores a draft, so only two windows at once can leave two.
        launch "open g/a.rnote; second open g/a.rnote; draw 1; second draw 3; sleep 5; drafts; sleep 100"
        wait_for '^@ drafts'
        kill_app
        run "report; strokes g/a.rnote; strokes ../Documents/a (recovered).rnote; drafts" -mnoteRecover yes
        check "two drafts of one file: the one of 2 strokes is kept" has '(strokes=2 |rnote 2$|:2")'
        check "and the one of 4" has '(strokes=4 |rnote 4$|:4")'
    fi
    two_files
    launch "open g/a.rnote; draw 2; sleep 5; drafts; sleep 100"
    wait_for '^@ drafts'
    kill_app
    run "external g/a.rnote g/b.rnote" >/dev/null
    run "sleep 12; all; strokes g/a.rnote" -mnoteRecover yes
    check "stale draft: the newer file is not replaced" is strokes 1 ' 7$'
    [ "$mode" = mac ] && check "and the draft opens beside it" has '^@ all strokes=3 '
    fresh
    run "new; draw 4; leave; sleep 1; drafts"
    check "draft written on resigning active" is drafts 1 ':4"\]'
    if [ "$mode" = sim ]; then
        run "clearDrafts; new; draw 3; leave background; sleep 1; drafts"
        check "draft written on entering the background" is drafts 1 ':3"\]'
        run "new; name; close; new; name"
        check "new documents are Untitled, numbered" is name 2 'Untitled [0-9]+$'
    fi
}

test_quit() {
    [ "$mode" = mac ] || return 0
    two_files
    launch "open g/a.rnote; draw 200; save; quit"
    wait_for '^@ ok quit' 90
    local i
    for ((i = 0; i < 300; i++)); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
    done
    ! kill -0 "$pid" 2>/dev/null
    check "quit during a save ends the app" [ $? -eq 0 ]
    kill_app
    run "strokes g/a.rnote; all" -mnoteRecover yes
    check "and nothing drawn is lost" has '(strokes a.rnote 201$|all strokes=201 )'
}

test_document_commands() {
    two_files
    run "open g/a.rnote; draw 1; move g/m.rnote; sleep 2; draw 1; save; sleep 3; strokes g/m.rnote; drafts"
    check "renamed while dirty: all strokes in the new name" is strokes 1 'm.rnote 3$'
    check "and no draft left" is drafts 1 '\[\]'
    [ "$mode" = mac ] || return 0
    two_files
    run "open g/a.rnote; draw 1; duplicate; sleep 2; all"
    check "duplicate has the strokes" [ "$(grep -c '^@ all strokes=2 ' "$out")" -eq 2 ]
    run "windows; drafts"
    check "duplicate is not reopened by AppKit" is windows 1 'documents=0'
    two_files
    run "open g/a.rnote; draw 1; duplicate; sleep 1; close; prompt; click Delete"
    check "closing a duplicate asks" is prompt 1 'Do you want to keep' 
    two_files
    run "open g/a.rnote; draw 2; revert; sleep 2; report; strokes g/a.rnote; drafts"
    check "revert goes back to the file" is report 1 'strokes=1 .*dirty=false'
    check "and leaves no draft" is drafts 1 '\[\]'
}

# Two document objects on one file, as two iPad windows have.
test_two_windows() {
    [ "$mode" = sim ] || return 0
    two_files
    run "open g/a.rnote; second open g/a.rnote; second draw 3; second save; sleep 3; report"
    check "the clean window follows the other" is report 1 'strokes=4 .*dirty=false'
    two_files
    run "open g/a.rnote; second open g/a.rnote; draw 1; second draw 3; second save; sleep 3; report; strokes g/a.rnote; second report; drafts"
    check "the dirty window keeps its strokes" is report 1 'strokes=2 .*status=conflict'
    check "the file has the other's" is strokes 1 ' 4$'
    check "and ours are in a draft" is drafts 1 ':2'
}

# Needs an engine built with MNOTE_TEST_HOOKS=1.
test_crash() {
    fresh
    run "new; saveAs g/p.rnote; draw 3; sleep 5; panic; sleep 3; report; error; draw 1; save; sleep 3; strokes g/p.rnote"
    check "engine crash: reopened from the draft" is report 1 'strokes=3 .*dirty=true'
    check "and says so" is error 1 'reopened'
    check "drawing and saving work after it" is strokes 1 ' 4$'
}

# A full disk. The sandboxed app cannot reach a disk image, so a copy without the sandbox runs
# it, with its own home folder.
test_disk_full() {
    [ "$mode" = mac ] || return 0
    local image=$work/full.dmg volume=$work/volume
    cp -R "$target" "$work/unsandboxed.app"
    codesign -f -s - "$work/unsandboxed.app" 2>/dev/null
    hdiutil create -quiet -size 3m -fs HFS+ -volname mnotefull "$image" || return
    mkdir -p "$volume" "$work/home"
    hdiutil attach -quiet -nobrowse -mountpoint "$volume" "$image" || return
    local sandboxed=$target
    target=$work/unsandboxed.app
    export CFFIXED_USER_HOME=$work/home
    run "new; draw 2; saveAs $volume/a.rnote" >/dev/null
    dd if=/dev/zero of="$volume/filler" bs=1k count=4000 2>/dev/null
    run "open $volume/a.rnote; draw 3; save; sleep 3; error; strokes $volume/a.rnote; drafts; report"
    check "disk full: the file keeps its old content" is strokes 1 ' 2$'
    check "the failure is told" is error 1 'space|full|volume'
    check "the draft has everything" is drafts 1 ':5"\]'
    unset CFFIXED_USER_HOME
    target=$sandboxed
    hdiutil detach -quiet -force "$volume"
}

test_xopp() {
    fresh
    # A Xournal++ page with two strokes.
    echo "H4sIAAAAAAACA32Q3W6DMAyF7/sUkXdZKZAUKEiEvsZuMwgQNY1RCFt5+yXAfrSLWbIs2zmfTlzfng9D3pWbNVoBjKZAZi9tJw1aJcAi3JpT/cTFWWlI65T06AQcg2kijHJ6AdJro74xGQSN196o5nV/eD6TDtvloayvk31zqic5KPKhOz8KyKuc8mueVywNFkalh9ELKDNGy7K6FlmYBsWbbO+Dw8V2xK9T8Dej0R2QFk109dIfET+xmrA32qoOkiA1clUu1Nk7vCviEY2ASdkfcbpFFB+eGM0YNMEQ2TIPyVPCj57H/pLWyU78F933f9Cc8mJHb7gy1Igutv4XMvmyncRjxXpcvjl9Ao4bnKe7AQAA" |
        base64 -d >"$work/x.xopp"
    put "$work/x.xopp" g/x.xopp
    run "open g/x.xopp; report"
    check "a Xournal++ file opens with its two strokes" has 'report strokes=2 '
}

# What the second review found: nothing is overwritten, closed or dropped without a choice.
test_safety() {
    two_files
    run "open g/a.rnote; draw 3; race g/a.rnote g/b.rnote; save; sleep 3; prompt; report; strokes g/a.rnote; drafts"
    check "a rename during the save: asks" is prompt 1 'changed by another application'
    check "a rename during the save: ours kept in memory" is report 1 'strokes=4 .*status=conflict'
    check "a rename during the save: theirs stays in the file" is strokes 1 ' 7$'
    check "a rename during the save: ours in a draft" is drafts 1 ':4"\]'
    two_files
    run "open g/a.rnote; draw 1; sleep 2; drafts"
    check "the first stroke is in a draft at once" is drafts 1 ':2"\]'
    two_files
    run "open g/a.rnote; draw 3; read g/a.rnote; sleep 2; save; sleep 2; drafts; external g/a.rnote g/b.rnote write; sleep 3; prompt; report"
    check "after a reader and a save no draft is left" is drafts 1 '\[\]'
    check "and the next change by others is just loaded" is report 1 'strokes=7 .*dirty=false'
    local how
    for how in "" coordinated; do
        two_files
        run "open g/a.rnote; draw 3; save; sleep 2; delete g/a.rnote $how; activate; sleep 3; prompt; report; drafts; click Save Again; sleep 3; strokes g/a.rnote; drafts"
        check "deleted $how: asks" is prompt 1 'was deleted'
        check "deleted $how: content still there, and in a draft" is drafts 1 ':4"\]'
        check "deleted $how: Save Again brings it back" is strokes 1 ' 4$'
        check "deleted $how: no draft left" is drafts 2 '\[\]'
    done
    two_files
    run "open g/a.rnote; draw 3; external g/a.rnote g/b.rnote write; sleep 3; delete g/a.rnote; activate; sleep 3; report; drafts"
    check "conflict, then deleted: ours still there" is report 1 'strokes=4 .*status=deleted'
    two_files
    run "open g/a.rnote; draw 3; external g/a.rnote g/b.rnote write; sleep 3; clickThenDraw 2 Reload; report; drafts"
    check "drawn during Reload: theirs shown" is report 1 'strokes=7 '
    check "drawn during Reload: the late strokes are kept" is drafts 1 'late strokes\):6'
    two_files
    if [ "$mode" = mac ]; then
        run "open g/a.rnote; draw 3; external g/a.rnote g/b.rnote write; sleep 3; click Cancel; lockDrafts 1; draw 1; quit; sleep 3; prompt; report; lockDrafts 0"
        check "no draft possible: quit is refused and says so" is prompt 1 'could not be saved'
        check "no draft possible: ink still there" is report 1 'strokes=5 '
    else
        run "open g/a.rnote; draw 3; external g/a.rnote g/b.rnote write; sleep 3; click Cancel; lockDrafts 1; draw 1; close; sleep 2; prompt; report; lockDrafts 0; click Try Again; sleep 3; drafts"
        check "no draft possible: close is refused and says so" is prompt 1 'could not be saved'
        check "no draft possible: ink still there" is report 1 'strokes=5 '
        check "no draft possible: Try Again keeps it" is drafts 1 ':5"\]'
        two_files
        run "open g/a.rnote; draw 3; external g/a.rnote g/b.rnote write; sleep 3; panel g/copy.rnote; clickThenDraw 2 Save a Copy…; strokes g/copy.rnote"
        check "drawn during Save a Copy: in the copy" is strokes 1 ' 6$'
        two_files
        run "open g/a.rnote; second show g/a.rnote; draw 1; report"
        check "a second window brings the open one forward" is second 1 'brought the open one forward'
        check "and drawing goes on in it" is report 1 'strokes=2 '
        two_files
        run "open g/a.rnote; draw 3; save; sleep 2; revert; sleep 3; report; strokes g/a.rnote"
        check "Revert: as it was opened" is report 1 'strokes=1 '
        check "Revert: in the file too" is strokes 1 ' 1$'
        two_files
        run "open g/a.rnote; draw 3; duplicate; sleep 3; report; strokes ../Documents/a copy.rnote"
        check "Duplicate: a second file with everything" is strokes 1 ' 4$'
    fi
}

# Third review: writes nobody noticed, versions, drafts which cannot be written, read-only files.
test_third() {
    two_files
    run "open g/a.rnote; draw 1; save; sleep 2; external g/a.rnote g/b.rnote; revert; sleep 3; prompt; strokes g/a.rnote; drafts"
    check "Revert over an unseen write asks" is prompt 1 'was changed by another'
    check "and leaves the other version in the file" is strokes 1 ' 7$'
    check "with ours in a draft" is drafts 1 ':2'
    two_files
    run "new; draw 2; saveAs g/c.rnote; close"
    run "open g/a.rnote; draw 1; external g/a.rnote g/b.rnote write; sleep 3; external g/a.rnote g/c.rnote; click Keep Mine; sleep 3; prompt; strokes g/a.rnote"
    check "Keep Mine after another unseen write asks again" is prompt 1 'was changed by another'
    check "and leaves it alone" is strokes 1 ' 2$'
    if [ "$mode" = sim ]; then
        two_files
        run "open g/a.rnote; second window g/a.rnote g/b.rnote"
        # On a phone there is one window and nothing to see.
        check "a window asked for an open file is closed or usable" \
            has '(second .*(sessions=1 |then=b )|failed second)'
    fi
    [ "$mode" = mac ] || return 0
    two_files
    run "open g/a.rnote; draw 2; sleep 14; versions g/a.rnote; draw 1; sleep 14; versions g/a.rnote; strokes g/a.rnote"
    check "autosave keeps the content as opened" is versions 1 '\[1\]'
    check "once, not at every autosave" is versions 2 '\[1\]'
    check "and saves the new one" is strokes 1 ' 4$'
    two_files
    run "open g/a.rnote; draw 1; save; sleep 2; lockDrafts 1; delete g/a.rnote; activate; sleep 3; click Cancel; quit; sleep 3; prompt; report; lockDrafts 0"
    check "deleted and no draft possible: quit is refused" is prompt 1 'could not be saved'
    check "and the content is still there" is report 1 'strokes=2 '
    local what
    for what in g/a.rnote g; do
        two_files
        run "open g/a.rnote; readonly $what 1; draw 1; close; sleep 3; prompt; strokes g/a.rnote; panel elsewhere.rnote; click Save a Copy…; sleep 3; strokes elsewhere.rnote; readonly $what 0; remove elsewhere.rnote"
        check "read-only $what: close offers a copy" is prompt 1 'could not be saved'
        check "read-only $what: not overwritten" is strokes 1 'a.rnote 1$'
        check "read-only $what: the copy has everything" is strokes 2 ' 2$'
    done
}

# One canvas per opened engine.
test_canvases() {
    two_files
    run "open g/a.rnote; sleep 3; canvases; revert; sleep 3; canvases; open g/b.rnote; sleep 3; canvases"
    check "opening builds one canvas" is canvases 1 'canvases 1$'
    check "a revert one more" is canvases 2 'canvases 2$'
    check "another document one more" is canvases 3 'canvases 3$'
}

test_tabs() {
    [ "$mode" = mac ] || return 0
    fresh
    run "new; newTab; windows"
    check "new tab joins the window" has 'windows documents=2 tabs=2'
}

run "clearDrafts; clearAutosave" >/dev/null
for t in ${ONLY:-save_reopen defaults recovery older_file errors external coordinated closing drafts quit document_commands two_windows crash disk_full xopp safety third canvases tabs kills}; do
    echo "== $t ($mode)"
    "test_$t"
done
run "clearDrafts; resetDefaults; remove g" >/dev/null
echo "== failures: $failures"
exit $((failures > 0))
