//! sedn: a programmable editor for EDN files.
//!
//! Reads and writes go straight to libc. A run on a small file is a few
//! system calls: open, fstat, read, and one writev of the output's slices.
const std = @import("std");
const c = std.c;
const mem = std.mem;
const Allocator = std.mem.Allocator;
const engine_mod = @import("engine.zig");
const doc_mod = @import("doc.zig");
const hook = @import("hook.zig");
const Engine = engine_mod.Engine;

const version = "0.1.0";

const usage =
    \\sedn - programmable editor for EDN files: structural edits that keep comments and layout
    \\
    \\  sedn [-i] [-r] [--arg NAME TEXT]... [--edn NAME EDN]... PROGRAM [FILE...]
    \\  sedn [options] -f PROGRAM-FILE [FILE...]
    \\  sedn --check [FILE...]      exit 1 and say where, for a file that is not valid EDN
    \\  sedn hook                   Claude Code PreToolUse hook (JSON on stdin)
    \\
    \\Without FILE, or with -, the document is stdin. The result goes to stdout; -i writes
    \\it back to each FILE instead (through a temporary file and a rename, and only when
    \\something changed). A file that does not exist is an empty document under -i.
    \\
    \\PROGRAM is one or more ops, run in order on every top-level form:
    \\
    \\  (assoc-in PATH VALUE)       set; missing keys become maps, the next index appends
    \\  (update-in PATH F ARG...)   replace what is there with (F it ARG...)
    \\  (dissoc-in PATH)            remove a map entry, vector element or set member
    \\  (get-in PATH)               print what PATH selects, one value per line, and
    \\                              nothing else; exit 1 when it selects nothing
    \\  (F ARG...)                  (update-in [] F ARG...): the whole form
    \\
    \\PATH is a vector. In a map a segment is a key (any form); in a vector or list it is
    \\an index, negative from the end. Two segments select several values at once:
    \\  *            every value of a map, every element of a vector, list or set
    \\  {:k v ...}   in a vector, list or set: every element that is a map with these entries
    \\Metadata and tags are transparent: a path walks through ^:m {...} and #tag {...}.
    \\
    \\F is one of:
    \\  assoc K V ...   dissoc K ...   merge MAP ...   conj X ...   into COLL ...
    \\  inc   dec   + N   - N   * N   str X ...   not   sort
    \\  keys   vals   count   first   last   identity
    \\conj appends to a vector, adds to a set, prepends to a list, and on nothing makes a
    \\vector. sort orders elements, or map entries by key.
    \\
    \\Lenses, after traversy (github.com/ctford/traversy), change what is there and
    \\create nothing: a missing key or index is not a focus.
    \\
    \\  (view LENS)                 print each focus, one per line; exit 1 when there is none
    \\  (view-single LENS)          the same, and an error unless there is exactly one
    \\  (update LENS F ARG...)      replace each focus with (F it ARG...)
    \\  (update LENS (F ARG...))    the same; (put V) as F sets each focus to V
    \\  (delete LENS)               remove each focus; a focus that is a whole top-level
    \\                              form leaves the document, and later ops do not see it
    \\
    \\LENS is one of:
    \\  it  nothing  each  all-entries  all-values  all-keys  indexed  maybe
    \\  (in PATH)  (in PATH NOT-FOUND)  (xth N)  (xth N NOT-FOUND)  [PATH...] as (in [PATH...])
    \\  (only P)  (conditionally P)  (select-entries KEYS)
    \\  (*> LENS...)  (combine A B)   one inside the other
    \\  (+> LENS...)  (both A B)      side by side at each focus: view gives both, update
    \\                               changes both
    \\each takes the entries of a map as [key value] vectors (a new key renames the entry;
    \\two keys that read the same are an error) and indexed the elements of a sequence as
    \\[index element]. A write that makes set members equal keeps one. NOT-FOUND is what
    \\view gives where PATH names nothing.
    \\P is a keyword (its value is truthy), a set (one of its members), {:k v ...} (a map
    \\with these entries), (complement P), (every-pred P...), (some-fn P...), or one of
    \\  nil? some? true? false? boolean? string? keyword? symbol? number? integer? int?
    \\  float? double? map? vector? list? seq? set? coll? empty? not-empty odd? even?
    \\  pos? neg? zero? identity
    \\
    \\$NAME in a program stands for the value bound with --arg NAME TEXT (a string, quoted
    \\and escaped for you) or --edn NAME EDN (any form).
    \\
    \\  -i, --in-place    write the result back to each FILE
    \\  -r, --raw         print a selected string as its characters, not as a literal
    \\  -f, --file FILE   read the program from FILE
    \\  -h, --help        this text
    \\      --version
    \\
    \\Examples
    \\  sedn '(get-in [:deps])' deps.edn
    \\  sedn -i '(assoc-in [:aliases :dev :extra-paths] ["dev"])' deps.edn
    \\  sedn -i '(update-in [:deps] assoc org.clojure/clojure {:mvn/version "1.12.0"})' deps.edn
    \\  sedn -i '(update-in [:hooks] conj {:id :lint :event :PreToolUse})' agents.edn
    \\  sedn -i '(dissoc-in [:hooks {:id :lint}])' agents.edn
    \\  sedn -r '(get-in [:hooks {:event :PreToolUse} :command])' agents.edn
    \\  sedn -i --arg cmd "$HOME/bin/x --flag" '(assoc-in [:hooks 0 :command] $cmd)' agents.edn
    \\  sedn '(view (*> [:hooks] each (in [:id])))' agents.edn
    \\  sedn -i '(update (*> [:hooks] (only (complement :on))) assoc :on true)' agents.edn
    \\  sedn -i '(update (*> [:deps] all-keys (conditionally #{foo/bar})) (put foo/baz))' deps.edn
    \\
    \\Exit status: 0 done, 1 get-in or view selected nothing or --check found a bad file,
    \\2 error.
    \\
