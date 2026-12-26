//! What the laws in property_test.zig are run with: a seeded source of choices that
//! replays and shrinks, documents and programs made from it, and a reading of EDN
//! text by clz-reader's parser alone, in which no code of sedn's takes part.
//!
//! SEDN_PROP_SEED and SEDN_PROP_ITERATIONS set the first seed and the cases per law.
//! Case n of a law uses the seed plus n, so the seed a failure prints, with one
//! iteration, is that case again. SEDN_PROP_STATS=1 prints how many cases were dropped.
const std = @import("std");
const sedn = @import("sedn");
const reader = @import("clz_reader");
const mem = std.mem;
const c = std.c;
const Allocator = std.mem.Allocator;
const Engine = sedn.engine.Engine;

pub const Tape = reader.tape.Tape;

const SEED: u64 = 2195;
const ITERATIONS: u64 = 400;
/// Runs, and seconds, spent on making a failing case smaller.
const SHRINKS: usize = 20_000;
const SHRINK_SECONDS: c.time_t = 20;
/// A case that takes longer than this many seconds hangs.
const PATIENCE: c_uint = 60;

const Note = struct { name: []const u8, text: []const u8 };

pub const Kind = enum { atom, vector, list, map, set };

/// A form as it was made, with where it went in the text of its document.
pub const Val = struct {
    kind: Kind,
    /// An atom as it is written.
    text: []const u8 = "",
    meta: []const u8 = "",
    tag: []const u8 = "",
    ns: ?[]const u8 = null,
    /// Elements, or keys and values in turn.
    kids: []Val = &.{},
    /// From its first prefix to its end, and the text between its brackets.
    start: usize = 0,
    end: usize = 0,
    open: usize = 0,
    close: usize = 0,

    pub fn stride(v: *const Val) usize {
        return if (v.kind == .map) 2 else 1;
    }
    pub fn count(v: *const Val) usize {
        return v.kids.len / v.stride();
    }
    /// What entry i holds: the value of a map's entry.
    pub fn at(v: *const Val, i: usize) *Val {
        return &v.kids[i * v.stride() + v.stride() - 1];
    }
    /// Where entry i starts: at its key in a map.
    pub fn entry(v: *const Val, i: usize) *Val {
        return &v.kids[i * v.stride()];
    }
};

pub const Layout = struct {
    /// Line ends, commas, comments, "#_ form" and no space at all; otherwise one space.
    gaps: bool = true,
    discards: bool = true,
    meta: bool = true,

    pub const plain: Layout = .{ .gaps = false, .meta = false };
};

/// Spellings the reader reads as one value.
const spellings = [_][]const []const u8{
    &.{ "1", "+1", "1N", "0x1", "01", "2r1" },
    &.{ "0", "-0", "0x0", "0N" },
    &.{ "10", "0xA", "012", "36rA" },
    &.{ "2", "4/2", "0x2" },
    &.{ "9223372036854775808", "9223372036854775808N", "0x8000000000000000" },
    &.{ "340282366920938463463374607431768211456", "0x100000000000000000000000000000000" },
    &.{ "1/2", "2/4" },
    &.{ "1.0", "1e0", "10e-1" },
    &.{ "1.5M", "1.50M", "15e-1M", "+01.5M" },
    &.{ "0.0", "-0.0" },
    &.{ "##Inf", "1e1000" },
    &.{ "\"a\"", "\"\\u0061\"", "\"\\141\"" },
    &.{ "\"\\n\"", "\"\n\"" },
    &.{ "\\a", "\\u0061", "\\o141" },
    &.{ "\\space", "\\u0020" },
};

const atoms = [_][]const u8{
    "1",     "2",       ":a",     ":b",                  "nil",    "\"a\"",   "a",         ":c",                                      "true",        "false",          "0",   "10",
    ":db/a", ":db/b",   "db/a",   "b",                   "\"\"",   "-1",      "1.5",       "\"x;y\"",                                 "\"q\\\"q\"",  "\"\xc3\xa9 b\"", "\\a", "\\newline",
    "\\;",   "\\\"",    "1/2",    "1.0",                 "0.0",    "1N",      "0x1",       "+1",                                      "\"\\u0061\"", "\\u0061",        "2/4", "##Inf",
    "1.5M",  "\"\\n\"", "\"\n\"", "\"[{(\"",             "-1.5e3", "\\space", "foo.bar",   ":x.y/z",                                  "10N",         "7",              "8",   "-",
    ":_/a",  "_/b",     "012",    "9223372036854775808", "-0.0",   "1e1000",  "\"\\141\"", "340282366920938463463374607431768211456",
};
/// Forms that equal nothing or are Clojure source and not EDN: values only.
const odd_atoms = [_][]const u8{ "##NaN", "'a", "@a", "#\"r\"", "#'a", "'(1 2)" };

