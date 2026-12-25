<h1 align="center">sedn</h1>
<p align="center">A command-line editor for EDN files: structural edits that keep comments and layout, for people and coding agents.</p>
<p align="center">
  <b>Stage:</b> beta · <b>Target:</b> personal · <b>License:</b> <a href="LICENSE">Apache-2.0</a>
  <br>
  <a href="#installation">Installation</a> · <a href="#usage">Usage</a> · <a href="#claude-code-hook">Claude Code hook</a> · <a href="docs/GUIDE.md">Guide</a>
</p>

```sh
sedn -i '(assoc-in [:deps metosin/malli] {:mvn/version "0.16.4"})
         (update-in [:aliases :test :extra-paths] conj "dev")' deps.edn
git diff deps.edn
```

```diff
diff --git a/deps.edn b/deps.edn
index 7aaeba2..59efdcb 100644
--- a/deps.edn
+++ b/deps.edn
@@ -2,8 +2,9 @@
 {:paths ["src"]
  :deps {org.clojure/clojure {:mvn/version "1.12.0"}
         ;; JSON for the API layer
-        cheshire/cheshire {:mvn/version "5.13.0"}}
+        cheshire/cheshire {:mvn/version "5.13.0"}
+        metosin/malli {:mvn/version "0.16.4"}}
 
  :aliases
- {:test {:extra-paths ["test"]   ; unit tests only
+ {:test {:extra-paths ["test" "dev"]   ; unit tests only
          :main-opts ["-m" "cognitect.test-runner"]}}}
```

