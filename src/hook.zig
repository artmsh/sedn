//! The Claude Code PreToolUse hook: sedn hook, with the tool call as JSON on
//! stdin. It keeps structural changes to .edn files on sedn and leaves the
//! rest to Edit and Write.
//!
//! For a call that would change a file named *.edn it works out the text the
//! call would leave behind and decides, by the first of these that holds:
//!   - the tokens are the same as before: allow, whatever the file holds, since
//!     only comments or whitespace changed, which sedn has no ops for;
//!   - that text is not valid EDN: deny, with the parser's position;
//!   - the file is new, or was not valid EDN before: allow (creating a file and
//!     repairing a broken one are what Write and Edit are for);
//!   - otherwise deny, with the sedn commands that make such a change.
//! Any other call, or input it cannot read, gets no decision.
const std = @import("std");
const mem = std.mem;
const Allocator = std.mem.Allocator;
const doc_mod = @import("doc.zig");
const main_mod = @import("main.zig");
const c = std.c;

const guide =
    \\Change .edn structure with sedn (Bash), which keeps comments and layout:
    \\  sedn -i '(assoc-in [:a :b] 42)' FILE                  set; missing keys become maps
    \\  sedn -i '(update-in [:deps] assoc foo/bar {:mvn/version "1.0"})' FILE
    \\  sedn -i '(update-in [:paths] conj "test")' FILE       F: assoc dissoc merge conj into inc dec + - * str not sort
    \\  sedn -i '(dissoc-in [:hooks {:id :old}])' FILE        in a path, {:k v} picks the matching maps of a vector, * picks all, -1 is the last
    \\  sedn '(get-in [:hooks 0 :command])' FILE              read; -r prints a string raw
    \\  sedn -i '(assoc-in [:a] 1) (dissoc-in [:b])' FILE     several ops run in order; (assoc-in [] FORM) replaces the whole form
    \\  sedn -i --arg v "any text" '(assoc-in [:k] $v)' FILE  $v is the text as a string literal; --edn binds a form
    \\  sedn -i '(update (*> [:hooks] (only {:on false})) assoc :on true)' FILE  traversy lenses (view update delete) change what is there and create nothing
    \\Edit and Write still work on .edn for changes to comments and whitespace only, and for new files. sedn --help has the rest.
;

fn str(v: std.json.Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const x = v.object.get(key) orelse return null;
    return if (x == .string) x.string else null;
}

/// One replacement a call asks for.
pub const Edit = struct {
    old: []const u8,
    new: []const u8,
    all: bool,

    fn of(v: std.json.Value) ?Edit {
        return .{
            .old = str(v, "old_string") orelse return null,
            .new = str(v, "new_string") orelse return null,
            .all = if (v.object.get("replace_all")) |x| switch (x) {
                .bool => |b| b,
                .string => |s| mem.eql(u8, s, "true"),
                else => false,
            } else false,
        };
    }
};