pub const Gen = struct {
    /// Lives as long as the case.
    a: Allocator,
    rng: ?std.Random,
    replay: []const u32 = &.{},
    draws: *std.ArrayList(u32),
    notes: std.ArrayList(Note) = .empty,
    why: []const u8 = "",
    /// Numbers comments and discarded forms, so that each is told from the rest.
    ids: usize = 0,
    /// Documents and values are EDN, not only Clojure source.
    strict: bool = true,

    /// A number under n. Zero is the simplest choice: shrinking aims for it.
    pub fn below(g: *Gen, n: usize) usize {
        const i = g.draws.items.len;
        const v: u32 = if (g.rng) |r|
            r.uintLessThan(u32, @intCast(n))
        else if (i < g.replay.len) @min(g.replay[i], @as(u32, @intCast(n - 1))) else 0;
        g.draws.append(std.heap.page_allocator, v) catch @panic("out of memory");
        return v;
    }
    /// True once in n.
    pub fn once(g: *Gen, n: usize) bool {
        return g.below(n) == n - 1;
    }
    pub fn pick(g: *Gen, comptime T: type, from: []const T) T {
        return from[g.below(from.len)];
    }
    pub fn fmt(g: *Gen, comptime f: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(g.a, f, args);
    }
    /// Text that is printed with a failure.
    pub fn note(g: *Gen, name: []const u8, text: []const u8) Allocator.Error!void {
        try g.notes.append(g.a, .{ .name = name, .text = text });
        crash.set(g.notes.items);
    }
    /// The law does not hold for this case.
    pub fn no(g: *Gen, comptime f: []const u8, args: anytype) error{ OutOfMemory, Falsified } {
        g.why = try g.fmt(f, args);
        return error.Falsified;
    }
    pub fn eq(g: *Gen, what: []const u8, want: []const u8, got: []const u8) error{ OutOfMemory, Falsified }!void {
        if (!mem.eql(u8, want, got)) return g.no("{s}\n--- expected\n{s}\n--- found\n{s}\n---", .{ what, want, got });
    }

    // Documents.

    pub const Want = struct {
        /// A key or a set member: nothing that equals nothing.
        key: bool = false,
        depth: usize = 3,
        /// Not an atom.
        coll: bool = false,
        /// More elements, atoms mostly.
        wide: bool = false,
    };

    fn atom(g: *Gen, want: Want) []const u8 {
        if (!want.key and g.once(16)) return if (g.strict) "##NaN" else g.pick([]const u8, &odd_atoms);
        return g.pick([]const u8, &atoms);
    }

    pub fn val(g: *Gen, want: Want) Allocator.Error!Val {
        const kind: Kind = if (want.coll) g.pick(Kind, &.{ .vector, .map, .list, .set }) else if (want.depth == 0) .atom else g.pick(Kind, &.{ .atom, .atom, .atom, .vector, .map, .list, .set });
        return g.valOf(kind, want);
    }

    pub fn valOf(g: *Gen, kind: Kind, want: Want) Allocator.Error!Val {
        var v: Val = .{ .kind = kind };
        if (g.once(12)) v.tag = g.pick([]const u8, &.{ "#t", "#x/y", "#t #u" });
        if (kind == .atom) {
            v.text = g.atom(want);
            // Only what can carry metadata: a symbol without a tag.
            if (v.tag.len == 0 and (v.text[0] == 'a' or v.text[0] == 'b' or v.text[0] == 'd') and g.once(6)) v.meta = "^:m";
            return v;
        }
        // Nor can a tagged form carry it.
        if (v.tag.len == 0 and g.once(8)) v.meta = g.pick([]const u8, &.{ "^:m", "^{:k [1]}", "^foo", "^\"s\"" });
        if (kind == .map and v.tag.len == 0 and g.once(4)) {
            v.ns = "db";
            v.tag = "#:db";
        }
        const n = g.below(if (want.wide) 14 else 5);
        const inner: Want = .{ .key = want.key, .depth = want.depth -| 1 };
        const member: Want = .{ .key = true, .depth = want.depth -| 1 };
        var kids: std.ArrayList(Val) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (0..n) |_| {
            const x = try g.val(if (kind == .map or kind == .set) member else inner);
            if (kind == .map or kind == .set) {
                const m = (try g.keyOf(v.ns, x)) orelse continue;
                if ((try seen.getOrPut(g.a, m)).found_existing) continue;
            }
            try kids.append(g.a, x);
            if (kind == .map) try kids.append(g.a, try g.val(inner));
        }
        v.kids = kids.items;
        return v;
    }

    /// A #:db map; it may hold a key twice.
    pub fn nsMap(g: *Gen, want: Want) Allocator.Error!Val {
        var v = try g.valOf(.map, want);
        v.ns = "db";
        v.tag = "#:db";
        return v;
    }

    /// What key x reads as in a map with namespace ns.
    pub fn keyOf(g: *Gen, ns: ?[]const u8, x: Val) Allocator.Error!?[]const u8 {
        const m = (try meaning(g.a, try g.plain(x))) orelse return null;
        return if (ns) |n| try qualify(g.a, n, m.text) else m.text;
    }

    /// Whether v, a map or a set, holds a key or member that reads as x.
    pub fn has(g: *Gen, v: *const Val, x: Val) Allocator.Error!bool {
        const m = (try g.keyOf(null, x)) orelse return true;
        for (0..v.count()) |i| if (mem.eql(u8, m, (try g.keyOf(v.ns, v.entry(i).*)).?)) return true;
        return false;
    }

    /// v as text, all its parts told where they are. Set out by layout.
    pub fn write(g: *Gen, out: *std.ArrayList(u8), v: *Val, layout: Layout) Allocator.Error!void {
        v.start = out.items.len;
        if (layout.meta and v.meta.len > 0) {
            try out.print(g.a, "{s} ", .{v.meta});
            if (layout.gaps) try g.between(out, layout);
        }
        try out.appendSlice(g.a, v.tag);
        if (v.tag.len > 0 and v.ns == null) {
            if (v.kind == .atom or v.kind == .set or v.kind == .list) try out.append(g.a, ' ');
            if (layout.gaps) try g.between(out, layout);
        }
        if (v.kind == .atom) {
            try out.appendSlice(g.a, v.text);
        } else {
            try out.appendSlice(g.a, switch (v.kind) {
                .vector => "[",
                .list => "(",
                .map => "{",
                .set => "#{",
                .atom => unreachable,
            });
            v.open = out.items.len;
            for (v.kids, 0..) |*k, i| {
                try g.gap(out, layout, if (i == 0) .first else if (touches(&v.kids[i - 1], k, layout)) .free else .needed);
                try g.write(out, k, layout);
            }
            try g.gap(out, layout, .last);
            v.close = out.items.len;
            try out.append(g.a, switch (v.kind) {
                .vector => ']',
                .list => ')',
                else => '}',
            });
        }
        v.end = out.items.len;
    }

    /// Between a prefix and its form: rarely anything.
    fn between(g: *Gen, out: *std.ArrayList(u8), layout: Layout) !void {
        if (!g.once(8)) return;
        g.ids += 1;
        // The space ends a tag: #t#_d is one.
        if (g.once(2) and layout.discards) try out.print(g.a, " #_d{d} ", .{g.ids}) else try out.print(g.a, " ;c{d}\n", .{g.ids});
    }

    /// Whether k may follow p with nothing between them.
    fn touches(p: *const Val, k: *const Val, layout: Layout) bool {
        if (p.kind != .atom or p.text[0] == '"') return true;
        if (k.tag.len > 0 or (layout.meta and k.meta.len > 0) or k.kind == .set) return false;
        return p.text[0] != '\\' and (k.kind != .atom or k.text[0] == '"');
    }

    fn gap(g: *Gen, out: *std.ArrayList(u8), layout: Layout, place_: enum { first, free, needed, last }) !void {
        const edge = place_ == .first or place_ == .last;
        if (!layout.gaps) return if (!edge) out.append(g.a, ' ');
        g.ids += 1;
        switch (g.below(if (edge) 18 else 13)) {
            1, 2 => try out.appendSlice(g.a, "\n  "),
            3 => try out.appendSlice(g.a, ", "),
            4 => try out.appendSlice(g.a, if (place_ == .needed) " " else ""),
            5 => try out.print(g.a, " ; c{d}\n ", .{g.ids}),
            6 => try out.print(g.a, "\n ;; c{d}\n ", .{g.ids}),
            7 => try out.appendSlice(g.a, ",\n\n\t"),
            8 => try out.appendSlice(g.a, "\r\n "),
            9 => if (layout.discards) try out.print(g.a, " #_d{d} ", .{g.ids}) else try out.append(g.a, ' '),
            10 => try out.print(g.a, " ; c{d}\r\n ;; c{d}x\r\n", .{ g.ids, g.ids }),
            else => if (!edge) try out.append(g.a, ' '),
        }
    }

    /// v on its own, set out anew: the places of v stay those of its document.
    pub fn textOf(g: *Gen, v: Val, layout: Layout) Allocator.Error![]const u8 {
        var copy = try g.copyOf(v);
        var out: std.ArrayList(u8) = .empty;
        try g.write(&out, &copy, layout);
        return out.items;
    }
    /// One line, single spaces, no metadata.
    pub fn plain(g: *Gen, v: Val) Allocator.Error![]const u8 {
        return g.textOf(v, .plain);
    }
    pub fn copyOf(g: *Gen, v: Val) Allocator.Error!Val {
        var n = v;
        n.kids = try g.a.dupe(Val, v.kids);
        for (n.kids) |*k| k.* = try g.copyOf(k.*);
        return n;
    }

    pub const Doc = struct {
        src: []const u8,
        roots: []Val,

        pub fn root(d: *const Doc) *Val {
            return &d.roots[0];
        }
        pub fn text(d: *const Doc, v: *const Val) []const u8 {
            return d.src[v.start..v.end];
        }
    };

    /// A document of so many top-level forms.
    pub fn doc(g: *Gen, want: Want, forms: usize) !Doc {
        const roots = try g.a.alloc(Val, forms);
        for (roots) |*r| r.* = try g.val(want);
        return g.lay(roots, .{});
    }
    /// roots as a document. The reader takes it, or the case is dropped.
    pub fn lay(g: *Gen, roots: []Val, layout: Layout) !Doc {
        var out: std.ArrayList(u8) = .empty;
        if (layout.gaps) try out.appendSlice(g.a, g.pick([]const u8, &.{ "", "\n", ";; c0\n", "  ", if (layout.discards) "#_d0\n" else "" }));
        for (roots) |*r| {
            try g.write(&out, r, layout);
            try out.appendSlice(g.a, if (layout.gaps) g.pick([]const u8, &.{ "\n", "\n\n", " ; end\n", "\r\n" }) else "\n");
        }
        try g.note("document", out.items);
        if (sedn.doc.describe(g.a, out.items, g.strict) != null) return error.Discard;
        return .{ .src = out.items, .roots = roots };
    }
    /// A value for a program: its text.
    pub fn value(g: *Gen, want: Want) Allocator.Error![]const u8 {
        return g.textOf(try g.val(want), .{ .gaps = g.once(3) });
    }

    /// v spelled otherwise in ways that read the same: other spellings, lists for
    /// vectors, another order of entries, a prefix written out, other metadata.
    pub fn respell(g: *Gen, v: Val) Allocator.Error!Val {
        var n = v;
        if (v.kind == .atom) {
            n.meta = "";
            for (spellings) |group| for (group) |s| {
                if (mem.eql(u8, s, v.text)) {
                    n.text = g.pick([]const u8, group);
                    return n;
                }
            };
            return n;
        }
        if (g.once(3) and bare(v)) n.meta = "^:other";
        n.kids = try g.a.dupe(Val, v.kids);
        for (n.kids) |*k| k.* = try g.respell(k.*);
        switch (v.kind) {
            .vector, .list => n.kind = g.pick(Kind, &.{ v.kind, .vector, .list }),
            else => g.shuffle(&n),
        }
        if (v.ns) |ns| if (g.once(2)) {
            n.ns = null;
            n.tag = "";
            for (0..n.count()) |i| {
                const k = n.entry(i);
                if (k.kind == .atom and k.tag.len == 0) k.text = try unqualified(g.a, ns, k.text);
            }
        };
        return n;
    }
    /// v written alike but for layout, metadata and the order of entries.
    pub fn reorder(g: *Gen, v: Val) Allocator.Error!Val {
        var n = v;
        if (g.once(3) and v.kind != .atom and bare(v)) n.meta = if (v.meta.len > 0) "" else "^:other";
        n.kids = try g.a.dupe(Val, v.kids);
        for (n.kids) |*k| k.* = try g.reorder(k.*);
        if (v.kind == .map or v.kind == .set) g.shuffle(&n);
        return n;
    }
    /// v with one atom somewhere in it replaced.
    pub fn tweak(g: *Gen, v: Val) Allocator.Error!Val {
        var n = try g.copyOf(v);
        var at = &n;
        while (at.kids.len > 0) at = &at.kids[g.below(at.kids.len)];
        if (at.kind == .atom) {
            at.text = g.pick([]const u8, &atoms);
            at.meta = "";
        } else at.kind = g.pick(Kind, &.{ .vector, .list, .set });
        if (at.kind != .map and at.ns != null) {
            at.ns = null;
            at.tag = "";
        }
        return n;
    }
    pub fn shuffle(g: *Gen, v: *Val) void {
        var i = v.count();
        while (i > 1) {
            i -= 1;
            // Zero leaves the order as it is.
            const j = i - g.below(i + 1);
            const s = v.stride();
            if (i != j) for (0..s) |k| mem.swap(Val, &v.kids[i * s + k], &v.kids[j * s + k]);
        }
    }

    // Places in a document.

    pub const Place = struct {
        /// The segments that lead to it, a space before each.
        path: []const u8 = "",
        node: *Val,
        parent: ?*Val = null,
        /// Which entry of parent it is.
        i: usize = 0,
    };

    pub const Walk = struct {
        /// At least one segment.
        inside: bool = false,
        /// End on a collection.
        coll: bool = false,
        /// Members of sets, and what is in them.
        sets: bool = false,
    };

    /// A place under root, or the case is dropped.
    pub fn place(g: *Gen, root: *Val, walk: Walk) !Place {
        var p: Place = .{ .node = root };
        while (true) {
            const enough = !(walk.inside and p.parent == null) and !(walk.coll and p.node.kind == .atom);
            const end = p.node.kids.len == 0 or (p.node.kind == .set and !walk.sets);
            if (end or (enough and g.below(5) < 2)) return if (enough) p else error.Discard;
            const i = g.below(p.node.count());
            const s = (try g.seg(p.node, i)) orelse return if (enough) p else error.Discard;
            const q = p.node;
            p = .{ .path = try g.fmt("{s} {s}", .{ p.path, s }), .node = q.at(i), .parent = q, .i = i };
        }
    }

    /// The segment that names entry i of v; null when a path cannot name it.
    pub fn seg(g: *Gen, v: *const Val, i: usize) Allocator.Error!?[]const u8 {
        switch (v.kind) {
            .atom => unreachable,
            .vector, .list => return if (g.once(4)) try g.fmt("-{d}", .{v.count() - i}) else try g.fmt("{d}", .{i}),
            // In a set a map names the members that hold its entries.
            .set => return if (v.at(i).kind == .map) null else try g.plain(v.at(i).*),
            .map => {
                const k = v.entry(i);
                const text = try g.plain(k.*);
                return if (v.ns != null and k.kind == .atom and k.tag.len == 0) try unqualified(g.a, v.ns.?, text) else text;
            },
        }
    }

    // Programs.

    const names = [_][]const u8{ "nil?", "some?", "string?", "keyword?", "symbol?", "number?", "integer?", "int?", "float?", "map?", "vector?", "list?", "set?", "coll?", "true?", "false?", "boolean?", "identity" };

    /// A predicate that takes any value.
    pub fn pred(g: *Gen, depth: usize) Allocator.Error![]const u8 {
        const n = g.below(if (depth == 0) 7 else 10);
        return switch (n) {
            4 => g.pick([]const u8, &.{ ":a", ":b", ":db/a" }),
            5 => g.fmt("#{{{s}}}", .{try g.plain(try g.val(.{ .key = true, .depth = 1 }))}),
            6 => g.fmt("{{:a {s}}}", .{g.pick([]const u8, &.{ "1", "2", "nil", "\"a\"" })}),
            7 => g.fmt("(complement {s})", .{try g.pred(depth - 1)}),
            8 => g.fmt("(every-pred {s} {s})", .{ try g.pred(depth - 1), try g.pred(depth - 1) }),
            9 => g.fmt("(some-fn {s} {s})", .{ try g.pred(depth - 1), try g.pred(depth - 1) }),
            else => g.pick([]const u8, &names),
        };
    }

    pub const Lens = struct { text: []const u8, focus: ?*Val };

    /// A lens made for v (null: for anything), with one of the places it may focus.
    pub fn lens(g: *Gen, v: ?*Val, depth: usize) Allocator.Error!Lens {
        const some: ?*Val = if (v) |x| (if (x.kids.len > 0) x.at(g.below(x.count())) else null) else null;
        const first: ?*Val = if (v != null and v.?.kind == .map and v.?.kids.len > 0) v.?.entry(0) else null;
        switch (g.below(if (depth == 0) 11 else 15)) {
            0 => return .{ .text = "it", .focus = v },
            1, 2, 3 => {
                const x = v orelse return .{ .text = "[:a]", .focus = null };
                const p = g.place(x, .{ .sets = true }) catch |e| switch (e) {
                    error.Discard => return .{ .text = "maybe", .focus = v },
                    error.OutOfMemory => return error.OutOfMemory,
                };
                if (g.once(6)) return .{ .text = try g.fmt("(in [{s}] {s})", .{ p.path, try g.value(.{ .depth = 1 }) }), .focus = p.node };
                return .{ .text = try g.fmt("[{s}]", .{p.path}), .focus = p.node };
            },
            4 => return .{ .text = "each", .focus = some },
            5 => return .{ .text = "all-values", .focus = some },
            6 => return .{ .text = "all-keys", .focus = first },
            7 => return .{ .text = try g.fmt("(xth {d})", .{@as(i64, @intCast(g.below(5))) - 1}), .focus = some },
            8 => return .{ .text = try g.fmt("(only {s})", .{try g.pred(1)}), .focus = some },
            9 => return .{ .text = try g.fmt("(conditionally {s})", .{try g.pred(1)}), .focus = v },
            10 => return .{ .text = if (v != null and v.?.kind != .map) "indexed" else "each", .focus = some },
            11 => {
                const key = if (first != null) (try g.seg(v.?, g.below(v.?.count()))).? else ":a";
                return .{ .text = try g.fmt("(select-entries [{s}])", .{key}), .focus = some };
            },
            14 => {
                const x = try g.lens(v, depth - 1);
                const y = try g.lens(v, depth - 1);
                return .{ .text = try g.fmt("(+> {s} {s})", .{ x.text, y.text }), .focus = x.focus };
            },
            else => {
                const x = try g.lens(v, depth - 1);
                const y = try g.lens(x.focus, depth - 1);
                return .{ .text = try g.fmt("(*> {s} {s})", .{ x.text, y.text }), .focus = y.focus };
            },
        }
    }

    /// F ARG... that v mostly takes.
    pub fn call(g: *Gen, v: ?*const Val) Allocator.Error![]const u8 {
        const small: Want = .{ .depth = 1 };
        const key: Want = .{ .key = true, .depth = 1 };
        const kind: Kind = if (v == null or g.once(8)) g.pick(Kind, &.{ .map, .vector, .set, .atom }) else v.?.kind;
        const n = g.below(12);
        switch (n) {
            9 => return "count",
            10 => return "sort",
            11 => return g.pick([]const u8, &.{ "first", "last", "identity", "str", "not" }),
            else => {},
        }
        const old = if (v != null and v.?.kind == kind and v.?.kids.len > 0) try g.seg(v.?, g.below(v.?.count())) else null;
        return switch (kind) {
            .map => switch (n) {
                0, 1 => g.fmt("assoc {s} {s}", .{ try g.value(key), try g.value(small) }),
                2 => g.fmt("assoc {s} {s}", .{ old orelse ":a", try g.value(small) }),
                3 => g.fmt("dissoc {s}", .{old orelse ":a"}),
                4 => g.fmt("merge {{{s} {s}}}", .{ try g.value(key), try g.value(small) }),
                5 => g.fmt("conj [{s} {s}]", .{ try g.value(key), try g.value(small) }),
                6 => g.fmt("into {{{s} {s}}}", .{ old orelse ":a", try g.value(small) }),
                7 => "keys",
                else => "vals",
            },
            .vector, .list, .set => switch (n) {
                0, 1, 2 => g.fmt("conj {s}", .{try g.value(if (kind == .set) key else small)}),
                3, 4 => g.fmt("into [{s} {s}]", .{ try g.value(key), try g.value(key) }),
                5, 6 => if (kind == .set) g.fmt("conj {s}", .{old orelse "1"}) else g.fmt("assoc {s} {s}", .{ old orelse "0", try g.value(small) }),
                else => g.fmt("dissoc {s}", .{old orelse "0"}),
            },
            .atom => switch (n) {
                0, 1 => "inc",
                2 => "dec",
                3 => "+ 2",
                4 => "* 3",
                5, 6 => g.fmt("str {s}", .{try g.value(small)}),
                else => "identity",
            },
        };
    }

    /// An op made for the document root is in. Selects nothing: the document is the output.
    pub fn op(g: *Gen, root: *Val) ![]const u8 {
        const sub: Want = .{ .depth = 2 };
        const n = g.below(12);
        if (n >= 7) {
            const l = try g.lens(root, 2);
            return switch (n) {
                7, 8 => g.fmt("(update {s} {s})", .{ l.text, try g.call(l.focus) }),
                9, 10 => g.fmt("(update {s} (put {s}))", .{ l.text, try g.value(sub) }),
                else => g.fmt("(delete {s})", .{l.text}),
            };
        }
        const p = try g.place(root, .{ .inside = n == 0 or n == 3, .sets = n == 3 });
        return switch (n) {
            0, 1 => g.fmt("(assoc-in [{s}] {s})", .{ p.path, try g.value(sub) }),
            2 => g.fmt("(assoc-in [{s} {s}] {s})", .{ p.path, if (p.node.kind == .vector or p.node.kind == .list) try g.fmt("{d}", .{p.node.count()}) else try g.value(.{ .key = true, .depth = 1 }), try g.value(sub) }),
            3 => g.fmt("(dissoc-in [{s}])", .{p.path}),
            4 => g.fmt("(update-in [{s} {s}] {s})", .{ p.path, g.pick([]const u8, &.{ "*", "{:a 1}", "* *" }), try g.call(null) }),
            else => g.fmt("(update-in [{s}] {s})", .{ p.path, try g.call(p.node) }),
        };
    }

    // Runs.

    pub const Ran = union(enum) {
        out: []const u8,
        /// The message of a program that failed.
        fail: []const u8,
    };

    pub fn run(g: *Gen, program: []const u8, src: []const u8) !Ran {
        var e: Engine = .{ .a = g.a };
        const out = e.runText(program, src) catch |err| switch (err) {
            error.Fail => return .{ .fail = e.msg },
            error.Syntax => return g.no("a syntax error from {s}\non {s}", .{ program, src }),
            error.OutOfMemory => return error.OutOfMemory,
        };
        return .{ .out = out };
    }
    /// The output of a program that must not fail.
    pub fn done(g: *Gen, program: []const u8, src: []const u8) ![]const u8 {
        return switch (try g.run(program, src)) {
            .out => |s| s,
            .fail => |msg| g.no("it failed: {s}\nprogram {s}\non {s}", .{ msg, program, src }),
        };
    }
    /// The output, or the case is dropped.
    pub fn maybe(g: *Gen, program: []const u8, src: []const u8) ![]const u8 {
        return switch (try g.run(program, src)) {
            .out => |s| s,
            .fail => error.Discard,
        };
    }
    /// Both gave the same output, or both failed.
    pub fn alike(g: *Gen, what: []const u8, want: Ran, got: Ran) !void {
        if (want == .fail and got == .fail) return;
        const w = if (want == .fail) try g.fmt("failure: {s}", .{want.fail}) else want.out;
        const f = if (got == .fail) try g.fmt("failure: {s}", .{got.fail}) else got.out;
        try g.eq(what, w, f);
    }

    /// The texts of the tokens of all parts, one a line.
    pub fn tokens(g: *Gen, parts: []const []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (parts) |text| {
            const t = try Tape.build(g.a, text);
            for (t.tags, t.starts, t.ends) |tag, s, e| if (tag != .eof) try out.print(g.a, "{s}\n", .{text[s..e]});
        }
        return out.items;
    }
    /// The names of the comments the generator laid out, in order.
    pub fn comments(g: *Gen, parts: []const []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (parts) |text| {
            const t = try Tape.build(g.a, text);
            var prev: usize = 0;
            for (t.starts, t.ends) |s, e| {
                var it = mem.splitScalar(u8, text[prev..s], '\n');
                while (it.next()) |line| if (mem.findScalar(u8, line, ';')) |k| try out.append(g.a, mem.trim(u8, line[k..], "; \r"));
                prev = e;
            }
        }
        return out.items;
    }
};

