#!/usr/bin/env bash
# End-to-end tests: the built binary against scratch files.
#   test/e2e.sh PATH-TO-SEDN
set -u
sedn=$1
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
fails=0

ok() { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; shift; printf '     %s\n' "$@"; fails=$((fails + 1)); }

# eq NAME WANT GOT
eq() { if [ "$2" == "$3" ]; then ok "$1"; else bad "$1" "want: $2" "got:  $3"; fi; }

# --- stdin, stdout, exit status
eq "stdin to stdout" '{:a 2}' "$(printf '{:a 1}' | "$sedn" '(update-in [:a] inc)')"
eq "- is stdin" '{:a 2}' "$(printf '{:a 1}' | "$sedn" '(update-in [:a] inc)' -)"
printf '{:a 1}' | "$sedn" '(get-in [:a])' >/dev/null; eq "get-in found: exit 0" 0 $?
printf '{:a 1}' | "$sedn" '(get-in [:zz])' >/dev/null; eq "get-in nothing: exit 1" 1 $?
printf '{:a 1}' | "$sedn" '(frob)' >/dev/null 2>&1; eq "bad program: exit 2" 2 $?
printf '{:a [1 2}' | "$sedn" '(assoc-in [:b] 1)' >/dev/null 2>"$dir/err"; eq "bad document: exit 2" 2 $?
eq "bad document: position" 'sedn: stdin:1:9: unexpected }' "$(cat "$dir/err")"
"$sedn" '(get-in [:a])' "$dir/nope.edn" >/dev/null 2>&1; eq "missing file: exit 2" 2 $?
eq "raw string" 'a "b"
c' "$(printf '{:s "a \\"b\\"\\nc"}' | "$sedn" -r '(get-in [:s])')"
eq "literal string" '"a \"b\""' "$(printf '{:s "a \\"b\\""}' | "$sedn" '(get-in [:s])')"
eq "several files" '1
2' "$(printf '{:a 1}' >"$dir/1.edn"; printf '{:a 2}' >"$dir/2.edn"; "$sedn" '(get-in [:a])' "$dir/1.edn" "$dir/2.edn")"

# --- bindings
eq "--arg quotes and escapes" '{:c "say \"hi\" \\ $HOME"}' "$(printf '{}' | "$sedn" --arg c 'say "hi" \ $HOME' '(assoc-in [:c] $c)')"
eq "--edn binds a form" '{:c {:k [1 2]}}' "$(printf '{}' | "$sedn" --edn c '{:k [1 2]}' '(assoc-in [:c] $c)')"
printf '{}' | "$sedn" --edn c '{:k' '(assoc-in [:c] $c)' >/dev/null 2>&1; eq "--edn rejects a broken form" 2 $?
printf '(assoc-in [:from-file] true)\n' >"$dir/prog"
eq "-f reads the program" '{:from-file true}' "$(printf '{}' | "$sedn" -f "$dir/prog")"

# --- in place
printf ';; keep me\n{:a 1 ; one\n :b 2}\n' >"$dir/f.edn"
"$sedn" -i '(assoc-in [:c] 3) (update-in [:a] inc)' "$dir/f.edn"
eq "-i rewrites, comments kept" ';; keep me
{:a 2 ; one
 :b 2
 :c 3}' "$(cat "$dir/f.edn")"
eq "-i leaves no temporary file" 'f.edn' "$(cd "$dir" && ls f.edn*)"

chmod 600 "$dir/f.edn"
"$sedn" -i '(dissoc-in [:c])' "$dir/f.edn"
eq "-i keeps the mode" '600' "$(stat -f %Lp "$dir/f.edn" 2>/dev/null || stat -c %a "$dir/f.edn")"

touch -t 202001010000 "$dir/f.edn"
before=$(stat -f %m "$dir/f.edn" 2>/dev/null || stat -c %Y "$dir/f.edn")
"$sedn" -i '(dissoc-in [:not-there])' "$dir/f.edn"
after=$(stat -f %m "$dir/f.edn" 2>/dev/null || stat -c %Y "$dir/f.edn")
eq "-i does not touch an unchanged file" "$before" "$after"