/// How the text around an Edit is worked out. It copies what the Edit tool of
/// Claude Code 2.1.358 was seen to do, which no document describes:
///   - old_string is looked for with CRLF read as LF; when it is not there, with
///     curly quotes read as straight ones too, and then the straight quotes of
///     new_string are written curly;
///   - when new_string is empty and old_string stands before a line end
///     somewhere, that line end is part of what is replaced;
///   - in a file with a CRLF, when only blanks stand between the new text and the
///     line end after it, or the end of the file, the CRs among them go, unless
///     whole lines were replaced by whole lines;
///   - an empty old_string writes a file that is missing, empty or blank;
///   - a new_string that is old_string is refused.
pub const Simulation = struct {
    a: Allocator,
    /// Write the quotes of new_string curly where the tool does. Another version
    /// may not, so both texts are judged.
    curl: bool,
    /// A curly quote was matched by a straight one: curl makes a difference.
    curled: bool = false,

    /// The text after e; null when e does not apply (the tool reports that itself).
    pub fn apply(s: *Simulation, text: ?[]const u8, e: Edit) Allocator.Error!?[]const u8 {
        if (mem.eql(u8, e.old, e.new)) return null;
        if (e.old.len == 0) return if (text == null or isBlank(text.?)) e.new else null;
        const t = text orelse return null;
        // The tool finds no CRLF of old_string in a file; read as LF it would.
        const at, var old = try s.find(t, e.old) orelse try s.find(t, try lf(s.a, e.old)) orelse return null;
        var new = e.new;
        if (at.curly) {
            old = try lf(s.a, t[at.span.from..at.span.to]);
            s.curled = true;
            if (s.curl) new = try curlQuotes(s.a, old, new);
        }
        if (new.len == 0 and old[old.len - 1] != '\n') {
            const line = try mem.concat(s.a, u8, &.{ old, "\n" });
            if ((try Matches.exact(s.a, t, line, false)).next(0) != null) old = line;
        }
        const crlf = mem.find(u8, t, "\r\n") != null;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        const matches: Matches = try .exact(s.a, t, old, false);
        var match = matches.next(0);
        while (match) |m| {
            try out.appendSlice(s.a, t[i..m.from]);
            try out.appendSlice(s.a, new);
            i = m.to;
            match = if (e.all) matches.next(i) else null;
            const kept = t[i..if (match) |n| n.from else t.len];
            const whole = old[old.len - 1] == '\n' and (out.items.len == 0 or out.items[out.items.len - 1] == '\n');
            const end = blanks(kept);
            const ends = if (end < kept.len) kept[end] == '\n' else match == null;
            if (!crlf or whole or !ends) continue;
            for (kept[0..end]) |ch| if (ch != '\r') try out.append(s.a, ch);
            i += end;
        }
        try out.appendSlice(s.a, t[i..]);
        return out.items;
    }

    const Found = struct { span: Span, curly: bool };

    /// The first place of old in t, and old.
    fn find(s: *Simulation, t: []const u8, old: []const u8) Allocator.Error!?struct { Found, []const u8 } {
        for ([_]bool{ false, true }) |quotes| {
            const m: Matches = try .exact(s.a, t, old, quotes);
            if (m.next(0)) |span| return .{ .{ .span = span, .curly = quotes }, old };
        }
        return null;
    }

    fn applyAll(s: *Simulation, before: ?[]const u8, edits: []const Edit) Allocator.Error!?[]const u8 {
        var text = before;
        for (edits) |e| text = try s.apply(text, e) orelse return null;
        return text;
    }
};

const Span = struct { from: usize, to: usize };

/// The places where old stands in text. CRLF is LF there, and with quotes a curly
/// quote is a straight one. Knuth-Morris-Pratt, so that a file that nearly
/// matches everywhere is searched within the time limit of a hook too.
pub const Matches = struct {
    text: []const u8,
    /// As unit gives it.
    old: []const u8,
    /// fall[i]: how many bytes old starts with that old[0..i + 1] ends with, itself left out.
    fall: []const u32,
    quotes: bool,

    /// With a CRLF of old read as LF.
    pub fn of(a: Allocator, text: []const u8, old: []const u8, quotes: bool) Allocator.Error!Matches {
        return exact(a, text, try lf(a, old), quotes);
    }

    fn exact(a: Allocator, text: []const u8, old: []const u8, quotes: bool) Allocator.Error!Matches {
        const want = if (quotes) try straight(a, old) else old;
        const fall = try a.alloc(u32, want.len);
        if (want.len > 0) fall[0] = 0;
        var n: u32 = 0;
        for (1..want.len) |i| {
            while (n > 0 and want[n] != want[i]) n = fall[n - 1];
            if (want[n] == want[i]) n += 1;
            fall[i] = n;
        }
        return .{ .text = text, .old = want, .fall = fall, .quotes = quotes };
    }

    /// The first one at or after from. O(text), whatever old is.
    pub fn next(m: Matches, from: usize) ?Span {
        const skips = !m.quotes or (m.old[0] != '\'' and m.old[0] != '"');
        var i = from;
        var n: usize = 0;
        while (i < m.text.len) {
            if (n == 0 and skips) {
                i = mem.findScalarPos(u8, m.text, i, m.old[0]) orelse return null;
                if (m.old[0] == '\n' and i > from and m.text[i - 1] == '\r') i -= 1;
            }
            const x = unit(m.text, i, m.quotes);
            while (n > 0 and m.old[n] != x.c) n = m.fall[n - 1];
            if (m.old[n] == x.c) n += 1;
            i += x.len;
            if (n == m.old.len) return .{ .from = m.start(i), .to = i };
        }
        return null;
    }

    /// Where the match that ends at to begins.
    fn start(m: Matches, to: usize) usize {
        var i = to;
        for (0..m.old.len) |_| {
            const back: usize = if (mem.endsWith(u8, m.text[0..i], "\r\n")) 2 else 3;
            i -= if (i >= back and unit(m.text, i - back, m.quotes).len == back) back else 1;
        }
        return i;
    }
};