;

var arena_state: std.heap.ArenaAllocator = undefined;
var A: Allocator = undefined;

fn eprint(comptime f: []const u8, args: anytype) void {
    const s = std.fmt.allocPrint(A, "sedn: " ++ f ++ "\n", args) catch return;
    _ = c.write(2, s.ptr, s.len);
}

fn die(comptime f: []const u8, args: anytype) noreturn {
    eprint(f, args);
    c.exit(2);
}

fn sysError() []const u8 {
    return @tagName(c.errno(@as(c_int, -1)));
}

/// Everything fd holds. O(size); one read for a regular file.
pub fn readFd(fd: c.fd_t) error{ OutOfMemory, ReadFailed }![]u8 {
    var cap: usize = 1 << 16;
    var st: c.Stat = undefined;
    if (c.fstat(fd, &st) == 0 and st.size > 0) cap = @intCast(st.size + 1);
    var buf = try A.alloc(u8, cap);
    var n: usize = 0;
    while (true) {
        if (n == buf.len) buf = try A.realloc(buf, buf.len * 2);
        const r = c.read(fd, buf.ptr + n, buf.len - n);
        if (r < 0) {
            if (c.errno(r) == .INTR) continue;
            return error.ReadFailed;
        }
        if (r == 0) break;
        n += @intCast(r);
    }
    return buf[0..n];
}

