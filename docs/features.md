# sedn features

sedn serves a person who keeps configuration in EDN files by hand, and the coding agents that edit those files for them. Both want to change one value without unbalancing the file and without losing the comments and layout that a reader depends on. The founding request was "Write ultrafast EDN programmable editor (cli) / use code/research results from clz-reader / use it explicitly when edit .edn in claude code (make hook)" (session 11-30, dk 1031). The scope is macOS and Zig 0.17, one person's own files, published as-is.

There is no tutorial and no OpenSpec behind sedn. [GUIDE.md](GUIDE.md) is the reference and holds the tables of ops, lenses, functions and predicates; this file gives the reason, limit and origin of each promise and links to those tables. Where the two differ, GUIDE.md wins.

Every line below completes the sentence **"As a user I want to …"**; under *Keeping agents off the text* it is **"As the owner of the files I want to …"**, and under *Maintaining sedn* **"As the developer I want to …"**. Each line ends with its origin:

- the document that makes the promise: `guide` with its section, `readme`, or `help` (`sedn --help`);
- a commit in this repository, or a dk task; dk 2195 is the QA pass of 2026-12-25, whose rulings settled what the documents left open;
- `session MM-DD`: the owner's words in a coding-agent session of 2026-MM-DD.

A † before the origin marks a reason that no source states: the behaviour is promised, the reason is inferred from it.

