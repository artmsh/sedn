#!/usr/bin/env bash
# The command line, and what -i and --check do to files.
#   test/files.sh PATH-TO-SEDN
# shellcheck source=test/lib.bash
. "$(dirname "$0")/lib.bash"
cd "$dir" || exit 2

# run ARG...: sedn with ARG... and nothing on stdin; sets $out, $err and $rc
run() { out=$("$sedn" "$@" 2>"$dir/.err" </dev/null); rc=$?; err=$(<"$dir/.err"); }
# says NAME TEXT: the message holds TEXT
says() { case "$err" in *"$2"*) ok "$1" ;; *) bad "$1" "want: $2" "got:  ${err:0:300}" ;; esac; }
mode() { stat -f %Lp "$1" 2>/dev/null || stat -c %a "$1"; }
there() { if [ -e "$1" ]; then echo yes; else echo no; fi; }
put='(assoc-in [:n] 1)'

# --- options stand anywhere
printf '{:a 1 :a 2}' >dup.edn; printf '{:a 1}' >a.edn; printf '(assoc-in [:p] 1)' >prog
run dup.edn --check; eq "FILE --check: exit 1" 1 $rc
says "FILE --check names the file" 'dup.edn:1:7: '
run a.edn --check dup.edn; eq "FILE --check FILE: exit 1" 1 $rc
run a.edn -f prog; eq "FILE -f PROG works on FILE" '{:a 1 :p 1}' "$out"
run -i a.edn -f prog; eq "-i FILE -f PROG" '0:{:a 1 :p 1}' "$rc:$(cat a.edn)"
run "$put" a.edn -i; eq "PROG FILE -i" '0:{:a 1 :p 1 :n 1}' "$rc:$(cat a.edn)"
run -ir '(assoc-in [:n] 2)' a.edn; eq "-ir" '0:{:a 1 :p 1 :n 2}' "$rc:$(cat a.edn)"
run -ri '(assoc-in [:n] 3)' a.edn; eq "-ri" '0:{:a 1 :p 1 :n 3}' "$rc:$(cat a.edn)"
run --in-place '(dissoc-in [:n])' a.edn; eq "--in-place" '0:{:a 1 :p 1}' "$rc:$(cat a.edn)"
run --file prog a.edn; eq "--file" '0:{:a 1 :p 1}' "$rc:$out"
printf '{:s "x"}' >s.edn; run --raw '(get-in [:s])' s.edn; eq "--raw" 0:x "$rc:$out"
printf '{:x 1}' >-x.edn
run '(get-in [:x])' -- -x.edn; eq "-- ends the options" 1 "$out"
run '(get-in [:x])' -x.edn; eq "a name with - in front and no --: exit 2" 2: "$rc:$out"
rm -- -x.edn
for o in -h --help --version; do
  run -i "$put" a.edn $o; eq "$o after a program and a file: exit 0, no message, the file stays" '0::{:a 1 :p 1}' "$rc:$err:$(cat a.edn)"
  case $out in sedn*) ok "$o prints" ;; *) bad "$o prints" "got: $out" ;; esac
done
run -i "$put"; eq "-i without a file: exit 2" 2: "$rc:$out"
[ -n "$err" ] && ok "-i without a file: a message" || bad "-i without a file: a message" "$err"
for args in '--foo' '-f' '--arg' '--arg x' '--edn x' ''; do
  # shellcheck disable=SC2086 # each word is an argument
  run $args; eq "sedn $args: exit 2" "2::yes" "$rc:$out:$([ -n "$err" ] && echo yes)"
done

# --- programs, as an argument and from a file
printf '{:b 1}' >b.edn
while IFS='|' read -r p want; do
  run "$p" b.edn; eq "program '$p': exit 2" 2: "$rc:$out"; says "program '$p': what is wrong" "$want"
  printf '%s' "$p" >p; run -f p b.edn; eq "-f, program '$p': exit 2" 2: "$rc:$out"; says "-f, program '$p': what is wrong" "$want"
