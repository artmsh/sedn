#!/usr/bin/env bash
# What the documents show, run: the blocks of README.md, the examples of
# --help, docs/GUIDE.md and the hook, and the names they list.
#   test/docs.sh PATH-TO-SEDN
# shellcheck source=test/lib.bash
. "$(dirname "$0")/lib.bash"
root=$(cd "$(dirname "$0")/.." && pwd)
case $sedn in /*) ;; *) sedn=$PWD/$sedn ;; esac
cd "$dir" || exit 2
mkdir bin; ln -s "$sedn" bin/sedn; PATH=$dir/bin:$PATH
"$sedn" --help >help

# block N FILE: the Nth fenced block of FILE, its text only
block() { awk -v n="$1" '/^```/ { if (in_) in_ = 0; else { in_ = 1; i++ } next } in_ && i == n' "$2"; }

# --- README
cat >deps0.edn <<'END'
;; What this project is made of
{:paths ["src"]
 :deps {org.clojure/clojure {:mvn/version "1.12.0"}
        ;; JSON for the API layer
        cheshire/cheshire {:mvn/version "5.13.0"}}

 :aliases
 {:test {:extra-paths ["test"]   ; unit tests only
         :main-opts ["-m" "cognitect.test-runner"]}}}
END
cp deps0.edn deps.edn; block 1 "$root/README.md" | grep -v '^git ' >cmd; bash cmd
eq "README: the first example gives the diff shown" "$(block 2 "$root/README.md" | sed -n '/^@@/,$p')" "$(diff -U3 deps0.edn deps.edn | sed -n '/^@@/,$p')"
printf '{:a 1 :a 2}\n' >bad.edn
n=$(grep -c '^```' "$root/README.md"); shown=0
for ((i = 3; i < n / 2; i++)); do
  cmd=$(block $i "$root/README.md")
  case $cmd in "sedn "*) ;; *) continue ;; esac
  shown=$((shown + 1)); eq "README: $cmd" "$(block $((i + 1)) "$root/README.md")" "$(bash -c "$cmd" 2>&1)"
done
eq "README: examples with their output" 2 $shown

# --- every other example runs and leaves valid EDN
printf '{:hooks [{:id :lint :event :PreToolUse :command "a b"}\n         {:id :old :event :Stop :on false}]\n :a {:b 1} :b 2 :deps {foo/bar 1} :paths ["src"]}\n' >agents0.edn
# example WHERE COMMAND
example() {
  cp deps0.edn deps.edn; cp agents0.edn agents.edn; cp agents0.edn FILE
  local out rc; out=$(HOME=/h bash -c "$2" 2>&1); rc=$?
  eq "$1: $2" "0:0" "$rc:$("$sedn" --check deps.edn agents.edn FILE >/dev/null 2>&1; echo $?)"
  [ $rc == 0 ] || printf '     %s\n' "$out"
}
count=0
while IFS= read -r cmd; do example "--help" "$cmd"; count=$((count + 1)); done < <(sed -n '/^Examples/,/^Exit/s/^  \(sedn .*\)/\1/p' help)
eq "--help: examples found" yes "$([ $count -ge 8 ] && echo yes || echo $count)"
count=0
while IFS= read -r cmd; do example "GUIDE" "$cmd"; count=$((count + 1)); done < <(grep "^sedn .*'" "$root/docs/GUIDE.md")
eq "GUIDE: examples found" yes "$([ $count -ge 4 ] && echo yes || echo $count)"
printf '{:a 1}\n' >h.edn
jq -cn --arg p "$dir/h.edn" '{tool_name: "Write", tool_input: {file_path: $p, content: "{:a 2}"}}' | "$sedn" hook | jq -r .hookSpecificOutput.permissionDecisionReason >deny
count=0
while IFS= read -r cmd; do example "hook" "$cmd"; count=$((count + 1)); done < <(sed -n 's/^  \(sedn .* FILE\)\( .*\)*$/\1/p' deny)
eq "hook: examples found" yes "$([ $count -ge 7 ] && echo yes || echo $count)"
block "$(awk '/^```/ { i++; if ($0 ~ /json/) { print (i + 1) / 2; exit } }' "$root/docs/GUIDE.md")" "$root/docs/GUIDE.md" >settings.json
eq "GUIDE: the settings entry" '$HOME/.local/bin/sedn hook' "$(jq -r '.hooks.PreToolUse[0].hooks[0].command' settings.json 2>&1)"

# --- names: --help, GUIDE.md and the program list the same
# names: the names in stdin, one a line, sorted; placeholders such as K and ... are none
names() { tr -s ' ' '\n' | grep -v '^[A-Z]*$' | grep -vF ... | sort -u; }
# known PROGRAM: whether the program is one but for its arguments
known() { case $("$sedn" "$1" h.edn 2>&1) in *"see sedn --help"*) echo no ;; *) echo yes ;; esac; }
sed -n '/^F is one of/,/^conj appends/p' help | sed '1d;$d' | names >fns
sed -n '/^  nil? some?/,/^$/p' help | names >preds
set -f  # * is a function, not a file name
{ sed -n '/^LENS is one of/,/^each takes/p' help | sed '1d;$d'; echo '(complement P) (every-pred P) (some-fn P)'; } | grep -oE '^  [a-z][a-z -]*|\([^ )]+' | tr -d '(' | names >lenses
sed -n 's/^  (\([a-z-]*\) .*/\1/p' help | sort -u >ops
# In GUIDE.md the functions are a line of names, or a table with `NAME ARG...` in its first column.
guide_fns() { awk -F'|' '/^## Lenses/ { exit } /^Functions: `/ { print } /^\| `[^(]/ { print $2 }' "$root/docs/GUIDE.md" | grep -o '`[^`]*`' | tr -d '`' | awk '/^Functions/ || NF > 6 { print; next } { print $1 }' | grep -vE '^--?[a-z]|^--$' | names; }
eq "GUIDE lists the functions of --help" "$(cat fns)" "$(guide_fns)"
eq "GUIDE lists the predicates of --help" "$(cat preds)" "$(awk '/^A predicate P is/ { on = 1 } on && /^$/ { exit } on' "$root/docs/GUIDE.md" | tr '\n' ' ' | grep -o '`nil? [^`]*`' | tr -d '`' | names)"
for f in $(cat fns); do eq "function $f of --help is one" yes "$(known "(update-in [:a] $f)")"; done
for p in $(cat preds); do eq "predicate $p of --help is one" yes "$(known "(view (only $p))")"; done
for o in $(cat ops); do
  case $o in only | conditionally | select-entries | in | xth) continue ;; esac
  eq "op $o of --help is one" yes "$(known "($o [:a])")"