/// Whether v has no tag: a #:ns is none.
fn bare(v: Val) bool {
    return v.tag.len == 0 or v.ns != null;
}

/// A key of a #:ns map as it reads outside it, by its text.
fn unqualified(a: Allocator, ns: []const u8, text: []const u8) Allocator.Error![]const u8 {
    const kw = text[0] == ':';
    if (!kw) {
        if (!std.ascii.isAlphabetic(text[0]) and text[0] != '_' and !mem.eql(u8, text, "-")) return text;
        for ([_][]const u8{ "nil", "true", "false" }) |x| if (mem.eql(u8, text, x)) return text;
    }
    const colon: []const u8 = if (kw) ":" else "";
    const name = text[colon.len..];
    if (mem.startsWith(u8, name, "_/")) return mem.concat(a, u8, &.{ colon, name[2..] });
    if (mem.findScalar(u8, name, '/') != null) return text;
    return mem.concat(a, u8, &.{ colon, ns, "/", name });
}

/// The same for what meaning gives: "k" and a name, or "y" and a name.
fn qualify(a: Allocator, ns: []const u8, m: []const u8) Allocator.Error![]const u8 {
    if (m[0] != 'k' and m[0] != 'y') return m;
    if (mem.startsWith(u8, m[1..], "_/")) return mem.concat(a, u8, &.{ m[0..1], m[3..] });
    if (mem.findScalar(u8, m, '/') != null) return m;
    return mem.concat(a, u8, &.{ m[0..1], ns, "/", m[1..] });
}

