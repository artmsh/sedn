#!/usr/bin/env bash
# Documents around the size where lexing goes parallel (1 MiB), and writes that
# are cut short or watched.
#   test/large.sh PATH-TO-SEDN
# shellcheck source=test/lib.bash
. "$(dirname "$0")/lib.bash"
cd "$dir" || exit 2
MiB=1048576

# fill N TEXT: TEXT over and over, N bytes
fill() { yes "$2" | head -c "$1"; }
size() { wc -c <"$1" | tr -d ' '; }

# --- the same edits below, at and above the threshold. The worker threads get
# pieces of the text, so a string, a comment and a run of escapes are each longer
# than a piece can be.
awk 'BEGIN {
  printf "[{:n 1} ; \"[ not open\n \"a string"
  for (i = 0; i < 7000; i++) printf " ; [ { \\\" \\\\\n  é #_ ) %d", i
  printf "\"\n ;"
  for (i = 0; i < 7000; i++) printf " \" [ ( { \\ é %d", i
  printf "\n \""
  for (i = 0; i < 130000; i++) printf "\\\\"
  printf "\"\n"
  for (i = 0; i < 9000; i++) printf " {:id %d :c \\\" :d [\\[ \"\\\"]\" #_\"]\"]} ; \" %d\n", i, i
  printf " :last"
}' >body
for n in $((MiB - 1)) $MiB $((MiB + 1)) $((3 * MiB)); do
  { cat body; fill $((n - $(size body) - 1)) ' ' | tr '\n' ' '; printf ']'; } >d.edn
  eq "$n bytes: the test's own size" $n "$(size d.edn)"
  "$sedn" --check d.edn; eq "$n bytes: --check" 0 $?
  eq "$n bytes: count" 9004 "$("$sedn" '(count)' d.edn)"
  eq "$n bytes: read the end" ':last' "$("$sedn" '(get-in [-1])' d.edn)"
  "$sedn" '(get-in [2])' d.edn | cmp -s - <(sed -n '/^ "\\/{s/^ //;p;}' body); eq "$n bytes: read a long string" 0 $?
  sed '1s/:n 1/:n 2/' d.edn >want
  before=$(ls -i d.edn); "$sedn" -i '(update-in [0 :n] identity)' d.edn; eq "$n bytes: unchanged, not written" "$before" "$(ls -i d.edn)"
  "$sedn" -i '(update-in [0 :n] inc)' d.edn; cmp -s d.edn want; eq "$n bytes: an edit changes one byte" 0 $?
done

# --- several of them in one run
cp want 1.edn; cp want 2.edn
"$sedn" -i '(update-in [0 :n] dec)' 1.edn 2.edn; eq "two large files in one run" 0 $?
sed '1s/:n 2/:n 1/' want | tee >(cmp -s - 1.edn; echo $? >c1) | cmp -s - 2.edn; c2=$?
while [ ! -s c1 ]; do :; done; eq "two large files, each as if alone" 0:0 "$(cat c1):$c2"

# --- one kind of token
while IFS='|' read -r name head unit tail program want; do
  { printf '%b' "$head"; fill 1500000 "$unit" | tr '\n' ' '; printf '%b' "$tail"; } >k.edn
  out=$("$sedn" "$program" k.edn 2>&1); eq "1.5 MB of $name" "0:$want" "$?:${out:0:60}"
done <<'END'
one string|["|xx|" 1]|(get-in [1])|1
one comment|[1 ;|"[|\n 2]|(get-in [1])|2
spaces|[1 | | 2]|(get-in [1])|2
one vector|[|1|]|(count)|750000
empty lists|[|()|]|(count)|500000
END

# --- 80,000 collections of one line that each get an entry: the line end to write is looked up once
{ printf '['; yes '{:id 12345 :name "a name of some length" :tags [:x :y]}' | head -n 80000 | tr '\n' ' '; printf ']'; } >row.edn
perl -e 'alarm 20; exec @ARGV' "$sedn" -i '(assoc-in [* :z] 1)' row.edn; eq "80,000 maps of one line: in proportion to the text" 0:80000 "$?:$(grep -o ':z 1}' row.edn | grep -c .)"
rm -f row.edn

# --- a fault: an edit and --check name the same place, and the file stays
line='{:k "v"} ; c'; half=$(fill 780000 "$line"; echo x); half=${half%x}  # 60000 lines
while IFS='|' read -r name a b c want; do
  { printf '%b' "$a"; printf %s "$half"; printf '%b' "$b"; printf %s "$half"; printf '%b' "$c"; } >e.edn; cp e.edn e0.edn
  out=$("$sedn" -i '(identity)' e.edn 2>&1); eq "1.5 MB, $name: an edit" "2:sedn: e.edn:$want" "$?:$out"
  out=$("$sedn" --check e.edn 2>&1); eq "1.5 MB, $name: --check" "1:e.edn:$want" "$?:$out"
  cmp -s e.edn e0.edn; eq "1.5 MB, $name: the file stays" 0 $?
done <<'END'
a stray closer at the start|[] ]\n|||1:4: unexpected ]
a stray closer in the middle||)\n||60001:1: unexpected )
a stray closer at the end|||}|120001:1: unexpected }
a bracket never closed|||[1|120001:3: unterminated collection, [ at 120001:1 is not closed
the wrong closer, far away|[||}|120001:1: unexpected }
a # before nothing||[1 # ]\n||60001:4: unexpected #
a string never closed||"x\n||120001:7: unexpected "} ; c
END

