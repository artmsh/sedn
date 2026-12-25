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
///   - an empty old_string writes a file that is missing, empty or blank.
pub const Simulation = struct {
    a: Allocator,
    /// Write the quotes of new_string curly where the tool does. Another version
    /// may not, so both texts are judged.
    curl: bool,
    /// A curly quote was matched by a straight one: curl makes a difference.
    curled: bool = false,

    /// The text after e; null when e does not apply (the tool reports that itself).
    pub fn apply(s: *Simulation, text: ?[]const u8, e: Edit) Allocator.Error!?[]const u8 {
        if (e.old.len == 0) return if (text == null or isBlank(text.?)) e.new else null;
        const t = text orelse return null;
        var new = e.new;
        var old = e.old;
        if (Matches.of(t, old, false).next(0) == null) {
            const at = Matches.of(t, old, true).next(0) orelse return null;
            old = t[at.from..at.to];
            s.curled = true;
            if (s.curl) new = try curlQuotes(s.a, old, new);
        }
        if (new.len == 0 and old[old.len - 1] != '\n') {
            const line = try mem.concat(s.a, u8, &.{ old, "\n" });
            if (Matches.of(t, line, false).next(0) != null) old = line;
        }
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        const matches: Matches = .of(t, old, false);
        while (matches.next(i)) |at| {
            try out.appendSlice(s.a, t[i..at.from]);
            try out.appendSlice(s.a, new);
            i = at.to;
            if (!e.all) break;
        }
        try out.appendSlice(s.a, t[i..]);
        return out.items;
    }

    fn applyAll(s: *Simulation, before: ?[]const u8, edits: []const Edit) Allocator.Error!?[]const u8 {
        var text = before;
        for (edits) |e| text = try s.apply(text, e) orelse return null;
        return text;
    }
};

const Span = struct { from: usize, to: usize };

/// The places where old stands in text. CRLF is LF there, and with quotes a curly
/// quote is a straight one.
pub const Matches = struct {
    text: []const u8,
    old: []const u8,
    quotes: bool,
    /// Neither rule applies: a plain search does.
    plain: bool,

    pub fn of(text: []const u8, old: []const u8, quotes: bool) Matches {
        const cr = mem.findScalar(u8, text, '\r') != null or mem.findScalar(u8, old, '\r') != null;
        return .{ .text = text, .old = old, .quotes = quotes, .plain = !quotes and !cr };
    }

    /// The first one at or after from. O(text * old) at worst.
    pub fn next(m: Matches, from: usize) ?Span {
        if (m.plain) {
            const at = mem.findPos(u8, m.text, from, m.old) orelse return null;
            return .{ .from = at, .to = at + m.old.len };
        }
        for (from..m.text.len) |at| {
            var i = at;
            var j: usize = 0;
            while (j < m.old.len and i < m.text.len) {
                const x = unit(m.text, i, m.quotes);
                const y = unit(m.old, j, m.quotes);
                if (x.c != y.c) break;
                i += x.len;
                j += y.len;
            }
            if (j == m.old.len) return .{ .from = at, .to = i };
        }
        return null;
    }
};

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

/// True when text is nothing to String.prototype.trim of JavaScript.
fn isBlank(text: []const u8) bool {
    var it: std.unicode.Utf8Iterator = .{ .bytes = text, .i = 0 };
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    while (it.nextCodepoint()) |ch| switch (ch) {
        '\t'...'\r', ' ', 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => {},
        else => return false,
    };
    return true;
}

/// Why a call that turns before (null: no file) into after is denied; null when
/// it is allowed.
pub fn verdict(a: Allocator, tool: []const u8, path: []const u8, before: ?[]const u8, after: []const u8) Allocator.Error!?[]const u8 {
    if (before) |old| if (doc_mod.sameTokens(a, old, after)) return null;
    if (doc_mod.describe(a, after, true)) |why| {
        return try std.fmt.allocPrint(a, "This {s} would leave {s} unreadable as EDN ({s}).\n{s}", .{ tool, path, why, guide });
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

pub fn run(a: Allocator, input: []const u8) u8 {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, input, .{ .duplicate_field_behavior = .use_last }) catch return 0;
    const tool = str(root, "tool_name") orelse return 0;
    if (root != .object) return 0;
    const ti = root.object.get("tool_input") orelse return 0;
    const path = str(ti, "file_path") orelse return 0;
    if (path.len < 4 or !std.ascii.eqlIgnoreCase(path[path.len - 4 ..], ".edn")) return 0;
    const path_z = a.dupeSentinel(u8, path, 0) catch return 0;
    const before: ?[]const u8 = main_mod.readPath(path_z) catch return 0;

    if (mem.eql(u8, tool, "Write")) {
        const after = str(ti, "content") orelse return 0;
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