pub const Meaning = struct {
    /// Equal for two texts when Clojure's = holds for what they read as.
    text: []const u8,
    /// A key or member that a map or a set holds twice.
    twice: ?[]const u8 = null,
    forms: usize = 0,

    pub fn eql(m: Meaning, n: Meaning) bool {
        return mem.eql(u8, m.text, n.text);
    }
    /// Holds something that equals nothing, itself included.
    pub fn odd(m: Meaning) bool {
        return mem.findScalar(u8, m.text, NOTHING) != null;
    }
};

const NOTHING = '\x01';

/// What clz-reader's parser reads in text; null when it reads nothing.
pub fn meaning(a: Allocator, text: []const u8) Allocator.Error!?Meaning {
    var p = reader.parser.Parser.init(a, text, .{ .dialect = .source, .read_cond = .preserve, .read_eval = .pass, .borrow_source = true }) catch return null;
    const tree = p.parseAllAst() catch return null;
    var r: Reading = .{ .a = a, .tree = &tree, .src = text };
    var out: std.ArrayList(u8) = .empty;
    for (tree.roots(), 0..) |id, i| {
        if (i > 0) try out.append(a, '\n');
        try out.appendSlice(a, try r.of(id));
    }
    return .{ .text = out.items, .twice = r.twice, .forms = tree.roots().len };
}

