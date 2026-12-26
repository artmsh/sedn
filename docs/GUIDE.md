# sedn guide

The full reference for [sedn](../README.md): programs, lenses, file handling, layout rules and how
the edits are made. `sedn --help` prints the same reference in short.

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
as `db/host` finds the symbol key `host`. A path has at most 512 segments, those of nested lenses
counted.

A segment that cannot index the collection it meets, such as a keyword in a vector or the index
`010`, is an error in the ops above, `get-in` and `dissoc-in` included, while a lens names nothing
there. A selector or `*` that matches nothing changes nothing and is no error. At a map, or where the
collection is missing, a selector is a key like any other: `(assoc-in [:hooks {:id :a} :on] true)` on
`{}` gives `{:hooks {{:id :a} {:on true}}}`.

A path finds a key or a set member as it is written: `10` does not find `0xA`, nor `"a"` the same
string spelled with an escape, but the entries of a map or a set used as a key may stand in any
order. So does a predicate: `(only #{2/4})` does not find `1/2`. Of a key that the document holds twice a path takes the first. What sedn writes is
compared as the reader compares, where `1`, `+1`, `1N` and `0x1` are one key, `1M` equals `1.0M`
and `[1]` equals `(1)`; under a tag a number equals only one of its own type, as in Clojure, so
`#a 1` and `#a 1N` are two. A new key that reads the same as one spelled otherwise is an error,
because replacing it would be a guess, and a member that the set holds in another spelling is not
added again. A write into the members of a set keeps one of those that end up equal. Only what the
op wrote is compared, so a key or a member that was in the document twice passes through.

The functions carry Clojure's names. Their arguments are plain keys, indexes and members: `*` and
`{:k v}` have their second meaning in a path only, so `(assoc * 1)` and `(dissoc *)` are the way
to reach the key `*` of a map.

| Function | Effect on the value `it` |
|---|---|
| `assoc K V ...`, `dissoc K ...` | Set or remove entries; in a vector or a list K is an index. |
| `merge MAP ...` | Set the entries of each map. |
| `conj X ...` | Append to a vector, add to a set, prepend to a list; to a map add a map or a `[key value]` pair, and `nil` adds nothing. |
| `into COLL ...` | `conj` of each element; those of a map are its `[key value]` entries. |
| `inc`, `dec`, `+ N ...`, `- N ...`, `* N ...` | Arithmetic on decimal integers of 64 bits and finite floats. Any other number (`0x10`, `010`, `1/2`, `1N`, `##Inf`) and a result out of range are errors. |
| `str X ...` | The text of `it` and of each X: a string or a character as what it stands for, `nil` as nothing, the rest as written. |
| `sort` | Order the elements, or the entries of a map by key: decimal integers and finite floats by value, then the rest, strings by their characters and all others by their text, so `1/2`, `1N` and `0x1` are not in numeric order. |
| `keys`, `vals` | A vector of them, `[]` for an empty map; the keys of `#:db{...}` with their namespace. |
| `count`, `first`, `last` | Of a collection, not of a string. For a map an element is a `[key value]` entry; the first of nothing is `nil`. |
| `not`, `identity` | As in Clojure. |

On a missing value or `nil`, `conj` and `into` make a vector and `assoc` and `merge` a map; a
function that has nothing to give for a missing key (`identity`, `first`, `sort`) writes nothing.
An entry of a `#:db{...}` map keeps its full key wherever it goes. After a `get-in` the rest of the
program works on what it selected, so `(get-in [:deps]) (keys)` prints the dependency names.

`$NAME` in a program stands for a value bound on the command line: `--arg NAME TEXT` binds a
string, quoted and escaped, and `--edn NAME EDN` binds any form. That keeps shell quoting out of
the program. It is replaced wherever it stands as a form, under a tag or metadata too, but not
inside strings, comments and `#_` forms; a name that is not bound is an error.

A program and an `--edn` value are read as `--check` reads a file, so syntax that only Clojure has is
an error: `'x`, `#"re"`, `@x`, `#(f)`, `::k`, `#?(...)`. Write a symbol key as `[x]`, not `['x]`. A
document that already holds such syntax can still be edited, but a program cannot name what is
written with it.

