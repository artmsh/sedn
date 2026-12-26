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

# --- the CR of the line end after the new text goes, blanks before it or not
call "the line end in a string after the new text loses its CR" deny '{:s "x\r\ny" :a 1\r\n}\r\n' Edit '{"old_string":"{:s \"x","new_string":"{:s  \"x"}'
call "the same with blanks before the line end" deny '{:s "x \t\r\ny"}\r\n' Edit '{"old_string":"{:s \"x","new_string":"{:s  \"x"}'
call "the same after each match" deny '{:s "x"\n :s "x\r\ny"}\r\n' Edit '{"old_string":":s \"x","new_string":":s  \"x","replace_all":true}'
call "a line end further on keeps its CR" allow '{:s "x z\r\ny"}\r\n' Edit '{"old_string":"{:s \"x","new_string":"{:s  \"x"}'
call "whole lines leave the next line end alone" allow '{:s "x\n\r\ny"}\r\n' Edit '{"old_string":"{:s \"x\n","new_string":"{:s  \"x\n"}'
call "a changed comment on a CRLF line" allow '{:a 1 ; b \r\n}\r\n' Edit '{"old_string":"; b","new_string":"; c"}'

# --- straight quotes find curly ones
call "straight quotes for curly ones, the string breaks" deny '{:a "say “hi”"}\n' Edit '{"old_string":"say \"hi\"","new_string":"say \"yo\" }"}'
# shellcheck disable=SC1112 # the curly quote is the point
call "straight quotes for curly ones, the string changes" deny '{:a "it’s"}\n' Edit '{"old_string":"it'"'"'s","new_string":"is"}'
call "straight quotes for curly ones in a comment" allow ';; say “hi”\n{:a 1}\n' Edit '{"old_string":"say \"hi\"","new_string":"say \"yo\""}'
call "outer quotes turn curly with the inner ones" deny '{:a "“x”" ; c\n}\n' Edit '{"old_string":"\"\"x\"\" ; c","new_string":"\"\"x\"\" ; d"}'
call "an exact match comes first" allow '{:a "“q”"}\n; "q"\n' Edit '{"old_string":"\"q\"","new_string":"\"w\""}'
call "curly quotes across a CRLF" deny '{:a "“b\r\nc”"}\r\n' Edit '{"old_string":"\"b\nc\"","new_string":"d"}'

# shellcheck disable=SC1112 # the curly quote is the point
call "only the text with straight quotes changes tokens" deny '{:a "it’s" :b 1}\n' Edit '{"old_string":"it'"'"'s\" :b","new_string":"it'"'"'s\"  :b"}'
call "only the text with curly quotes breaks" deny '{:a “x”}\n' Edit '{"old_string":"\"x\"","new_string":"\"y\""}'
# shellcheck disable=SC1112 # the curly quote is the point
call "a quote after a bracket opens" deny '{:a (‘x)}\n' Edit '{"old_string":"('"'"'x","new_string":"(\" ('"'"'y"}'
# shellcheck disable=SC1112 # the curly quote is the point
has "the quote is the opening one" 'unexpected " (‘y)}'

# --- an empty old_string writes the file
for body in - '' '\n' ' \r\n\t' '\xc2\xa0\xe2\x80\xa8'; do
  call "empty old_string on $(printf '%q' "$body"), broken text" deny "$body" Edit '{"old_string":"","new_string":"{:a [1}"}'
  call "MultiEdit, the same" deny "$body" MultiEdit '{"edits":[{"old_string":"","new_string":"{:a [1}"}]}'
done
call "empty old_string on a missing file, valid text" allow - Edit '{"old_string":"","new_string":"{:a 1}\n"}'
call "empty old_string on a file with contents is the tool's to refuse" allow '{:a 1}\n' Edit '{"old_string":"","new_string":"{:a [1}"}'
call "MultiEdit creates and goes on" deny - MultiEdit '{"edits":[{"old_string":"","new_string":"{:a 1}"},{"old_string":"1}","new_string":"1"}]}'
call "old_string on a missing file is the tool's to refuse" allow - Edit '{"old_string":"a","new_string":"{"}'

# --- replace_all
call "replace_all as the string true counts as true" deny ';; :a\n{:a 1}\n' Edit '{"old_string":":a","new_string":":b","replace_all":"true"}'
call "replace_all false is the first match" allow ';; :a\n{:b 1}\n' Edit '{"old_string":":a","new_string":":c","replace_all":false}'