done <<'END'
|program: no op
; c|program: no op
#_(count)|program: no op
()|program: ()
x|program: expected (op ...), found x
[1]|program: expected (op ...), found [1]
(count|program: 1:7: unterminated collection
(count))|program: 1:8: unexpected )
(assoc-in [:a])|assoc-in takes a path and a value
(update-in [:a])|update-in takes a path and a function
END
run '(count) #_ (frob) (identity)' b.edn; eq "a discarded op is skipped" 0:1 "$rc:$out"
printf ';; c\n(assoc-in [:x] 1)\n; d\n(update-in [:b] inc) ; e\n' >p
run -f p b.edn; eq "-f with comments and two ops" '0:{:b 2 :x 1}' "$rc:$out"
run -f nofile b.edn; eq "-f on a missing file: exit 2" 2: "$rc:$out"; says "-f on a missing file: named" nofile
for p in '(assoc-in [:x] 1) (get-in [:x])' '(inc) (view-single [:b])' '(view [:b]) (count)'; do
  run -i "$p" b.edn; eq "-i $p: exit 2, nothing written" '2::{:b 1}' "$rc:$out:$(cat b.edn)"
  printf '%s' "$p" >p; run -i -f p b.edn; eq "-i -f, $p: exit 2, nothing written" '2::{:b 1}' "$rc:$out:$(cat b.edn)"
done

# --- what is selected
u='\u'
printf '{:n nil :f false :c [1 ; c\n 2] :v ["x" 2 :k] :m ^:q "s" :t #i "s" :bad "\\q" :e "a\\tb\\n\\"\\\\%s" :w ["ok" "\\q"] :all "\\t\\r\\n\\b\\f\\"\\\\\\101\\0%s%s"}' "${u}0041" "${u}00e9" "${u}d83d${u}de00" >sel.edn
nl='~'  # stands for a line end
while IFS='|' read -r args p want; do
  # shellcheck disable=SC2086 # an option or none
  out=$("$sedn" $args "$p" sel.edn b.edn 2>/dev/null); eq "sedn $args '$p'" "$want" "$?:${out//$'\n'/$nl}"
done <<'END'
|(get-in [:n])|0:nil
|(get-in [:f])|0:false
|(get-in [:c])|0:[1 ; c~ 2]
|(get-in [:b])|0:1
|(get-in [:zz])|1:
|(view (*> [:v] each))|0:"x"~2~:k
-r|(view (*> [:v] each))|0:x~2~:k
-r|(get-in [:m])|0:s
-r|(get-in [:t])|0:#i "s"
-r|(get-in [:n])|0:nil
-r|(get-in [:e])|0:a	b~"\A
-r|(get-in [:bad])|2:
-r|(view (*> [:w] each))|2:
END
"$sedn" -r '(get-in [:all])' sel.edn >raw; printf '\t\r\n\b\f"\\A\000\303\251\360\237\230\200\n' | cmp -s - raw; eq "-r of every escape" 0 $?
run '(get-in [:v]) (update-in [1] inc)' sel.edn; eq "an op after get-in works on what it selected" '0:["x" 3 :k]' "$rc:$out"
run '(view-single [:f])' sel.edn; eq "view-single of false" 0:false "$rc:$out"
run '(view-single (*> [:v] nothing))' sel.edn; eq "view-single of nothing: exit 2" 2: "$rc:$out"
run '(view-single (*> [:v] each))' sel.edn; eq "view-single of three: exit 2" 2: "$rc:$out"

# --- bindings
printf '[0]' >v.edn
for v in '1 2' '1 #_2 3' '' '; c' '#_1' '1]' '[1'; do
  run --edn x "$v" '(assoc-in [0] $x)' v.edn; eq "--edn '$v' is not one form" "2:" "$rc:$out"
done
for v in ' 1 ' '1 ; c' $'; c\n1' '1 #_2' '1 #_ #_ 2 3 ; c'; do
  run --edn x "$v" '(assoc-in [0] $x)' v.edn; eq "--edn $(printf %q "$v") is 1" "0:[1]" "$rc:$out"
