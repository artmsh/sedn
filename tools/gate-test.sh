#!/usr/bin/env bash
# The merge gate's own test: every way main can move, in throwaway repositories with their own HOME, a stub
# tools/gate.sh and a stub release install; then the real tools/gate.sh against stub tools.
#   tools/gate-test.sh
set -u
root=$(cd "$(dirname "$0")/.." && pwd -P)
all=$(mktemp -d "${TMPDIR:-/tmp}/sedn-gate-test.XXXXXX") && all=$(cd "$all" && pwd -P) || exit 1
trap 'rm -rf "$all"' EXIT
for v in $(git rev-parse --local-env-vars) SEDN_GATE_TIMEOUT; do unset "$v"; done
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_EDITOR=true
# install-release reports a failed build with a desktop notification; not from here.
mkdir "$all/bin"; printf '#!/bin/sh\n' >"$all/bin/osascript"; chmod +x "$all/bin/osascript"; PATH=$all/bin:$PATH
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
# part FUNCTION: in the background, with a folder ($w), a HOME and a count of failures of its own.
parts=()
part() {
  parts+=("$1")
  (w=$all/$1 fails=0
    export HOME=$w/home TMPDIR=$w/tmp
    mkdir -p "$HOME" "$TMPDIR"; : >"$w/runs"; : >"$w/installs"
    "$1"
    echo "$fails" >"$w/failed") >"$all/$1.log" 2>&1 </dev/null &
}
ok() { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; shift; printf '     %s\n' "$@"; fails=$((fails + 1)); }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want: $2" "got:  $3" "said: $(tail -n 12 "$w/said" 2>/dev/null)"; fi; }
said() { if grep -qF -- "$2" "$w/said"; then ok "$1"; else bad "$1" "want: $2" "got:  $(cat "$w/said")"; fi; }

# --- the hook
# repo DIR: main with this checkout's hooks, a stub check and a stub installer, and two branches off it:
# good, and bad, which has a file the stub check refuses.
repo() {
  git init -q -b main "$1" && cd "$1" || exit 1
  git config receive.denyCurrentBranch ignore
  cp -R "$root/hooks" hooks
  mkdir tools src; cp "$root/tools/gate-stub" "$root/tools/install-gate.sh" tools/
  cat >hooks/install.conf <<EOF
NAME=fx
BRANCH=main
INPUTS=src
TOOLCHAIN_VERSION="echo 1"
BUILD='mkdir -p "\$OUT/bin" && cp src/v "\$OUT/bin/fx" && chmod +x "\$OUT/bin/fx"'
ARTIFACT=bin/fx
DEST=$w/home/.local/bin/fx
EOF
  # One line for each start of the installer: how often the "committed" branch acts.
  mv hooks/install-release hooks/real-install
  printf '#!/bin/sh\necho "start" >>"%s"\nexec "$(dirname "$0")/real-install"\n' "$w/installs" >hooks/install-release
  chmod +x hooks/install-release
  stub '[ ! -e red ] || { echo "FAILED red"; exit 1; }'
  echo v1 >src/v
  git add -A; git commit -qm base
  git checkout -q -b bad; echo x >red; git add -A; git commit -qm bad
  git checkout -q -b good main; echo v2 >src/v; echo x >green; git add -A; git commit -qm good
  git checkout -q main
  base=$(git rev-parse main)
}
# stub CHECK: a tools/gate.sh that counts its runs in $w/runs.
stub() {
  printf '#!/usr/bin/env bash\nif [ "${1:-}" = --versions ]; then [ ! -e "%s/missing" ] || { echo "missing tool: zig"; exit 1; }; [ ! -e "%s/slow" ] || { sleep 300 & echo $! >"%s/pid"; wait; }; echo 1; exit; fi\necho run >>"%s/runs"\n%s\necho "PASSED stub"\n' \
    "$w" "$w" "$w" "$w" "$1" >tools/gate.sh
}
runs() { grep -c . "$w/runs" 2>/dev/null || true; }
fresh() { : >"$w/runs"; }
main() { git rev-parse refs/heads/main; }
ungated() { git -c core.hooksPath=/dev/null "$@"; }
# back: main, the index and the files as at the start, past the gate.
back() {
  rm -rf .git/rebase-merge .git/rebase-apply .git/MERGE_HEAD .git/CHERRY_PICK_HEAD .git/index.lock
  ungated checkout -qf --detach "$base"; ungated update-ref refs/heads/main "$base"
  ungated checkout -qf main; ungated clean -qfd
}
try() { "$@" >"$w/said" 2>&1; }

