//! Laws sedn's code must obey, tried on random documents, programs and bytes. Each
//! compares the code with itself or with clz-reader's parser: test/ and
//! engine_test.zig hold the examples. property_gen.zig makes the input and prints
//! the seed and the smallest input when a law does not hold.
const std = @import("std");
const sedn = @import("sedn");
const reader = @import("clz_reader");
const gen = @import("property_gen.zig");
const mem = std.mem;
const Gen = gen.Gen;
const Val = gen.Val;
const Engine = sedn.engine.Engine;
const hook = sedn.hook;

fn isSpace(ch: u8) bool {
    return mem.findScalar(u8, " \t\r\n,", ch) != null;
}

/// out is src with mid for its bytes from..to. A space may stand on a side of mid
/// where src had nothing between two forms.
fn spliced(g: *Gen, what: []const u8, src: []const u8, from: usize, to: usize, mid: []const u8, out: []const u8) !void {
    const left = from > 0 and !isSpace(src[from - 1]);
    const right = to < src.len and !isSpace(src[to]);
    for ([_][2][]const u8{ .{ "", "" }, .{ " ", "" }, .{ "", " " }, .{ " ", " " } }) |s| {
        if ((s[0].len > 0 and !left) or (s[1].len > 0 and !right)) continue;
        if (mem.eql(u8, out, try mem.concat(g.a, u8, &.{ src[0..from], s[0], mid, s[1], src[to..] }))) return;
    }
    try g.eq(what, try mem.concat(g.a, u8, &.{ src[0..from], mid, src[to..] }), out);
}

/// What is between the start of the line and i.
fn lineStart(text: []const u8, i: usize) []const u8 {
    return text[if (mem.findScalarLast(u8, text[0..i], '\n')) |k| k + 1 else 0..i];
}

fn joined(g: *Gen, names: []const []const u8) ![]const u8 {
    return mem.join(g.a, "\n", names);
}

test "property: an op that changes nothing leaves every byte" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const d = try g.doc(.{ .coll = true }, 1 + g.below(3));
            const l = try g.lens(d.root(), 2);
            const p = try g.place(d.root(), .{});
            const program = switch (g.below(6)) {
                0, 1 => try g.fmt("(update {s} identity)", .{l.text}),
                2 => try g.fmt("(update (*> {s} nothing) (put 0))", .{l.text}),
                3 => try g.fmt("(delete (*> {s} (conditionally #{{:zz}})))", .{l.text}),
                4 => try g.fmt("(update-in [{s} * *] identity)", .{p.path}),
                else => try g.fmt("(update [{s} :zz] (put 0)) (delete [{s} :zz])", .{ p.path, p.path }),
            };
            try g.note("program", program);
            try g.eq("a byte changed", d.src, try g.maybe(program, d.src));
        }
    }.law, 100);
}

test "property: a value set in place takes the bytes of the old one and reads back" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const d = try g.doc(.{ .coll = true }, 1);
            const p = try g.place(d.root(), .{ .inside = true });
            const v = try g.value(.{ .depth = 2 });
            try g.note("path", p.path);
            try g.note("value", v);
            try g.eq("get-in is not the text at the path", try g.fmt("{s}\n", .{d.text(p.node)}), try g.done(try g.fmt("(get-in [{s}])", .{p.path}), d.src));
            const out = try g.done(try g.fmt("(assoc-in [{s}] {s})", .{ p.path, v }), d.src);
            try spliced(g, "assoc-in", d.src, p.node.start, p.node.end, v, out);
            try g.eq("get-in after assoc-in", try g.fmt("{s}\n", .{v}), try g.done(try g.fmt("(get-in [{s}])", .{p.path}), out));
            try g.eq("put is not assoc-in", out, try g.done(try g.fmt("(update [{s}] (put {s}))", .{ p.path, v }), d.src));
        }
    }.law, 100);
}

test "property: a new entry is added after the last one, in its column, and moves nothing" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const d = try g.doc(.{ .coll = true }, 1);
            const p = try g.place(d.root(), .{ .coll = true });
            const c = p.node;
            if (c.kind == .set or c.ns != null) return error.Discard;
            const k = try g.val(.{ .key = true, .depth = 1 });
            if (c.kind == .map and try g.has(c, k)) return error.Discard;
            const key = if (c.kind == .map) try g.plain(k) else "";
            const v = try g.value(.{ .depth = 1 });
            const seg = if (c.kind == .map) key else try g.fmt("{d}", .{c.count()});
            const program = try g.fmt("(assoc-in [{s} {s}] {s})", .{ p.path, seg, v });
            try g.note("program", program);
            const out = try g.done(program, d.src);
            const before = d.src[0..c.close];
            try g.eq("tokens", try g.tokens(&.{ before, key, v, d.src[c.close..] }), try g.tokens(&.{out}));
            try g.eq("comments", try joined(g, try g.comments(&.{ before, v, d.src[c.close..] })), try joined(g, try g.comments(&.{out})));
            const kept = if (c.kids.len > 0) c.kids[c.kids.len - 1].end else c.open;
            if (!mem.startsWith(u8, out, d.src[0..kept])) return g.no("text before the entry changed: {s}", .{out});
            if (!mem.endsWith(u8, out, d.src[c.close..])) return g.no("text after the entry changed: {s}", .{out});
            if (c.count() == 0) return;
            const line = lineStart(d.src, c.entry(c.count() - 1).start);
            const t = try gen.Tape.build(g.a, out);
            const new = lineStart(out, t.starts[(try gen.Tape.build(g.a, before)).len() - 1]);
            if (c.count() > 1) {
                if (line.len == 0 or mem.trim(u8, line, " \t").len > 0) return;
                return g.eq("the new entry is not under the last one", line, new);
            }
            // One entry right after the bracket: a line below, the new one is in its column.
            if (mem.trim(u8, d.src[c.open..c.entry(0).start], " ,").len > 0 or mem.trim(u8, new, " \t").len > 0) return;
            if (try std.unicode.utf8CountCodepoints(line) != new.len) return g.no("not in the column of the first entry: {s}", .{out});
        }
    }.law, 100);
}

