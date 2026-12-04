//! The Claude Code PreToolUse hook: sedn hook, with the tool call as JSON on
//! stdin. It keeps structural changes to .edn files on sedn and leaves the
//! rest to Edit and Write.
//!
//! For a call that would change a file named *.edn it works out the text the
//! call would leave behind and decides:
//!   - that text is not valid EDN: deny, with the parser's position;
//!   - the file is new, or was not valid EDN before: allow (creating a file and
//!     repairing a broken one are what Write and Edit are for);
//!   - the tokens are the same as before: allow, since only comments or
//!     whitespace changed, which sedn has no ops for;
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

/// text with old replaced by new, once or everywhere; null when old is not there
/// (the tool reports that itself).
fn replace(a: Allocator, text: []const u8, old: []const u8, new: []const u8, all: bool) ?[]const u8 {
    if (old.len == 0) return null;
    const at = mem.find(u8, text, old) orelse return null;
    if (all) return mem.replaceOwned(u8, a, text, old, new) catch null;
    return mem.concat(a, u8, &.{ text[0..at], new, text[at + old.len ..] }) catch null;
}

fn deny(a: Allocator, reason: []const u8) u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    aw.writer.writeAll("{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":") catch return 0;
    std.json.Stringify.value(reason, .{}, &aw.writer) catch return 0;
    aw.writer.writeAll("}}\n") catch return 0;
    const out = aw.written();
    _ = c.write(1, out.ptr, out.len);
    return 0;
}

pub fn run(a: Allocator, input: []const u8) u8 {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, input, .{}) catch return 0;
    const tool = str(root, "tool_name") orelse return 0;
    if (root != .object) return 0;
    const ti = root.object.get("tool_input") orelse return 0;
    const path = str(ti, "file_path") orelse return 0;
    if (path.len < 4 or !std.ascii.eqlIgnoreCase(path[path.len - 4 ..], ".edn")) return 0;
    const path_z = a.dupeSentinel(u8, path, 0) catch return 0;
    const before: ?[]const u8 = main_mod.readPath(path_z) catch return 0;

    var after: []const u8 = undefined;
    if (mem.eql(u8, tool, "Write")) {
        after = str(ti, "content") orelse return 0;
    } else if (mem.eql(u8, tool, "Edit")) {
        const all = if (ti.object.get("replace_all")) |x| x == .bool and x.bool else false;
        after = replace(a, before orelse return 0, str(ti, "old_string") orelse return 0, str(ti, "new_string") orelse return 0, all) orelse return 0;
    } else if (mem.eql(u8, tool, "MultiEdit")) {
        const edits = ti.object.get("edits") orelse return 0;
        if (edits != .array) return 0;
        after = before orelse return 0;
        for (edits.array.items) |e| {
            const all = if (e == .object) if (e.object.get("replace_all")) |x| x == .bool and x.bool else false else false;
            after = replace(a, after, str(e, "old_string") orelse return 0, str(e, "new_string") orelse return 0, all) orelse return 0;
        }
    } else return 0;

    if (doc_mod.describe(a, after, true)) |why| {
        return deny(a, std.fmt.allocPrint(a, "This {s} would leave {s} unreadable as EDN ({s}).\n{s}", .{ tool, path, why, guide }) catch return 0);
    }
    const old = before orelse return 0;
    if (doc_mod.describe(a, old, true) != null) return 0;
    if (doc_mod.sameTokens(a, old, after)) return 0;
    return deny(a, std.fmt.allocPrint(a, "{s} is EDN and this {s} changes its structure, not only comments or whitespace.\n{s}", .{ path, tool, guide }) catch return 0);
}