# moves BRANCH: each line a way to bring BRANCH into main. "off" ones need main not to be checked out.
moves() {
  cat <<EOF
commit                on   git checkout -q $1 -- . && git commit -qm moved
commit --no-verify    on   git checkout -q $1 -- . && git commit --no-verify -qm moved
merge                 on   git merge --no-ff --no-edit $1
merge --no-verify     on   git merge --no-verify --no-ff --no-edit $1
fast-forward          on   git merge --ff-only $1
pull                  on   git pull -q --ff-only . $1
reset --hard          on   git reset -q --hard $1
rebase                on   git rebase $1
cherry-pick           on   git cherry-pick $1
branch -f             off  git branch -f main $1
fetch into main       off  git fetch -q . $1:main
update-ref            on   git update-ref refs/heads/main $1
update-ref in .git    on   cd .git && git update-ref refs/heads/main $1
push                  on   cd ../clone && git push -q origin origin/$1:refs/heads/main
EOF
}
# Splits a line of moves into name, on or off, and command.
split() { name=$(printf %.22s "$1" | sed 's/ *$//') place=$(printf %.27s "$1" | cut -c23- | tr -d ' ') cmd=$(echo "$1" | cut -c28-); }

each_move() { # WHAT: the moves with the hook installed as WHAT says
  local what=$1 line name place cmd before
  while IFS= read -r line; do
    split "$line"
    back; [ "$place" = on ] || ungated checkout -q --detach
    (eval "$cmd") >"$w/said" 2>&1 </dev/null
    if [ $? != 0 ] && [ "$(main)" = "$base" ] && grep -q 'gate: REFUSED: .*failed: red' "$w/said"; then ok "$what: a failing commit is refused by $name"
    else bad "$what: a failing commit is refused by $name" "main: $(main), base: $base" "$(cat "$w/said")"; fi
  done < <(moves bad)
  fresh
  while IFS= read -r line; do
    split "$line"
    back; [ "$place" = on ] || ungated checkout -q --detach
    before=$(main)
    (eval "$cmd") >"$w/said" 2>&1 </dev/null
    if [ "$(main)" != "$before" ] && git cat-file -e "$(main):green" 2>/dev/null; then ok "$what: a passing commit gets in by $name"; real=$((real + 1))
    else bad "$what: a passing commit gets in by $name" "$(cat "$w/said")"; fi
  done < <(moves good)
  eq "$what: the same files are tested once" 1 "$(runs)"
}

