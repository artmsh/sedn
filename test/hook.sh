#!/usr/bin/env bash
# The Claude Code hook against calls as Claude Code makes them.
#   test/hook.sh PATH-TO-SEDN
# The Edit rows rest on what the Edit tool of Claude Code 2.1.358 did to files
# with the same bytes.
# shellcheck source=test/lib.bash
. "$(dirname "$0")/lib.bash"

# call NAME allow|deny CONTENT TOOL INPUT: the decision on TOOL with INPUT (JSON
# without file_path) for a file that holds CONTENT (printf %b; "-" for no file).
# A denial must be JSON with a string for a reason; it is left in $reason.
call() {
  local f=$dir/t.edn out got rc
  rm -f "$f"
  [ "$3" == - ] || printf '%b' "$3" >"$f"
  out=$(jq -cn --arg p "$f" --arg t "$4" --argjson i "$5" '{tool_name:$t, tool_input:($i + {file_path:$p})}' | "$sedn" hook)
  rc=$?
  reason=$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$out" 2>/dev/null)
  if [ -z "$out" ]; then got=allow
  elif jq -e '.hookSpecificOutput | .hookEventName == "PreToolUse" and .permissionDecision == "deny" and (.permissionDecisionReason | type) == "string"' <<<"$out" >/dev/null 2>&1; then got=deny
  else got="malformed ${out:0:180}"; fi
  eq "hook: $1" "$2:0" "$got:$rc"
}

# has NAME TEXT: the last reason holds TEXT
has() { case "$reason" in *"$2"*) ok "hook: $1" ;; *) bad "hook: $1" "want: $2" "got:  ${reason:0:300}" ;; esac; }

# --- the line end after a deleted text goes with it
call "deleting the end of a comment line pulls the next form into it" deny ';; note x\n{:a 1}\n' Edit '{"old_string":"x","new_string":""}'
call "the same with CRLF" deny ';; note x\r\n{:a 1}\r\n' Edit '{"old_string":"x","new_string":""}'
call "a whole comment line may go" allow '{:a 1}\n;; note\n{:b 1}\n' Edit '{"old_string":";; note","new_string":""}'
call "a deleted text that ends in a line end takes no second one" allow ';; x\n;; y\n{:a 1}\n' Edit '{"old_string":" x\n","new_string":""}'
call "with replace_all a match at a line end decides for all" deny ';; x 1\n;; x\n{:a 1}\n' Edit '{"old_string":"x","new_string":"","replace_all":true}'
call "MultiEdit deletes alike" deny ';; note x\n{:a 1}\n' MultiEdit '{"edits":[{"old_string":"note","new_string":"n"},{"old_string":"x","new_string":""}]}'

# --- a CRLF file is matched as if its line ends were LF
call "CRLF file, LF in old_string, a value changes" deny '{:a 1\r\n :b 2}\r\n' Edit '{"old_string":"{:a 1\n :b 2}","new_string":"{:a 1\n :b 3}"}'
call "CRLF file, LF in old_string, a closer goes" deny '{:a 1\r\n :b 2}\r\n' Edit '{"old_string":"{:a 1\n :b 2}","new_string":"{:a 1\n :b 2"}'
has "the position is that of the text left behind" 'unreadable as EDN (3:1: '
call "CRLF file, LF in old_string, a comment changes" allow ';; a\r\n;; b\r\n{:a 1}\r\n' Edit '{"old_string":";; a\n;; b","new_string":";; c\n;; d"}'
call "CRLF in old_string too" deny '{:a 1\r\n :b 2}\r\n' Edit '{"old_string":"{:a 1\r\n :b 2}","new_string":"{:a 1\r\n :b 3}"}'
call "mixed line ends, replace_all takes both kinds" deny ';; a\n;; b\n{:a 1} ; a\r\n;; b 1\r\n' Edit '{"old_string":" a\n;; b","new_string":" a\n","replace_all":true}'
call "MultiEdit on a CRLF file" deny '{:a 1\r\n :b 2}\r\n' MultiEdit '{"edits":[{"old_string":"1\n :b","new_string":"9\n :b"}]}'

# --- straight quotes find curly ones
call "straight quotes for curly ones, the string breaks" deny '{:a "say “hi”"}\n' Edit '{"old_string":"say \"hi\"","new_string":"say \"yo\" }"}'
# shellcheck disable=SC1112 # the curly quote is the point
call "straight quotes for curly ones, the string changes" deny '{:a "it’s"}\n' Edit '{"old_string":"it'"'"'s","new_string":"is"}'
call "straight quotes for curly ones in a comment" allow ';; say “hi”\n{:a 1}\n' Edit '{"old_string":"say \"hi\"","new_string":"say \"yo\""}'
call "outer quotes turn curly with the inner ones" deny '{:a "“x”" ; c\n}\n' Edit '{"old_string":"\"\"x\"\" ; c","new_string":"\"\"x\"\" ; d"}'
call "an exact match comes first" allow '{:a "“q”"}\n; "q"\n' Edit '{"old_string":"\"q\"","new_string":"\"w\""}'
call "curly quotes across a CRLF" deny '{:a "“b\r\nc”"}\r\n' Edit '{"old_string":"\"b\nc\"","new_string":"d"}'

# --- an empty old_string writes the file
for body in - '' '\n' ' \r\n\t'; do
  call "empty old_string on $(printf '%q' "$body"), broken text" deny "$body" Edit '{"old_string":"","new_string":"{:a [1}"}'
  call "MultiEdit, the same" deny "$body" MultiEdit '{"edits":[{"old_string":"","new_string":"{:a [1}"}]}'
