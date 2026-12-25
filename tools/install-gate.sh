#!/bin/sh
# Puts the merge gate in force for this clone and all its worktrees:
#   tools/install-gate.sh           do it
#   tools/install-gate.sh --check   say what it would change; exit 0 when nothing
#
# It writes a stub, <git dir>/hooks/reference-transaction, and sets core.hooksPath to that folder's absolute
# path. The relative path "hooks" that release-install-hook sets names the files of whatever is checked out:
# a push into the repository finds none, nor does a worktree on an older branch, and after a fast-forward
# the hook is already the one of the branch being judged. The stub runs main's own copy of hooks/ instead,
# unpacked into <git dir>/gate/hooks/TREE. While main has no gate, because it is not merged yet or was rolled
# back, the copy made here decides moves and main's own hooks still do the release install.
#
# The check fails as soon as the hook in force stops refusing: it hands that hook a move of main that the
# gate never allows.
set -eu
cd "$(dirname "$0")/.."
common=$(git rev-parse --path-format=absolute --git-common-dir)
hook=$common/hooks/reference-transaction
copy=$common/gate/hooks/installed

stub=tools/gate-stub

zero=0000000000000000000000000000000000000000
# refuses HOOK: this reference-transaction hook refuses to make main a symbolic ref.
refuses() {
  [ -x "$1" ] && ! said=$(echo "$zero ref:refs/heads/gate-probe refs/heads/main" | "$1" prepared 2>&1) &&
    case $said in *"gate: REFUSED"*) true ;; *) false ;; esac
}
path=$(git config --get core.hooksPath || true)

todo() { echo "$1"; bad=1; }
check() {
  bad=0
  [ "$path" = "$common/hooks" ] || todo "core.hooksPath is '$path', not '$common/hooks'"
  if [ ! -x "$hook" ]; then todo "$hook is missing"
  elif ! cmp -s "$stub" "$hook"; then todo "$hook is not $stub"
  elif [ ! -x "$copy/gate-main" ]; then todo "$copy, the gate for a main without one, is missing"
  elif ! refuses "$hook"; then todo "$hook does not call the gate: it would let main become a symbolic ref"
  fi
  return $bad
}

case ${1:-} in
  --check)
    check && echo "the merge gate is in force: $hook" && exit 0
    echo "tools/install-gate.sh puts the gate in force"
    exit 1
    ;;
  '') ;;
  *) echo "usage: tools/install-gate.sh [--check]" >&2; exit 2 ;;
esac

if [ -e "$hook" ] && ! grep -q 'Installed by tools/install-gate.sh' "$hook"; then
  echo "$hook is another hook; it is left alone and nothing is installed" >&2
  exit 1
fi
case $path in
  ''|hooks|"$common/hooks") ;;
  *)
    if [ "$(cd "$path" 2>/dev/null && pwd -P)" != "$(cd "$(dirname "$common")/hooks" 2>/dev/null && pwd -P)" ]; then
      echo "core.hooksPath is '$path', set by something else; it is left alone and nothing is installed" >&2
      exit 1
    fi ;;
esac
mkdir -p "$common/hooks" "$common/gate/hooks"
rm -rf "$copy.new"
cp -R hooks "$copy.new"
rm -rf "$copy"
mv "$copy.new" "$copy"
cp "$stub" "$hook.new"
chmod 755 "$hook.new"
mv -f "$hook.new" "$hook"
[ "$path" = "$common/hooks" ] || echo "core.hooksPath: '$path' -> '$common/hooks'"
git config --local core.hooksPath "$common/hooks"
path=$(git config --get core.hooksPath)
check && echo "the merge gate is in force: $hook"
