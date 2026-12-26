//! sedn: a programmable editor for EDN files.
//!
//! Reads and writes go straight to libc. A run on a small file is a few
//! system calls: open, fstat, read, and one writev of the output's slices.
const std = @import("std");
const builtin = @import("builtin");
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
    \\something changed). A file that does not exist is an empty document under -i. An error
    \\in one of several files leaves all of them as they were. Options may stand anywhere;
    \\-- ends them.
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
    \\A path has at most 512 segments.
    \\
    \\F is one of:
    \\  assoc K V ...   dissoc K ...   merge MAP ...   conj X ...   into COLL ...
    \\  inc   dec   + N   - N   * N   str X ...   not   sort
    \\  keys   vals   count   first   last   identity
    \\conj appends to a vector, adds to a set, prepends to a list, and on nothing makes a
    \\vector. Arithmetic takes decimal integers of 64 bits and finite floats. sort orders
    \\elements, or map entries by key: those numbers first, by value, then the rest by text.
    \\first and last of a map give a [key value] entry, and into takes a map as such
    \\entries. As arguments of F, * and {:k v} are plain keys.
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
    \\and escaped for you) or --edn NAME EDN (any form), under a tag or metadata too. The
    \\program and EDN are EDN, not Clojure source: 'x, #"re", @x, #(f) and ::k are errors.
    \\
    \\  -i, --in-place    write the result back to each FILE
    \\  -r, --raw         print a selected string as its characters, not as a literal;
    \\                    -ir is -i -r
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

/// The name of errno, or its number: opening a socket gives one std.c has no name for.
fn sysError() []const u8 {
    const e = c.errno(@as(c_int, -1));
    return std.enums.tagName(c.E, e) orelse std.fmt.allocPrint(A, "errno {d}", .{@backingInt(e)}) catch "unknown error";
}

/// The largest input: macOS reads and writes no more than this in one call.
const MAX_BYTES = std.math.maxInt(i32) - 1;

const ReadError = error{ OutOfMemory, ReadFailed, OpenFailed, NotFound, TooLarge };

/// Why a read failed, for a message; errno must be that of the failure.
fn why(e: ReadError) []const u8 {
    return switch (e) {
        error.OutOfMemory => "out of memory",
        error.NotFound => "no such file",
        error.TooLarge => "too large, sedn takes less than 2 GiB",
        error.ReadFailed, error.OpenFailed => sysError(),
    };
}