test "property: an entry added or renamed is found by its key, in a #:ns map too" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const roots = try g.a.alloc(Val, 1);
            roots[0] = if (g.once(2)) try g.nsMap(.{ .depth = 1 }) else try g.valOf(.map, .{ .depth = 2 });
            const d = try g.lay(roots, .{});
            const m = d.root();
            const k = try g.val(.{ .key = true, .depth = 1 });
            if ((try gen.meaning(g.a, d.src)).?.twice != null or try g.has(m, k)) return error.Discard;
            const key = try g.textOf(k, .{ .gaps = false });
            try g.note("key", key);
            const added = try g.fmt("(assoc-in [{s}] :z/new)", .{key});
            const renamed = if (m.count() > 0) try g.fmt("(update (*> (select-entries [{s}]) [0]) (put {s}))", .{ (try g.seg(m, 0)).?, key }) else added;
            for ([_][]const u8{ added, renamed }, 0..) |program, i| {
                const out = switch (try g.run(program, d.src)) {
                    .out => |s| s,
                    .fail => |msg| if (m.ns != null and mem.find(u8, msg, "cannot be written as a key") != null) continue else return g.no("{s}: {s}", .{ program, msg }),
                };
                const want = if (i == 0 or m.count() == 0) ":z/new" else d.text(m.at(0));
                try g.eq(program, try g.fmt("{s}\n", .{want}), try g.done(try g.fmt("(get-in [{s}])", .{key}), out));
                const n = m.count() + @intFromBool(i == 0 or m.count() == 0);
                try g.eq("entries", try g.fmt("{d}", .{n}), mem.trim(u8, try g.done("(count)", try g.done("(get-in [])", out)), "\n"));
            }
        }
    }.law, 100);
}

test "property: a removed entry takes its tokens and at most the comment that ends its line" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const d = try g.doc(.{ .coll = true }, 1);
            const p = try g.place(d.root(), .{ .inside = true });
            const q = p.parent.?;
            const from = q.entry(p.i).start;
            const rest = d.src[p.node.end..];
            const program = try g.fmt("(dissoc-in [{s}])", .{p.path});
            try g.note("program", program);
            const out = try g.done(program, d.src);
            try g.eq("delete is not dissoc-in", out, try g.done(try g.fmt("(delete [{s}])", .{p.path}), d.src));
            try g.eq("tokens", try g.tokens(&.{ d.src[0..from], rest }), try g.tokens(&.{out}));
            const kept = if (p.i > 0) q.at(p.i - 1).end else q.open;
            if (!mem.startsWith(u8, out, d.src[0..kept])) return g.no("text before the entry changed: {s}", .{out});
            const tail = d.src[if (p.i + 1 < q.count()) q.entry(p.i + 1).start else q.close..];
            if (!mem.endsWith(u8, out, tail)) return g.no("text after the entry changed: {s}", .{out});
            const before = try joined(g, try g.comments(&.{d.src[0..from]}));
            const after = try g.comments(&.{rest});
            const got = try joined(g, try g.comments(&.{out}));
            const gap = rest[0..(try gen.Tape.build(g.a, rest)).starts[0]];
            const own = mem.findScalar(u8, gap[0 .. mem.findScalar(u8, gap, '\n') orelse gap.len], ';') != null;
            const sep: []const u8 = if (before.len > 0) "\n" else "";
            if (own) {
                const less = try joined(g, after[1..]);
                if (mem.eql(u8, got, try mem.concat(g.a, u8, &.{ before, if (less.len > 0) sep else "", less }))) return;
            }
            try g.eq("comments", try mem.concat(g.a, u8, &.{ before, if (after.len > 0) sep else "", try joined(g, after) }), got);
        }
    }.law, 100);
}

test "property: a delete of many entries is one delete after another from the last" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const d = try g.doc(.{ .coll = true }, 1);
            const p = try g.place(d.root(), .{ .coll = true });
            var lens: std.ArrayList(u8) = .empty;
            var singly: std.ArrayList(u8) = .empty;
            var i = p.node.count();
            while (i > 0) {
                i -= 1;
                if (g.once(3)) continue;
                const text = if (p.node.kind == .map) (try g.seg(p.node, i)).? else try g.fmt("{d}", .{i});
                const one = if (p.node.kind == .map) try g.fmt("(select-entries [{s}])", .{text}) else try g.fmt("(xth {s})", .{text});
                // In any order: what a path names is found before anything goes.
                for (0..if (g.once(5)) 2 else 1) |_| {
                    if (g.once(2)) try lens.insertSlice(g.a, 0, one) else try lens.appendSlice(g.a, one);
                }
                try singly.print(g.a, "(delete (*> [{s}] {s}))", .{ p.path, one });
            }
            if (singly.items.len == 0) return error.Discard;
            const program = try g.fmt("(delete (*> [{s}] (+> {s})))", .{ p.path, lens.items });
            try g.note("program", program);
            try g.eq("not what one after another leaves", try g.done(singly.items, d.src), try g.done(program, d.src));
        }
    }.law, 100);
}

test "property: a delete by predicate leaves the elements it does not hold for" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const d = try g.doc(.{ .coll = true }, 1);
            const p = try g.place(d.root(), .{ .coll = true });
            const pred = try g.pred(2);
            const program = try g.fmt("(delete (*> [{s}] (only {s})))", .{ p.path, pred });
            try g.note("program", program);
            const out = try g.done(program, d.src);
            const others = try g.done(try g.fmt("(view (*> [{s}] (only (complement {s}))))", .{ p.path, pred }), d.src);
            try g.eq("what is left", others, try g.done(try g.fmt("(view (*> [{s}] each))", .{p.path}), out));
            try g.eq("a second time", out, try g.done(program, out));
        }
    }.law, 100);
}