const Reading = struct {
    a: Allocator,
    tree: *const reader.ast.Ast,
    src: []const u8,
    twice: ?[]const u8 = null,
    /// Under a tag Clojure compares with Java's equals, but looks keys and members up with =.
    under: enum { nothing, tag, key_under_tag } = .nothing,

    fn put(r: *Reading, comptime f: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(r.a, f, args);
    }

    fn of(r: *Reading, id: reader.ast.NodeId) Allocator.Error![]const u8 {
        const t = r.tree;
        const n = t.node(id);
        switch (n.tag) {
            .nil => return "nil",
            .boolean => return if (t.booleanValue(id)) "true" else "false",
            .integer => return r.put("i{d}", .{t.integerValue(id)}),
            .big_int => {
                const s = mem.trimStart(u8, t.bigIntValue(id), "+");
                return r.put("{s}{s}", .{ if (r.under == .tag) "big" else "i", if (mem.eql(u8, s, "-0")) "0" else s });
            },
            .ratio => return r.put("r{d}:{d}", .{ t.ratioValue(id).numerator, t.ratioValue(id).denominator }),
            .big_decimal => return r.decimal(t.bigDecimalValue(id)),
            .float => {
                const f = t.floatValue(id);
                if (std.math.isNan(f)) return if (r.under != .nothing) "fnan" else "\x01nan";
                return r.put("f{d}", .{if (f == 0 and r.under != .tag) 0 else f});
            },
            .character => return r.put("c{d}", .{t.characterValue(id)}),
            .string => return r.put("s{s}", .{t.stringValue(id)}),
            .symbol => return r.put("y{s}", .{t.symbolName(id)}),
            .keyword => return r.put("k{s}", .{mem.trimStart(u8, t.keywordValue(id), ":")}),
            .meta => return r.of(t.children(id)[1]),
            .tagged_literal => {
                const was = r.under;
                defer r.under = was;
                r.under = .tag;
                return r.put("#{s} {s}", .{ t.symbolName(t.children(id)[0]), try r.of(t.children(id)[1]) });
            },
            .namespaced_map => {
                const spec = t.symbolName(t.children(id)[0]);
                return r.coll(t.children(id)[1], if (mem.startsWith(u8, spec, "::")) null else mem.trimStart(u8, spec, ":"));
            },
            .list, .vector, .map, .set => return r.coll(id, null),
            .quote, .syntax_quote, .unquote, .unquote_splicing, .deref, .var_quote => return r.put("\x01{t} {s}", .{ n.tag, try r.of(t.children(id)[0]) }),
            else => return r.put("\x01{s}", .{r.src[n.span.start..n.span.end]}),
        }
    }

    /// A decimal as an integer without zeros at its end, times a power of ten.
    fn decimal(r: *Reading, text: []const u8) Allocator.Error![]const u8 {
        var it = mem.splitAny(u8, text, "eE");
        const mantissa = it.first();
        var power = std.fmt.parseInt(i64, it.next() orelse "0", 10) catch return r.put("m{s}", .{text});
        var digits: std.ArrayList(u8) = .empty;
        var past = false;
        const e = power;
        const places = if (mem.findScalar(u8, mantissa, '.')) |dot| mantissa.len - dot - 1 else 0;
        const scale = if (r.under == .tag) try r.put("s{d}", .{@as(i64, @intCast(places)) - e}) else "";
        for (mantissa) |ch| if (ch == '.') {
            past = true;
        } else if (ch != '+' and ch != '-') {
            if (ch != '0' or digits.items.len > 0) try digits.append(r.a, ch);
            power -= @intFromBool(past);
        };
        while (digits.items.len > 0 and digits.items[digits.items.len - 1] == '0') : (power += 1) _ = digits.pop();
        if (digits.items.len == 0) return r.put("m0{s}", .{scale});
        return r.put("m{s}{s}e{d}{s}", .{ if (mantissa[0] == '-') "-" else "", digits.items, power, scale });
    }

    fn coll(r: *Reading, id: reader.ast.NodeId, ns: ?[]const u8) Allocator.Error![]const u8 {
        const tag = r.tree.node(id).tag;
        const kids = r.tree.children(id);
        const keyed = tag == .map or tag == .set;
        var parts: std.ArrayList([]const u8) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var i: usize = 0;
        while (i < kids.len) : (i += if (tag == .map) 2 else 1) {
            const was = r.under;
            if (keyed and was == .tag) r.under = .key_under_tag;
            var k = try r.of(kids[i]);
            if (ns) |x| k = try qualify(r.a, x, k);
            // The keys and members of one literal are compared with =, under a tag too.
            r.under = .nothing;
            const apart = keyed and was != .nothing;
            var own = if (apart) try r.of(kids[i]) else k;
            r.under = was;
            if (apart) if (ns) |x| {
                own = try qualify(r.a, x, own);
            };
            if (keyed and (try seen.getOrPut(r.a, own)).found_existing and mem.findScalar(u8, own, NOTHING) == null) {
                const span = r.tree.node(kids[i]).span;
                r.twice = r.src[span.start..span.end];
            }
            try parts.append(r.a, if (tag == .map) try r.put("{d}:{s}{s}", .{ k.len, k, try r.of(kids[i + 1]) }) else k);
        }
        if (keyed) mem.sort([]const u8, parts.items, {}, less);
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(r.a, switch (tag) {
            .map => "{",
            .set => "#{",
            else => "(",
        });
        for (parts.items) |x| try out.print(r.a, "{d}:{s}", .{ x.len, x });
        try out.append(r.a, ')');
        return out.items;
    }

    fn less(_: void, x: []const u8, y: []const u8) bool {
        return mem.lessThan(u8, x, y);
    }
};