/// Everything fd holds. O(size); one read for a regular file.
pub fn readFd(fd: c.fd_t) ReadError![]u8 {
    var cap: usize = 1 << 16;
    var st: c.Stat = undefined;
    if (c.fstat(fd, &st) == 0 and st.size > 0) {
        if (st.size > MAX_BYTES) return error.TooLarge;
        cap = @intCast(st.size + 1);
    }
    var buf = try A.alloc(u8, cap);
    var n: usize = 0;
    while (true) {
        if (n > MAX_BYTES) return error.TooLarge;
        if (n == buf.len) buf = try A.realloc(buf, @min(buf.len * 2, MAX_BYTES + 1));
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
pub fn readPath(path: [:0]const u8) ReadError!?[]u8 {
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

fn readInput(path: ?[:0]const u8) ReadError![]u8 {
    const p = path orelse return readFd(0);
    return try readPath(p) orelse error.NotFound;
}

fn name(path: ?[:0]const u8) []const u8 {
    return path orelse "stdin";
}

/// A file under -i: what it holds and what takes its place.
const Target = struct {
    /// The path as it was given.
    path: [:0]const u8,
    src: []const u8 = "",
    /// Null when there is no such file yet.
    st: ?c.Stat = null,
    /// Where the bytes go, links followed. Known from the start for a new file,
    /// and once the file is to be written for one that exists.
    real: [:0]const u8 = "",
    out: engine_mod.Out = .{},
    /// The new bytes, beside real, until the rename.
    tmp: ?[:0]const u8 = null,

    fn open(path: [:0]const u8) Target {
        var t: Target = .{ .path = path };
        // Without NONBLOCK the open of a FIFO waits for a writer.
        const fd = c.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true });
        if (fd < 0) {
            if (c.errno(fd) != .NOENT) die("{s}: {s}", .{ path, sysError() });
            t.real = newPath(path);
            return t;
        }
        defer _ = c.close(fd);
        var st: c.Stat = undefined;
        if (c.fstat(fd, &st) != 0) die("{s}: {s}", .{ path, sysError() });
        // A rename would put a file in the place of a device or a pipe.
        if (!c.S.ISREG(st.mode)) die("{s}: not a regular file", .{path});
        t.st = st;
        t.src = readFd(fd) catch |e| die("{s}: {s}", .{ path, why(e) });
        return t;
    }

    fn same(a: *const Target, b: *const Target) bool {
        const x = a.st orelse return b.st == null and mem.eql(u8, a.real, b.real);
        const y = b.st orelse return false;
        return x.dev == y.dev and x.ino == y.ino;
    }

    /// Writes out to a temporary file beside the target; the message when it
    /// cannot. A file keeps its mode, a new one gets what the umask leaves.
    fn prepare(t: *Target) ?[]const u8 {
        if (t.st != null) {
            var buf: [std.posix.PATH_MAX]u8 = undefined;
            const real = c.realpath(t.path, &buf) orelse return sysError();
            t.real = A.dupeSentinel(u8, mem.span(real), 0) catch return "out of memory";
        }
        const mode: ?c.mode_t = if (t.st) |st| st.mode & 0o7777 else null;
        const dir = std.fs.path.dirname(t.real) orelse ".";
        // The name is short, so that it fits where that of the file does.
        const tmp, const fd = while (true) {
            const tmp = std.fmt.allocPrintSentinel(A, "{s}/.sedn-{d}-{d}.tmp", .{ dir, c.getpid(), temporaries }, 0) catch return "out of memory";
            temporaries += 1;
            const fd = c.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, @as(c_uint, mode orelse 0o666));
            if (fd >= 0) break .{ tmp, fd };
            // Left by a run that was killed.
            if (c.errno(fd) != .EXIST) return failure("cannot write in its directory");
        };
        t.tmp = tmp;
        writeParts(fd, t.out.parts.items) catch {
            const msg = failure("write failed");
            _ = c.close(fd);
            return msg;
        };
        if (mode) |m| if (c.fchmod(fd, m) != 0) {
            const msg = failure("cannot set the mode");
            _ = c.close(fd);
            return msg;
        };
        if (c.close(fd) != 0) return failure("write failed");
        return null;
    }

    /// Puts the temporary file in place. A new file replaces none that was made
    /// meanwhile, or by this run under another spelling of its name.
    fn place(t: *Target) bool {
        if (comptime builtin.os.tag.isDarwin()) if (t.st == null) {
            if (renamex_np(t.tmp.?, t.real, RENAME_EXCL) == 0) return true;
            // A file system without it.
            if (c.errno(@as(c_int, -1)) != .OPNOTSUPP) return false;
        };
        return c.rename(t.tmp.?, t.real) == 0;
    }

    fn drop(t: *Target) void {
        if (t.tmp) |tmp| _ = c.unlink(tmp);
        t.tmp = null;
    }
};

/// How many names for temporary files were tried.
var temporaries: u32 = 0;

extern "c" fn renamex_np(from: [*:0]const u8, to: [*:0]const u8, flags: c_uint) c_int;
const RENAME_EXCL: c_uint = 4;

fn failure(what: []const u8) []const u8 {
    return std.fmt.allocPrint(A, "{s}: {s}", .{ what, sysError() }) catch what;
}