test "property: keys and members are one exactly when the reader reads them as equal" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const x = if (g.once(4)) try g.nsMap(.{ .key = true, .depth = 1 }) else try g.val(.{ .key = true, .depth = 2 });
            var y = if (g.once(5)) try g.val(.{ .key = true, .depth = 1 }) else try g.respell(x);
            if (g.once(3)) y = try g.tweak(y);
            const tx = try g.textOf(x, .{});
            const ty = try g.textOf(y, .{});
            try g.note("one", tx);
            try g.note("other", ty);
            const mx = (try gen.meaning(g.a, tx)) orelse return error.Discard;
            const my = (try gen.meaning(g.a, ty)) orelse return error.Discard;
            // Tweaked, it may hold a member twice.
            if (mx.twice != null or my.twice != null) return error.Discard;
            const equal = mx.eql(my);
            const count: []const u8 = if (equal) "1" else "2";
            const set = try g.fmt("#{{{s}\n}}", .{tx});
            try g.eq("conj onto a set", count, try g.done(try g.fmt("(conj {s}\n) (count)", .{ty}), set));
            try g.eq("conj of many", if (equal) "9" else "10", try g.done(try g.fmt("(conj :z/a :z/b :z/c :z/d :z/e :z/f :z/g :z/h {s}\n) (count)", .{ty}), set));
            try g.eq("a member written through a lens", count, try g.done(try g.fmt("(update [:z/z] (put {s}\n)) (count)", .{ty}), try g.fmt("#{{:z/z {s}\n}}", .{tx})));
            const map = try g.fmt("{{{s}\n 1}}", .{tx});
            for ([_][]const u8{ "(assoc {s}\n 2) (count)", "(assoc-in [{s}\n] 2) (count)" }) |form| {
                const program = try mem.replaceOwned(u8, g.a, form, "{s}", ty);
                switch (try g.run(program, map)) {
                    .out => |n| try g.eq(program, count, n),
                    .fail => |msg| if (!equal) return g.no("refused as a key: {s}", .{msg}),
                }
            }
            const rename = try g.fmt("(update (*> (select-entries [:z/z]) [0]) (put {s}\n))", .{ty});
            const renamed = try g.run(rename, try g.fmt("{{:z/z 0 {s}\n 1}}", .{tx}));
            if ((renamed == .fail) != equal) return g.no("a key renamed to the other: failure {}, equal {}", .{ renamed == .fail, equal });
            const literal = try g.run(try g.fmt("(assoc-in [] #{{{s}\n{s}\n}})", .{ tx, ty }), "0");
            if ((literal == .fail) != equal) return g.no("both in a set of the program: failure {}, equal {}", .{ literal == .fail, equal });
        }
    }.law, 60);
}

test "property: a path finds a key written alike in any order, and no key that reads otherwise" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const roots = try g.a.alloc(Val, 1);
            roots[0] = try g.valOf(.map, .{ .depth = 3 });
            const d = try g.lay(roots, .{});
            const m = d.root();
            if (m.count() == 0) return error.Discard;
            const i = g.below(m.count());
            const k = m.entry(i);
            const path = if (k.kind == .atom) (try g.seg(m, i)).? else try g.textOf(try g.reorder(k.*), .{});
            try g.note("path", path);
            try g.eq("get-in", try g.fmt("{s}\n", .{d.text(m.at(i))}), try g.done(try g.fmt("(get-in [{s}\n])", .{path}), d.src));
            const other = try g.tweak(k.*);
            if (try g.has(m, other)) return;
            const text = try g.textOf(other, .{});
            // A program may not hold a key twice itself.
            if ((try gen.meaning(g.a, text)).?.twice != null) return;
            try g.note("other", text);
            try g.eq("get-in of a key that is not there", "", try g.done(try g.fmt("(get-in [{s}\n])", .{text}), d.src));
        }
    }.law, 100);
}

test "property: what a program writes is valid EDN with no key or member twice" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const d = try g.doc(.{ .coll = true }, 1 + g.below(2));
            var program: std.ArrayList(u8) = .empty;
            for (0..1 + g.below(3)) |_| try program.appendSlice(g.a, try g.op(d.root()));
            try g.note("program", program.items);
            const out = try g.maybe(program.items, d.src);
            if (sedn.doc.describe(g.a, out, true)) |why| return g.no("{s}\nin {s}", .{ why, out });
            if ((try gen.meaning(g.a, out)).?.twice) |k| return g.no("{s} is there twice\nin {s}", .{ k, out });
        }
    }.law, 200);
}

test "property: two ops are the second on the output of the first" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const d = try g.doc(.{ .coll = true }, 1);
            var first = try g.op(d.root());
            var second = try g.op(d.root());
            if (g.once(6)) {
                // A value the first op wrote into, twice: a write to one is none to the other.
                const p = try g.place(d.root(), .{ .inside = true, .coll = true });
                first = try g.fmt("(update-in [{s}] {s}\n) (view (+> it it))", .{ p.path, try g.call(p.node) });
                second = try g.fmt("(update [{s}] {s}\n)", .{ p.path, try g.call(p.node) });
            } else if (g.once(3)) {
                // The second op on what a view gives, some of it twice.
                const l = try g.lens(d.root(), 1);
                const m = try g.lens(l.focus, 1);
                first = try g.fmt("{s} (view (+> {s} it {s}))", .{ first, l.text, l.text });
                second = try g.fmt("(update {s} {s}\n)", .{ m.text, try g.call(m.focus) });
            }
            try g.note("first", first);
            try g.note("second", second);
            const between = try g.maybe(first, d.src);
            const m = (try gen.meaning(g.a, between)) orelse return error.Discard;
            // A form that is gone is gone for the ops after it; a text without one is a new document.
            if (m.forms == 0) return error.Discard;
            try g.note("between", between);
            const want = try g.run(second, between);
            const got = try g.run(try g.fmt("{s} {s}", .{ first, second }), d.src);
            if (want == .fail or got == .fail) return g.alike("together", want, got);
            try g.eq("together", try flush(g, want.out), try flush(g, got.out));
        }

        /// text without its indentation and with one kind of line end: what the first op
        /// made has no column yet, and its line ends are not the document's.
        fn flush(g: *Gen, text: []const u8) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            var it = mem.splitScalar(u8, text, '\n');
            while (it.next()) |line| try out.print(g.a, "{s}\n", .{mem.trim(u8, line, " \t\r")});
            return out.items;
        }
    }.law, 200);
}