/// text with each CRLF as LF.
fn lf(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (mem.find(u8, text, "\r\n") == null) return text;
    return mem.replaceOwned(u8, a, text, "\r\n", "\n");
}

/// text with straight quotes for curly ones.
fn straight(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const x = unit(text, i, true);
        try out.appendSlice(a, if (x.len == 3) &.{x.c} else text[i..][0..x.len]);
        i += x.len;
    }
    return out.items;
}

/// The byte at i as Matches compares it, and how many bytes it stands for.
fn unit(text: []const u8, i: usize, quotes: bool) struct { c: u8, len: u8 } {
    const rest = text[i..];
    if (mem.startsWith(u8, rest, "\r\n")) return .{ .c = '\n', .len = 2 };
    if (quotes and mem.startsWith(u8, rest, "\xe2\x80") and rest.len > 2) switch (rest[2]) {
        0x98, 0x99 => return .{ .c = '\'', .len = 3 },
        0x9c, 0x9d => return .{ .c = '"', .len = 3 },
        else => {},
    };
    return .{ .c = rest[0], .len = 1 };
}

/// new with its straight quotes written curly, each kind if old has curly ones of
/// that kind: opening at the start and after a space, an opening bracket or a dash.
fn curlQuotes(a: Allocator, old: []const u8, new: []const u8) Allocator.Error![]const u8 {
    const double = mem.find(u8, old, "\u{201c}") != null or mem.find(u8, old, "\u{201d}") != null;
    const single = mem.find(u8, old, "\u{2018}") != null or mem.find(u8, old, "\u{2019}") != null;
    var out: std.ArrayList(u8) = .empty;
    for (new, 0..) |ch, i| {
        const opens = i == 0 or mem.findScalar(u8, " \t\r\n([{", new[i - 1]) != null or
            mem.endsWith(u8, new[0..i], "\u{2014}") or mem.endsWith(u8, new[0..i], "\u{2013}");
        try out.appendSlice(a, if (ch == '"' and double)
            (if (opens) "\u{201c}" else "\u{201d}")
        else if (ch == '\'' and single)
            (if (opens) "\u{2018}" else "\u{2019}")
        else
            new[i..][0..1]);
    }
    return out.items;
}

/// How many bytes of white space, as JavaScript has it, text starts with. A line
/// feed ends them.
fn blanks(text: []const u8) usize {
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch return i;
        if (n > text.len - i) return i;
        switch (std.unicode.utf8Decode(text[i..][0..n]) catch return i) {
            '\t', 0x0b, 0x0c, '\r', ' ', 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => i += n,
            else => return i,
        }
    }
    return i;
}

/// True when text is nothing to String.prototype.trim of JavaScript.
fn isBlank(text: []const u8) bool {
    return trim(text).len == 0;
}

/// String.prototype.trim of JavaScript.
fn trim(text: []const u8) []const u8 {
    var from: usize = 0;
    while (true) {
        from += blanks(text[from..]);
        if (from == text.len or text[from] != '\n') break;
        from += 1;
    }
    var to = from;
    var i = from;
    while (i < text.len) {
        const n = blanks(text[i..]);
        i += n;
        if (i == text.len) break;
        const blank = text[i] == '\n';
        i += 1;
        if (!blank) to = i;
    }
    return text[from..to];
}

/// Why a call that turns before (null: no file) into after is denied; null when
/// it is allowed.
pub fn verdict(a: Allocator, tool: []const u8, path: []const u8, before: ?[]const u8, after: []const u8) Allocator.Error!?[]const u8 {
    if (before) |old| if (doc_mod.sameTokens(a, old, after)) return null;
    if (doc_mod.describe(a, after, true)) |why| {
        const mark = if (mem.startsWith(u8, after, doc_mod.BOM) and mem.startsWith(u8, before orelse "", doc_mod.BOM))
            "Edit and Write keep the byte order mark of a file; take it off first: tail -c +4 FILE > NEW.\n"
        else
            "";
        return try std.fmt.allocPrint(a, "This {s} would leave {s} unreadable as EDN ({s}).\n{s}{s}", .{ tool, path, why, mark, guide });
    }
    const old = before orelse return null;
    if (doc_mod.describe(a, old, true) != null) return null;
    return try std.fmt.allocPrint(a, "{s} is EDN and this {s} changes its structure, not only comments or whitespace.\n{s}", .{ path, tool, guide });
}