call "replace_all false, the first match is a token" deny '{:a 1} ; :a\n' Edit '{"old_string":":a","new_string":":c","replace_all":false}'
call "without replace_all the first match" allow ';; :a\n{:b 1}\n' Edit '{"old_string":":a","new_string":":c"}'
call "MultiEdit, a later edit works on the result of the first" deny ';; x\n{:a 1}\n' MultiEdit '{"edits":[{"old_string":"x","new_string":"y"},{"old_string":"y\n{:a","new_string":"y\n{:b"}]}'
call "MultiEdit, the edits cancel out" allow '{:a 1}\n' MultiEdit '{"edits":[{"old_string":":a","new_string":":b"},{"old_string":":b","new_string":":a"}]}'
call "MultiEdit, broken in between and whole at the end" allow '{:a 1}\n' MultiEdit '{"edits":[{"old_string":"1}","new_string":"1"},{"old_string":"{:a 1","new_string":"{:a 1}"}]}'

# --- the reason is a string of whole characters
u='\u'
for text in '[1 2]' '{:a “x”:}' '{:a —: 1}' '[1😀]' '[é/]' '{:café/ 1}' '[1é]' '{1　}'; do
  call "Write of $text" deny - Write "$(jq -cn --arg c "$text" '{content:$c}')"
done
call "Write of [1 é/]" deny - Write '{"content":"[1 é/]"}'
has "the name at fault is quoted whole" 'Invalid token: é/)'
for text in '{:a “x”}' '{:a —}' '[1 😀]' '[é]' '{:café 1}' '[1　2]' '[a:b :http://x.y/z]'; do
  call "Write of $text, which is EDN" allow - Write "$(jq -cn --arg c "$text" '{content:$c}')"
done
call "a blank before a byte order mark goes" deny ' \xef\xbb\xbf{}\n' Edit '{"old_string":" ","new_string":""}'
call "Write of a byte order mark" deny - Write "{\"content\":\"${u}feff{}\"}"
has "it is named" '1:1: a byte order mark)'
call "a Write over a file with a byte order mark, which stays" deny '\xef\xbb\xbf{:a 1}\n' Write '{"content":"{:a 2}\n"}'
has "how to take it off" 'tail -c +4'
call "whole lines for whole lines keep the CR after them" allow ';c\n"\n\r\nx"' Edit '{"old_string":";c\n\"\n","new_string":";d\n\"\n"}'
call "a CR that ends no line stays" allow ';c\n"a\rb\r\n"' Edit '{"old_string":";c\n\"a","new_string":";d\n\"a"}'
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
call "a #! comment beside a symbol" deny '[é #!a\n 1]\n' Edit '{"old_string":"#!a","new_string":"#!b"}'
call "a space splits a non-ASCII symbol" deny '[aé]\n' Edit '{"old_string":"aé","new_string":"a é"}'
call "a blank after a #_ inside a non-ASCII symbol" deny '[é#_x 1]\n' Edit '{"old_string":"#_x","new_string":"#_ x"}'
call "and one taken away there" deny '[é#_ x 1]\n' Edit '{"old_string":"#_ x","new_string":"#_x"}'
call "a blank after a #_ of its own beside one" allow '[é #_x 1]\n' Edit '{"old_string":"#_x","new_string":"#_ x"}'
call "a space splits a symbol with a colon" deny '[test:jvm 1]\n' Edit '{"old_string":"test:jvm","new_string":"test :jvm"}'
call "a no-break space is not whitespace" deny '[é 1]\n' Edit '{"old_string":"é 1","new_string":"é 1"}'