test "property: a lens inside a lens is the second on each focus of the first" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const d = try g.doc(.{ .coll = true }, 1);
            const x = try g.lens(d.root(), 1);
            const y = try g.lens(x.focus, 1);
            const z = try g.lens(d.root(), 1);
            try g.note("outer", x.text);
            try g.note("inner", y.text);
            const foci = try g.maybe(try g.fmt("(view {s})", .{x.text}), d.src);
            const inner = try g.run(try g.fmt("(view {s})", .{y.text}), foci);
            try g.alike("(*> outer inner)", inner, try g.run(try g.fmt("(view (*> {s} {s}))", .{ x.text, y.text }), d.src));
            try g.alike("view after view", inner, try g.run(try g.fmt("(view {s}) (view {s})", .{ x.text, y.text }), d.src));
            try g.note("beside", z.text);
            const beside = try g.maybe(try g.fmt("(view {s})", .{z.text}), d.src);
            try g.eq("(+> outer beside)", try mem.concat(g.a, u8, &.{ foci, beside }), try g.done(try g.fmt("(view (+> {s} {s}))", .{ x.text, z.text }), d.src));
        }
    }.law, 100);
}

test "property: what a lens views, put back, changes nothing" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const d = try g.doc(.{ .coll = true }, 1);
            const l = try g.lens(d.root(), 2);
            const program = try g.fmt("(view {s})", .{l.text});
            try g.note("program", program);
            const seen = try g.maybe(program, d.src);
            const m = (try gen.meaning(g.a, seen)) orelse return g.no("a view that does not parse: {s}", .{seen});
            if (m.forms != 1) return error.Discard;
            const out = try g.done(try g.fmt("(update {s} (put {s}))", .{ l.text, seen }), d.src);
            // A space is added where two forms touched.
            try g.eq("put", try squeezed(g, d.src), try squeezed(g, out));
            if (out.len < d.src.len or out.len > d.src.len + 3) return g.no("space changed: {s}", .{out});
        }

        fn squeezed(g: *Gen, text: []const u8) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (text) |ch| if (!isSpace(ch)) try out.append(g.a, ch);
            return out.items;
        }
    }.law, 100);
}

test "property: a function on a place in a document does what it does on the value alone" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const d = try g.doc(.{ .coll = true }, 1);
            const p = try g.place(d.root(), .{ .inside = true });
            const call = try g.call(p.node);
            try g.note("path", p.path);
            try g.note("function", call);
            const alone = try g.run(try g.fmt("({s}\n)", .{call}), d.text(p.node));
            const inside = try g.run(try g.fmt("(update-in [{s}] {s}\n)", .{ p.path, call }), d.src);
            if (alone == .fail and inside == .fail) return;
            if (alone == .fail or inside == .fail) return g.alike("only one failed", alone, inside);
            const want = [_][]const u8{ d.src[0..p.node.start], alone.out, d.src[p.node.end..] };
            try g.eq("tokens", try g.tokens(&want), try g.tokens(&.{inside.out}));
        }
    }.law, 100);
}

test "property: ops on two places apart do the same in either order" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const d = try g.doc(.{ .coll = true }, 1);
            const p = try g.place(d.root(), .{ .coll = true });
            if (p.node.kind == .set or p.node.count() < 2) return error.Discard;
            const i = g.below(p.node.count() - 1);
            const j = i + 1 + g.below(p.node.count() - 1 - i);
            const x = try change(g, p, i);
            const y = try change(g, p, j);
            try g.note("one", x);
            try g.note("other", y);
            try g.alike("order", try g.run(try g.fmt("{s} {s}", .{ x, y }), d.src), try g.run(try g.fmt("{s} {s}", .{ y, x }), d.src));
        }

        fn change(g: *Gen, p: Gen.Place, i: usize) ![]const u8 {
            const sub = try g.place(p.node.at(i), .{});
            const path = try g.fmt("{s} {s}{s}", .{ p.path, (try g.seg(p.node, i)).?, sub.path });
            return switch (g.below(3)) {
                0 => g.fmt("(assoc-in [{s}] {s})", .{ path, try g.value(.{ .depth = 1 }) }),
                1 => g.fmt("(update-in [{s}] {s}\n)", .{ path, try g.call(sub.node) }),
                else => g.fmt("(update (*> [{s}] each) {s}\n)", .{ path, try g.call(null) }),
            };
        }
    }.law, 100);
}