// Running a law.

pub const Law = fn (*Gen) anyerror!void;

fn setting(name: [*:0]const u8, default: u64) !u64 {
    const text = mem.span(c.getenv(name) orelse return default);
    return std.fmt.parseInt(u64, text, 10) catch {
        std.debug.print("{s}={s} is not a number\n", .{ name, text });
        return error.BadSetting;
    };
}

/// What is printed when the process dies in a case, or a case does not end.
const crash = struct {
    var law: []const u8 = "";
    var seed: u64 = 0;
    var notes: []const Note = &.{};
    var dying = false;

    fn set(n: []const Note) void {
        notes = n;
    }
    fn arm() void {
        const act: std.posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
        std.posix.sigaction(.ABRT, &act, null);
        std.posix.sigaction(.ALRM, &act, null);
    }
    fn say(s: []const u8) void {
        _ = c.write(2, s.ptr, s.len);
    }
    fn onSignal(sig: std.posix.SIG) callconv(.c) void {
        if (dying) return;
        dying = true;
        say(if (sig == .ALRM) "\nno end of a case of: " else "\ndied in a case of: ");
        say(law);
        for (notes) |n| {
            say("\n--- ");
            say(n.name);
            say("\n");
            say(n.text);
        }
        var buf: [32]u8 = undefined;
        say("\n--- the case again: SEDN_PROP_ITERATIONS=1 SEDN_PROP_SEED=");
        say(std.fmt.bufPrint(&buf, "{d}\n", .{seed}) catch "?\n");
        if (sig == .ALRM) std.process.abort();
    }
};