done
call "empty old_string on a missing file, valid text" allow - Edit '{"old_string":"","new_string":"{:a 1}\n"}'
call "empty old_string on a file with contents is the tool's to refuse" allow '{:a 1}\n' Edit '{"old_string":"","new_string":"{:a [1}"}'
call "MultiEdit creates and goes on" deny - MultiEdit '{"edits":[{"old_string":"","new_string":"{:a 1}"},{"old_string":"1}","new_string":"1"}]}'
call "old_string on a missing file is the tool's to refuse" allow - Edit '{"old_string":"a","new_string":"{"}'

# --- replace_all
call 'replace_all "true" counts as true' deny ';; :a\n{:a 1}\n' Edit '{"old_string":":a","new_string":":b","replace_all":"true"}'
call 'replace_all false is the first match' allow ';; :a\n{:b 1}\n' Edit '{"old_string":":a","new_string":":c","replace_all":false}'

# --- the reason is a string of whole characters
for text in '[1 2]' '{:a “x”}' '{:a —}' '[1 😀]' '[é]' '{:café 1}' '[1é]' '[1　2]'; do
  call "Write of $text" deny - Write "$(jq -cn --arg c "$text" '{content:$c}')"
done
call "Write of [1 é]" deny - Write '{"content":"[1 é]"}'
has "the character at fault is quoted whole" 'unexpected é)'
call "a file that is not UTF-8" deny '{:caf\xe9 1 :b 1}\n' Edit '{"old_string":":b 1","new_string":":b 2"}'

# --- a message quotes little of the document
long=$(printf 'x%.0s' {1..500})
call "an open string" deny '{:a "b"\n :c 1\n :d 2}\n' Edit '{"old_string":"\"b\"","new_string":"\"b"}'
has "an open string is quoted to the line end" 'unexpected "b)'
call "a long key at fault" deny - Write "{\"content\":\"{:$long 1 :$long 2}\"}"
eq "hook: a long key is cut" yes "$([ ${#reason} -lt 1600 ] && echo yes || echo "${#reason} characters")"

# --- comments may change whatever the file holds
call "comment, file with a quote" allow ";; c\n{:a 'x}\n" Edit '{"old_string":";; c","new_string":";; d"}'
call "comment, file with an open bracket" allow ';; c\n{:a [1}\n' Edit '{"old_string":";; c","new_string":";; d"}'
call "comment, file with a non-ASCII keyword" allow ';; c\n{:café 1}\n' Edit '{"old_string":";; c","new_string":";; d"}'
call "comment, file with an open string after it" allow ';; c\n{:a "x}\n' Edit '{"old_string":";; c","new_string":";; d"}'
call "token, file with a quote" deny ";; c\n{:a 'x}\n" Edit '{"old_string":":a","new_string":":b"}'
call "token, file with an open bracket" deny ';; c\n{:a [1}\n' Edit '{"old_string":":a","new_string":":b"}'
call "text inside an open string" deny '{:a "x ; c\n}\n' Edit '{"old_string":"; c","new_string":"; d"}'
call "a token becomes a comment" deny "[1 'x\n 2]\n" Edit '{"old_string":" 2]","new_string":" ;2]"}'
call "a comment becomes a token" deny "['x ;1\n]\n" Edit '{"old_string":";1","new_string":"1"}'
call "a space splits a non-ASCII symbol" deny '[aé]\n' Edit '{"old_string":"aé","new_string":"a é"}'
call "a space splits a symbol with a colon" deny '[test:jvm 1]\n' Edit '{"old_string":"test:jvm","new_string":"test :jvm"}'
call "a no-break space is not whitespace" deny '[é 1]\n' Edit '{"old_string":"é 1","new_string":"é 1"}'

# --- the rules for structure
call "a new file" allow - Write '{"content":"{:a 1}\n"}'
call "a repair" allow '{:a [1}\n' Edit '{"old_string":"[1","new_string":"[1]"}'
call "a repair of a file with a quote" allow "{:a 'x}\n" Edit '{"old_string":"'"'"'x","new_string":"x"}'
for text in '{:b 2 :a 1}' '{:a 1 :b 3}' '{:a 1 #_1 :b 2}' '^:m {:a 1 :b 2}' '{:a 1 :b #t 2}' '{:a 1 ;:b 2}\n}'; do
  call "a Write that changes tokens: $text" deny '{:a 1 :b 2}\n' Write "{\"content\":\"$text\"}"
done
call "line ends, commas and blank lines" allow '{:a 1\r\n :b 2}\r\n' Write '{"content":"\n{:a 1,\n\n :b 2}"}'

# --- input that is no call: no decision, no crash
f=$dir/t.edn; printf '{:a 1}' >"$f"
while IFS= read -r line; do
  out=$(printf '%s' "${line//FILE/$f}" | "$sedn" hook 2>&1)
  eq "hook: no decision on ${line:0:60}" "0:" "$?:$out"
done <<'END'

[]
"x"
null
{"tool_name":1}
{"tool_name":"Write"}
{"tool_name":"Write","tool_input":[]}
{"tool_name":"Write","tool_input":{"file_path":1}}
{"tool_name":"Write","tool_input":{"file_path":"FILE","content":1}}
{"tool_name":"Edit","tool_input":{"file_path":"FILE","old_string":null,"new_string":"x"}}
{"tool_name":"MultiEdit","tool_input":{"file_path":"FILE","edits":{}}}
{"tool_name":"MultiEdit","tool_input":{"file_path":"FILE","edits":[1,null]}}
{"tool_name":"MultiEdit","tool_input":{"file_path":"FILE","edits":[]}}
{"tool_name":"Other","tool_input":{"file_path":"FILE","content":"{"}}
{"tool_name":"Write","tool_input":{"file_path":"FILE.bak","content":"{"}}
END

finish