test "property: many entries at once are the same entries one at a time" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const roots = try g.a.alloc(Val, 1);
            roots[0] = try g.val(.{ .depth = 2, .coll = true });
            const d = try g.lay(roots, .{});
            const v = d.root();
            var many: std.ArrayList(u8) = .empty;
            var singly: std.ArrayList(u8) = .empty;
            const op: []const u8 = if (v.kind == .map) "assoc" else "conj";
            for (0..1 + g.below(12)) |_| {
                const old = v.kids.len > 0 and g.once(4);
                const k = if (old) (try g.seg(v, g.below(v.count()))) orelse "0" else try g.value(.{ .key = true, .depth = 1 });
                const x = if (v.kind == .map) try g.fmt("{s}\n{s}\n", .{ k, try g.value(.{ .depth = 0 }) }) else try g.fmt("{s}\n", .{k});
                try many.appendSlice(g.a, x);
                try singly.print(g.a, "({s} {s})", .{ op, x });
            }
            const program = try g.fmt("({s} {s})", .{ op, many.items });
            try g.note("program", program);
            const want = try g.run(singly.items, d.src);
            const got = try g.run(program, d.src);
            if (v.kind != .list or want == .fail or got == .fail) return g.alike("not what one at a time gives", want, got);
            // In a list a "#_ form" can end up before or among the new elements.
            try g.eq("not what one at a time gives", (try gen.meaning(g.a, want.out)).?.text, (try gen.meaning(g.a, got.out)).?.text);
        }
    }.law, 100);
}

test "property: sort keeps the elements, puts them in the order documented and is done after once" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const d = try g.doc(if (g.once(2)) .{ .coll = true, .wide = true, .depth = g.below(2) } else .{ .coll = true }, 1);
            const p = try g.place(d.root(), .{ .coll = true });
            const program = try g.fmt("(update-in [{s}] sort)", .{p.path});
            try g.note("program", program);
            const out = try g.done(program, d.src);
            try g.eq("a second time", out, try g.done(program, out));

            const view = if (p.node.kind == .map) "(view all-keys)" else "(view each)";
            const flat = try g.plain(p.node.*);
            // One element a line.
            if (mem.findScalar(u8, flat, '\n') != null) return;
            const old = try lines(g, try g.done(view, flat));
            const new = try lines(g, try g.done(try g.fmt("(sort) {s}", .{view}), flat));
            // Keys of a #:ns map sort as they are written, and are not viewed so.
            if (p.node.ns == null) {
                for (new[0..new.len -| 1], new[@min(1, new.len)..]) |x, y| {
                    if (after(x, y)) return g.no("{s} stands before {s}", .{ x, y });
                }
            }
            mem.sort([]const u8, old, {}, less);
            mem.sort([]const u8, new, {}, less);
            try g.eq("elements", try joined(g, old), try joined(g, new));
        }

        fn lines(g: *Gen, text: []const u8) ![][]const u8 {
            var out: std.ArrayList([]const u8) = .empty;
            var it = mem.tokenizeScalar(u8, text, '\n');
            while (it.next()) |x| try out.append(g.a, x);
            return out.items;
        }
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return mem.lessThan(u8, x, y);
        }
        /// The value of a decimal integer of 64 bits or a finite float.
        fn number(x: []const u8) ?f128 {
            const digits = mem.trimStart(u8, x, "+-");
            if (digits.len == 0 or !std.ascii.isDigit(digits[0])) return null;
            if (mem.findAny(u8, digits, ".eE") == null) {
                if (digits.len > 1 and digits[0] == '0') return null;
                return @floatFromInt(std.fmt.parseInt(i64, x, 10) catch return null);
            }
            for (digits) |ch| if (!std.ascii.isDigit(ch) and mem.findScalar(u8, ".eE+-", ch) == null) return null;
            const f = std.fmt.parseFloat(f64, x) catch return null;
            return if (std.math.isFinite(f)) f else null;
        }
        /// Whether x must not stand before y.
        fn after(x: []const u8, y: []const u8) bool {
            const n = number(x) orelse {
                if (number(y) != null) return true;
                // A string sorts by its characters: not told here when it has escapes.
                if (x[0] == '"' and mem.findScalar(u8, x, '\\') != null) return false;
                if (y[0] == '"' and mem.findScalar(u8, y, '\\') != null) return false;
                return mem.order(u8, bare(x), bare(y)) == .gt;
            };
            return if (number(y)) |m| n > m else false;
        }
        fn bare(x: []const u8) []const u8 {
            return if (x[0] == '"') x[0 .. x.len - 1] else x;
        }
    }.law, 100);
}

test "property: a large source is lexed and paired as a small one is" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            var pieces: [8][]const u8 = undefined;
            for (&pieces) |*p| p.* = (try g.doc(.{ .coll = true }, 1)).src;
            g.notes.clearRetainingCapacity();
            var text: std.ArrayList(u8) = .empty;
            const odd = g.below(1 << 20);
            var mixed = g.once(2);
            while (text.items.len < sedn.doc.PAR_BYTES + 1000) {
                if (mixed and text.items.len > odd) {
                    mixed = false;
                    try text.appendSlice(g.a, g.pick([]const u8, &.{ "\"", ";", "]", "(", "\\", "{\"a\n", "#", "\x00" }));
                }
                // A long string or comment now and then: it spans the ranges the threads take.
                if (g.once(400)) try text.print(g.a, "\"{s}\" ;{s}\n", .{ try repeated(g, "x;\n[", 9000), try repeated(g, "(\" ", 9000) });
                try text.appendSlice(g.a, pieces[g.below(pieces.len)]);
            }
            const t = try gen.Tape.buildScalar(g.a, text.items);
            const pt = try reader.pairs.build(g.a, t);
            const d = sedn.doc.Doc.init(g.a, text.items) catch |e| {
                if (e == error.Syntax and (!pt.balanced or pt.has_err)) return;
                return g.no("{t} from a source that is balanced", .{e});
            };
            if (!pt.balanced or pt.has_err) return g.no("a source with an error was taken", .{});
            if (!mem.eql(sedn.doc.Tag, t.tags, d.tags)) return g.no("other tokens", .{});
            if (!mem.eql(u32, t.starts, d.starts) or !mem.eql(u32, t.ends, d.ends)) return g.no("tokens elsewhere", .{});
            for (t.tags, 0..) |tag, i| switch (tag) {
                .lparen, .lbracket, .lbrace, .hash_set, .hash_fn => if (pt.pairs[i] != d.pairs[i]) return g.no("token {d} is closed by {d}, not {d}", .{ i, d.pairs[i], pt.pairs[i] }),
                else => {},
            };
        }

        fn repeated(g: *Gen, piece: []const u8, n: usize) ![]const u8 {
            const out = try g.a.alloc(u8, piece.len * n);
            for (0..n) |i| @memcpy(out[i * piece.len ..][0..piece.len], piece);
            return out;
        }
    }.law, 3);
}