| Option | Effect |
|---|---|
| `-i`, `--in-place` | Write the result back to each file ([Files](#files)). |
| `-r`, `--raw` | Print a selected string as its characters; `-ir` is `-i -r`. |
| `-f`, `--file FILE` | Read the program from a file. |
| `--arg NAME TEXT`, `--edn NAME EDN` | Bind `$NAME`. |
| `--check` | Parse only ([Files](#files)). |
| `-h`, `--help`, `--version` | Print the short reference; the version. |
| `--` | End the options: what follows may begin with `-`. |

Options may stand anywhere. With `--check` or `-f` every other argument is a file; otherwise the
first is the program. `--edn` takes one form, with any comments around it, and a name can be bound
once.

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
place, keeping its value and the text around it. When an op has renamed a key to one that reads the
same as another, the program fails rather than merge them as `into` would; a key that a
`#:ns{...}` map cannot spell is an error too. A write that makes two members of a set equal
keeps the first of them, as `conj` would, and a set member a path names can be replaced through
a lens (`(update [:old] (put :new))`), which `update-in` refuses. An index from `indexed` cannot
change. A `delete` whose focus is a whole top-level form, as in `(delete (conditionally {:id
:old}))` on a file of several forms, removes that form, and the ops after it do not
see it: they do not start on an empty document.

## Files

Without a file, or with `-`, the document is stdin and the result goes to stdout. `-i` writes
the result back: to a temporary file beside the original and then a rename over it, so a reader
sees the old bytes or the new ones. The file keeps its mode, a file the program did not change is
not written at all, and a file that does not exist is an empty document (without `-i`, an error);
a new file gets the mode the umask leaves. A symlink keeps pointing where it did, and one whose
target does not exist gets that target, if its directory is there. `-i` refuses a program with
`get-in` or `view`, which would replace the file with the selection, and anything that is not a
regular file.

With several files `-i` reads and computes them all and writes all the temporary files before it
renames the first, so an error in one leaves every file as it was. If a rename fails, the message
names the files already written. The same file named twice, also through a link, is an error. So is a
new file whose name is taken by the time it is put in place, by another program or by a second
spelling of it on the command line (`New.edn` and `new.edn` on most Macs).

`sedn --check FILE...` parses each file as strict EDN and exits 1 with `FILE:LINE:COL: message`
for one that is not (unbalanced brackets, an odd map, a duplicate key, Clojure-only syntax). A file
it cannot read is reported too, the rest are still checked, and the exit status is 2. A message
quotes at most 60 characters of the document and nothing past the end of the line.

Exit status: 0 done, 1 `get-in` or `view` selected nothing or `--check` found a bad file, 2 error.

## Layout rules

A new entry is laid out as its neighbours are: on a line of its own at their indentation when they
have lines of their own, after a separator like theirs (a space, a comma and a space) when they
share a line. It goes after a comma or a comment that ends the last entry, and before blank lines
and a closer that had its own line. An element put at the front of a list goes after a comment that
stands there. The lines sedn adds end as those around them do, in CR LF or LF, and are indented by
characters. Removing an entry removes its line, or its share of one, with whatever stands between
its key and its value. Other comments stay, except one that ends the removed entry's own line. A
replaced value takes the place of the old one and the text around it does not move. sedn never
reindents or reflows anything it was not asked to change.

## Claude Code hook

`sedn hook` is a PreToolUse hook for the Edit, Write and MultiEdit tools. It reads the tool
call from stdin and, for a file named `*.edn` in any case, works out the text the call would leave
behind. The first of these rules that holds decides:

- the same tokens as before: allowed, whatever the file holds, since only comments or whitespace
  changed, which sedn has no ops for;
- not valid EDN: denied, with the position;
- the file is new, or was not valid EDN before: allowed (creating and repairing are what those
  tools are for);
- otherwise denied, with the sedn commands that make such a change.

The text is the one the Edit tool of Claude Code 2.1.358 was seen to leave, which is not always
`old_string` replaced by `new_string`: it reads CRLF as LF, turns the CRLF that ends the last changed
line into LF, lets straight quotes match curly ones and then writes curly ones, takes a line end away
with a deleted text, and writes the whole file when `old_string` is empty and the file is missing or
blank. A later version can differ. Where the tool may write either kind of quote, the call is denied
if either text breaks a rule. An `old_string` that is not in the file, or is the same as
`new_string`, gets no decision, since the tool refuses it, and neither does input that sedn cannot
read. Half of a surrogate pair counts as U+FFFD, which the tools write for it. As in the tools, white
space at the ends of `file_path` does not count.

In Claude Code's `settings.json`:

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "Edit|Write|MultiEdit",
        "hooks": [{"type": "command", "command": "$HOME/.local/bin/sedn hook", "timeout": 5}]
      }
    ]
  }
}
```

It does not see edits made from the shell (`sed -i`, a redirect).

## Limits

- `-i` puts a new file in the place of the old one: hard links part, extended attributes are lost,
  and a read-only file is replaced if its directory is writable.
- There is no lock: of two `-i` runs on one file at once, one edit can be lost.
- A run that is killed can leave temporary files, `.sedn-PID-N.tmp`, one beside each file it was
  going to replace; they are safe to delete. With several files it can also leave some replaced and
  the others as they were, with no message that says which.
- A file of 2 GiB or more is refused.
- A byte order mark is a syntax error. Edit and Write keep the one a file has, so the hook denies
  what they would leave there; `tail -c +4` takes it off.
- The column in a message counts bytes.
- `--check`, and so the hook, refuses more than 512 levels of nesting. A member or key nested deeper
  cannot be compared with others, so writing one into a set or as a key of a map is an error; one
  that was there is left alone.
- An op is refused in a collection that holds a `##` or `#:` with a blank after it (`## Inf`), or an
  atom that Clojure divides in two and `clojure.edn` refuses (`a@b`, `1'b`). Elsewhere in the file
  such text stays as it is. Other forms may touch: `a\b`, `1[2]`, `1#{2}` and `"x"y` are two forms
  each.
- Members of a set and keys of a map that Clojure's `=` takes for one are one, so `#t #{1.0M}` is not
  added beside `#t #{1M}`. A Clojure set may keep both.
- A keyword that begins with a digit (`:1`) cannot be written into a `#:ns{...}` map, unless it is of
  that namespace.
- A comment ends at a line feed, not at a carriage return alone.

## How it works

sedn is built on [clz-reader](https://github.com/artmsh/clz-reader), the reader of clz, and uses its first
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
