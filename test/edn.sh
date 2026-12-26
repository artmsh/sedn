#!/usr/bin/env bash
# What --check takes for EDN and where it says a fault is.
#   test/edn.sh PATH-TO-SEDN
# shellcheck source=test/lib.bash
. "$(dirname "$0")/lib.bash"
here=$(cd "$(dirname "$0")" && pwd)
cd "$dir" || exit 2

# --- edn-table.txt: C S SNIPPET, the snippet for printf %b.
# C is what clojure.edn/read makes of it until the end of the text (Clojure
# 1.12.8, unknown tags kept): + it reads, - it throws. S is what --check does:
#   the same as C, or
#   x  refused on purpose: a quote and a byte order mark are letters to clojure.edn
#   the other sign: clz-reader differs there (its docs/features.md says how)
# When clz-reader learns to read such a snippet, its S here must follow.
n=0; mkdir table; files=()
clj=(); sed_=(); text=()
while read -r c s snippet; do
  n=$((n + 1)); clj[n]=$c; sed_[n]=$s; text[n]=$snippet; files+=("table/$n")
  printf '%b' "$snippet" >"table/$n"
done <"$here/edn-table.txt"
"$sedn" --check "${files[@]}" 2>err; rc=$?
got=()
while IFS=: read -r f _; do case $f in table/*) got[${f#table/}]=- ;; esac; done <err
agree=0; known=0
for ((i = 1; i <= n; i++)); do
  g=${got[i]:-+} s=${sed_[i]}
  [ "$s" == x ] && s=-
  if [ "$g" != "$s" ]; then
    if [ "$g" == "${clj[i]}" ]; then bad "--check agrees with Clojure now: ${text[i]}" "change its line in test/edn-table.txt to ${clj[i]} $g, and README's Limitations if it was the last of its kind"
    else bad "--check of ${text[i]}" "clojure.edn: ${clj[i]}, --check: $g"; fi
  elif [ "${sed_[i]}" == "${clj[i]}" ]; then agree=$((agree + 1))
  elif [ "${sed_[i]}" != x ]; then known=$((known + 1)); fi
done
echo "note $known snippets are read otherwise than by Clojure"
eq "--check of the whole table: exit 1" 1 $rc
eq "--check and clojure.edn agree on the other snippets" yes "$([ $agree -gt 380 ] && [ $fails == 0 ] && echo yes || echo "$agree of $n")"

# --- where: LINE:COL, COL in bytes. TEXT is for printf %b.
while IFS='|' read -r name text want; do
  out=$(printf '%b' "$text" | "$sedn" --check 2>&1); eq "--check says where: $name" "1:stdin:$want" "$?:$out"
done <<'END'
a tab|\t}|1:2: unexpected }
a character of two bytes|"é" }|1:6: unexpected }
a character of four bytes|"😀" }|1:8: unexpected }
after CRLF|1\r\n2\r\n }|3:2: unexpected }
after a string of two lines|"a\nbc" }|2:5: unexpected }
a collection left open|{:a [1 2]\n :b [3\n|3:1: unterminated collection, [ at 2:5 is not closed
the wrong closer|{:a [1 2]\n :b [3}\n|2:7: unexpected }
a string left open|{:a 1\n :b "x\n :c 2}\n|2:5: unexpected "x
a repeated key|{:a 1\n :b 2 :a 3}|2:7: Duplicate key: :a
an odd map|[1 {:a}]|1:7: Map literal must contain an even number of forms
a bad escape|["\\q"]|1:2: Unsupported escape character: \q
a quote|[1 'x]|1:4: ' not allowed in EDN
a deref|[1 @x]|1:4: @ not allowed in EDN
a var|[1 #'x]|1:4: #' not allowed in EDN
a regex|[1 #"x"]|1:4: #" not allowed in EDN
a function|[1 #(x)]|1:4: #( not allowed in EDN
a syntax quote|[1 `x]|1:4: ` not allowed in EDN
an unquote|[1 ~x]|1:4: ~ not allowed in EDN
a splice|[1 ~@x]|1:4: ~@ not allowed in EDN
a reader conditional|[1 #?(:clj 1)]|1:4: Conditional read not allowed
a read-eval|[1 #=(x)]|1:4: #= not supported
an auto-resolved keyword|[1 ::k]|1:4: Invalid token: ::
an auto-resolved map|[1 #::{:a 1}]|1:4: Invalid token: ::
END
nest() { local s; s=$(printf "%$1s" ''); printf '%s%s' "${s// /[}" "${s// /]}"; }
nest 512 | "$sedn" --check; eq "--check takes 512 levels" 0 $?
while IFS='|' read -r text open; do
  eq "--check of '$text' names the innermost open bracket" "$open is not closed" "$(printf '%b' "$text" | "$sedn" --check 2>&1 | sed 's/.*collection, //')"
done <<'END'
[1 {:a (2|( at 1:8
{:a [1 (2) {}\n #{"]" ; }\n|#{ at 2:2
#t ^:m {:é [1] \\]|{ at 1:8
(count|( at 1:1
END
eq "--check refuses 513 levels" "stdin:1:513: Nesting too deep" "$(nest 513 | "$sedn" --check 2>&1)"

# --- valid
for text in '' '; c' '; c\n' ' \n' '1 2 {:a 1}' '#_x'; do
  out=$(printf '%b' "$text" | "$sedn" --check 2>&1); eq "--check of '$text'" 0: "$?:$out"
done

# --- an edit takes more than --check does, and less than anything
while IFS='|' read -r name text want; do
  printf '%b' "$text" >d.edn
  out=$("$sedn" -i '(assoc-in [:n] 1)' d.edn 2>&1); eq "an edit, the document holds $name" "$want" "$?:$out:$(cat d.edn)"
done <<'END'
Clojure syntax|{:a 'x :b #"r" :c @y}|0::{:a 'x :b #"r" :c @y :n 1}
an odd map elsewhere|{:z {:q} :a 1}|0::{:z {:q} :a 1 :n 1}
an odd map itself|{:z}|2:sedn: d.edn: a map literal holds an odd number of forms:{:z}
a repeated key|{:a 1 :a 2}|0::{:a 1 :a 2 :n 1}
a stray closer|{:a 1}}|2:sedn: d.edn:1:7: unexpected }:{:a 1}}
a bracket left open|{:a [1}|2:sedn: d.edn:1:7: unexpected }:{:a [1}
a name outside ASCII|{:a é}|0::{:a é :n 1}
a name that is none|{:a b/}|0::{:a b/ :n 1}
a # before nothing|{:a # }|2:sedn: d.edn:1:5: unexpected #:{:a # }
a BOM|\xef\xbb\xbf{}|2:sedn: d.edn:1:1: a byte order mark:﻿{}
a tag without a form|{:a #b}|2:sedn: d.edn:1:7: unexpected }:{:a #b}
END

# --- a program and an --edn value are EDN, whatever the document holds
while IFS='|' read -r name form fault; do
  printf '{:a 1}' >d.edn
  out=$("$sedn" -i "(assoc-in [:n] [$form])" d.edn 2>&1)
  eq "a program with $name" "2:sedn: program: 1:17: $fault:{:a 1}" "$?:$out:$(cat d.edn)"
  out=$("$sedn" -i --edn v "$form" '(assoc-in [:n] $v)' d.edn 2>&1)
  eq "--edn with $name" "2:sedn: --edn v: 1:1: $fault:{:a 1}" "$?:$out:$(cat d.edn)"
done <<'END'
a quote|'x|' not allowed in EDN
a deref|@x|@ not allowed in EDN
a var|#'x|#' not allowed in EDN
a regex|#"x"|#" not allowed in EDN
a function|#(x)|#( not allowed in EDN
a syntax quote|`x|` not allowed in EDN
an unquote|~x|~ not allowed in EDN
a splice|~@x|~@ not allowed in EDN
a reader conditional|#?(:clj 1)|Conditional read not allowed
a read-eval|#=(x)|#= not supported
an auto-resolved keyword|::k|Invalid token: ::
an auto-resolved map|#::{:a 1}|Invalid token: ::
END
printf "{:a 'x :b 1}" >d.edn
eq "a path cannot name a quoted key" 2 "$("$sedn" "(get-in ['x])" d.edn >/dev/null 2>&1; echo $?)"
eq "a program with metadata and a tag" "{:a 'x :b #t ^:m [1]}" "$("$sedn" '(assoc-in [:b] #t ^:m [1])' d.edn 2>&1)"

printf '\r\n{:a 1} ; \x00\xff\r\n; "[\r\n' >d.edn; printf '\r\n{:a 2} ; \x00\xff\r\n; "[\r\n' >want
"$sedn" -i '(update-in [:a] inc)' d.edn; cmp d.edn want; eq "an edit keeps CRLF, a NUL and bytes that are not UTF-8" 0 $?

finish
