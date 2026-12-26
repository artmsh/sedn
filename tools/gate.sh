#!/usr/bin/env bash
# Every check of this repository, on the files of the checkout it is started in:
#   tools/gate.sh              run them; exit 0 when all pass
#   tools/gate.sh --versions   the versions of the tools they use; exit 1 when one is missing
# hooks/gate-main runs this on a clean copy of a commit before main moves to it, and records the pass.
# Started by hand it checks the working tree, uncommitted and untracked files included, and records nothing.
#
# Checks are found by pattern, so a new one is picked up without a change here:
#   lint-zig     zig fmt --check on every .zig and .zon file
#   lint-shell   shellcheck on every *.sh, every file with an sh or bash shebang and every file whose first
#                line is a "# shellcheck shell=" directive. Severity warning: below it are style remarks,
#                some of them about release-install-hook's template, which is not edited here
#   zig          every step zig build -l lists except install, uninstall and run. A step that is not a
#                check says "not in the gate" in its description. Each must report at least one test,
#                through zig's test runner or as a line that starts with "ok ". Every test block in a .zig
#                file must be in a test binary one of the steps built
#   release      the binary hooks/install.conf installs, built with its BUILD, and every test/*.sh against
#                it (the binary is the argument, "ok NAME" a passed check)
#   gate         every tools/*-test.sh; gate-test.sh, the test of the hook, must be there
# A line that starts with SKIPPED or "skip " is a skipped check: it is shown, and the pass is not recorded.
set -u
export LC_ALL=C NO_COLOR=1

versions() {
  local missing=0 tool
  for tool in git zig shellcheck jq bb nm perl awk; do
    command -v "$tool" >/dev/null || { echo "missing tool: $tool"; missing=1; }
  done
  [ $missing = 0 ] || return 1
  echo "zig $(zig version)"
  shellcheck --version | sed -n 's/^version: /shellcheck /p'
  jq --version
  bb --version
  git --version
  echo "bash $BASH_VERSION"
  uname -mrs
}

if [ "${1:-}" = --versions ]; then versions; exit; fi

root=$(git rev-parse --show-toplevel) && cd "$root" || exit 1
versions || exit 1
tmp=$(mktemp -d "${TMPDIR:-/tmp}/sedn-checks.XXXXXX") && tmp=$(cd "$tmp" && pwd -P) || exit 1
jobs_started=()
# report: the output of every check, then a line for each and, for the red ones, the end of their output.
report() {
  local name what
  for name in "${jobs_started[@]}"; do echo "== $name"; cat "$tmp/$name.log"; done
  echo "-- summary"
  red=0
  for name in "${jobs_started[@]}"; do
    what=$(cat "$tmp/$name.detail" 2>/dev/null | paste -sd, - | sed 's/,\([^ ]\)/, \1/g')
    case $(cat "$tmp/$name.rc" 2>/dev/null) in
      0) echo "PASSED $name: $what"; continue ;;
      '') what="did not finish" ;;
    esac
    red=1
    echo "FAILED $name: $what"
    grep -vE '^(ok |info\(verbose\)|$)' "$tmp/$name.log" | tail -n 40 | sed 's/^/  /'
  done
  cat "$tmp"/*.skipped 2>/dev/null | sed 's/^/SKIPPED /'
  cat "$tmp"/*.notrun 2>/dev/null | sed 's/^/NOT RUN /'
}
trap 'rm -rf "$tmp"' EXIT
# shellcheck disable=SC2046 # a list of pids
trap 'trap - TERM INT; report; kill $(jobs -p) 2>/dev/null; exit 143' TERM INT

# The files git knows or would add, one a line.
list() { git -c core.quotePath=false ls-files -co --exclude-standard -- "$@" | sort -u | while IFS= read -r f; do [ ! -f "$f" ] || echo "$f"; done; }
detail() { echo "$*" >>"$tmp/$job.detail"; }
fail() { echo "FAIL $*"; bad=1; }

lint_zig() {
  local files=() f
  while IFS= read -r f; do files+=("$f"); done < <(list '*.zig' '*.zon')
  [ ${#files[@]} -gt 0 ] || { fail "no .zig file found"; return; }
  detail "${#files[@]} files"
  zig fmt --check "${files[@]}" || fail "zig fmt would change the files above"
}

lint_shell() {
  local files=() f first
  while IFS= read -r f; do
    case $f in *.sh) files+=("$f"); continue ;; esac
    first=
    IFS= read -r -n 200 first <"$f" 2>/dev/null
    [[ $first =~ ^\#!.*[/\ ](sh|bash|dash|ksh)(\ |$) || $first =~ ^\#\ shellcheck\ shell= ]] && files+=("$f")
  done < <(list)
  [ ${#files[@]} -gt 0 ] || { fail "no shell script found"; return; }
  detail "${#files[@]} scripts"
  shellcheck -x -P SCRIPTDIR -S warning "${files[@]}" || fail "shellcheck reports the problems above"
}

# skips FILE: pass on what FILE says was skipped.
skips() { grep -E '^(SKIPPED|skip) ' "$1" | sed -E "s/^(SKIPPED|skip) */$job: /" >>"$tmp/$job.skipped"; }