Timings are those of 2026-11-30 from [How it works](GUIDE.md#how-it-works), on an Apple Silicon laptop with macOS 27 and a warm file cache. They were not measured again for this file, and they are records, not thresholds. Behaviour that only the code shows is under *Behaviour no document promises*, so that it is not read as a requirement. [test-scenarios.md](test-scenarios.md) says how each promise is tested.

## Terms

A *form* is one EDN value with its metadata and tags. A *focus* is a value a lens names. A *top-level form* is a value that stands directly in the file; a file may hold several.

| Word | One meaning | The other |
|---|---|---|
| `{:k v}` in a path | at a vector, list or set, and as a predicate: selects the maps holding these entries | at a map or under a missing key: a key that is itself a map |
| equal | paths compare forms as written, so `10` and `0xA` differ | the check for duplicate keys and members after a write compares as the reader does, so `1`, `+1` and `0x1` are one |
| `*` and a map | in a PATH: every element, and a selector | in the arguments of a function: a plain key, index or member |
| valid | an edit needs balanced brackets and tokens the lexer accepts | `--check` and the hook need strict EDN |

## Changing one thing and nothing else

- … have every byte I did not ask to change come out as it went in: comments, alignment, blank lines, commas and `#_` forms, in order that a diff shows the edit alone. Tools that parse to values and print again lose what a person reads in a configuration file. sedn emits the untouched slices of the input and prints nothing from values. (guide How it works, readme Rationale; `fea3464`)
- … have a new entry laid out as its neighbours are, in order not to tidy up after the tool. It gets its own line at their indentation if they have lines of their own, otherwise a separator like theirs. It goes after a comment that ends the last entry and before a closer that had its own line, and a line sedn adds ends as the lines around it do, CRLF included. † (guide Layout rules; `fea3464`; dk 2195)
- … have a removed entry take its line, or its share of one, with it, in order not to leave holes. Other comments stay, because sedn cannot tell what they describe; only a comment that ends the removed entry's own line, or stands between its key and its value, goes. † (guide Layout rules; `fea3464`; dk 2195)
- … have a replaced value take the place of the old one with the text around it unmoved, and nothing reindented or reflowed, in order that alignment made by hand survives. (guide Layout rules; `fea3464`)

## Naming a value

- … name a value by a vector of keys and indexes, any form being a key and a negative index counting from the end, in order to use the paths I know from Clojure without quoting: `[setup "tv-port"]` works as written. † (guide Programs; `fea3464`)
- … select several values with `*` or with a map such as `{:id :lint}`, in order to reach an element of a vector of maps by what it is rather than by a position that shifts. The map selects every element that is a map holding those entries. (guide Programs; dk 1031)
- … have a path walk through metadata, tags and `#:ns{...}` as through the map itself, in order to write the key as it reads: `:db/host` finds `:host` in `#:db{...}`, and `db/host` finds the symbol `host`. (guide Programs; `fea3464` → `a69a198` for symbols)
- … have paths compare forms as written, with map entries and set members in any order, in order that a path matches only what is spelled in the file. † (readme Limitations; `d2d101b`)

## Programs

- … set, update, remove and read with `assoc-in`, `update-in`, `dissoc-in` and `get-in`, in order to need no new vocabulary. [The op table](GUIDE.md#programs) defines each: `assoc-in` makes missing keys into maps and appends at the index one past the end; `dissoc-in` of nothing is no change. (guide Programs; dk 1031)
- … apply the [listed functions](GUIDE.md#programs) with `update-in`, or to the whole form as `(F ARG...)`, in order to change a value relative to what it was. `conj` appends to a vector, adds to a set, prepends to a list and makes a vector of nothing; `sort` orders elements, or map entries by key. They do what Clojure's do except where the guide says otherwise, and refuse arguments they do not take. The set is fixed because sedn has no evaluator. † (guide Programs, help; dk 1031, dk 2195)
- … give a function's arguments as plain keys, indexes and members, in order that data holding a key `*` or a map as a key is merged as it is. Only a PATH gives them their second meaning. Entries of a `#:ns{...}` map keep their full key wherever they go. (dk 2195)
- … have arithmetic refuse, with exit 2, any number that is not a decimal integer in 64 bits or a finite float, and any float result that is not finite, in order that no number changes its kind or value in silence: `inc` once made `0x10` into `17.0` and `1e400` into the symbol `inf`. (readme Limitations; dk 2195)
- … have no write leave two keys or two members that the reader takes for one, in order that the file still reads. A new key that reads the same as one spelled otherwise is refused, since replacing would be a guess; a member the set holds already is no change. Duplicates that were in the input and are not touched pass through. (readme Limitations; dk 2195)
- … run several ops in order on every top-level form, each seeing what the earlier ones did, in order to make a compound edit in one write. The document is lexed once for all of them. † (guide Programs, How it works; `fea3464`)
- … print what `get-in` or `view` selects, one value per line, as it is written in the file and nothing else, in order to feed it to another program. Exit status 1 says nothing was selected. Ops after a `get-in` work on the selection. † (guide Programs, readme Usage; `fea3464`)
- … print a selected string as its characters with `-r`, in order to use it in a shell without unquoting it. † (help, readme Usage; `fea3464`)
- … bind `$NAME` with `--arg NAME TEXT`, quoted and escaped for me, or exactly one form with `--edn NAME EDN`, and read a program from a file with `-f`, in order to keep shell quoting out of the program. A bound name is replaced everywhere outside strings, comments and `#_` forms; an unbound one, or one bound twice, is an error. (guide Programs; `fea3464`; dk 2195)
- … get an error when a program or an `--edn` value holds syntax that only Clojure has, such as `'x`, `#"re"` or `::k`, in order that an edit does not turn a valid file into one `clojure.edn` misreads. (guide Programs; dk 2247)
- … put options anywhere on the command line, in order that a forgotten one can go at the end. With `--check` or `-f` every other argument is a file; otherwise the first is the program. `sedn a.edn --check` once checked stdin and passed. † (dk 2195)

## Lenses

The owner asked to "Add lenses syntax to sedn" and, offered Specter navigators, Haskell optics or a jq-like path, answered with the traversy repository (session 12-04, dk 1321). [The lens tables](GUIDE.md#lenses) define each op, lens and predicate.

- … compose lenses with `view`, `view-single` and `update` under traversy's names, in order to state conditions that a path segment cannot, such as every hook without `:on`. A bare vector is `(in VECTOR)`; `view-single` is an error unless there is exactly one focus. (guide Lenses; dk 1321, `aea998b`)
- … have lens ops change what is there and create nothing, on an empty document too, in order that a lens that misses cannot invent structure. This is traversy's rule; `assoc-in` is the op that builds. (guide Lenses; dk 1321)
- … remove each focus with `delete`, sedn's own addition, in order to use the same lens for reading and removing. A focus that is a whole top-level form leaves the document and later ops do not see it. † (guide Lenses; dk 1321)
- … have `(+> A B)` branch at each focus, in order that foci keep their order, a predicate before the branch is not asked again between its paths, and a `delete` removes what each path named before anything went. `(delete (+> [0] [1]))` removes the first two elements. (guide Lenses; `b208799` → `a69a198`)
- … rename a key in place by writing an entry's `[key value]` vector back, in order to keep its value and the text around it. Two keys that then read the same, or a key a `#:ns{...}` map cannot spell, are an error, because merging entries would lose one. (guide Lenses; `aea998b` → `b208799` → `a69a198`)
- … replace a set member through a lens and have the set keep the first of members that become equal, as `conj` would, in order that the result is still a set. `update-in` refuses a member. An index from `indexed` cannot change. (guide Lenses; `b208799`)
- … test values with a fixed set of predicates, where `{:k v}` is sedn's selector and not Clojure's map lookup, in order that a program stays plain EDN, which has no functions. (guide Lenses; dk 1321)

## Files

- … read the document from stdin and write to stdout when I name no file or `-`, and write back to each file only with `-i`, in order that trying a program is safe. † (guide Files; `fea3464`)
- … have `-i` write a temporary file beside the original and rename it over, in order that a reader sees the old bytes or the new ones and never a part. (guide Files; dk 1031)
- … have `-i` read and compute every file before it writes the first, in order that a program that fails on one leaves all as they were. One file named twice, also through a link, is refused. A failure while writing cannot be undone, so the message names the files already written. (dk 2195)
- … keep a symlink pointing where it did, also when its target is still to be created, and keep the file's mode, in order that linked or private configuration stays so. A new file gets the mode the umask gives any new file; what is not a regular file is refused. † (guide Files; `fea3464`; dk 2195)
- … have a file the program did not change left unwritten, in order that watchers and build tools see no false change. † (guide Files; `fea3464` → `bc0fd17` for `identity`)
- … start a file with `-i` on a path that does not exist, taken as an empty document (without `-i` it is an error), in order that one command creates or changes it. † (guide Files, help; `fea3464`)
- … have `-i` refuse a program with `get-in` or `view`, in order not to replace a file with a selection from it. (guide Files; `fea3464`)
- … tell the outcome by exit status: 0 done, 1 nothing selected or `--check` found a bad file, 2 error, in order to branch on it in a script. † (guide Files, readme, help; `fea3464`)

## Checking a file

- … run `sedn --check FILE...` and get `FILE:LINE:COL: message` for each file that is not strict EDN, in order to find a break before the program that reads the file does. It reports unbalanced brackets, an odd map, a duplicate key and Clojure-only syntax. A file that cannot be read is reported too, the rest is still checked, and the status is 2. † (guide Files; `fea3464`; dk 2195)
- … get messages of a bounded length, quoting at most 60 characters of the document and never past a line end, in order that a string left open does not print the rest of the file. For a bracket left open they name the innermost one and its place. (dk 2195, dk 2233)

## Keeping agents off the text

An agent's string replace does not know where a form ends. The owner asked for sedn to be used "explicitly" for `.edn` in Claude Code (session 11-30), so `sedn hook` is a PreToolUse hook for Edit, Write and MultiEdit; [the guide](GUIDE.md#claude-code-hook) has the settings entry.

- … have a call pass when only comments or whitespace change, whatever the file holds, in order that work sedn has no ops for stays possible. This rule comes first. (guide Claude Code hook, readme; dk 1031, dk 2195)
- … have a call denied, with the position, when the text it would leave in a `*.edn` file is not valid EDN, in order that no edit breaks a file. (guide Claude Code hook; dk 1031)
- … have a call pass when it creates a valid file or repairs a broken one, in order that creating and repairing stay with the tools made for them. (guide Claude Code hook; dk 1031)
- … have every other call denied with the sedn commands that make such a change, in order that the agent can go on at once. † (guide Claude Code hook; dk 1031)
- … have the call judged by the text the tool would really leave, in order that no edit slips past because sedn matched the text differently. The Edit tool reads CRLF as LF, matches straight quotes with curly ones, takes the line end with a deleted text and fills an empty file when `old_string` is empty; the hook copies Claude Code 2.1.358, and a later version can differ. Where two readings are possible it denies if either breaks a rule. (dk 2195)
- … have the hook always exit 0 and print a denial as JSON with a string reason, and give no decision on input it cannot read, in order that a fault in sedn does not stop other work. † (dk 2195)

## Speed

- … have an edit cost little more than starting a process, in order that a script or an agent can make many ("ultrafast", session 11-30). A 12 KB `assoc-in` took 1.6 to 1.8 ms where an empty C `main` took 1.5 ms, and babashka with rewrite-clj 14 ms. (guide How it works; dk 1031)
- … edit a 61 MB file without waiting, in order to use one tool at every size: `get-in` of the last of 600,000 maps took 0.03 s and `assoc-in` there 0.06 to 0.11 s, against 28 s for rewrite-clj. sedn uses only clz-reader's token tape and bracket table, builds no tree, and lexes on worker threads from 1 MiB, below which starting threads costs more than the lexing. (guide How it works; dk 1031)

## Maintaining sedn

- … run every test with `zig build test`, in order to check a change in seconds: unit tests, property tests that set, remove and extend at every path of two real files, laws on random documents and programs, and end-to-end checks of the built binary. † (readme Development; `fea3464`, `aea998b`; dk 2195)
- … run random edits, files and hook calls beside a model of the guide with `zig build sim`, in order to find states nobody thought of; a failure is printed as its smallest case with the seed that repeats it. (readme Development; dk 2195)
- … have a move of `main` build and install the release binary at `~/.local/bin/sedn`, in order that the hook runs what is on `main`. A fresh clone must set `core.hooksPath` first. ("install release-hook", session 11-30; `a779442` → `51dcffb`; dk 1032)
- … have `main` refuse a commit that fails lint, a test or the release build, in whatever way it is moved, in order that a broken binary is never installed as the hook. The gate is a local git hook that each clone installs with `tools/install-gate.sh`; it guards against mistakes, not intent. (readme Merge gate; dk 2195)
- … build from GitHub alone, in order that someone outside can: clz-reader is pinned there by commit and hash. sedn is not on fg.jo. (readme Development; `0232bbc`; "remove sedn from fg.jo", session 12-07)

## Behaviour no document promises

Seen in the code of `fca26b0`. None of it is a requirement.

| Behaviour | Where |
|---|---|
| A function that returns nothing for a missing key leaves the key out | `transformSeg` in `src/engine.zig` |
| `hook` is a command only as the first argument | `main` in `src/main.zig` |
| Without `-i`, the results of several files follow each other with nothing between | `main` in `src/main.zig` |
| `-i` beside `--check`, and a binding no op uses, are ignored | `main` in `src/main.zig` |
| A closed output pipe ends sedn by signal, status 141 | `writeParts` in `src/main.zig` |

## Known limits

- The hook does not see edits made from the shell, such as `sed -i` or a redirect; the owner's `AGENTS.md` carries a rule for that instead (guide Claude Code hook; session 11-30).
- It builds on macOS only and there is no CI (readme; dk 1034).
- No op edits comments. `sort` puts integers first by value and the rest by text, and moves forms through the layout, so a comment stays on its line while its entry moves. An inserted value keeps the layout it had in the program (readme Limitations; dk 2195).
- An edit is not a full parse: an odd map off the path goes out as it came in (readme Limitations).
- A program is data and is not evaluated: `(symbol "x")` in a path is a list, taken literally as a key. This and `'x`, now refused, twice broke a `bb.edn` (sessions 12-15 and 12-23).
- A document that holds Clojure-only syntax can be edited around it, but a program cannot name a key such as `'x` (guide Programs; dk 2247).
- A path that selects nothing with `*` or a map is no change and no message; under a missing key the map is a new key. A path uses the first of duplicate keys (dk 2195).
- Validity is clz-reader's, which reads as Clojure 1.12.8 does but for rare cases such as `٣` (readme Limitations; dk 2242). An op is refused beside `## Inf` or `a@b`, which would be edited as two forms (guide Limits; dk 2242).
- `--check` and the hook stop at 512 levels of nesting, and so does a path; a lens write into a set deeper than that is refused (dk 2195).
- `-i` replaces the file, so hard links part, extended attributes go, and a read-only file is replaced if its directory is writable. Two runs at once can lose an edit, since there is no lock. A run that is killed can leave a temporary file (dk 2195).
- A byte order mark is a syntax error, and the column in a message counts bytes (dk 2195). Edit and Write keep a file's mark, so the hook denies what they would leave there (guide Limits; dk 2233).
- A key such as `:1` cannot go into a `#:ns{...}` map, where it would be written `:_/1`, which Clojure does not read. Set members that Clojure's `=` takes for one are one, though a Clojure set can keep both `#t #{1M}` and `#t #{1.0M}` (guide Limits; dk 2233).

## Contradictions

- Commits named in dk 1032, dk 1321 and the journals do not resolve, because the history was rewritten when sedn moved to GitHub on 2026-12-07.