settled() { # WANT: wait for that many installer starts, then a little longer for one too many
  local i=0
  while [ "$(grep -c . "$w/installs")" -lt "$1" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  sleep 0.5
  while [ -d "$HOME/.local/state/fx/lock" ] && [ $i -lt 200 ]; do sleep 0.1; i=$((i + 1)); done
  grep -c . "$w/installs"
}

installed() {
  repo "$w/stubbed"
  git clone -q . ../clone
  try tools/install-gate.sh --check; eq "install --check: not in force on a fresh clone" 1 $?
  try tools/install-gate.sh; eq "install" 0 $?
  try tools/install-gate.sh --check; eq "install --check: in force" 0 $?
  : >"$w/installs"; real=0
  each_move "installed"
  eq "the release install starts once for each real move" "$real" "$(settled "$real")"
  eq "the release install installs main's binary" v2 "$(cat "$HOME/.local/bin/fx")"
  local log=$HOME/.local/state/fx/hook.log built n
  ungated checkout -qf main; built=$(grep -c building "$log"); n=$(grep -c . "$w/installs")
  echo words >doc.md; git add -A; try git commit -qm "documents only"; settled $((n + 1)) >/dev/null
  eq "documents only: nothing is built" "$built skip" "$(grep -c building "$log") $(tail -n 1 "$log" | grep -o skip)"
  # The stub build copies src/v.
  git mv src/v src/w; try git commit -qm "does not build"; settled $((n + 2)) >/dev/null
  eq "a commit that does not build: the old binary stays" v2 "$(cat "$HOME/.local/bin/fx")"
  eq "and the failure is reported" "main@$(main)" "$(sed -n '1s/.* //p' "$HOME/.local/state/fx/FAILED")"
}

free_moves() {
  repo "$w/stubbed"; tools/install-gate.sh >/dev/null
  fresh
  ungated checkout -q good; try git commit -q --allow-empty -m "on a branch"; eq "a commit on another branch passes" 0 $?
  ungated checkout -q main; ungated branch -qf good good~1
  try git merge -q --ff-only good
  fresh
  try git reset -q --hard "$base"; eq "going back to an ancestor passes" "0 $base" "$? $(main)"
  try git commit -q --allow-empty -m "same files"
  rm -rf .git/gate/passed; fresh
  try git pack-refs --all; eq "git pack-refs --all passes" 0 $?
  echo x >>src/v; try git gc -q; eq "git gc passes" 0 $?
  eq "none of these runs the checks" 0 "$(runs)"

  back
  try git symbolic-ref refs/heads/main refs/heads/bad; eq "main does not become a symbolic ref" "1 $base" "$(($? != 0)) $(main)"
  try git update-ref refs/heads/Main bad; eq "nor does Main, the same file where case is ignored" "1 $base" "$(($? != 0)) $(main)"
  ungated checkout -q --detach
  try git branch -D main; eq "main is not deleted" "1 $base" "$(($? != 0)) $(main)"
  git pack-refs --all
  try git branch -D main; eq "nor when it is packed" "1 $base" "$(($? != 0)) $(main)"
  ungated branch -q victim bad
  try git branch -M victim main; eq "a branch is not renamed onto main" "1 $base" "$(($? != 0)) $(main)"
  undo=$(sed -n 's/^gate:   \(git branch NAME .*\)/\1/p' "$w/said" | sed 's/NAME/victim/')
  eval "$undo"; eq "the refusal says how to get the renamed branch back" "$(git rev-parse bad)" "$(git rev-parse -q --verify victim)"

  back
  try git merge --ff-only bad
  undo=$(sed -n 's/.*put them back with: //p' "$w/said"); eval "$undo"
  eq "a refused fast-forward: the files go back as the message says" "" "$(git status --porcelain)"
  try git merge --no-ff --no-edit bad; said "a refused merge: the message names merge --abort" "git merge --abort"
  git merge --abort; eq "a refused merge: nothing is left after it" "" "$(git status --porcelain)"
  try git rebase bad; said "a refused rebase: the message names rebase --abort" "git rebase --abort"

}

# What judges: main's hooks and main's checks, then the branch's own.
judges() {
  repo "$w/stubbed"; tools/install-gate.sh >/dev/null
  back; fresh; rm -rf .git/gate/passed
  git checkout -q -b weak-hook; printf '#!/bin/sh\nexit 0\n' >hooks/reference-transaction; echo x >red; git add -A; git commit -qm weak-hook
  git checkout -q main
  try git merge --ff-only weak-hook; eq "a branch does not get in by emptying the hook" "1 $base" "$(($? != 0)) $(main)"
  back; git checkout -q -b weak-check; stub :; echo x >red; git add -A; git commit -qm weak-check; git checkout -q main
  try git merge --ff-only weak-check; eq "nor by emptying the checks" "1 $base" "$(($? != 0)) $(main)"
  back; git checkout -q -b no-check; git rm -q tools/gate.sh; git commit -qm no-check; git checkout -q main
  try git merge --ff-only no-check; eq "nor by removing them" "1 $base" "$(($? != 0)) $(main)"
  back; git checkout -q -b new-check; stub '[ -e fixed ] || { echo "FAILED new"; exit 1; }'; git add -A; git commit -qm new-check; git checkout -q main
  fresh; try git merge --ff-only new-check; eq "a new check judges the branch that brings it" "1 $base 2" "$(($? != 0)) $(main) $(runs)"
  back; ungated checkout -q --detach; git worktree add -q --detach "$w/old" good; rm -rf "$w/old/hooks"
  (cd "$w/old" && try git branch -f main bad); eq "a worktree without hooks/ is gated too" "1 $base" "$(($? != 0)) $(main)"
  said "by the same gate" "failed: red"
}

# The run: by hand first, a missing tool, out of time, one at a time, skips.
the_run() {
  repo "$w/stubbed"; tools/install-gate.sh >/dev/null
  back; rm -rf .git/gate/passed; fresh
  try hooks/gate-main good; eq "a pass by hand" "0 1" "$? $(runs)"
  try git merge --ff-only good; eq "the merge after it runs nothing" "0 1" "$? $(runs)"
  back; try hooks/gate-main bad; eq "a failure by hand" 1 $?
  rm -rf .git/gate/passed; fresh
  (try hooks/gate-main good) & (hooks/gate-main good >"$w/said2" 2>&1); one=$?; wait $!
  eq "two runs at once: one tests, the other takes its pass" "0 0 1" "$? $one $(runs)"
  touch "$w/missing"; try git merge --ff-only good; eq "a missing tool refuses" "1 $base" "$(($? != 0)) $(main)"; rm "$w/missing"
  said "and is named" "missing tool: zig"
  touch "$w/slow"; began=$SECONDS
  SEDN_GATE_TIMEOUT=2 try git merge --ff-only good; eq "a tool that hangs when asked for its version refuses" "1 $base" "$(($? != 0)) $(main)"; rm "$w/slow"
  said "and the message says so" "--versions ran out of time (2 s)"
  eq "within the limit, with all it started" "1 gone" "$((SECONDS - began < 20)) $(kill -0 "$(cat "$w/pid")" 2>/dev/null && echo alive || echo gone)"
  rm -rf .git/gate/passed; try hooks/gate-main good; git replace bad good
  try git update-ref refs/heads/main bad; eq "git replace does not lend a commit the pass of another" "1 $base" "$(($? != 0)) $(main)"
  said "its own files are tested" "failed: red"
  git replace -d bad >/dev/null; back
  rm -rf .git/gate/passed; echo 100 >.git/gate/seconds; fresh
  try git merge --ff-only good; eq "checks that take over a minute are not run under main's lock" "1 $base 0" "$(($? != 0)) $(main) $(runs)"
  said "and the command to run is named" "Run hooks/gate-main $(git rev-parse --short good)"
  back; try hooks/gate-main good; try git merge --ff-only good; eq "a recorded pass still lets main move" 0 $?
  back; rm .git/gate/seconds
  git checkout -q -b hangs; stub "(sleep 300; echo \"$w\") & echo \$! >\"$w/pid\"; wait"; git add -A; git commit -qm hangs; git checkout -q main
  ungated update-ref refs/heads/main hangs; ungated reset -q --hard; base=$(main)
  echo x >another; git add another
  began=$SECONDS
  SEDN_GATE_TIMEOUT=2 try git commit -qm another; eq "checks that hang are stopped and refused" "1 $base" "$(($? != 0)) $(main)"
  said "and the message says so" "ran out of time (2 s)"
  eq "within the limit" 1 "$((SECONDS - began < 20))"
  eq "with all they started" gone "$(kill -0 "$(cat "$w/pid")" 2>/dev/null && echo alive || echo gone)"
  stub 'echo "SKIPPED ui: screen locked"'; git add -A; ungated commit -qm skips; base=$(main)
  echo x >skipped; git add skipped; fresh
  try git commit -qm skipped; eq "a skipped check does not refuse" 0 $?
  said "it is shown" "SKIPPED ui: screen locked"
  base=$(git rev-parse main~1); moved=$(main); back
  try git merge --ff-only "$moved"; eq "and is tried again next time" "0 2" "$? $(runs)"

}

# install --check: as soon as the hook in force no longer calls the gate.
check_mode() {
  repo "$w/stubbed"; tools/install-gate.sh >/dev/null
  git config core.hooksPath hooks
  try tools/install-gate.sh --check; eq "install --check: core.hooksPath set back to hooks" 1 $?
  try tools/install-gate.sh; eq "install repairs it" 0 $?
  printf '#!/bin/sh\nexit 0\n' >.git/hooks/reference-transaction
  try tools/install-gate.sh --check; eq "install --check: another hook in its place" 1 $?
  try tools/install-gate.sh; eq "install leaves another hook alone" 1 $?
  rm .git/hooks/reference-transaction; try tools/install-gate.sh
  printf '#!/bin/sh\n# gate-main\nexit 0\n' >hooks/reference-transaction; git add -A; ungated commit -qm "no gate"
  try tools/install-gate.sh --check; eq "install --check: main's hook no longer calls the gate" 1 $?

}

# <git dir>/gate deleted: the stub makes it again from main, or says what to run.
deleted_state() {
  repo "$w/stubbed"; tools/install-gate.sh >/dev/null
  rm -rf .git/gate
  try git merge --ff-only bad; eq ".git/gate deleted: a failing commit is refused" "1 $base" "$(($? != 0)) $(main)"
  said "by the checks" "failed: red"
  back; rm -rf .git/gate; : >"$w/installs"
  try git merge --ff-only good; eq ".git/gate deleted: a passing commit gets in" "0 $(git rev-parse good)" "$? $(main)"
  eq "and the release install starts once" 1 "$(settled 1)"
  back; rm -rf .git/gate; : >.git/gate
  try git merge --ff-only good; eq ".git/gate cannot be made: main stays" "1 $base" "$(($? != 0)) $(main)"
  said "and the installer is named" "Run tools/install-gate.sh"
  rm .git/gate
  # main from before the gate: only the copy made by the installer can refuse.
  git rm -q hooks/gate-main; printf '#!/bin/sh\nexit 0\n' >hooks/reference-transaction; git add -A; ungated commit -qm "no gate"
  base=$(main); rm -rf .git/gate
  try git merge --no-edit good; eq "a main without a gate, and no copy of one: main stays" "1 $base" "$(($? != 0)) $(main)"
  said "and the installer is named here too" "Run tools/install-gate.sh"
  back; ungated checkout -q good; try tools/install-gate.sh; ungated checkout -q main
  try git merge --no-edit bad; said "the installer puts the gate back" "failed: red"
  back; try git merge --no-edit good; eq "and a passing commit gets in" 0 $?
}

# Before it is installed: core.hooksPath = hooks, the files of the checkout.
relative() {
  repo "$w/relative"; git config core.hooksPath hooks
  : >"$w/installs"; real=0
  moves() { cat <<EOF
commit                on   git checkout -q $1 -- . && git commit -qm moved
merge                 on   git merge --no-ff --no-edit $1
fast-forward          on   git merge --ff-only $1
update-ref            on   git update-ref refs/heads/main $1
EOF
  }
  each_move "core.hooksPath = hooks"
  eq "core.hooksPath = hooks: the release install starts once for each real move" "$real" "$(settled "$real")"
}

# --- tools/gate.sh, with stub tools whose answers are files of the tree
check_script() {
  bin=$w/bin; mkdir "$bin"
  cat >"$bin/zig" <<'EOF'
#!/bin/sh
case "$1 ${2:-}" in
  "version ") echo 9.9.9 ;;
  "fmt --check") [ ! -e red-fmt ] || { echo src/a.zig; exit 1; } ;;
  "build --fetch") ;;
  "build -l") cat steps ;;
  "build test"|"build sim")
    echo "info(verbose): $PWD/$2-binary --cache-dir=x --seed=0x1 --listen=-"
    cat "summary-$2"; [ ! -e "red-$2" ] || exit 1 ;;
  "build --release") [ ! -e red-release ] || exit 1; mkdir -p "$OUT/bin"; cp src/bin "$OUT/bin/fx"; chmod +x "$OUT/bin/fx" ;;
  *) echo "stub zig: $*"; exit 1 ;;