/// Where a file that does not exist is to be made: what a dangling link points
/// to, in a directory that is there.
fn newPath(path: [:0]const u8) [:0]const u8 {
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    var p: []const u8 = path;
    for (0..32) |_| {
        const z = A.dupeSentinel(u8, p, 0) catch die("out of memory", .{});
        const n = c.readlink(z, &buf, buf.len);
        if (n < 0) break;
        const to = buf[0..@intCast(n)];
        p = if (std.fs.path.isAbsolute(to))
            A.dupe(u8, to) catch die("out of memory", .{})
        else
            mem.concat(A, u8, &.{ std.fs.path.dirname(p) orelse ".", "/", to }) catch die("out of memory", .{});
    } else die("{s}: too many links", .{path});
    const base = std.fs.path.basename(p);
    if (base.len == 0 or mem.endsWith(u8, p, "/")) die("{s}: no such file", .{path});
    const dir = A.dupeSentinel(u8, std.fs.path.dirname(p) orelse ".", 0) catch die("out of memory", .{});
    const real = c.realpath(dir, &buf) orelse die("{s}: {s}: {s}", .{ path, dir, sysError() });
    return std.fmt.allocPrintSentinel(A, "{s}/{s}", .{ mem.span(real), base }, 0) catch die("out of memory", .{});
}

/// Edits the files in place. Each is read and computed, and its new bytes are
/// written beside it, before the first rename: until then a failure leaves all
/// of them as they were. A reader sees the old bytes or the new ones.
fn editFiles(eng: *Engine, prog: engine_mod.Program, files: []const ?[:0]const u8) void {
    for (files) |f| if (f == null) die("-i takes files, not stdin", .{});
    const targets = A.alloc(Target, files.len) catch die("out of memory", .{});
    for (files, targets, 0..) |f, *t, i| {
        t.* = .open(f.?);
        for (targets[0..i]) |*u| if (u.same(t)) die("{s} and {s} are one file", .{ u.path, t.path });
    }
    for (targets) |*t| _ = process(eng, prog, t.path, t.src, &t.out, false);

    var changed: std.ArrayList(*Target) = .empty;
    for (targets) |*t| if (!sameBytes(t.out.parts.items, t.src)) changed.append(A, t) catch die("out of memory", .{});
    for (changed.items, 0..) |t, i| if (t.prepare()) |msg| {
        for (changed.items[0 .. i + 1]) |u| u.drop();
        die("{s}: {s}", .{ t.path, msg });
    };
    for (changed.items, 0..) |t, i| {
        if (t.place()) continue;
        const msg = failure("cannot replace");
        for (changed.items[i..]) |u| u.drop();
        if (i == 0) die("{s}: {s}", .{ t.path, msg });
        var done: std.ArrayList(u8) = .empty;
        for (changed.items[0..i]) |u| done.print(A, " {s}", .{u.path}) catch die("out of memory", .{});
        die("{s}: {s}; already written:{s}", .{ t.path, msg, done.items });
    }
}

/// Runs prog on src and appends the result to out; how many values it selected.
fn process(eng: *Engine, prog: engine_mod.Program, file: ?[:0]const u8, src: []const u8, out: *engine_mod.Out, raw: bool) usize {
    return eng.process(prog, src, out, raw) catch |e| switch (e) {
        error.Fail => die("{s}: {s}", .{ name(file), eng.msg }),
        error.Syntax => die("{s}:{s}", .{ name(file), doc_mod.describe(A, src, false) orelse " a prefix has no form to apply to" }),
        error.OutOfMemory => die("out of memory", .{}),
    };
}

/// Reports each file that is not valid EDN or cannot be read, and goes on.
fn check(files: []const ?[:0]const u8) u8 {
    var status: u8 = 0;
    for (files) |f| {
        const src = readInput(f) catch |e| {
            eprint("{s}: {s}", .{ name(f), why(e) });
            status = 2;
            continue;
        };
        const fault = doc_mod.describe(A, src, true) orelse continue;
        const s = std.fmt.allocPrint(A, "{s}:{s}\n", .{ name(f), fault }) catch return 2;
        _ = c.write(2, s.ptr, s.len);
        status = @max(status, 1);
    }
    return status;
}