# --- a character literal ends at ; " \ and ^, and a number at #
call "a blank for the comma that was a character" deny '[\\a\\, 1]\n' Edit '{"old_string":", 1","new_string":"  1"}'
call "a blank before the bracket that was a character" deny '[\\a\\] 1]\n' Edit '{"old_string":"] 1","new_string":" ] 1"}'
call "a blank after a ^ that follows a character" allow '[\\a^ b 2]\n' Edit '{"old_string":"^ b","new_string":"^  b"}'
call "a blank between a number with a hash and a bracket" deny '[1#{2} 3]\n' Edit '{"old_string":"#{","new_string":"# {"}'
call "an entry moves into the comment after a character" deny '{:k \\a;d\n :b 1}\n' Edit '{"old_string":"d\n :b 1","new_string":"d :b 1\n"}'
call "the same for a named character" deny '[\\space;d\n 1]\n' Edit '{"old_string":"d\n 1","new_string":"d 1\n"}'
call "a blank in the string after a character" deny '[\\a"x y"]\n' Edit '{"old_string":"x y","new_string":"x  y"}'
call "an Edit that the tool refuses: old_string is new_string" allow '{:s "x\r\ny"}\r\n' Edit '{"old_string":"x","new_string":"x"}'
call "LF to CRLF in a CRLF file, which the tool leaves as it was" allow '{:s "x\r\ny"}\r\n' Edit '{"old_string":"\n","new_string":"\r\n","replace_all":true}'
call "a Write that changes nothing in such a file" allow '[\\a;d\n 1]\n' Write '{"content":"[\\a;d\n 1]\n"}'
call "a comment after a character and a blank may change" allow '[\\; ;d\n 1]\n' Edit '{"old_string":";d","new_string":";e"}'