/// Pieces that change how the text around them reads.
const bits = [_][]const u8{
    " ",  "a",    "\n",   ";", "\"", "\\",  "#_",  ":", ",", "]", "[", "{", "}", "(", ")", "1", "\r", "#", "^", "/", "'", "0x", "N", "#{", "#:a", "##", "@", "~", "%", "-", "\x00", "\xc3", "\xa9", "\xe2\x80",
    "\t", "\x0b", "\x7f", "+", ".",  "#?(", "#\"", "u",
};

/// text with a few places cut or added to.
fn damaged(g: *Gen, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(g.a, text);
    for (0..1 + g.below(3)) |_| {
        const at = g.below(out.items.len + 1);
        const cut = @min(g.below(4), out.items.len - at);
        try out.replaceRange(g.a, at, cut, if (cut > 0 and g.once(2)) "" else g.pick([]const u8, &bits));
    }
    return out.items;
}

test "property: the hook lets a new layout through, and nothing that reads otherwise" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const roots = try g.a.alloc(Val, 1 + g.below(2));
            for (roots) |*r| r.* = try g.val(.{ .coll = true });
            const x = (try g.lay(roots, .{ .discards = false })).src;
            const y = (try g.lay(roots, .{ .discards = false })).src;
            if (try hook.verdict(g.a, "Write", "a.edn", x, y)) |why| return g.no("a new layout is denied: {s}", .{why[0..@min(why.len, 120)]});
            const z = try damaged(g, if (g.once(2)) x else y);
            try g.note("changed", z);
            const same = sedn.doc.sameTokens(g.a, x, z);
            if (same != sedn.doc.sameTokens(g.a, z, x)) return g.no("the same one way and not the other", .{});
            if (same != sedn.doc.sameTokens(g.a, y, z)) return g.no("the same as one layout and not as the other", .{});
            const allowed = (try hook.verdict(g.a, "Write", "a.edn", x, z)) == null;
            if (!allowed) return;
            if (sedn.doc.describe(g.a, z, true)) |why| return g.no("allowed, and not valid: {s}", .{why});
            const m = (try gen.meaning(g.a, z)).?;
            if (!m.eql((try gen.meaning(g.a, x)).?)) return g.no("allowed, and reads otherwise", .{});
        }
    }.law, 200);
}

test "property: text the hook cannot lex is the same only when each byte outside the layout is" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const d = try g.doc(.{ .coll = true, .depth = 2 }, 1);
            const at = g.below(d.src.len);
            const junk = g.pick([]const u8, &.{ "\x00", "\x7f", "\xff", "\x0b" });
            const x = if (g.once(2)) try mem.concat(g.a, u8, &.{ d.src[0..at], junk, d.src[at..] }) else try damaged(g, d.src);
            const y = if (g.once(3)) try damaged(g, x) else try spaced(g, x);
            try g.note("one", x);
            try g.note("other", y);
            if (!sedn.doc.sameTokens(g.a, x, x)) return g.no("not the same as itself", .{});
            const same = sedn.doc.sameTokens(g.a, x, y);
            if (same != sedn.doc.sameTokens(g.a, y, x)) return g.no("the same one way and not the other", .{});
            if (!same) return;
            // ## Inf is ##Inf, in two tokens.
            try g.eq("tokens", try closed(g, x), try closed(g, y));
            for ([_]bool{ true, false }) |strict| {
                const a = sedn.doc.describe(g.a, x, strict) == null;
                if (a != (sedn.doc.describe(g.a, y, strict) == null)) return g.no("the same, and only one of them parses", .{});
            }
            // And so they are once the bytes that are no token are out.
            const m = try gen.meaning(g.a, try repaired(g, x));
            const n = try gen.meaning(g.a, try repaired(g, y));
            if ((m == null) != (n == null)) return g.no("the same, and only one of them can be repaired", .{});
            if (m != null) try g.eq("meaning", m.?.text, n.?.text);
        }

        fn closed(g: *Gen, text: []const u8) ![]const u8 {
            return mem.replaceOwned(u8, g.a, try g.tokens(&.{text}), "##\n", "##");
        }

        /// text with the layout before one of its tokens changed.
        fn spaced(g: *Gen, text: []const u8) ![]const u8 {
            const tape = try gen.Tape.build(g.a, text);
            // The bytes that are no token are where it matters.
            const err = mem.findScalar(sedn.doc.Tag, tape.tags, .err);
            const i = if (err != null and g.once(2)) @min(err.? + g.below(2), tape.tags.len - 1) else g.below(tape.tags.len);
            const from = if (i == 0) 0 else tape.ends[i - 1];
            return mem.concat(g.a, u8, &.{ text[0..from], g.pick([]const u8, &.{ "", " ", "\n", " ;c\n", "," }), text[tape.starts[i]..] });
        }

        fn repaired(g: *Gen, text: []const u8) ![]const u8 {
            const tape = try gen.Tape.build(g.a, text);
            var out: std.ArrayList(u8) = .empty;
            var from: usize = 0;
            for (tape.tags, tape.starts, tape.ends) |tag, s, e| if (tag == .err) {
                try out.appendSlice(g.a, text[from..s]);
                from = e;
            };
            try out.appendSlice(g.a, text[from..]);
            return out.items;
        }
    }.law, 200);
}