/// The file's bytes; null when there is no such file.
pub fn readPath(path: [:0]const u8) error{ OutOfMemory, ReadFailed, OpenFailed }!?[]u8 {
    const fd = c.open(path, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return if (c.errno(fd) == .NOENT) null else error.OpenFailed;
    defer _ = c.close(fd);
    return try readFd(fd);
}

fn writeParts(fd: c.fd_t, parts: []const []const u8) error{ OutOfMemory, WriteFailed }!void {
    const iov = try A.alloc(c.iovec_const, parts.len);
    for (parts, iov) |p, *v| v.* = .{ .base = p.ptr, .len = p.len };
    var i: usize = 0;
    while (i < iov.len) {
        const n = c.writev(fd, iov.ptr + i, @intCast(@min(iov.len - i, 1024)));
        if (n < 0) {
            if (c.errno(n) == .INTR) continue;
            return error.WriteFailed;
        }
        var left: usize = @intCast(n);
        while (i < iov.len and left >= iov[i].len) {
            left -= iov[i].len;
            i += 1;
        }
        if (left > 0) {
            iov[i].base += left;
            iov[i].len -= left;
        }
    }
}

fn sameBytes(parts: []const []const u8, orig: []const u8) bool {
    var n: usize = 0;
    for (parts) |p| {
        if (n + p.len > orig.len or !mem.eql(u8, p, orig[n..][0..p.len])) return false;
        n += p.len;
    }
    return n == orig.len;
}

/// Replaces the file at path with parts: a temporary file beside it, then a
/// rename, so a reader sees the old bytes or the new ones. A symlink keeps
/// pointing where it did; the file keeps its mode.
fn writeFile(path: [:0]const u8, parts: []const []const u8) void {
    var real_buf: [std.posix.PATH_MAX]u8 = undefined;
    const real: [:0]const u8 = if (c.realpath(path, &real_buf)) |p| mem.span(p) else path;
    var mode: c.mode_t = 0o644;
    var st: c.Stat = undefined;
    const old = c.open(real, .{ .ACCMODE = .RDONLY });
    if (old >= 0) {
        if (c.fstat(old, &st) == 0) mode = st.mode & 0o7777;
        _ = c.close(old);
    }
    const tmp = std.fmt.allocPrintSentinel(A, "{s}.sedn-{d}.tmp", .{ real, c.getpid() }, 0) catch die("out of memory", .{});
    const fd = c.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, @as(c_uint, mode));
    if (fd < 0) die("{s}: cannot create {s}: {s}", .{ path, tmp, sysError() });
    writeParts(fd, parts) catch {
        const why = sysError();
        _ = c.close(fd);
        _ = c.unlink(tmp);
        die("{s}: write failed: {s}", .{ path, why });
    };
    _ = c.fchmod(fd, mode);
    _ = c.close(fd);
    if (c.rename(tmp, real) != 0) {
        const why = sysError();
        _ = c.unlink(tmp);
        die("{s}: cannot replace: {s}", .{ path, why });
    }
}

fn readInput(path: ?[:0]const u8, missing_ok: bool) []u8 {
    const p = path orelse return readFd(0) catch die("stdin: read failed: {s}", .{sysError()});
    const got = readPath(p) catch |e| switch (e) {
        error.OutOfMemory => die("out of memory", .{}),
        else => die("{s}: {s}", .{ p, sysError() }),
    };
    return got orelse if (missing_ok) &.{} else die("{s}: no such file", .{p});
}

fn name(path: ?[:0]const u8) []const u8 {
    return path orelse "stdin";
}