/// The form of --arg NAME TEXT (a string literal of TEXT) or --edn NAME EDN.
fn bound(eng: *Engine, option: []const u8, key: []const u8, value: []const u8) engine_mod.Form {
    if (mem.eql(u8, option, "--arg")) {
        var buf: std.ArrayList(u8) = .empty;
        buf.append(A, '"') catch die("out of memory", .{});
        engine_mod.escapeInto(A, &buf, value) catch die("out of memory", .{});
        buf.append(A, '"') catch die("out of memory", .{});
        return eng.atom(buf.items) catch die("out of memory", .{});
    }
    if (doc_mod.describe(A, value, true)) |fault| die("--edn {s}: {s}", .{ key, fault });
    const form = eng.atom(value) catch die("--edn {s}: not one EDN form", .{key});
    if (!(doc_mod.atEnd(form.src.doc, form.src.end) catch false)) {
        if (engine_mod.apart(form.src.doc, form.src.end - 1)) die("--edn {s}: a blank after {s}", .{ key, form.src.doc.text(form.src.end - 1) });
        die("--edn {s}: more than one EDN form", .{key});
    }
    return form;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    arena_state = .init(std.heap.page_allocator);
    A = arena_state.allocator();
    const args = init.args.toSlice(A) catch die("out of memory", .{});

    var in_place = false;
    var raw = false;
    var checking = false;
    var program_file: ?[:0]const u8 = null;
    // The program and the files. Which is which depends on all the options.
    var words: std.ArrayList([:0]const u8) = .empty;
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
                program_file = args[i];
            } else if (mem.eql(u8, arg, "--arg") or mem.eql(u8, arg, "--edn")) {
                if (i + 2 >= args.len) die("{s} takes a name and a value", .{arg});
                const key = args[i + 1];
                for (binds.items) |b| if (mem.eql(u8, b.name, key)) die("${s} is bound twice", .{key});
                binds.append(A, .{ .name = key, .form = bound(&eng, arg, key, args[i + 2]) }) catch die("out of memory", .{});
                i += 2;
            } else {
                die("unknown option {s} (see sedn --help)", .{arg});
            }
        } else if (i == 1 and mem.eql(u8, arg, "hook")) {
            const input = readFd(0) catch return 0;
            return hook.run(A, input);
        } else {
            words.append(A, arg) catch die("out of memory", .{});
        }
    }
    const named = checking or program_file != null;
    if (!named and words.items.len == 0) {
        _ = c.write(2, usage.ptr, usage.len);
        return 2;
    }
    var files: std.ArrayList(?[:0]const u8) = .empty;
    for (words.items[if (named) 0 else 1..]) |w|
        files.append(A, if (mem.eql(u8, w, "-")) null else w) catch die("out of memory", .{});
    if (files.items.len == 0) files.append(A, null) catch die("out of memory", .{});
    if (checking) return check(files.items);

    const text = if (program_file) |f| readInput(f) catch |e| die("{s}: {s}", .{ f, why(e) }) else words.items[0];
    const prog = eng.compile(text, binds.items) catch |e| switch (e) {
        error.Fail => die("{s}", .{eng.msg}),
        else => die("program: {t}", .{e}),
    };
    if (in_place and prog.narrows) die("-i with get-in or view would replace the file with what it selects; drop one of them", .{});

    if (in_place) {
        editFiles(&eng, prog, files.items);
        return 0;
    }

    var selected: usize = 0;
    var stdout: engine_mod.Out = .{};
    for (files.items) |f| {
        const src = readInput(f) catch |e| die("{s}: {s}", .{ name(f), why(e) });
        selected += process(&eng, prog, f, src, &stdout, raw);
    }
    writeParts(1, stdout.parts.items) catch |e| switch (e) {
        error.OutOfMemory => die("out of memory", .{}),
        // A closed pipe (sedn ... | head) is the reader's choice.
        error.WriteFailed => if (c.errno(@as(c_int, -1)) != .PIPE) die("stdout: {s}", .{sysError()}),
    };
    return if (prog.narrows and selected == 0) 1 else 0;
}