/// Text around the characters the hook and its messages treat apart.
fn prose(g: *Gen, most: usize, cr: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const all = [_][]const u8{ "a", "b", "\n", " ", "\r\n", "\"", "'", "\xe2\x80\x9c", "\xe2\x80\x9d", "\xe2\x80\x98", "\xe2\x80\x99", "\xe2\x80\x94", "\xc3\xa9", "\xf0\x9f\x98\x80", "[", "\r" };
    for (0..g.below(most)) |_| try out.appendSlice(g.a, g.pick([]const u8, if (cr) &all else all[0 .. all.len - 1]));
    return out.items;
}

/// text as the Edit tool compares it, and where each byte of that comes from.
fn units(text: []const u8, quotes: bool, a: mem.Allocator) !struct { text: []const u8, at: []const usize } {
    var out: std.ArrayList(u8) = .empty;
    var at: std.ArrayList(usize) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        try at.append(a, i);
        const rest = text[i..];
        if (mem.startsWith(u8, rest, "\r\n")) {
            try out.append(a, '\n');
            i += 2;
        } else if (quotes and (mem.startsWith(u8, rest, "\xe2\x80\x9c") or mem.startsWith(u8, rest, "\xe2\x80\x9d"))) {
            try out.append(a, '"');
            i += 3;
        } else if (quotes and (mem.startsWith(u8, rest, "\xe2\x80\x98") or mem.startsWith(u8, rest, "\xe2\x80\x99"))) {
            try out.append(a, '\'');
            i += 3;
        } else {
            try out.append(a, text[i]);
            i += 1;
        }
    }
    try at.append(a, text.len);
    return .{ .text = out.items, .at = at.items };
}

test "property: the hook finds old_string where a search of the text read its way does" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const text = try prose(g, 30, true);
            const from = g.below(text.len + 1);
            const old = if (g.once(3)) try prose(g, 4, true) else text[from..@min(text.len, from + g.below(8))];
            if (old.len == 0 or !std.unicode.utf8ValidateSlice(old)) return error.Discard;
            const quotes = g.once(2);
            try g.note("text", text);
            try g.note("old", old);
            const t = try units(text, quotes, g.a);
            const o = try units(old, quotes, g.a);
            const m: hook.Matches = try .of(g.a, text, old, quotes);
            var i: usize = 0;
            var got: usize = 0;
            while (mem.findPos(u8, t.text, i, o.text)) |k| : (i = k + o.text.len) {
                const span = m.next(got) orelse return g.no("nothing found from {d}, where {d} matches", .{ got, t.at[k] });
                if (span.from != t.at[k] or span.to != t.at[k + o.text.len]) return g.no("found {d} to {d}, not {d} to {d}", .{ span.from, span.to, t.at[k], t.at[k + o.text.len] });
                got = span.to;
            }
            if (m.next(got)) |span| return g.no("found {d} to {d}, where nothing matches", .{ span.from, span.to });
        }
    }.law, 300);
}

test "property: the text an Edit leaves keeps all that old_string did not match" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            // No CR but in CRLF: beside a change it could make one that was not there.
            const text = try prose(g, 30, false);
            const from = g.below(text.len + 1);
            const old = if (g.once(4)) try prose(g, 4, true) else text[from..@min(text.len, from + 1 + g.below(6))];
            const new = try prose(g, 5, false);
            // The tool refuses an edit to the same text.
            if (old.len == 0 or mem.eql(u8, old, new) or !std.unicode.utf8ValidateSlice(old)) return error.Discard;
            const all = g.once(2);
            try g.note("text", text);
            try g.note("old", old);
            try g.note("new", new);
            var s: hook.Simulation = .{ .a = g.a, .curl = false };
            const got = try s.apply(text, .{ .old = old, .new = new, .all = all });
            const exact = try units(text, false, g.a);
            const plain = (try units(old, false, g.a)).text;
            if (mem.find(u8, exact.text, plain) == null) {
                const loose = (try units(text, true, g.a)).text;
                if ((mem.find(u8, loose, (try units(old, true, g.a)).text) != null) != (got != null)) return g.no("applied: {}", .{got != null});
                return;
            }
            // Read with LF for CRLF, the edit is a replacement: of the line end too when nothing is put in.
            var what = plain;
            if (new.len == 0 and plain[plain.len - 1] != '\n') {
                const line = try g.fmt("{s}\n", .{plain});
                if (mem.find(u8, exact.text, line) != null) what = line;
            }
            var want: std.ArrayList(u8) = .empty;
            var i: usize = 0;
            while (mem.findPos(u8, exact.text, i, what)) |k| {
                try want.appendSlice(g.a, exact.text[i..k]);
                try want.appendSlice(g.a, (try units(new, false, g.a)).text);
                i = k + what.len;
                if (!all) break;
            }
            try want.appendSlice(g.a, exact.text[i..]);
            const out = got orelse return g.no("not applied", .{});
            try g.eq("text", want.items, (try units(out, false, g.a)).text);
        }
    }.law, 300);
}

/// Bytes: text, damaged text, or none of it text.
fn bytes(g: *Gen, most: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // All of these, those without a line end, or whole characters alone.
    const last = g.pick(usize, &.{ 14, 11, 4 });
    for (0..g.below(most)) |_| {
        if (last > 4 and g.once(6)) try out.append(g.a, @intCast(g.below(256))) else try out.appendSlice(g.a, ([_][]const u8{ "a", "\xc3\xa9", "\xe2\x82\xac", "\xf0\x9f\x98\x80", " ", "\"", "\\", "\t", "\xf0\x9f", "\xed\xa0\x80", "[", "\xff", "\n", "\r" })[g.below(last)]);
    }
    return out.items;
}