mkdir "$dir/real"; printf '{:a 1}' >"$dir/real/t.edn"; ln -s real/t.edn "$dir/link.edn"
"$sedn" -i '(assoc :b 2)' "$dir/link.edn"
eq "-i through a symlink edits the target" '{:a 1 :b 2}' "$(cat "$dir/real/t.edn")"
eq "-i keeps the symlink" real/t.edn "$(readlink "$dir/link.edn")"

"$sedn" -i '(assoc-in [:made] true)' "$dir/new.edn"
eq "-i creates a missing file" '{:made true}' "$(cat "$dir/new.edn")"
"$sedn" -i '(get-in [:a])' "$dir/f.edn" >/dev/null 2>&1; eq "-i refuses get-in" 2 $?
eq "-i refused get-in left the file" ';; keep me
{:a 2 ; one
 :b 2}' "$(cat "$dir/f.edn")"
printf '{:a [1 2}' >"$dir/broken.edn"
"$sedn" -i '(assoc :b 1)' "$dir/broken.edn" >/dev/null 2>&1; eq "-i on a broken file: exit 2" 2 $?
eq "-i left the broken file alone" '{:a [1 2}' "$(cat "$dir/broken.edn")"

# --- lenses
eq "view prints each focus" ':a
:b' "$(printf '{:hooks [{:id :a} {:id :b}]}' | "$sedn" '(view (*> [:hooks] each [:id]))')"
printf '{:a 1}' | "$sedn" '(view [:zz])' >/dev/null; eq "view nothing: exit 1" 1 $?
printf '[1 2]' | "$sedn" '(view-single each)' >/dev/null 2>&1; eq "view-single of two: exit 2" 2 $?
"$sedn" -i '(view [:a])' "$dir/f.edn" >/dev/null 2>&1; eq "-i refuses view" 2 $?
printf ';; hooks\n{:hooks [{:id :a :on false} ; off\n         {:id :b :on true}]}\n' >"$dir/l.edn"
"$sedn" -i '(update (*> [:hooks] (only (complement :on))) assoc :on true)' "$dir/l.edn"
eq "-i update through a lens" ';; hooks
{:hooks [{:id :a :on true} ; off
         {:id :b :on true}]}' "$(cat "$dir/l.edn")"
printf '{:id :a}\n{:id :b}\n' >"$dir/forms.edn"
"$sedn" -i '(delete (conditionally {:id :a}))' "$dir/forms.edn"
eq "-i delete of a whole top-level form" '{:id :b}' "$(cat "$dir/forms.edn")"
eq "a lens bound with --edn" '{:a 2}' "$(printf '{:a 1}' | "$sedn" --edn l '(*> each [1])' '(update $l inc)')"

# --- a file past the size where lexing goes parallel
awk 'BEGIN{print "{:items ["; for(i=0;i<40000;i++) printf "  {:id %d :name \"item-%d\" ; note %d\n   :tags [:a :b]}\n", i,i,i; print " ]\n :meta {:count 40000}}"}' >"$dir/big.edn"
eq "big: read the far end" '"item-39999"' "$("$sedn" '(get-in [:items -1 :name])' "$dir/big.edn")"
cp "$dir/big.edn" "$dir/big2.edn"
"$sedn" -i '(assoc-in [:items {:id 20000} :name] "changed") (update-in [:meta :count] inc)' "$dir/big2.edn"
eq "big: an edit changes its two lines and nothing else" '40002c40002
<   {:id 20000 :name "item-20000" ; note 20000
---
>   {:id 20000 :name "changed" ; note 20000
80003c80003
<  :meta {:count 40000}}
---
>  :meta {:count 40001}}' "$(diff "$dir/big.edn" "$dir/big2.edn")"
"$sedn" --check "$dir/big2.edn"; eq "big: the result is valid EDN" 0 $?

# --- check
"$sedn" --check "$dir/f.edn"; eq "--check good file" 0 $?
"$sedn" --check "$dir/broken.edn" 2>"$dir/err"; eq "--check bad file" 1 $?
eq "--check says where" "$dir/broken.edn:1:9: unexpected }" "$(cat "$dir/err")"
printf "{:a 'quoted}" | "$sedn" --check 2>/dev/null; eq "--check is strict EDN" 1 $?
printf '{:a 1 :a 2}' | "$sedn" --check 2>/dev/null; eq "--check finds a duplicate key" 1 $?