# --- a prefix reads the same with and without a blank after it, and so does what a character ends
for pair in '[k \\{]|[k\\{]' '[1 \\b :a \\c nil \\d]|[1\\b :a\\c nil\\d]' '#t \\a|#t\\a' '#_ foo 1|#_foo 1' '[#_ :a]|[#_:a]' '^ :a {}|^:a {}' '#_ #_ 1 2|#_#_ 1 2' '#_ ^ :a b 1|#_^:a b 1' '#_ ;c\n1 2|#_1 2' '[1 #_a]|[1#_a]' '[1 #{2}]|[1#{2}]' '[1 ##Inf]|[1##Inf]' '[a ^:b c]|[a^:b c]' '[é {:ü 1}]|[é{:ü 1}]' '[## Inf]|[##Inf]' '{:a ##  -Inf 1 2}|{:a ##-Inf 1 2}'; do
  a=${pair%|*} b=${pair#*|}
  call "$a to $b" allow "$a" Write "$(printf '%b' "$b" | jq -Rs '{content:.}')"
  call "$b to $a" allow "$b" Write "$(printf '%b' "$a" | jq -Rs '{content:.}')"
done
for pair in "' x|'x" '[a @b]|[a@b]' "[1 'b]|[1'b]" '[## Inf]|[##NaN]' '#a b|# a b'; do
  call "${pair%|*} to ${pair#*|}" deny "${pair%|*}" Write "$(jq -cn --arg c "${pair#*|}" '{content:$c}')"
done

# --- the rules for structure
call "a new file" allow - Write '{"content":"{:a 1}\n"}'
call "a repair" allow '{:a [1}\n' Edit '{"old_string":"[1","new_string":"[1]"}'
call "a repair of a file with a quote" allow "{:a 'x}\n" Edit '{"old_string":"'"'"'x","new_string":"x"}'
for text in '{:b 2 :a 1}' '{:a 1 :b 3}' '{:a 1 #_1 :b 2}' '^:m {:a 1 :b 2}' '{:a 1 :b #t 2}' '{:a 1 ;:b 2}\n}'; do
  call "a Write that changes tokens: $text" deny '{:a 1 :b 2}\n' Write "{\"content\":\"$text\"}"
done
call "a string's text" deny '{:a "x y"}\n' Edit '{"old_string":"x y","new_string":"x  y"}'
call "a token split in two" deny '[ab]\n' Edit '{"old_string":"ab","new_string":"a b"}'
call "two tokens joined" deny '[a b]\n' Edit '{"old_string":"a b","new_string":"ab"}'
call "a Write that repairs" allow '{:a [1}\n' Write '{"content":"{:a [1]}\n"}'
call "a Write that leaves a broken file broken" deny '{:a [1}\n' Write '{"content":"{:b [1}\n"}'
call "a MultiEdit that breaks" deny '{:a [1]}\n' MultiEdit '{"edits":[{"old_string":"1]","new_string":"1"}]}'
call "line ends, commas and blank lines" allow '{:a 1\r\n :b 2}\r\n' Write '{"content":"\n{:a 1,\n\n :b 2}"}'

# --- which files
mkdir "$dir/a b"; printf '{:a 1}' >"$dir/a b/é.edn"; ln -s "a b/é.edn" "$dir/link.edn"; cp "$dir/a b/é.edn" "$dir/X.EDN"; cp "$dir/X.EDN" "$dir/x.txt"; ln -s x.txt "$dir/text.edn"
# named NAME deny|none PATH: the decision on breaking the file at PATH, from $dir
named() { eq "hook: $1" "$2" "$(cd "$dir" && jq -cn --arg p "$3" '{tool_name: "Write", tool_input: {file_path: $p, content: "{"}}' | "$sedn" hook | jq -r '.hookSpecificOutput.permissionDecision' | grep . || echo none)"; }
case $sedn in /*) ;; *) sedn=$PWD/$sedn ;; esac
named "a name in capitals" deny "$dir/X.EDN"
named "a path with spaces and non-ASCII" deny "$dir/a b/é.edn"
named "a relative path" deny X.EDN
named "a link to an .edn file" deny "$dir/link.edn"
named "a name that ends in .edn, whatever it links to" deny "$dir/text.edn"
named "a new file in a missing directory" deny "$dir/no/x.edn"
named ".edn as the whole name" deny "$dir/.edn"
for end in ' ' $'\t' $'\n' $'\r\n ' $'\xc2\xa0'; do named "$(printf 'a path that ends in %q' "$end")" deny "$dir/X.EDN$end"; done
named "a path that begins with a blank" deny " $dir/X.EDN"
named "a path that ends in /." deny "$dir/X.EDN/."
named "a path with .. after a file" deny "$dir/x.txt/../X.EDN"
out=$(echo '{"tool_name":"Write","tool_input":{"file_path":"~/X.EDN","content":"{:a 2}"}}' | HOME=$dir "$sedn" hook | jq -r .hookSpecificOutput.permissionDecision)
eq "hook: a path from ~ is the file in the home directory" deny "$out"
named "another extension" none "$dir/x.txt"
cp "$dir/X.EDN" "$dir/locked.edn"; chmod 0 "$dir/locked.edn"
named "a file that cannot be read" none "$dir/locked.edn"

# --- a search takes time in proportion to the file
{ printf '{:a 1}\r\n;'; printf '%0200000d' 0; printf '\n'; } >"$dir/slow.edn"
old=$(printf '%020000d' 0)
out=$(jq -cn --arg p "$dir/slow.edn" --arg o "${old}1" '{tool_name: "Edit", tool_input: {file_path: $p, old_string: $o, new_string: "x"}}' | perl -e 'alarm 4; exec @ARGV' "$sedn" hook)
eq "hook: a long text that nearly matches everywhere" 0: "$?:$out"

# --- JSON as it may come
call "escapes in the input" deny '{:a "é"}\n' Edit "{\"old_string\":\"${u}00e9\",\"new_string\":\"${u}00e8\"}"
call "a surrogate pair in the input" deny '{:a "😀"}\n' Edit "{\"old_string\":\"${u}d83d${u}de00\",\"new_string\":\"x\"}"
# The tool writes half of a pair as U+FFFD.
for half in d83d de00 "d83d${u}0041"; do
  out=$(printf '%s' "{\"tool_name\":\"Write\",\"x\":\"${u}$half\",\"tool_input\":{\"file_path\":\"$dir/X.EDN\",\"content\":\"{\"}}" | "$sedn" hook 2>&1); rc=$?
  eq "hook: half of a surrogate pair beside the call: $half" 0:deny "$rc:$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out" 2>&1)"
done
"$sedn" hook <&- >"$dir/closed" 2>&1; eq "hook: stdin closed, no decision" 0: "$?:$(cat "$dir/closed")"
deep=$(printf '%10000s' ''); deep=${deep// /[}1${deep// /]}
out=$(printf '{"x":%s,"tool_name":"Write","session_id":1,"tool_input":{"file_path":"%s","content":"{","y":[1]}}' "$deep" "$dir/X.EDN" | "$sedn" hook 2>&1); rc=$?
eq "hook: 10,000 nested arrays beside the call" 0:deny "$rc:$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out" 2>&1)"
out=$(printf '{"tool_name":"Read","tool_name":"Write","tool_input":{"file_path":"%s","content":"1","content":"{"}}' "$dir/X.EDN" | "$sedn" hook 2>&1); rc=$?
eq "hook: of a repeated key the last counts, as in JSON.parse" 0:deny "$rc:$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out" 2>&1)"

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