test "property: a message quotes one line of at most 60 whole characters" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const text = try bytes(g, 90);
            try g.note("text", text);
            const whole = try sedn.doc.lossy(g.a, text);
            if (!std.unicode.utf8ValidateSlice(whole)) return g.no("lossy is not UTF-8", .{});
            if (std.unicode.utf8ValidateSlice(text)) try g.eq("lossy changed good text", text, whole);
            try g.eq("ASCII characters", try ascii(g, text), try ascii(g, whole));
            const line = text[0 .. mem.findAny(u8, text, "\r\n") orelse text.len];
            const all = try sedn.doc.lossy(g.a, line);
            const q = try sedn.doc.quote(g.a, text);
            if (!std.unicode.utf8ValidateSlice(q)) return g.no("quote is not UTF-8", .{});
            if (try std.unicode.utf8CountCodepoints(all) <= 60) return g.eq("a short line", all, q);
            if (try std.unicode.utf8CountCodepoints(q) != 63 or !mem.endsWith(u8, q, "...")) return g.no("not 60 characters and three dots: {s}", .{q});
            if (!mem.startsWith(u8, all, q[0 .. q.len - 3])) return g.no("not the start of the line: {s}", .{q});
        }

        fn ascii(g: *Gen, text: []const u8) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (text) |ch| if (ch < 0x80) try out.append(g.a, ch);
            return out.items;
        }
    }.law, 300);
}

test "property: a string bound by --arg comes back byte for byte" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            const text = try bytes(g, 40);
            try g.note("text", text);
            var literal: std.ArrayList(u8) = .empty;
            try literal.append(g.a, '"');
            try sedn.engine.escapeInto(g.a, &literal, text);
            try literal.append(g.a, '"');
            var e: Engine = .{ .a = g.a };
            const form = try e.atom(literal.items);
            const prog = try e.compile("(assoc-in [:a $v] [$v]) (get-in [:a $v 0])", &.{.{ .name = "v", .form = form }});
            var out: sedn.engine.Out = .{};
            const n = try e.process(prog, "{}", &out, true);
            if (n != 1) return g.no("{d} values", .{n});
            try g.eq("text", try g.fmt("{s}\n", .{text}), try out.flatten(g.a));
        }
    }.law, 200);
}

test "property: no text, program or tool call makes sedn crash or hang" {
    try gen.check(@src(), struct {
        fn law(g: *Gen) anyerror!void {
            g.strict = g.once(2);
            const d = try g.doc(.{ .coll = true }, 1);
            // Clojure's syntax in a program is refused before the document is read.
            g.strict = true;
            const op = try g.op(d.root());
            const src = switch (g.below(4)) {
                0 => d.src,
                1, 2 => try damaged(g, d.src),
                else => try soup(g),
            };
            const program = switch (g.below(4)) {
                0, 1 => op,
                2 => try damaged(g, op),
                else => try soup(g),
            };
            try g.note("input", src);
            try g.note("program", program);
            var e: Engine = .{ .a = g.a };
            // Read as sedn reads it: its brackets close and every token is one.
            const read = if (sedn.doc.Doc.init(g.a, src)) |_| true else |_| false;
            if (e.runText("(identity)", src)) |out| {
                try g.eq("a byte changed", src, out);
            } else |err| if (read and sedn.doc.describe(g.a, src, false) == null) {
                // The guide's Limits: atoms that touch as in a@b, and a blank as in ## Inf.
                if (mem.find(u8, e.msg, "sedn cannot work in what holds it") == null) return g.no("{t} on a text that parses: {s}", .{ err, e.msg });
            }
            const good = sedn.doc.describe(g.a, src, true) == null;
            if (e.runText(program, src)) |out| {
                if (good) if (sedn.doc.describe(g.a, out, true)) |why| return g.no("it is not EDN any more: {s}\nin {s}", .{ why, out });
                _ = try hook.verdict(g.a, "Write", "a.edn", src, out);
            } else |err| if (err == error.Fail) {
                if (e.msg.len == 0 or (program.ptr == op.ptr and e.msg.len > 2000)) return g.no("a message of {d} bytes", .{e.msg.len});
            }
            const why = (try hook.verdict(g.a, "Edit", "a.edn", d.src, src)) orelse return;
            if (!std.unicode.utf8ValidateSlice(try sedn.doc.lossy(g.a, why))) return g.no("a reason that is not UTF-8", .{});
        }

        fn soup(g: *Gen) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (0..g.below(12)) |_| {
                const piece = if (g.once(4)) try g.value(.{ .depth = 1 }) else g.pick([]const u8, &(bits ++ [_][]const u8{ "(update ", "each ", "(*> ", "(+> ", "(only ", "(delete ", "[*]", "$a", "(xth ", "nil " }));
                for (0..if (g.once(40)) 600 else 1) |_| try out.appendSlice(g.a, piece);
            }
            return out.items;
        }
    }.law, 200);
}

test "the quotes an Edit writes are curled as the tool curls them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Seen with Claude Code: the first is what its Edit tool left.
    for ([_][4][]const u8{
        .{ "\u{2014}\u{201c}a\u{201d} \u{2013}\u{2018}b\u{2019} x", "\u{2014}\"a\" \u{2013}'b' x", "\u{2014}\"c\" \u{2013}'d' y", "\u{2014}\u{201c}c\u{201d} \u{2013}\u{2018}d\u{2019} y" },
        .{ "\u{201c}a\u{201d}", "\"a\"", "\"b\" (\"c\") it's", "\u{201c}b\u{201d} (\u{201c}c\u{201d}) it's" },
    }) |c| {
        var s: hook.Simulation = .{ .a = arena.allocator(), .curl = true };
        try std.testing.expectEqualStrings(c[3], (try s.apply(c[0], .{ .old = c[1], .new = c[2], .all = false })).?);
        try std.testing.expect(s.curled);
    }
}