/// Runs law on the iterations asked for, times part in 100: less than 100 for a slow
/// law. A case it drops (error.Discard) does not count, and too many of those fail,
/// since a law that is hardly ever tried says nothing.
pub fn check(where: std.builtin.SourceLocation, comptime law: Law, part: u64) !void {
    const seed = try setting("SEDN_PROP_SEED", SEED);
    const wanted = @max(1, try setting("SEDN_PROP_ITERATIONS", ITERATIONS) * part / 100);
    const name = where.fn_name;
    crash.law = name;
    crash.arm();
    defer _ = c.alarm(0);
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    var draws: std.ArrayList(u32) = .empty;
    defer draws.deinit(std.heap.page_allocator);
    var tried: u64 = 0;
    var held: u64 = 0;
    while (held < wanted) : (tried += 1) {
        if (tried >= 20 * wanted) {
            // One iteration is a case to see again: it may be a dropped one.
            if (wanted == 1) return;
            std.debug.print("{s}: {d} of {d} cases dropped\n", .{ name, tried - held, tried });
            return error.TooFewCases;
        }
        crash.seed = seed +% tried;
        crash.set(&.{});
        _ = c.alarm(PATIENCE);
        _ = arena.reset(.retain_capacity);
        draws.clearRetainingCapacity();
        var prng: std.Random.DefaultPrng = .init(seed +% tried);
        var g: Gen = .{ .a = arena.allocator(), .rng = prng.random(), .draws = &draws };
        if (law(&g)) |_| {
            held += 1;
        } else |err| if (err != error.Discard) {
            try shrink(name, law, seed +% tried, err, &arena, &draws);
            return error.Falsified;
        }
    }
    if (c.getenv("SEDN_PROP_STATS") != null) std.debug.print("{s}: {d} cases, {d} dropped\n", .{ name, held, tried - held });
}