# --- a write that fails or is stopped. big.edn is 5 MB, the limit 100 KB.
{ printf '{:a 1 :l ["'; fill 5000000 'line of text'; printf '"]}'; } >big0.edn
sed '1s/:a 1/:a 2/' big0.edn >big1.edn
mkdir t; cp big0.edn t/big.edn; chmod 600 t/big.edn
inc='(update-in [:a] inc)'
# state: whether t/big.edn is the old text, the new one, or neither
state() { if cmp -s t/big.edn big0.edn; then echo old; elif cmp -s t/big.edn big1.edn; then echo new; else echo torn; fi; }
# shellcheck disable=SC2016 # for the inner shell
out=$(bash -c 'trap "" XFSZ; ulimit -f 100; exec "$0" -i "$1" t/big.edn' "$sedn" "$inc" 2>&1)
eq "a write that fails: exit 2" '2:sedn: t/big.edn: write failed: FBIG' "$?:$out"
eq "a write that fails: the file stays, nothing is left" old: "$(state):$(leftovers t)"
# shellcheck disable=SC2016
bash -c 'trap "" XFSZ; ulimit -f 100; exec "$0" "(identity)" t/big.edn >out.edn' "$sedn" 2>err
eq "stdout that takes no more: exit 2" '2:sedn: stdout: FBIG' "$?:$(cat err)"
# shellcheck disable=SC2016
{ (umask 000; bash -c 'ulimit -f 100; "$0" -i "$1" t/big.edn; exit 0' "$sedn" "$inc"); } 2>/dev/null
eq "stopped while it writes: the file stays" old "$(state)"
left=$(leftovers t); eq "the temporary file is no more open than the file" 600 "$(stat -f %Lp "$left" 2>/dev/null || stat -c %a "$left")"
rm -f "$left"
for sig in KILL TERM INT KILL TERM INT; do
  cp big0.edn t/big.edn
  # bash starts a background job with SIGINT ignored; perl puts it back.
  perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' "$sedn" -i "$inc" t/big.edn 2>/dev/null & pid=$!
  # Stop it as soon as its temporary file is there, or it is done.
  while [ -z "$(leftovers t)" ] && kill -0 $pid 2>/dev/null; do :; done
  kill -$sig $pid 2>/dev/null; wait $pid 2>/dev/null
  case $(state) in old | new) ok "SIG$sig while it writes: old or new" ;; *) bad "SIG$sig while it writes: old or new" torn ;; esac
  rm -f t/.sedn-*
done
cp big0.edn t/big.edn; "$sedn" -i "$inc" t/big.edn; eq "the run after that works" new "$(state)"

# --- readers and other writers
{ printf '{:a 0 :l ['; fill 20000 1 | tr '\n' ' '; printf ']}'; } >t/s.edn; len=$(size t/s.edn)
( while [ ! -e stop ]; do
    IFS= read -r -d '' text <t/s.edn; touch reads
    case ${#text}:$text in $((len))':{:a '*']}' | $((len + 1))':{:a '*']}' | $((len + 2))':{:a '*']}') ;; *) echo "${#text} bytes" ;; esac
  done ) >torn 2>&1 & reader=$!
while [ ! -e reads ] && kill -0 $reader 2>/dev/null; do :; done
for ((i = 0; i < 200; i++)); do "$sedn" -i "$inc" t/s.edn; done
touch stop; wait $reader
eq "a reader during 200 runs sees whole files" "" "$(cat torn)"
eq "200 runs one after the other" 200 "$("$sedn" '(get-in [:a])' t/s.edn)"
pids=(); for ((i = 0; i < 8; i++)); do "$sedn" -i "$inc" t/s.edn & pids+=($!); done; wait "${pids[@]}"
"$sedn" --check t/s.edn; eq "8 runs at once leave a whole file" 0 $?
eq "8 runs at once leave nothing else" '' "$(leftovers t)"

finish