> [!WARNING]
> **Beta.** Ops, flags and output can change before a first tagged release. sedn is used daily on
> the author's Mac as the guard for Claude Code edits to EDN files, with unit, property and
> end-to-end tests that a [merge gate](#merge-gate) runs, and no CI. It becomes stable once a release
> is tagged with CI.

## Rationale

Text tools (sed, an agent's string replace) do not know where a form ends, so an edit that looks
right can unbalance a file or land in the wrong map. Tools that read EDN into values and print it
back ([jet](https://github.com/borkdude/jet), a Clojure one-liner) lose the comments and the
layout, which in a hand-kept configuration file are most of what a person reads.
[rewrite-clj](https://github.com/clj-commons/rewrite-clj) keeps both and is the model for what
sedn does to a file; sedn does it without a JVM or an interpreter, in a process that is mostly
start-up cost: a 12 KB edit takes 1.6 to 1.8 ms as a whole process, where babashka with
rewrite-clj takes 14 ms for the same bytes ([measurements](docs/GUIDE.md#how-it-works)).

## Features

- Edits through a program of Clojure-named ops (`assoc-in`, `update-in`, `dissoc-in`, `get-in`)
  or [traversy](https://github.com/ctford/traversy) lenses (`view`, `update`, `delete`), and
  leaves every byte it was not asked to change as it was: comments, alignment, blank lines,
  commas, discarded forms.
- Addresses values by key (any form), by index (negative from the end), by `*`, or by a map such
  as `{:id :lint}` that selects the elements holding those entries. Paths walk through metadata,
  tags and `#:ns{...}` maps.
- Lays out a new entry as its neighbours are laid out, and never reindents or reflows anything it
  was not asked to change.
- Writes `-i` results through a temporary file and a rename, keeps symlinks and the file mode,
  and does not write a file the program left unchanged.
- Parses files as strict EDN with `--check` and reports `FILE:LINE:COL` for unbalanced brackets,
  odd maps, duplicate keys and Clojure-only syntax.
- Runs as a Claude Code PreToolUse hook that refuses an Edit, Write or MultiEdit which would break
  an `.edn` file or change its structure.

## Comparison

Compared with [jet](https://github.com/borkdude/jet) 0.7.27, from its README.

| | sedn | [jet](https://github.com/borkdude/jet) |
|---|---|---|
| Result | the input bytes with only the edited forms changed | the value printed again, pretty-printed unless `--no-pretty` |
| Writes the file back | `-i` | no; output goes to stdout |
| Program | a fixed set of ops, functions and predicates | any Clojure function (`--func`, `-t`, `-T`), with Specter |
| Formats | EDN | EDN, JSON, YAML, Transit |
| Install | build from source with Zig 0.17; macOS only | Homebrew, scoop, asdf, release binaries |

jet is the better choice for converting between formats or running arbitrary Clojure over data
where the file's layout does not matter.

## Installation

Building needs Zig 0.17 (`minimum_zig_version` in `build.zig.zon`) and macOS; see
[Limitations](#limitations).

```sh
git clone https://github.com/artmsh/sedn.git
cd sedn
zig build -Doptimize=ReleaseSafe
cp zig-out/bin/sedn ~/.local/bin/
```

## Usage

`get-in` prints what a path selects as it is written in the file, comments included:

```sh
sedn '(get-in [:deps])' deps.edn
```

```text
{org.clojure/clojure {:mvn/version "1.12.0"}
        ;; JSON for the API layer
        cheshire/cheshire {:mvn/version "5.13.0"}
        metosin/malli {:mvn/version "0.16.4"}}
```

| Op or flag | Effect |
|---|---|
| `(assoc-in PATH VALUE)` | Set; missing keys become maps, the index one past the end appends. |
| `(update-in PATH F ARG...)` | Replace what is there with `(F it ARG...)`. |
| `(dissoc-in PATH)` | Remove a map entry, a vector element or a set member. |
| `(get-in PATH)`, `(view LENS)` | Print what is selected, one value per line; exit 1 when nothing is. |
| `(update LENS F ARG...)`, `(delete LENS)` | Change or remove each focus of a lens; create nothing. |
| `-i` | Write the result back to each file. |
| `-r` | Print a selected string as its characters. |
| `--arg NAME TEXT`, `--edn NAME EDN` | Bind `$NAME` in the program to a string or a form. |
| `-f FILE` | Read the program from a file. |
| `--check FILE...` | Parse each file as strict EDN; exit 1 and say where for one that is not. |

```sh
sedn --check bad.edn
```

```text
bad.edn:1:7: Duplicate key: :a
```

Exit status: 0 done, 1 `get-in` or `view` selected nothing or `--check` found a bad file, 2 error.
The [guide](docs/GUIDE.md) and `sedn --help` hold the full reference: path segments, functions,
lenses and predicates, file handling and layout rules. [docs/features.md](docs/features.md) gives
the reason, origin and limits of each behaviour.

## Claude Code hook

`sedn hook` reads an Edit, Write or MultiEdit call on stdin and, for a file named `*.edn`, works
out the text the call would leave behind. It denies the call when that text is not valid EDN, or
when the tokens changed in a file that was valid before, and names the sedn commands that make
such a change. New files, repairs of broken files and edits to comments or whitespace pass.
It does not see edits made from the shell (`sed -i`, a redirect). The
[guide](docs/GUIDE.md#claude-code-hook) has the `settings.json` entry.

## Scope

Written for the author's own EDN configuration and as a guard for coding agents that edit it,
and published as-is. Issues are read; no response or fix is promised. For converting between
formats or running arbitrary Clojure over data, see [Comparison](#comparison).

## Limitations

- Builds on macOS only: with Zig 0.17.1 a Linux target fails to compile at the `fstat` calls in
  `src/main.zig`.
- A path compares forms as written, so `10` does not find `0xA`. A write that would leave two keys
  the reader takes for one is an error ([rules](docs/GUIDE.md#programs)).
- No op edits comments. Use a text edit for those; the hook lets it through.
- `sort` moves forms through the existing layout, so a comment stays on its line while the entry
  it described moves away.
- A value inserted from a program keeps the layout it had in the program; it is not reindented to
  the depth it lands at.
- An edit checks the document for balanced brackets and tokens the lexer rejects, and nothing
  more: an odd map the path does not pass through goes out as it came in. `--check` is the full
  parse.
- Arithmetic is on decimal integers that fit 64 bits, and finite floats; any other number is an
  error. `sort` puts those first, by value, and orders ratios and all other numbers by their text.
- A path has at most 512 segments.
- What is valid EDN is decided by clz-reader, which differs from Clojure in places. It rejects
  symbols, keywords, tags and character literals outside ASCII (`:café`; strings and comments may hold
  any character), so an edit refuses a file that holds one (a character aside), and the hook lets only
  its comments and whitespace change. It rejects a blank after `##` (`## Inf`). It splits a symbol or
  keyword at an inner colon, so `--check` finds an odd map in `{test:jvm 1}`, runs a character on over
  a comment (`\a;why`) and a number over a `#` (`1#{2}`); an op refuses to work in a collection that
  holds such a token and leaves it as it is elsewhere. `--check` misses some duplicates: `1` beside
  `1N`, `[1]` beside `(1)`, two maps or sets with the same members in another order, a tagged key held
  twice (`{#a 1 1 #a 1 2}`), and a key of a `#:ns` map held with and without its namespace
  (`#:db{:a 1 :db/a 2}`). A write of one of the two finds those, but takes `1.5M` and `1.50M` for two
  keys, unlike Clojure.

## Development

```sh
zig build test
```

```text
…
ok   hook: unreadable input, no decision
all passed
```

It runs the unit tests, two property tests over real files (for every path: set, remove and
extend there, then check that the result parses, reads back, and differs from the input by
exactly the tokens the op is about), the laws of `src/property_test.zig` on random documents and
programs, and six scripts against the built binary: `test/e2e.sh` for
programs, `test/files.sh` for the command line and `-i`, `test/hook.sh` for the Claude Code hook,
`test/edn.sh` for `--check` against the verdicts of `clojure.edn` in `test/edn-table.txt`,
`test/large.sh` for documents over 1 MiB and writes cut short, `test/docs.sh` for the examples and
names in the documents. A new `test/*.sh` is picked up by its name; it gets the binary as its argument.

```sh
zig build property               # the laws alone
zig build sim                    # random edits, files and hook calls beside a model of the guide (babashka)
SEDN_PROP_SEED=7 SEDN_PROP_ITERATIONS=6000 zig build property
SIM_SEED=7 SIM_COUNT=1000 zig build sim
```

Both use a fixed seed unless told otherwise and print the smallest failing case with the seed that
repeats it. The gate runs the simulator too. `SIM_DISK=1` adds a full disk, on a small image that it mounts.

[clz-reader](https://github.com/artmsh/clz-reader) is pinned by URL and hash in `build.zig.zon`;
sedn uses its token tape and bracket-pair table and builds no syntax tree
([how it works](docs/GUIDE.md#how-it-works)).

### Merge gate

`main` moves only to a commit that passes [`tools/gate.sh`](tools/gate.sh), which finds its checks by
pattern: `zig fmt` on every Zig file, shellcheck (severity warning) on every shell script, every step
`zig build -l` lists, the release build that `hooks/install.conf` installs with every `test/*.sh` run
against it, and the test of the gate itself. A step or script that reports no tests fails, and so does a
`test` block that no test binary contains. A step that is not a check says "not in the gate" in its
description.

```sh
tools/gate.sh                    # check the working tree
hooks/gate-main                  # check the commit HEAD and record the pass
tools/install-gate.sh --check    # is the gate in force in this clone, and what would installing change
tools/install-gate.sh            # put it in force
```

The gate is the `prepared` state of git's `reference-transaction` hook, so it sees commits, merges,
fast-forwards, rebases, resets, pulls, pushes into the repository and `update-ref`, and `--no-verify` does
not skip it. It tests a clean copy of the commit with an empty `HOME` and no network, using `main`'s
`tools/gate.sh` and then the commit's own if that differs. A pass is recorded in `.git/gate` by the hash of
the files, of the gate script and of the tool versions, so merging a branch that `hooks/gate-main` passed
takes no time. An untested commit is tested during the merge, for at most 60 s because git holds the lock
on `main` meanwhile; when the last full run took longer, the hook only looks for a recorded pass and prints
the command to run. Moving `main` back to an ancestor is not tested. Deleting `main` or renaming a branch
onto it is refused. After a refusal the message names the failed check, the log and the command that puts
the checkout back.

Hooks are local configuration, so each clone needs `tools/install-gate.sh` once. It sets `core.hooksPath`
to the absolute path of `.git/hooks` and puts a stub there that runs the `hooks/` of `main`, whichever
branch a worktree has checked out. When a move is done, the same hook builds and installs the release
binary ([`hooks/install-release`](hooks/install-release)). Do not run release-install-hook's
`ensure --apply` in this repository: it replaces the hook with its template and resets `core.hooksPath`,
which removes the gate (dk 2140). `tools/install-gate.sh --check` fails when that has happened. Deleting
`.git/gate` costs the recorded passes and the copy of the gate for a `main` that has none;
`tools/install-gate.sh` makes the copy again.

A local hook guards against mistakes and not against intent: `git -c core.hooksPath=/dev/null …` goes past
it, as does `git branch -C BRANCH main`, for which git runs no hook.
