# shellcheck shell=bash
# What the end-to-end scripts share. Sourced with the path of sedn in $1, it
# gives $sedn, a scratch directory $dir that goes away at the end, ok, bad, eq
# and finish.
set -u
# shellcheck disable=SC2034 # used by the scripts
sedn=$1
dir=$(mktemp -d)
trap 'chmod -R u+rwx "$dir" 2>/dev/null; rm -rf "$dir"' EXIT
fails=0

ok() { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; shift; printf '     %.400s\n' "$@"; fails=$((fails + 1)); }

# eq NAME WANT GOT
eq() { if [ "$2" == "$3" ]; then ok "$1"; else bad "$1" "want: $2" "got:  $3"; fi; }

# leftovers DIR...: the temporary files of sedn there
leftovers() { local d f; for d; do for f in "$d"/.sedn-* "$d"/*.sedn-*; do [ -e "$f" ] && echo "$f"; done; done; }

finish() {
  [ "$fails" -eq 0 ] && echo "all passed" || echo "$fails failed"
  exit "$((fails > 0))"
}