fn check(files: []const ?[:0]const u8) u8 {
    var bad: u8 = 0;
    for (files) |f| {
        const src = readInput(f, false);
        if (doc_mod.describe(A, src, true)) |why| {
            const s = std.fmt.allocPrint(A, "{s}:{s}\n", .{ name(f), why }) catch return 2;
            _ = c.write(2, s.ptr, s.len);
            bad = 1;
        }
    }
    return bad;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    arena_state = .init(std.heap.page_allocator);
    A = arena_state.allocator();
    const args = init.args.toSlice(A) catch die("out of memory", .{});

    var in_place = false;
    var raw = false;
    var checking = false;
    var program: ?[]const u8 = null;
    var files: std.ArrayList(?[:0]const u8) = .empty;
    var eng: Engine = .{ .a = A };
    var binds: std.ArrayList(engine_mod.Bind) = .empty;

    var i: usize = 1;
    var options = true;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (options and arg.len > 1 and arg[0] == '-') {
            if (mem.eql(u8, arg, "--")) {
                options = false;
            } else if (mem.eql(u8, arg, "-i") or mem.eql(u8, arg, "--in-place")) {
                in_place = true;
            } else if (mem.eql(u8, arg, "-r") or mem.eql(u8, arg, "--raw")) {
                raw = true;
            } else if (mem.eql(u8, arg, "-ir") or mem.eql(u8, arg, "-ri")) {
                in_place = true;
                raw = true;
            } else if (mem.eql(u8, arg, "--check")) {
                checking = true;
            } else if (mem.eql(u8, arg, "-h") or mem.eql(u8, arg, "--help")) {
                _ = c.write(1, usage.ptr, usage.len);
                return 0;
            } else if (mem.eql(u8, arg, "--version")) {
                const v = "sedn " ++ version ++ "\n";
                _ = c.write(1, v.ptr, v.len);
                return 0;
            } else if (mem.eql(u8, arg, "-f") or mem.eql(u8, arg, "--file")) {
                i += 1;
                if (i >= args.len) die("{s} takes a file", .{arg});
                program = readInput(args[i], false);
            } else if (mem.eql(u8, arg, "--arg") or mem.eql(u8, arg, "--edn")) {
                if (i + 2 >= args.len) die("{s} takes a name and a value", .{arg});
                const value = args[i + 2];
                var text: []const u8 = value;
                if (arg[2] == 'a') {
                    var buf: std.ArrayList(u8) = .empty;
                    buf.append(A, '"') catch die("out of memory", .{});
                    engine_mod.escapeInto(A, &buf, value) catch die("out of memory", .{});
                    buf.append(A, '"') catch die("out of memory", .{});
                    text = buf.items;
                } else if (doc_mod.describe(A, value, false)) |why| {
                    die("--edn {s}: {s}", .{ args[i + 1], why });
                }
                const form = eng.atom(text) catch die("--edn {s}: not one EDN form", .{args[i + 1]});
                binds.append(A, .{ .name = args[i + 1], .form = form }) catch die("out of memory", .{});
                i += 2;
            } else {
                die("unknown option {s} (see sedn --help)", .{arg});
            }
        } else if (i == 1 and mem.eql(u8, arg, "hook")) {
            const input = readFd(0) catch die("stdin: read failed", .{});
            return hook.run(A, input);
        } else if (program == null and !checking) {
            program = arg;
        } else {
            files.append(A, if (mem.eql(u8, arg, "-")) null else arg) catch die("out of memory", .{});
        }
    }
    if (files.items.len == 0) files.append(A, null) catch die("out of memory", .{});
    if (checking) return check(files.items);

    const text = program orelse {
        _ = c.write(2, usage.ptr, usage.len);
        return 2;
    };
    const prog = eng.compile(text, binds.items) catch |e| switch (e) {
        error.Fail => die("{s}", .{eng.msg}),
        else => die("program: {t}", .{e}),
    };
    if (in_place and prog.narrows) die("-i with get-in or view would replace the file with what it selects; drop one of them", .{});

    var selected: usize = 0;
    var stdout: engine_mod.Out = .{};
    for (files.items) |f| {
        if (in_place and f == null) die("-i takes files, not stdin", .{});
        const src = readInput(f, in_place);
        var out: engine_mod.Out = .{};
        selected += eng.process(prog, src, if (in_place) &out else &stdout, raw) catch |e| switch (e) {
            error.Fail => die("{s}: {s}", .{ name(f), eng.msg }),
            error.Syntax => die("{s}:{s}", .{ name(f), doc_mod.describe(A, src, false) orelse " a prefix has no form to apply to" }),
            error.OutOfMemory => die("out of memory", .{}),
        };
        if (in_place and !sameBytes(out.parts.items, src)) writeFile(f.?, out.parts.items);
    }
    writeParts(1, stdout.parts.items) catch |e| switch (e) {
        error.OutOfMemory => die("out of memory", .{}),
        // A closed pipe (sedn ... | head) is the reader's choice.
        error.WriteFailed => if (c.errno(@as(c_int, -1)) != .PIPE) die("stdout: {s}", .{sysError()}),
    };
    return if (prog.narrows and selected == 0) 1 else 0;
}