done
for l in $(cat lenses); do
  case $l in complement | every-pred | some-fn) p="(view (only ($l nil?)))" ;; it | nothing | each | all-* | indexed | maybe) p="(view $l)" ;; xth) p='(view (xth 0))' ;; only | conditionally) p="(view ($l nil?))" ;; select-entries) p='(view (select-entries [:a]))' ;; in) p='(view (in [:a]))' ;; *) p="(view ($l it it))" ;; esac
  eq "lens $l of --help is one" yes "$(known "$p")"
  grep -qF -- "$l" "$root/docs/GUIDE.md"; eq "lens $l is in GUIDE" 0 $?
done
eq "a name that is none is found out" 'no no no' "$(known '(update-in [:a] frob)') $(known '(view (only frob?))') $(known '(view frob)')"
# The names in the source: one that no document lists shows here.
enum() { sed -n "s/^pub const $1 = enum {\(.*\)};/\1/p" "$root/src/engine.zig" | tr -d '@",' | names; }
eq "--help lists every function there is" "$(enum Fn)" "$(cat fns)"
eq "--help lists every predicate there is" "$(enum Named)" "$(cat preds)"
# status: the sentence on exit codes in stdin, on one line
status() { awk '/^Exit status: / { on = 1 } on { print } on && /error\.$/ { exit }' | tr '\n' ' ' | tr -d '`' | sed 's/ *$//'; }
eq "GUIDE lists the exit codes of --help" "$(status <help)" "$(status <"$root/docs/GUIDE.md")"
printf '{:a' >open.edn; codes=
for args in '(identity) h.edn' '(get-in[:none]) h.edn' '(view[:none]) h.edn' '--check h.edn' '--check open.edn' '(frob) h.edn'; do
  # shellcheck disable=SC2086 # a program without blanks and a file
  "$sedn" $args >/dev/null 2>&1; codes="$codes $?"
done
eq "the exit codes are those" ' 0 1 1 0 1 2' "$codes"
sed '/^Examples/,/^Exit/d' help >options
for o in $(grep -oE '(^|[ ,|])--?[a-z][a-z-]*' options | grep -oE -- '--?[a-z][a-z-]*' | sort -u); do
  case $o in
    -h | --help | --version) set -- "$o" ;;
    -f | --file) printf '(count)' >prog; set -- "$o" prog h.edn ;;
    --arg | --edn) set -- "$o" x 1 '(count)' h.edn ;;
    --check) set -- "$o" h.edn ;;
    -i | --in-place | -ir) set -- "$o" '(identity)' h.edn ;;
    -r | --raw) set -- "$o" '(count)' h.edn ;;
    *) set -- "$o" h.edn ;;
  esac
  eq "option $o of --help" 0: "$("$sedn" "$@" 2>&1 >/dev/null; echo $?):"
  grep -qE "(^|[^a-z-])$o([^a-z-]|$)" "$root/docs/GUIDE.md"; eq "option $o is in GUIDE" 0 $?
done

finish