esac
EOF
  printf '#!/bin/sh\ncase $1 in *empty*) ;; *) cat symbols ;; esac\n' >"$bin/nm"
  printf '#!/bin/sh\n[ "$1" != --version ] || { echo "version: 9"; exit; }\n[ ! -e red-shell ] || { echo "SC0000 (warning)"; exit 1; }\nfor f; do echo "checked $f"; done\n' >"$bin/shellcheck"
  chmod +x "$bin"/*
  git init -q -b main "$w/checks" && cd "$w/checks" || exit 1
  mkdir src test tools hooks
  cp "$root/tools/gate.sh" tools/
  printf 'BUILD="zig build --release"\nARTIFACT=bin/fx\n' >hooks/install.conf
  printf '  install (default)   Copy\n  uninstall   Remove\n  test    Run\n' >steps
  printf 'Build Summary: 5/5 steps succeeded; 3/3 tests passed\n+- run test 3 pass (3 total) 1s\nok   e2e\n' >summary-test
  printf 'const b = @import("b.zig");\ntest "a \\"q\\"" {\n}\ntest {\n}\n' >src/a.zig
  printf 'const S = struct {\n    test "in b" {}\n};\n' >src/b.zig
  printf '0001 t _a.test.a "q"\n0002 t _a.test_0\n0003 t _b.S.test.in b\n' >symbols
  printf '#!/bin/sh\n' >src/bin
  printf '[ ! -e red-e2e ] || { echo "FAIL e2e"; exit 1; }\n[ -x "$1" ] && echo "ok   e2e"\n' >test/e2e.sh
  printf 'echo "ok   gate"\n' >tools/gate-test.sh
  printf '#!/bin/sh\n' >noext
  git add -A; git commit -qm base
  # checks NAME STATUS LINE [LINE...]: tools/gate.sh exits with STATUS and says each LINE; the tree is put back.
  checks() {
    local name=$1 want=$2 got line miss=
    shift 2
    PATH=$bin:$PATH tools/gate.sh >"$w/said" 2>&1; got=$?
    for line; do grep -qF -- "$line" "$w/said" || miss="$miss [$line]"; done
    if [ $got = "$want" ] && [ -z "$miss" ]; then ok "checks: $name"; else bad "checks: $name" "exit $got, want $want; not said:$miss" "$(cat "$w/said")"; fi
    git reset -q --hard; git clean -qfd
  }
  only() { # NAME: the one job that fails
    sed -n 's/^FAILED \([a-z-]*\):.*/\1/p' "$w/said" | tr '\n' ' '
  }
  checks "all pass" 0 "PASSED lint-zig" "PASSED lint-shell" "PASSED zig: 3 zig tests, 1 shell checks" "PASSED release: 1 shell checks" "PASSED gate"
  checks "a script without .sh is linted" 0 "checked noext"
  touch red-fmt; checks "zig fmt alone refuses" 1; eq "and nothing else does" "lint-zig " "$(only)"
  touch red-shell; checks "a shellcheck warning alone refuses" 1 "SC0000"; eq "and nothing else does" "lint-shell " "$(only)"
  touch red-test; checks "a failing test step alone refuses" 1 "zig build test (exit 1)"; eq "and nothing else does" "zig " "$(only)"
  touch red-release; checks "a failing release build alone refuses" 1; eq "and nothing else does" "release " "$(only)"
  touch red-e2e; checks "a test that fails with the release binary alone refuses" 1 "FAIL e2e"; eq "and nothing else does" "release " "$(only)"
  echo 'echo "FAIL x"; exit 1' >tools/gate-test.sh; checks "a failing test of the gate alone refuses" 1; eq "and nothing else does" "gate " "$(only)"
  echo 'Build Summary: 5/5 steps succeeded' >summary-test; checks "zero tests refuse" 1 "zig build test reported no tests"
  echo 'info(verbose): /empty/test --cache-dir=x --seed=0x1 --listen=-' >>summary-test
  checks "a test binary without tests refuses" 1 "a test binary has no tests: /empty/test"
  echo : >test/e2e.sh; checks "an end-to-end script without checks refuses" 1 "test/e2e.sh reported no tests"
  echo 'echo "FAIL new"; exit 1' >test/new.sh; checks "a new test script is found" 1 "test/new.sh against the release binary"
  echo '  sim   Simulate' >>steps; echo 'ok   sim' >summary-sim; checks "a new step is found" 0 "2 shell checks" "--- zig build sim"
  echo '  sim   Simulate' >>steps; echo 'ok   sim' >summary-sim; touch red-sim; checks "and refuses" 1 "zig build sim (exit 1)"
  echo '  bench   Measure, not in the gate' >>steps; checks "a step that is no check is named" 0 "NOT RUN zig build bench"
  printf '  install (default)   Copy\n' >steps; checks "a build without a test step refuses" 1 "no test step"
  printf 'test "lost" {\n}\n' >src/c.zig; checks "a test no binary has refuses" 1 "src/c.zig:1: this test is in no test binary"
  printf 'test {\n}\n' >>src/a.zig; checks "nor one without a name" 1 "src/a.zig: 2 test blocks without a name (lines 4 6), 1 in a test binary"
  printf 'Build Summary: 5/5 steps succeeded; 2/3 tests passed (1 skipped)\n' >summary-test; checks "a skipped test is reported" 0 "SKIPPED zig: 1 in zig build test"
  rm tools/gate-test.sh; checks "the gate's own test cannot be dropped" 1 "tools/gate-test.sh is missing"
  mkdir "$w/few"; for t in git zig jq nm perl awk bash sed uname; do ln -s "$(PATH=$bin:$PATH command -v $t)" "$w/few/$t"; done
  PATH=$w/few "$BASH" tools/gate.sh >"$w/said" 2>&1; eq "checks: a missing tool refuses" 1 $?; said "and is named" "missing tool: shellcheck"; said "as is each other one" "missing tool: bb"
}

for p in installed free_moves judges the_run check_mode deleted_state relative check_script; do part "$p"; done
wait
fails=0
for p in "${parts[@]}"; do
  echo "--- $p"; cat "$all/$p.log"
  # No count: the part did not get to its end.
  fails=$((fails + $(cat "$all/$p/failed" 2>/dev/null || { echo "FAIL $p stopped early" >&2; echo 1; })))
done
if [ "$fails" -eq 0 ]; then echo "all passed"; else echo "$fails failed"; fi
exit $((fails > 0))