zig_steps() {
  local step rest out rc unit shell cached skipped total_unit=0 total_shell=0 seen=
  export ZIG_LOCAL_CACHE_DIR=$tmp/cache-test   # empty, so that no test result comes from an earlier run
  zig build -l >"$tmp/steps" || { fail "zig build -l"; return; }
  while read -r step rest; do
    case $step in install|uninstall|run) continue ;; esac
    case $rest in *"not in the gate"*) echo "zig build $step ($rest)" >>"$tmp/$job.notrun"; continue ;; esac
    [ "$step" != test ] || seen=1
    out=$tmp/step-$step.log
    echo "--- zig build $step"
    # tee, so that a run that is stopped shows how far it came
    zig build "$step" --summary all --verbose --test-timeout 300s 2>&1 | tee "$out"
    rc=${PIPESTATUS[0]}
    [ $rc = 0 ] || fail "zig build $step (exit $rc)"
    unit=$(sed -n 's/^Build Summary: .*; \([0-9]*\)\/[0-9]* tests passed.*/\1/p' "$out")
    shell=$(grep -c '^ok ' "$out")
    cached=$(grep -cE '^[ |+-]*run .* cached' "$out")   # it ran under a step before this one
    skipped=$(sed -n 's/^Build Summary: .*(\([0-9]*\) skipped).*/\1/p' "$out")
    [ -z "$skipped" ] || echo "$job: $skipped in zig build $step" >>"$tmp/$job.skipped"
    skips "$out"
    [ $((${unit:-0} + shell + cached)) -gt 0 ] || fail "zig build $step reported no tests"
    total_unit=$((total_unit + ${unit:-0})); total_shell=$((total_shell + shell))
  done <"$tmp/steps"
  [ -n "$seen" ] || fail "build.zig has no test step"
  detail "$total_unit zig tests, $total_shell shell checks"
  reached
}

# Every test block in the sources is a function of a test binary: FILE.test.NAME, FILE.test_N without a
# name, FILE.decltest.NAME for a declaration's, with the names of the structs around it after FILE.
reached() {
  local bin
  : >"$tmp/symbols"
  while IFS= read -r bin; do
    nm "$bin" | grep -E '^[0-9a-f]+ [tT] .*\.((decl)?test\.|test_[0-9]+$)' >"$tmp/found" || fail "a test binary has no tests: $bin"
    cat "$tmp/found" >>"$tmp/symbols"
  done < <(cat "$tmp"/step-*.log | sed -n 's/^info(verbose): \(.*\) --cache-dir=.* --listen=-$/\1/p' | sort -u)
  # shellcheck disable=SC2016 # perl's variables
  list '*.zig' | perl -e '
    open my $s, "<", shift or die; my (%have, $n);
    while (<$s>) { $have{$1} = 1 if /^[0-9a-f]+ [tT] _?(.*)$/ }
    my @have = keys %have;
    while (my $file = <STDIN>) {
      chomp $file; next if $file eq "build.zig";
      (my $path = $file) =~ s/\.zig$//;
      my @parts = split m{/}, $path; my $from = join "|", map { quotemeta join ".", @parts[$_ .. $#parts] } 0 .. $#parts;
      my @mine = grep { /^(?:$from)\./ } @have;
      my ($unnamed, @lines) = (0);
      open my $f, "<", $file or die "$file: $!\n";
      while (<$f>) {
        next unless /^\s*test(?:\s+(?:"((?:[^"\\]|\\.)*)"|(\@"[^"]*"|\w+)))?\s*\{/;
        $n++;
        my ($name, $decl) = ($1, $2);
        if (defined $name) {
          # a name with a line break ends there in the output of nm
          $name =~ s/\\n.*//; $name =~ s/\\(["\\\x27])/$1/g;
          next if grep { /\.test\.\Q$name\E$/ } @mine;
        } elsif (defined $decl) { next if grep { /\.decltest\.\Q$decl\E$/ } @mine }
        else { $unnamed++; push @lines, $.; next }
        print "$file:$.: this test is in no test binary\n"; $bad = 1;
      }
      my $built = grep { /\.test_\d+$/ } @mine;
      if ($built < $unnamed) { print "$file: $unnamed test blocks without a name (lines @lines), $built in a test binary\n"; $bad = 1 }
    }
    if (!$n) { print "no test block found\n"; $bad = 1 }
    exit($bad ? 1 : 0)' "$tmp/symbols" || fail "tests that never run: import their file from the root of a test in build.zig"
}