# --- hook
hook() { "$sedn" hook; }
decision() { jq -r '.hookSpecificOutput.permissionDecision // "none"' 2>/dev/null || echo none; }
printf ';; note\n{:a 1\n :b [1 2]}\n' >"$dir/h.edn"
j() { jq -cn --arg p "$1" --arg t "$2" --argjson i "$3" '{tool_name:$t, tool_input:($i + {file_path:$p})}'; }

out=$(j "$dir/h.edn" Edit '{"old_string":":a 1","new_string":":a 2"}' | hook)
eq "hook: structural Edit is denied" deny "$(decision <<<"$out")"
case "$out" in *"sedn -i"*) ok "hook: the denial shows sedn commands" ;; *) bad "hook: the denial shows sedn commands" "$out" ;; esac
out=$(j "$dir/h.edn" Edit '{"old_string":";; note","new_string":";; a better note"}' | hook)
eq "hook: comment-only Edit passes" "" "$out"
out=$(j "$dir/h.edn" Edit '{"old_string":"{:a 1\n :b","new_string":"{:a 1,   :b"}' | hook)
eq "hook: whitespace-only Edit passes" "" "$out"
out=$(j "$dir/h.edn" Edit '{"old_string":"[1 2]","new_string":"[1 2"}' | hook)
eq "hook: Edit that breaks the file is denied" deny "$(decision <<<"$out")"
case "$out" in *"unreadable as EDN (3:9: unexpected })"*) ok "hook: the denial says where it breaks" ;; *) bad "hook: the denial says where it breaks" "$out" ;; esac
out=$(j "$dir/h.edn" Edit '{"old_string":"not in the file","new_string":"x"}' | hook)
eq "hook: Edit that does not apply is the tool's to report" "" "$out"
out=$(j "$dir/h.edn" Edit '{"old_string":"1","new_string":"7","replace_all":true}' | hook)
eq "hook: replace_all is simulated" deny "$(decision <<<"$out")"
out=$(j "$dir/h.edn" MultiEdit '{"edits":[{"old_string":";; note","new_string":";; n"},{"old_string":":a 1","new_string":":a 3"}]}' | hook)
eq "hook: MultiEdit with a structural edit is denied" deny "$(decision <<<"$out")"
out=$(j "$dir/h.edn" MultiEdit '{"edits":[{"old_string":";; note","new_string":";; n"},{"old_string":";; n","new_string":";; m"}]}' | hook)
eq "hook: MultiEdit of comments passes" "" "$out"
out=$(j "$dir/fresh.edn" Write '{"content":"{:a 1}\n"}' | hook)
eq "hook: Write of a new valid file passes" "" "$out"
out=$(j "$dir/fresh.edn" Write '{"content":"{:a 1\n"}' | hook)
eq "hook: Write of invalid EDN is denied" deny "$(decision <<<"$out")"
out=$(j "$dir/h.edn" Write '{"content":"{:a 1 :b [1 2] :c 3}\n"}' | hook)
eq "hook: Write that changes structure is denied" deny "$(decision <<<"$out")"
out=$(j "$dir/h.edn" Write '{"content":"{:a 1 :b [1 2]}\n"}' | hook)
eq "hook: Write that only reformats passes" "" "$out"
out=$(j "$dir/broken.edn" Edit '{"old_string":"[1 2}","new_string":"[1 2]}"}' | hook)
eq "hook: Edit that repairs a broken file passes" "" "$out"
out=$(j "$dir/notes.md" Edit '{"old_string":"a","new_string":"b"}' | hook)
eq "hook: other files are not its business" "" "$out"
out=$(j "$dir/h.edn" Read '{}' | hook)
eq "hook: other tools are not its business" "" "$out"
out=$(printf 'not json' | hook); eq "hook: unreadable input, no decision" "0:" "$?:$out"

[ "$fails" -eq 0 ] && echo "all passed" || echo "$fails failed"
exit "$fails"