done
run --arg x 1 --arg x 2 '(assoc-in [0] $x)' v.edn; eq "--arg twice: exit 2" "2:" "$rc:$out"
says "--arg twice names it" 'x'
run --arg x 1 --edn x 2 '(assoc-in [0] $x)' v.edn; eq "--arg and --edn of one name: exit 2" "2:" "$rc:$out"
run --edn x '## Inf' '(assoc-in [0] $x)' v.edn; eq "--edn '## Inf': what is wrong" 'sedn: --edn x: a blank after ##' "$err"
text=$'q" b\\ \n\r\t ; #_ $x é\x01'
run --arg x "$text" '(assoc-in [0] $x)' v.edn; printf '%s' "$out" >w.edn
run -r '(get-in [0])' w.edn; eq "--arg and -r give a text back" "$text" "$out"
run --check w.edn; eq "--arg leaves valid EDN" 0: "$rc:$err"
for text in '' -x --; do run --arg x "$text" '(assoc-in [0] $x)' v.edn; eq "--arg '$text'" "0:[\"$text\"]" "$rc:$out"; done

# --- --check goes on after a file it cannot read
printf '{:a' >open.edn; printf '{}' >ok.edn; printf '{}' >locked.edn; chmod 0 locked.edn; mkdir sub
run --check open.edn missing.edn locked.edn sub ok.edn dup.edn
eq "--check with files it cannot read: exit 2" 2 $rc
eq "--check reports every file" 'open.edn missing.edn locked.edn sub dup.edn ' "$(sed 's/^sedn: //; s/:.*//' <<<"$err" | tr '\n' ' ')"

# --- messages quote little of the document
{ printf '{:a "b\n'; for i in {1..200}; do printf ' :k%d 1\n' "$i"; done; printf '}'; } >quote.edn
run --check quote.edn; eq "--check quotes an open string to the line end" 'quote.edn:1:5: unexpected "b' "$err"
run "$put" quote.edn; eq "an edit does too" 'sedn: quote.edn:1:5: unexpected "b' "$err"
long=$(printf 'é%.0s' {1..200}); printf '{"%s" 1 "%s" 2}' "$long" "$long" >long.edn
run --check long.edn; eq "a long key is cut after 60 characters" 'long.edn:1:407: Duplicate key: "'"$(printf 'é%.0s' {1..59})"'...' "$err"
printf '[é/]' >e.edn; run --check e.edn; eq "a name is quoted whole" 'e.edn:1:2: Invalid token: é/' "$err"

# --- what goes to stdout
printf '{:a 1}\n' >a.edn
run '(update-in [:a] inc)' a.edn; eq "a result: nothing on stderr" '0::{:a 2}' "$rc:$err:$out"
"$sedn" '(update-in [:a] inc)' <(cat a.edn) >fifo.out; eq "a pipe as FILE" 0:0 "$?:$(printf '{:a 2}\n' | cmp -s - fifo.out; echo $?)"
for f in missing.edn locked.edn sub open.edn; do
  run "$put" a.edn $f ok.edn; eq "$f among the files: exit 2, nothing printed" 2: "$rc:$out"; says "$f among the files: named" "sedn: $f"
done
"$sedn" '(get-in [:a])' a.edn >&- 2>err; eq "stdout closed: exit 2" '2:sedn: stdout: BADF' "$?:$(cat err)"
{ printf '['; for i in {1..60000}; do printf '"%d"\n' "$i"; done; printf ']'; } >wide.edn
{ "$sedn" '(identity)' wide.edn 2>err; echo $? >rc; } | head -c 1 >/dev/null
eq "a pipe closed early: SIGPIPE, no message" 141: "$(cat rc):$(cat err)"
rm -f wide.edn

# --- several files
abc() { local f; for f in a b c; do printf '{:a 1}' >$f.edn; done; }
same() { eq "$1: exit 2, nothing written" '2:{:a 1}{:a 1}{:a 1}' "$rc:$(cat a.edn b.edn c.edn)"; }
printf '[1]' >vec.edn
for f in open.edn locked.edn vec.edn sub no/x.edn b.edn/x.edn -; do
  abc; run -i "$put" a.edn "$f" c.edn; same "-i with $f among the files"
  says "-i names $f" "$([ "$f" == - ] && echo stdin || echo "$f")"
done
abc; ln -s a.edn la.edn; ln b.edn hb.edn
for pair in 'a.edn a.edn' 'a.edn ./a.edn' 'a.edn la.edn' 'b.edn hb.edn' 'c.edn sub/../c.edn'; do
  # shellcheck disable=SC2086 # two arguments
  run -i '(update-in [:a] inc)' $pair; same "-i $pair"