/// Prints the denial. The reason must be UTF-8: std.json writes other bytes as an
/// array of numbers, which is no reason to Claude Code.
fn deny(a: Allocator, reason: []const u8) u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    aw.writer.writeAll("{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":") catch return 0;
    std.json.Stringify.value(doc_mod.lossy(a, reason) catch return 0, .{}, &aw.writer) catch return 0;
    aw.writer.writeAll("}}\n") catch return 0;
    const out = aw.written();
    _ = c.write(1, out.ptr, out.len);
    return 0;
}

/// The file the tools take file_path for: white space at its ends is cut off, ~ is
/// the home directory, and . and .. are resolved in the text, as path.normalize does.
fn filePath(a: Allocator, given: []const u8) Allocator.Error![]const u8 {
    const path = trim(given);
    const home = if (mem.startsWith(u8, path, "~/")) c.getenv("HOME") else null;
    return std.fs.path.resolvePosix(a, if (home) |h| &.{ mem.span(h), path[2..] } else &.{path});
}

/// json with an escaped half of a surrogate pair as U+FFFD, which is what the tools
/// write for one; std.json takes none. A backslash stands only inside a string.
fn paired(a: Allocator, json: []const u8) Allocator.Error![]const u8 {
    var out: ?[]u8 = null;
    var i: usize = 0;
    while (mem.findScalarPos(u8, json, i, '\\')) |k| {
        i = k + 2;
        const high = surrogate(json[k..]) orelse continue;
        i = k + 6;
        if (high) if (surrogate(json[i..])) |next| if (!next) {
            i += 6;
            continue;
        };
        if (out == null) out = try a.dupe(u8, json);
        @memcpy(out.?[k + 2 ..][0..4], "fffd");
    }
    return out orelse json;
}

/// Whether the escape that text starts with is the first half of a pair; null
/// when it is no half.
fn surrogate(text: []const u8) ?bool {
    if (text.len < 6 or text[0] != '\\' or text[1] != 'u') return null;
    const unit16 = std.fmt.parseInt(u16, text[2..6], 16) catch return null;
    return if (unit16 & 0xf800 == 0xd800) unit16 < 0xdc00 else null;
}

pub fn run(a: Allocator, input: []const u8) u8 {
    const json = paired(a, input) catch return 0;
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{ .duplicate_field_behavior = .use_last }) catch return 0;
    const tool = str(root, "tool_name") orelse return 0;
    if (root != .object) return 0;
    const ti = root.object.get("tool_input") orelse return 0;
    const path = filePath(a, str(ti, "file_path") orelse return 0) catch return 0;
    if (path.len < 4 or !std.ascii.eqlIgnoreCase(path[path.len - 4 ..], ".edn")) return 0;
    const path_z = a.dupeSentinel(u8, path, 0) catch return 0;
    const before: ?[]const u8 = main_mod.readPath(path_z) catch return 0;

    if (mem.eql(u8, tool, "Write")) {
        const content = str(ti, "content") orelse return 0;
        // The tool keeps the byte order mark of the file it writes over.
        const marked = mem.startsWith(u8, before orelse "", doc_mod.BOM) and !mem.startsWith(u8, content, doc_mod.BOM);
        const after = if (marked) mem.concat(a, u8, &.{ doc_mod.BOM, content }) catch return 0 else content;
        return deny(a, (verdict(a, tool, path, before, after) catch return 0) orelse return 0);
    }
    var edits: std.ArrayList(Edit) = .empty;
    if (mem.eql(u8, tool, "Edit")) {
        edits.append(a, Edit.of(ti) orelse return 0) catch return 0;
    } else if (mem.eql(u8, tool, "MultiEdit")) {
        const list = ti.object.get("edits") orelse return 0;
        if (list != .array) return 0;
        for (list.array.items) |e| edits.append(a, Edit.of(e) orelse return 0) catch return 0;
    } else return 0;
    for ([_]bool{ true, false }) |curl| {
        var s: Simulation = .{ .a = a, .curl = curl };
        const after = (s.applyAll(before, edits.items) catch return 0) orelse return 0;
        if (verdict(a, tool, path, before, after) catch return 0) |why| return deny(a, why);
        if (!s.curled) break;
    }
    return 0;
}
