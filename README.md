# sedn

A programmable editor for EDN files, as a command. It makes structural edits (set this key, append
to that vector, remove the hook whose `:id` is `:old`) and leaves every other byte of the file as it
was: comments, alignment, blank lines, commas, discarded forms.

Stage: working, used on this machine; no release yet. Target: personal tooling, and a guard for
coding agents that edit EDN configuration.

```sh
sedn '(get-in [:deps])' deps.edn
sedn -i '(assoc-in [:aliases :dev :extra-paths] ["dev"])' deps.edn
sedn -i '(update-in [:deps] assoc org.clojure/clojure {:mvn/version "1.12.0"})' deps.edn
sedn -i '(update-in [:hooks] conj {:id :lint :event :PreToolUse})' agents.edn
sedn -i '(dissoc-in [:hooks {:id :lint}])' agents.edn
sedn -r '(get-in [:hooks {:event :PreToolUse} :command])' agents.edn
sedn -i --arg cmd "$HOME/bin/x --flag" '(assoc-in [:hooks 0 :command] $cmd)' agents.edn
sedn -i '(update (*> [:hooks] (only {:on false})) assoc :on true)' agents.edn
```

## Why

Text tools (sed, an agent's string replace) do not know where a form ends, so an edit that looks
right can unbalance a file or land in the wrong map. Tools that read EDN into values and print it
back (jet, a Clojure one-liner) lose the comments and the layout, which in a hand-kept
configuration file are most of what a person reads. rewrite-clj keeps both and is the model for
what sedn does to a file; sedn does it without a JVM or an interpreter, in a process that is
mostly start-up cost.

## Programs

A program is one or more ops in Clojure's own names, or traversy's (see [Lenses](#lenses)), run in
order on every top-level form of the document. Later ops see what earlier ops did.

| Op | Effect |
|---|---|
| `(assoc-in PATH VALUE)` | Set. Missing keys become maps; the index one past the end appends. |
| `(update-in PATH F ARG...)` | Replace what is there with `(F it ARG...)`. |
| `(dissoc-in PATH)` | Remove a map entry, a vector element or a set member. Nothing there: no change. |
| `(get-in PATH)` | Print what PATH selects, one value per line, and nothing else. Exit 1 when it selects nothing. |
| `(F ARG...)` | `(update-in [] F ARG...)`: the whole form. |

A path is a vector. In a map a segment is a key, and any form can be one (`[setup "tv-port"]`
works as written). In a vector or list it is an index, negative from the end. Two segments select
several values at once: `*` is every value of a map or every element, and a map such as
`{:id :lint}` is every element of a vector, list or set that is a map holding those entries.
Metadata and tags are transparent, so a path walks through `^:private {...}` and
`#profile {...}` as through the map itself, and `:db/host` finds `:host` inside `#:db{...}`,
as `db/host` finds the symbol key `host`. A write into the members of a set keeps one of the
members that end up equal.

Functions: `assoc dissoc merge conj into inc dec + - * str not sort keys vals count first last identity`.
`conj` appends to a vector, adds to a set, prepends to a list, and on nothing makes a vector.
After a `get-in` the rest of the program works on what it selected, so
`(get-in [:deps]) (keys)` prints the dependency names.

`$NAME` in a program stands for a value bound on the command line: `--arg NAME TEXT` binds a
string, quoted and escaped, and `--edn NAME EDN` binds any form. That keeps shell quoting out of
the program. `-f FILE` reads the program from a file. `sedn --help` has the full reference.

## Lenses

The ops above address one place per path segment, and `*` and `{:k v}` are the only ways a path
fans out. Lenses are a second notation for the same edits, taken from
[traversy](https://github.com/ctford/traversy): a lens names the values it focuses on, lenses
compose, and one lens drives both reading and writing.

```sh
sedn '(view (*> [:hooks] each (in [:id])))' agents.edn
sedn -i '(update (*> [:hooks] (only (complement :on))) assoc :on true)' agents.edn
sedn -i '(update (*> [:deps] all-keys (conditionally #{foo/bar})) (put foo/baz))' deps.edn
sedn -i '(delete (*> [:hooks] (only {:event :Stop})))' agents.edn
```

| Op | Effect |
|---|---|
| `(view LENS)` | Print each focus, one per line. Exit 1 when there is none. |
| `(view-single LENS)` | The same, and an error unless there is exactly one. |
| `(update LENS F ARG...)` | Replace each focus with `(F it ARG...)`; `(update LENS (F ARG...))` is the same. |
| `(update LENS (put V))` | Set each focus to `V`. |
| `(delete LENS)` | Remove each focus. sedn's own; traversy has no delete. |

| Lens | Focus |
|---|---|
| `it`, `nothing` | The value itself; nothing. |
| `(in PATH)`, `(in PATH NF)` | What PATH names, as in the ops above. `view` gives `NF` where it names nothing. A bare vector is `(in VECTOR)`. |
| `(xth N)`, `(xth N NF)` | The element at index N of a vector, list or set. |
| `each`, `all-entries` | Every element; every entry of a map as a `[key value]` vector. |
| `all-values`, `all-keys` | `(*> each (in [1]))` and `(*> each (in [0]))`. |
| `indexed` | Every element of a sequence as an `[index element]` vector. |
| `(only P)`, `(conditionally P)`, `maybe` | The elements for which P holds; the value itself when P holds; `(conditionally some?)`. |
| `(select-entries KEYS)` | The entries whose key is one of KEYS. |
| `(*> L...)`, `(combine A B)` | Each lens inside the foci of the one before it. |
| `(+> L...)`, `(both A B)` | The lenses side by side: `view` gives the foci of both, `update` changes both in turn. |

A predicate P is a keyword (true of a map whose value there is truthy), a set (true of its
members), a map `{:k v ...}` (true of a map holding those entries, as in a path), `(complement P)`,
`(every-pred P...)`, `(some-fn P...)`, or one of `nil? some? true? false? boolean? string?
keyword? symbol? number? integer? int? float? double? map? vector? list? seq? set? coll? empty?
not-empty odd? even? pos? neg? zero? identity`. Since EDN has no functions, the predicates are a
fixed set and `{:k v}` reads as sedn's selector, not as Clojure's map lookup.

Lens ops change what is there and create nothing, which is traversy's own rule (`update` through
`in` applies only where `get-in` finds a value). `(update [:a :b] (put 1))` on `{}` leaves it
as it was, and so does any lens op on an empty document; `assoc-in` is the op that builds the
maps a path needs. `(+> A B)` branches at each focus, so `(*> each (+> [0] [1]))` gives the
key and value of one entry before those of the next, and a predicate before the branch is not
asked again between its paths. A `delete` through it removes what each path named before
anything goes, so `(delete (+> [0] [1]))` removes the first two elements.

An entry focused as a `[key value]` vector is written back as one: a new key renames the entry in
place, keeping its value and the text around it. When the renames of one traversal leave two keys
that read the same (as the reader compares them: `1`, `+1` and `0x1` are one key), the program fails rather than merge them as `into` would; a key that a
`#:ns{...}` map cannot spell is an error too. A write that makes two members of a set equal
keeps the first of them, as `conj` would, and a set member a path names can be replaced through
a lens (`(update [:old] (put :new))`), which `update-in` refuses. An index from `indexed` cannot
change. A `delete` whose focus is a whole top-level form, as in `(delete (conditionally {:id
:old}))` on a file of several forms, removes that form, and the ops after it do not see it.

## Files

Without a file, or with `-`, the document is stdin and the result goes to stdout. `-i` writes
the result back: to a temporary file beside the original and then a rename over it, so a reader
sees the old bytes or the new ones. A symlink keeps pointing where it did, the file keeps its
mode, a file the program did not change is not written at all, and a file that does not exist is
an empty document. `-i` refuses a program with `get-in` or `view`, which would replace the file with
the selection.

`sedn --check FILE...` parses each file as strict EDN and exits 1 with `FILE:LINE:COL: message`
for one that is not (unbalanced brackets, an odd map, a duplicate key, Clojure-only syntax).

Exit status: 0 done, 1 `get-in` or `view` selected nothing or `--check` found a bad file, 2 error.

## Layout rules

A new entry is laid out as its neighbours are: on a line of its own at their indentation when they
have lines of their own, after a separator like theirs (a space, a comma and a space) when they
share a line. It goes after a comment that ends the last entry, and before a closer that had its
own line. Removing an entry removes its line, or its share of one. Comments stay, except a comment
that ends the removed entry's own line. A replaced value takes the place of the old one and the
text around it does not move. sedn never reindents or reflows anything it was not asked to change.

## How it works

sedn is built on [clz-reader](https://fg.jo/art/clz-reader), the reader of clz, and uses its first
stage only: the SIMD token tape (`tape.Tape`: tags and byte offsets, no values) and the
bracket-pair table over it. A form is a token range. A path is resolved by walking tags and
jumping over each sibling collection through the pair table, so the cost of an edit is one pass of
the lexer plus the siblings on the way to the target. No syntax tree is built and nothing is
printed from values.

An op that changes a collection turns that one collection into a list of its children, each with
the source text that stood before it. Rendering writes those lists piece by piece and everything
else as the slice of the input it already was, in a single `writev`. Because later ops walk
the same overlay, a program of many ops lexes the document once.

A source of 1 MiB or more is lexed and paired on worker threads (clz-reader's `par_tape` and
`pairs.buildRanges`); below that, starting threads costs more than the lexing.

Measured on an Apple Silicon laptop, macOS 27, 2026-11-30, warm file cache:

| Input | Operation | Time |
|---|---|---|
| 12 KB configuration | `assoc-in`, whole process | 1.6 to 1.8 ms; a C `main` that only returns takes 1.5 ms there |
| 61 MB, 600,000 maps with comments | `get-in` of the last element | 0.03 s |
| same | `assoc-in` in the last element, `-i` | 0.06 to 0.11 s |
| same | `(update-in [:items * :id] inc)`, `-i` | 0.4 s |

For scale, on the same files: babashka with rewrite-clj makes the 12 KB edit in 14 ms (and
produces the same bytes), and takes 28 s for one `assoc` in the 61 MB file;
`clojure.edn/read-string` under babashka reads the 61 MB file in 2.4 s.

## Claude Code hook

`sedn hook` is a PreToolUse hook for the Edit, Write and MultiEdit tools. It reads the tool
call from stdin and, for a file named `*.edn`, works out the text the call would leave behind:

- not valid EDN: denied, with the position;
- the file is new, or was not valid EDN before: allowed (creating and repairing are what those
  tools are for);
- the same tokens as before: allowed, since only comments or whitespace changed, which sedn has
  no ops for;
- otherwise denied, with the sedn commands that make such a change.

Declared through agentctl in `~/.config/agents.edn`:

```clojure
{:id :sedn-edn-guard :event :PreToolUse :matcher "Edit|Write|MultiEdit"
 :command "$HOME/.local/bin/sedn hook" :timeout 5 :in :all :acli [:claude]}
```

It does not see edits made from the shell (`sed -i`, a redirect).

## Build

Zig 0.17. `zig build -Doptimize=ReleaseSafe` puts the binary in `zig-out/bin/sedn`;
`zig build test` runs the unit tests, a property test over two real files (for every path:
set, remove and extend there, then check that the result parses, reads back, and differs from the
input by exactly the tokens the op is about) and the end-to-end script against the built binary.

clz-reader is pinned by URL and hash in `build.zig.zon`. Where `zig fetch` cannot reach fg.jo,
`zig fetch ~/projects/clz-reader` at the pinned commit fills the cache with the same hash.

## Limits

- A path compares forms as written: `1` and `1.0` differ, and so do `10` and `0xA`, and a
  string and the same string spelled with an escape. Map entries and set members compare in any
  order. Checks for duplicate keys and set members after a write compare as the reader does.
- No op edits comments. Use a text edit for those; the hook lets it through.
- `sort` moves forms through the existing layout, so a comment keeps its line, not its entry.
- A value inserted from a program keeps the layout it had in the program; it is not reindented to
  the depth it lands at.
- The document is checked for balanced brackets and tokens the lexer rejects, not parsed in full:
  an odd map the path does not pass through goes out as it came in. `--check` is the full parse.
- Arithmetic is on decimal integers that fit 64 bits, and floats.