done
run -i "$put" new.edn sub/../new.edn; eq "-i on a missing file twice" '2:no' "$rc:$(there new.edn)"
mkdir ro; printf '{:a 1}' >ro/x.edn; chmod 555 ro
abc; run -i "$put" a.edn ro/x.edn c.edn; same "-i with a directory that cannot be written"
says "-i names the file it cannot write" 'ro/x.edn'
if command -v chflags >/dev/null; then
  abc; chflags uchg b.edn; run -i "$put" a.edn b.edn c.edn; chflags nouchg b.edn
  eq "-i, a rename fails: exit 2, the rest as it was" '2:{:a 1 :n 1}{:a 1}{:a 1}' "$rc:$(cat a.edn b.edn c.edn)"
  says "-i says what is written" 'already written: a.edn'
fi
abc; run -i "$put" a.edn b.edn c.edn; eq "-i on three files" '0:{:a 1 :n 1}{:a 1 :n 1}{:a 1 :n 1}' "$rc:$(cat a.edn b.edn c.edn)"

mkdir many; for i in {1..1100}; do printf '{:a 1}' >many/$i.edn; done
run -i "$put" many/*.edn; eq "-i on 1100 files of one directory" "0::1100" "$rc:$err:$(cat many/*.edn | grep -o ':n 1' | grep -c .)"
eq "-i on 1100 files leaves nothing else" '' "$(leftovers many)"; rm -rf many
printf x >case.txt
if [ -e CASE.txt ]; then
  run -i "$put" Two.edn two.edn; eq "-i on two spellings of one new file: exit 2" 2 $rc; says "-i on two spellings: the second is named" 'two.edn: '
  eq "-i on two spellings leaves nothing else" '' "$(leftovers .)"
fi

# --- links
mkdir real; ln -s real/t.edn l1; ln -s l1 l2; ln -s "$dir/l2" sub/l3; ln -s real rd
for l in l1 l2 sub/l3 rd/t.edn; do
  printf '{:a 1}' >real/t.edn; run -i "$put" $l; eq "-i through $l" '0:{:a 1 :n 1}' "$rc:$(cat real/t.edn)"
done
eq "-i keeps the links" "real/t.edn l1 $dir/l2" "$(readlink l1) $(readlink l2) $(readlink sub/l3)"
ln -s real/new.edn d1; ln -s ../d1 sub/d2
run -i "$put" sub/d2; eq "-i through dangling links creates the target" '0:{:n 1}' "$rc:$(cat real/new.edn 2>/dev/null)"
eq "-i keeps the dangling links" 'real/new.edn ../d1' "$(readlink d1) $(readlink sub/d2)"
ln -s nodir/new.edn d3; run -i "$put" d3; eq "-i, the target's directory is missing: exit 2" '2:nodir/new.edn' "$rc:$(readlink d3)"
ln -s loop loop; run -i "$put" loop; eq "-i on a loop of links: exit 2" 2 $rc

# --- a changed file
printf '{:a 1}' >one.edn; ino=$(ls -i one.edn); run -i "$put" one.edn
eq "-i prints nothing and gives a new inode" '0::{:a 1 :n 1}:new' "$rc:$out$err:$(cat one.edn):$([ "$ino" == "$(ls -i one.edn)" ] || echo new)"

# --- modes
for m in 600 640 444 755; do for u in 077 000; do
  rm -f m.edn; printf '{:a 1}' >m.edn; chmod $m m.edn; (umask $u; "$sedn" -i "$put" m.edn); eq "-i keeps mode $m under umask $u" $m "$(mode m.edn)"
done; done
for u in 077:600 022:644 002:664; do
  rm -f m.edn; (umask ${u%:*}; "$sedn" -i "$put" m.edn); eq "-i creates a file under umask ${u%:*}" ${u#*:} "$(mode m.edn)"
done

printf '{:a 1}' >m.edn; chmod 4755 m.edn; run -i "$put" m.edn
eq "-i keeps the setuid bit" 4755 "$(perl -e 'printf "%o", (stat shift)[2] & 07777' m.edn)"

# --- the temporary file
n=$(printf 'x%.0s' {1..251}).edn; printf '{:a 1}' >"$n"
run -i "$put" "$n"; eq "-i on a name of 255 bytes" '0:{:a 1 :n 1}' "$rc:$(cat "$n")"
rm -f "$n"
for n in 'a b.edn' "it's.edn" '"q".edn' $'line\nend.edn' 'é日.edn' '$x.edn' '*.edn'; do
  printf '{:a 1}' >"$n"; run -i "$put" "$n"; eq "-i on a file named $(printf %q "$n")" '0:{:a 1 :n 1}' "$rc:$(cat "$n")"; rm -f "$n"
done
mkdir t; printf '{:a 1}' >t/a.edn
# shellcheck disable=SC2016 # for the inner shell, whose pid sedn takes over
bash -c 'touch t/.sedn-$$-{0..3}.tmp t/a.edn.sedn-$$.tmp; exec "$0" -i "$1" t/a.edn' "$sedn" "$put"
eq "-i with leftovers of the same pid" '0:{:a 1 :n 1}' "$?:$(cat t/a.edn)"
rm -rf t; mkdir t; { printf '{:a 1 :l ['; for i in {1..60000}; do printf '"%d"\n' "$i"; done; printf ']}'; } >t/big.edn; cp t/big.edn big0.edn
# shellcheck disable=SC2016 # for the inner shell
bash -c 'ulimit -f 100; "$0" -i "$1" t/big.edn; exit 0' "$sedn" "$put" 2>/dev/null
cmp -s t/big.edn big0.edn; eq "-i stopped in the middle of a write leaves the file" 0 $?
run -i "$put" t/big.edn; eq "-i after that works" 0 $rc
rm -rf t

# --- only regular files
mkfifo pipe.edn
# The alarm ends a run that waits for a writer.
perl -e 'alarm 30; exec @ARGV' "$sedn" -i "$put" pipe.edn </dev/null 2>/dev/null; eq "-i on a FIFO: exit 2" 2 $?
eq "-i leaves the FIFO" fifo "$([ -p pipe.edn ] && echo fifo)"
ln -s /dev/null null.edn; run -i "$put" null.edn; eq "-i on a link to a device: exit 2, the link stays" 2:/dev/null "$rc:$(readlink null.edn)"
perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Local => "sock.edn", Listen => 1) or die $!'
for args in "-i (inc)" '(inc)' --check; do
  # shellcheck disable=SC2086 # an option and a program
  run $args sock.edn; eq "$args on a socket: exit 2, it stays" 2:socket "$rc:$([ -S sock.edn ] && echo socket)"; says "$args on a socket: named" "sock.edn: "
done
run -i "$put" /dev/null; eq "-i on a device: exit 2" 2 $rc
says "-i on a device: message" 'not a regular file'

# --- too large
dd if=/dev/zero of=huge.edn bs=1 count=0 seek=5000000000 2>/dev/null
for args in '--check' "-i (inc)" '(inc)'; do
  # shellcheck disable=SC2086 # an option and a program
  run $args huge.edn; eq "$args on 5 GB: exit 2" 2 $rc; says "$args on 5 GB: message" 'huge.edn: too large'
done
rm -f huge.edn

# --- nothing written, nothing left
printf '{:a 1}' >ro2.edn; chmod 444 ro2.edn; ino=$(ls -i ro2.edn)
for p in '(identity)' '(assoc-in [:a] 1)' '(dissoc-in [:z])' '(update-in [:a] inc) (update-in [:a] dec)' '(update [:z] inc)'; do
  run -i "$p" ro2.edn; eq "-i $p writes nothing" "0:$ino" "$rc:$(ls -i ro2.edn)"
done
mkdir rod; printf '{:a 1}' >rod/a.edn; touch -t 202001010000 rod/a.edn; chmod 444 rod/a.edn; chmod 555 rod
was=$(ls -lind rod rod/a.edn); run -i '(assoc-in [:a] 1)' rod/a.edn; eq "-i without a change in a read-only directory" "0:$was" "$rc:$(ls -lind rod rod/a.edn)"
chmod 755 rod
for p in '(update [:z] inc)' '(dissoc-in [:z])'; do run -i "$p" none.edn; eq "-i $p creates nothing" '0:no' "$rc:$(there none.edn)"; done
chmod 755 ro
eq "no temporary file is left" '' "$(leftovers . real ro sub)"

finish