/// text with its control characters, but for line ends, spelled out.
fn visible(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |ch| if (ch < ' ' and ch != '\n') try out.print(a, "<{x:0>2}>", .{ch}) else try out.append(a, ch);
    return out.items;
}

/// Whether law breaks with err on the choices in replay.
fn again(comptime law: Law, arena: *std.heap.ArenaAllocator, replay: []const u32, draws: *std.ArrayList(u32), g: *Gen, err: anyerror) bool {
    crash.set(&.{});
    _ = arena.reset(.retain_capacity);
    draws.clearRetainingCapacity();
    _ = c.alarm(PATIENCE);
    g.* = .{ .a = arena.allocator(), .rng = null, .replay = replay, .draws = draws };
    return if (law(g)) |_| false else |e| e == err;
}

fn now() c.time_t {
    var t: c.timespec = undefined;
    _ = c.clock_gettime(.MONOTONIC, &t);
    return t.sec;
}

/// Looks for the shortest and smallest choices that still break the law in the same
/// way, and prints what they make.
fn shrink(name: []const u8, comptime law: Law, seed: u64, err: anyerror, arena: *std.heap.ArenaAllocator, draws: *std.ArrayList(u32)) !void {
    const gpa = std.heap.page_allocator;
    var best: std.ArrayList(u32) = .empty;
    defer best.deinit(gpa);
    try best.appendSlice(gpa, draws.items);
    var next: std.ArrayList(u32) = .empty;
    defer next.deinit(gpa);
    var g: Gen = undefined;
    var runs: usize = 0;
    const end = now() + SHRINK_SECONDS;
    var better = true;
    while (better and runs < SHRINKS and now() < end) {
        better = false;
        var width: usize = 32;
        while (width > 0) : (width /= 2) {
            var i: usize = 0;
            while (i + width <= best.items.len and runs < SHRINKS and now() < end) {
                next.clearRetainingCapacity();
                try next.appendSlice(gpa, best.items[0..i]);
                try next.appendSlice(gpa, best.items[i + width ..]);
                runs += 1;
                if (again(law, arena, next.items, draws, &g, err) and draws.items.len < best.items.len) {
                    best.clearRetainingCapacity();
                    try best.appendSlice(gpa, draws.items);
                    better = true;
                } else i += 1;
            }
        }
        var i: usize = 0;
        while (i < best.items.len and runs < SHRINKS and now() < end) : (i += 1) {
            var low: u32 = 0;
            while (i < best.items.len and low < best.items[i] and runs < SHRINKS and now() < end) {
                next.clearRetainingCapacity();
                try next.appendSlice(gpa, best.items);
                next.items[i] = low;
                runs += 1;
                if (again(law, arena, next.items, draws, &g, err) and draws.items.len <= best.items.len) {
                    best.clearRetainingCapacity();
                    try best.appendSlice(gpa, draws.items);
                    better = true;
                    break;
                }
                low += @max(1, (best.items[i] - low) / 2);
            }
        }
    }
    _ = again(law, arena, best.items, draws, &g, err);
    std.debug.print("\n{s}\ndoes not hold, {t}: {s}\n", .{ name, err, try visible(g.a, g.why) });
    for (g.notes.items) |n| std.debug.print("--- {s}\n{s}\n", .{ n.name, try visible(g.a, n.text) });
    std.debug.print("--- made smaller in {d} runs; the case itself: SEDN_PROP_ITERATIONS=1 SEDN_PROP_SEED={d} zig build test\n", .{ runs, seed });
}