release() {
  local script out rc n total=0 found=
  export ZIG_LOCAL_CACHE_DIR=$tmp/cache-release
  # The variables of install.conf name what the hook installs and where; only BUILD and ARTIFACT are used.
  . hooks/install.conf || { fail "hooks/install.conf"; return; }
  OUT=$tmp/release; export OUT
  eval "$BUILD" || { fail "the release build: $BUILD"; return; }
  [ -x "$OUT/$ARTIFACT" ] || { fail "the release build left no $ARTIFACT"; return; }
  for script in test/*.sh; do
    [ -e "$script" ] || continue
    found=1 out=$tmp/release-$(basename "$script").log
    echo "--- $script against $ARTIFACT"
    bash "$script" "$OUT/$ARTIFACT" 2>&1 | tee "$out"
    rc=${PIPESTATUS[0]}
    skips "$out"
    n=$(grep -c '^ok ' "$out"); total=$((total + n))
    [ $rc = 0 ] || fail "$script against the release binary (exit $rc)"
    [ "$n" -gt 0 ] || fail "$script reported no tests"
  done
  [ -n "$found" ] || fail "no test/*.sh found"
  detail "$total shell checks"
}

gate() {
  local script out rc n total=0
  [ -e tools/gate-test.sh ] || fail "tools/gate-test.sh is missing"
  for script in tools/*-test.sh; do
    [ -e "$script" ] || continue
    out=$tmp/gate-$(basename "$script").log
    echo "--- $script"
    bash "$script" 2>&1 | tee "$out"
    rc=${PIPESTATUS[0]}
    skips "$out"
    n=$(grep -c '^ok ' "$out"); total=$((total + n))
    [ $rc = 0 ] || fail "$script (exit $rc)"
    [ "$n" -gt 0 ] || fail "$script reported no tests"
  done
  detail "$total checks"
}

# start NAME FUNCTION: in the background, output to $tmp/NAME.log.
start() {
  jobs_started+=("$1")
  : >"$tmp/$1.log"
  (job=$1 bad=0 began=$SECONDS
    "$2"
    detail "$((SECONDS - began)) s"
    echo $bad >"$tmp/$1.rc") >"$tmp/$1.log" 2>&1 </dev/null &
}

# Dependencies come out of zig's global cache; only one that is not there needs the network, which the
# checks do not get.
export ZIG_LOCAL_PKG_DIR=$tmp/zig-pkg
ZIG_LOCAL_CACHE_DIR=$tmp/cache-test zig build --fetch || { echo "FAILED dependencies: zig build --fetch"; exit 1; }
export http_proxy=http://127.0.0.1:9 https_proxy=http://127.0.0.1:9 all_proxy=http://127.0.0.1:9
export HTTP_PROXY=$http_proxy HTTPS_PROXY=$https_proxy ALL_PROXY=$all_proxy

start lint-zig lint_zig
start lint-shell lint_shell
start zig zig_steps
start release release
start gate gate
wait

report
exit $red
