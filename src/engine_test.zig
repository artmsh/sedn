const std = @import("std");
const engine = @import("engine.zig");
const doc_mod = @import("doc.zig");
const Engine = engine.Engine;
const testing = std.testing;

fn run(arena: std.mem.Allocator, program: []const u8, input: []const u8) ![]const u8 {
    var e: Engine = .{ .a = arena };
    return e.runText(program, input) catch |err| {
        if (err == error.Fail) std.debug.print("sedn: {s}\n  program: {s}\n", .{ e.msg, program });
        return err;
    };
}

fn quiet(arena: std.mem.Allocator, program: []const u8, input: []const u8) ?[]const u8 {
    var e: Engine = .{ .a = arena };
    return e.runText(program, input) catch null;
}

/// program on input gives want, and want is still EDN.
fn t(program: []const u8, input: []const u8, want: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try run(arena.allocator(), program, input);
    try testing.expectEqualStrings(want, got);
    if (doc_mod.describe(arena.allocator(), got, false)) |why| {
        std.debug.print("output does not parse: {s}\n{s}\n", .{ why, got });
        return error.OutputDoesNotParse;
    }
}

fn fails(program: []const u8, input: []const u8, part: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var e: Engine = .{ .a = arena.allocator() };
    if (e.runText(program, input)) |got| {
        std.debug.print("expected a failure, got: {s}\n", .{got});
        return error.ExpectedFailure;
    } else |err| {
        try testing.expectEqual(error.Fail, err);
        if (std.mem.find(u8, e.msg, part) == null) {
            std.debug.print("message {s} lacks {s}\n", .{ e.msg, part });
            return error.WrongMessage;
        }
    }
}

const Case = struct {
    p: []const u8,
    i: []const u8,
    /// The result; null for a program that must fail.
    w: ?[]const u8 = null,
    /// $NAME and the form it is bound to.
    binds: []const [2][]const u8 = &.{},
    /// The reader refuses the input already, for a key it holds twice or an
    /// integer literal past 128 bits, and so the result: only its bytes are
    /// compared.
    unread: bool = false,
};

/// Runs every case and reports all that differ, not the first alone.
fn table(cases: []const Case) !void {
    var bad: usize = 0;
    for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var e: Engine = .{ .a = a };
        var binds: std.ArrayList(engine.Bind) = .empty;
        for (c.binds) |b| try binds.append(a, .{ .name = b[0], .form = try e.atom(b[1]) });
        e.binds = binds.items;
        const got: ?[]const u8 = e.runText(c.p, c.i) catch |err| if (err == error.Fail) null else return err;
        const why = if (c.unread or got == null) null else doc_mod.describe(a, got.?, false);
        const same = if (c.w) |w| got != null and std.mem.eql(u8, w, got.?) else got == null;
        if (same and why == null) continue;
        bad += 1;
        std.debug.print("{s}\n  on   {s}\n  want {s}\n  got  {s}\n", .{ c.p, c.i, c.w orelse "a failure", got orelse e.msg });
        if (why) |w| std.debug.print("  which does not parse: {s}\n", .{w});
    }
    if (bad > 0) return error.CasesDiffer;
}

test "assoc-in replaces a value and leaves the rest byte for byte" {
    try t("(assoc-in [:a] 9)", "{:a 1 :b 2}", "{:a 9 :b 2}");
    try t("(assoc-in [:b :c] [1 2])",
        \\;; header
        \\{:a   1 ; one
        \\ :b {:c nil,
        \\     :d "x"}} ; tail
        \\
    ,
        \\;; header
        \\{:a   1 ; one
        \\ :b {:c [1 2],
        \\     :d "x"}} ; tail
        \\
    );
}

test "assoc-in creates the maps a path needs" {
    try t("(assoc-in [:a :b :c] 1)", "{}", "{:a {:b {:c 1}}}");
    try t("(assoc-in [:a :b] 1)", "{:a nil}", "{:a {:b 1}}");
    try t("(assoc-in [:a :b] 1)", "", "{:a {:b 1}}\n");
    try t("(assoc-in [:a] 1)", "; only a comment", "; only a comment\n{:a 1}\n");
    try t("(assoc-in [:x] 1)", "{:a 1}", "{:a 1 :x 1}");
}

test "a new entry follows the layout of the entries beside it" {
    try t("(assoc-in [:c] 3)", "{:a 1\n :b 2}", "{:a 1\n :b 2\n :c 3}");
    try t("(assoc-in [:c] 3)", "{\n  :a 1\n  :b 2\n}\n", "{\n  :a 1\n  :b 2\n  :c 3\n}\n");
    try t("(assoc-in [:c] 3)", "{:a 1, :b 2}", "{:a 1, :b 2, :c 3}");
    try t("(assoc-in [:m :c] 3)", "{:m {:a 1\n     :b 2}}", "{:m {:a 1\n     :b 2\n     :c 3}}");
    try t("(assoc-in [:b] 2)", "{:a 1\n}", "{:a 1\n :b 2\n}");
    try t("(assoc-in [:b] 2)", "\t{:a 1\n\t}", "\t{:a 1\n\t :b 2\n\t}");
    try t("(update-in [:v] conj 3)", "{:v [1\n     2]}", "{:v [1\n     2\n     3]}");
    // A lone entry that runs over several lines puts the next one on its own line.
    try t("(update-in [:hooks] conj {:id :b})", "{:hooks [{:id :a\n          :n 1}]}", "{:hooks [{:id :a\n          :n 1}\n         {:id :b}]}");
    try t("(assoc-in [:b] 2)", "{:a [1\n     2]}", "{:a [1\n     2]\n :b 2}");
    try t("(update-in [:hooks] conj {:id :b})", "{:hooks [{:id :a :n 1}]}", "{:hooks [{:id :a :n 1} {:id :b}]}");
}

test "a new entry goes after the comment that ends the last one" {
    try t("(assoc-in [:b] 2)", "{:a 1 ; one\n}", "{:a 1 ; one\n :b 2\n}");
    try t("(conj 3)", "[1 2 ; two\n]", "[1 2 ; two\n 3\n]");
    try t("(conj 1)", "[;; nothing yet\n]", "[;; nothing yet\n1\n]");
    try t("(assoc-in [:b] 2)", "{:a 1\n ;; :old 0\n }", "{:a 1\n ;; :old 0\n :b 2\n }");
}

test "dissoc-in removes an entry and closes the gap" {
    try t("(dissoc-in [:b])", "{:a 1 :b 2 :c 3}", "{:a 1 :c 3}");
    try t("(dissoc-in [:a])", "{:a 1 :b 2 :c 3}", "{:b 2 :c 3}");
    try t("(dissoc-in [:c])", "{:a 1 :b 2 :c 3}", "{:a 1 :b 2}");
    try t("(dissoc-in [:a])", "{:a 1}", "{}");
    try t("(dissoc-in [:b])", "{:a 1\n :b 2\n :c 3}", "{:a 1\n :c 3}");
    try t("(dissoc-in [:a])", "{:a 1\n :b 2\n :c 3}", "{:b 2\n :c 3}");
    try t("(dissoc-in [:c])", "{:a 1\n :b 2\n :c 3}", "{:a 1\n :b 2}");
    try t("(dissoc-in [:b])", "{\n  :a 1\n  :b 2\n}\n", "{\n  :a 1\n}\n");
    try t("(dissoc-in [:a])", "{\n  :a 1\n  :b 2\n}\n", "{\n  :b 2\n}\n");
    try t("(dissoc-in [:zz])", "{:a 1}", "{:a 1}");
    try t("(dissoc-in [:a :zz])", "{:a 1}", "{:a 1}");
    try t("(dissoc-in [:a :b])", "{:a {:b 1 :c 2}}", "{:a {:c 2}}");
    try t("(dissoc-in [1])", "[:a\"b\":c]", "[:a :c]");
}

test "dissoc-in keeps comments, except the one ending the removed line" {
    try t("(dissoc-in [:b])", "{:a 1 ; one\n :b 2 ; two\n :c 3}", "{:a 1 ; one\n :c 3}");
    try t("(dissoc-in [:b])", "{:a 1 ; one\n :b 2}", "{:a 1 ; one\n}");
    try t("(dissoc-in [:b])", "{:a 1\n ;; about b\n :b 2\n :c 3}", "{:a 1\n ;; about b\n :c 3}");
    try t("(dissoc-in [:a])", "{:a 1 ; one\n :b 2}", "{:b 2}");
    try t("(dissoc-in [1])", "[1 2 ; pair\n 3]", "[1 ; pair\n 3]");
}

test "vectors: index, negative index, append at the end" {
    try t("(assoc-in [1] :x)", "[1 2 3]", "[1 :x 3]");
    try t("(assoc-in [-1] :x)", "[1 2 3]", "[1 2 :x]");
    try t("(assoc-in [3] :x)", "[1 2 3]", "[1 2 3 :x]");
    try t("(dissoc-in [0])", "[1 2 3]", "[2 3]");
    try t("(dissoc-in [9])", "[1 2 3]", "[1 2 3]");
    try fails("(assoc-in [5] :x)", "[1 2 3]", "out of range");
    try fails("(assoc-in [:k] :x)", "[1 2 3]", "not an index");
}

test "selectors: a map picks matching elements, * picks all" {
    const hooks = "{:hooks [{:id :a :n 1} {:id :b :n 2} {:id :c :n 1}]}";
    try t("(assoc-in [:hooks {:id :b} :n] 9)", hooks, "{:hooks [{:id :a :n 1} {:id :b :n 9} {:id :c :n 1}]}");
    try t("(dissoc-in [:hooks {:n 1}])", hooks, "{:hooks [{:id :b :n 2}]}");
    try t("(update-in [:hooks * :n] inc)", hooks, "{:hooks [{:id :a :n 2} {:id :b :n 3} {:id :c :n 2}]}");
    try t("(dissoc-in [:hooks * :n])", hooks, "{:hooks [{:id :a} {:id :b} {:id :c}]}");
    try t("(get-in [:hooks {:n 1} :id])", hooks, ":a\n:c\n");
    try t("(get-in [:hooks * :id])", hooks, ":a\n:b\n:c\n");
    try t("(assoc-in [* :x] 0)", "{:a {} :b {:x 1}}", "{:a {:x 0} :b {:x 0}}");
    try t("(get-in [{:a 1}])", "{{:a 1} :found}", ":found\n");
}

test "keys are compared as written, whatever their kind" {
    try t("(get-in [[setup \"x\"] :in])", "{[setup \"x\"] {:in :all}}", ":all\n");
    try t("(get-in [\"k\"])", "{\"k\" 1}", "1\n");
    try t("(get-in [sym])", "{sym 1}", "1\n");
    try t("(get-in [7])", "{7 :seven}", ":seven\n");
    try t("(get-in [{:b 2 :a 1}])", "{{:a 1, :b 2} :found}", ":found\n");
    try t("(get-in [#{2 1}])", "{#{1 2} :found}", ":found\n");
    try t("(get-in [:a])", "{:a 1 :a 2}", "1\n");
}

test "get-in narrows, and ops after it work on what it selected" {
    try t("(get-in [:a :b])", "{:a {:b [1 2]}}", "[1 2]\n");
    try t("(get-in [:a]) (keys)", "{:a {:b 1 :c 2}}", "[:b :c]\n");
    try t("(get-in [:a]) (count)", "{:a {:b 1 :c 2}}", "2\n");
    try t("(get-in [:v]) (last)", "{:v [1 2 3]}", "3\n");
    try t("(get-in [:zz])", "{:a 1}", "");
    try t("(get-in [])", "1 2", "1\n2\n");
    try t("(get-in [:a]) (assoc :x 1)", "{:a {}}", "{:x 1}\n");
}

test "the program runs on every top-level form" {
    try t("(assoc :x 1)", "{:a 1}\n{:b 2}\n", "{:a 1 :x 1}\n{:b 2 :x 1}\n");
    try t("(get-in [:a])", "{:a 1} {:a 2} {:b 3}", "1\n2\n");
}

test "update-in functions" {
    try t("(update-in [:n] inc)", "{:n 41}", "{:n 42}");
    try t("(update-in [:n] dec)", "{:n 0}", "{:n -1}");
    try t("(update-in [:n] + 10 5)", "{:n 1}", "{:n 16}");
    try t("(update-in [:n] * 2)", "{:n 1.5}", "{:n 3.0}");
    try t("(update-in [:n] - 1)", "{:n 0.5}", "{:n -0.5}");
    try t("(update-in [:v] conj 4 5)", "{:v [1 2 3]}", "{:v [1 2 3 4 5]}");
    try t("(update-in [:v] conj 1)", "{}", "{:v [1]}");
    try t("(update-in [:s] conj 2 3)", "{:s #{1 2}}", "{:s #{1 2 3}}");
    try t("(update-in [:l] conj 0)", "{:l (1 2)}", "{:l (0 1 2)}");
    try t("(update-in [:m] conj [:b 2] {:c 3})", "{:m {:a 1}}", "{:m {:a 1 :b 2 :c 3}}");
    try t("(update-in [:v] into [3 4])", "{:v [1 2]}", "{:v [1 2 3 4]}");
    try t("(update-in [:m] assoc :b 2 :a 0)", "{:m {:a 1}}", "{:m {:a 0 :b 2}}");
    try t("(update-in [:m] dissoc :a :zz)", "{:m {:a 1 :b 2}}", "{:m {:b 2}}");
    try t("(update-in [:m] merge {:a 0 :c 3} nil)", "{:m {:a 1 :b 2}}", "{:m {:a 0 :b 2 :c 3}}");
    try t("(update-in [:m] merge {:a 1})", "{}", "{:m {:a 1}}");
    try t("(update-in [:s] str \"-b\" 1 :k)", "{:s \"a\"}", "{:s \"a-b1:k\"}");
    try t("(update-in [:on] not)", "{:on true}", "{:on false}");
    try t("(update-in [:on] not)", "{:on nil}", "{:on true}");
    try t("(update-in [:v] sort)", "{:v [3 10 2 b a]}", "{:v [2 3 10 a b]}");
    try t("(sort)", "{:b 1\n :a 2}", "{:a 2\n :b 1}");
    try t("(update-in [:m] vals)", "{:m {:a 1 :b 2}}", "{:m [1 2]}");
    try t("(update-in [:v] first)", "{:v [1 2]}", "{:v 1}");
    try fails("(update-in [:n] inc)", "{:n :k}", "not a number");
    try fails("(update-in [:n] inc)", "{}", "not a number");
    try fails("(update-in [:n] frob)", "{}", "no function frob");
    try fails("(update-in [:n] + 9223372036854775807)", "{:n 1}", "overflow");
}

test "ops on the whole form" {
    try t("(assoc :b 2) (dissoc :a)", "{:a 1}", "{:b 2}");
    try t("(assoc-in [] {:fresh true})", ";; c\n{:a 1}\n", ";; c\n{:fresh true}\n");
    try t("(conj 3)", "[1 2]", "[1 2 3]");
    try t("(merge {:a 1})", "", "{:a 1}\n");
}

test "later ops see what earlier ops did" {
    try t("(assoc-in [:a] {}) (assoc-in [:a :b] 1) (update-in [:a :b] inc) (assoc-in [:a :c] [])  (update-in [:a :c] conj :x)", "{}", "{:a {:b 2 :c [:x]}}");
    try t("(assoc-in [:a] 1) (dissoc-in [:a])", "{:z 0}", "{:z 0}");
    try t("(update-in [:v] conj {:id 1}) (assoc-in [:v {:id 1} :on] true)", "{:v []}", "{:v [{:id 1 :on true}]}");
}

test "metadata, tags and namespaced maps are walked through" {
    try t("(update-in [:m :n] inc)", "{:m ^:private {:n 41}}", "{:m ^:private {:n 42}}");
    try t("(assoc-in [:p :test] 3)", "{:p #profile {:dev 1 :prod 2}}", "{:p #profile {:dev 1 :prod 2 :test 3}}");
    try t("(get-in [:db/host])", "#:db{:host \"h\" :port 1}", "\"h\"\n");
    try t("(assoc-in [:db/port] 2)", "#:db{:host \"h\" :port 1}", "#:db{:host \"h\" :port 2}");
    try t("(assoc-in [:db/user] \"u\")", "#:db{:host \"h\"}", "#:db{:host \"h\" :user \"u\"}");
    try t("(assoc-in [:plain] 1)", "#:db{:host \"h\"}", "#:db{:host \"h\" :_/plain 1}");
    try t("(get-in [:plain])", "#:db{:_/plain 1}", "1\n");
    try t("(get-in [:t])", "{:t #inst \"2026-01-01\"}", "#inst \"2026-01-01\"\n");
    try t("(get-in [#inst \"2026\"])", "{\"2026\" :str #inst \"2026\" :inst}", ":inst\n");
}

test "discarded forms stay where they are and are not counted" {
    try t("(assoc-in [:a] 9)", "{:a #_0 1 #_:b #_2}", "{:a #_0 9 #_:b #_2}");
    try t("(get-in [1])", "[1 #_2 3]", "3\n");
    try t("(dissoc-in [:a])", "{#_:x :a 1 :b 2}", "{#_:x :b 2}");
    try t("(assoc-in [:plugins] 1)", "{:a 1\n #_#_:plugins {}\n :b 2}", "{:a 1\n #_#_:plugins {}\n :b 2\n :plugins 1}");
    try t("(conj 1)", "[#_0]", "[#_0 1]");
    try t("(count)", "[1 #_2 3]", "2");
}

test "a replaced value never runs into its neighbours" {
    try t("(assoc-in [:a] 1)", "{:a\"x\":b 2}", "{:a 1 :b 2}");
    try t("(assoc-in [0] a)", "[\"x\"\"y\"]", "[a \"y\"]");
    try t("(assoc-in [] 7)", "1", "7");
}

test "bindings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var e: Engine = .{ .a = arena.allocator() };
    const binds = [_]engine.Bind{
        .{ .name = "cmd", .form = try e.atom("\"a \\\"b\\\"\"") },
        .{ .name = "m", .form = try e.atom("{:k 1}") },
    };
    e.binds = &binds;
    try testing.expectEqualStrings("{:c \"a \\\"b\\\"\" :h [{:k 1} {:cmd \"a \\\"b\\\"\"}]}", try e.runText("(assoc-in [:c] $cmd) (assoc-in [:h] [$m {:cmd $cmd}])", "{}"));
    try fails("(assoc-in [:c] $nope)", "{}", "not bound");
}

test "errors name what is wrong" {
    try fails("(assoc-in [:a :b] 1)", "{:a 5}", "cannot look up :b in 5");
    try fails("(frob)", "{}", "no op frob");
    try fails("(assoc-in :a 1)", "{}", "a path is a vector");
    try fails("(assoc-in [:a] 1", "{}", "program:");
    try fails("(assoc-in [:a])", "{}", "assoc-in takes");
    try fails("(dissoc-in [])", "{}", "names something");
    try fails("(assoc-in [:b] 1)", "{:a}", "odd number");
    try fails(":a", "{}", "expected (op ...)");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var e: Engine = .{ .a = arena.allocator() };
    try testing.expectError(error.Syntax, e.runText("(assoc-in [:a] 1)", "{:a [1 2}"));
    try testing.expectError(error.Syntax, e.runText("(assoc-in [:a] 1)", "{:a \"open}"));
}

test "lenses: traversy's README examples" {
    try t("(update all-values inc)", "{:x 2 :y 4}", "{:x 3 :y 5}");
    try t("(view all-values)", "{:x 2 :y 4}", "2\n4\n");
    try t("(update (*> each all-values) inc)", "[{:x 1 :y 2} {:x 2 :y 7}]", "[{:x 2 :y 3} {:x 3 :y 8}]");
    try t("(view (*> each all-values))", "[{:x 1 :y 2} {:x 2 :y 7}]", "1\n2\n2\n7\n");
    try t("(update (only odd?) inc) (update (only odd?) inc)", "[1 2 3]", "[2 2 4]");
}

test "lenses: each kind of lens" {
    try t("(view it)", "{:a 1}", "{:a 1}\n");
    try t("(view nothing)", "{:a 1}", "");
    try t("(view each)", "{:x 2 :y 4}", "[:x 2]\n[:y 4]\n");
    try t("(view all-entries)", "#{1}", "1\n");
    try t("(view all-keys)", "{:x 2 :y 4}", ":x\n:y\n");
    try t("(view indexed)", "[:a :b]", "[0 :a]\n[1 :b]\n");
    try t("(update (*> indexed (in [1])) str)", "[:a :b]", "[\":a\" \":b\"]");
    try t("(view (in [:a :b]))", "{:a {:b 1}}", "1\n");
    try t("(view [:a :b])", "{:a {:b 1}}", "1\n");
    try t("(view (in [:a :zz] :none))", "{:a {:b 1}}", ":none\n");
    try t("(view (xth 1))", "(:a :b :c)", ":b\n");
    try t("(view (xth -1))", "[:a :b :c]", ":c\n");
    try t("(view (xth 9 :none))", "[:a]", ":none\n");
    try t("(view (*> all-values maybe))", "{:a 1 :b nil}", "1\n");
    try t("(view (conditionally map?))", "{:a 1} [2]", "{:a 1}\n");
    try t("(view (select-entries [:b :c]))", "{:a 1 :b 2 :c 3}", "[:b 2]\n[:c 3]\n");
    try t("(view (*> [:a] each))", "{:a [1 2]}", "1\n2\n");
    try t("(view (combine [:a] each))", "{:a [1 2]}", "1\n2\n");
    try t("(view (+> [:a] [:b]))", "{:a 1 :b 2}", "1\n2\n");
    try t("(view (both [:b] [:a]))", "{:a 1 :b 2}", "2\n1\n");
    try t("(view (*> (+> [:a] [:b]) (+> [:x] [:y])))", "{:a {:x 1 :y 2} :b {:x 3}}", "1\n2\n3\n");
    try t("(view (*>))", "1", "1\n");
    try t("(view (+>))", "1", "");
    try t("(view (*> each [1]))", "[[:a :b] [:c :d]]", ":b\n:d\n");
}

test "lenses: predicates" {
    const v = "[1 -2 0 :k \"s\" \"\" nil true [] [1] {:on true} {:on false}]";
    try t("(view (only string?))", v, "\"s\"\n\"\"\n");
    try t("(view (only (some-fn nil? true?)))", v, "nil\ntrue\n");
    try t("(view (only (every-pred coll? not-empty)))", v, "[1]\n{:on true}\n{:on false}\n");
    try t("(view (only :on))", v, "{:on true}\n");
    try t("(view (only (every-pred map? (complement :on))))", v, "{:on false}\n");
    try t("(view (only {:on false}))", v, "{:on false}\n");
    try t("(view (only #{:k 0}))", v, "0\n:k\n");
    try t("(view (only (every-pred number? pos?)))", v, "1\n");
    try t("(view (only (every-pred integer? even?)))", v, "-2\n0\n");
    try t("(view (only identity))", "[nil false 0]", "0\n");
    try t("(view (only :a))", "[#{:a} #{:b}]", "#{:a}\n");
    try fails("(view (only pos?))", "[:k]", "pos? takes a number");
    try fails("(view (only frob?))", "[]", "no predicate frob?");
    try fails("(view (only (frob 1)))", "[]", "is not a predicate");
}

test "lenses: update and put change what is there and create nothing" {
    try t("(update [:a] inc)", "{:a 1}", "{:a 2}");
    try t("(update [:b] (put 1))", "{:a 1}", "{:a 1}");
    try t("(update [:a :b] (put 1))", "{}", "{}");
    try t("(update [:a :b] (put 1))", "{:a 5}", "{:a 5}");
    try t("(update [:k] (put 1))", "[1]", "[1]");
    try t("(update [5] (put 1))", "[1]", "[1]");
    try t("(update [1] (put 1))", "[1]", "[1]");
    try t("(update (xth 7) inc)", "[1]", "[1]");
    try t("(update (in [:a] 0) inc)", "{}", "{}");
    try t("(update each (assoc :x 1))", "[{} {:x 0}]", "[{:x 1} {:x 1}]");
    try t("(update (*> [:hooks] (only (complement :on))) assoc :on true)", "{:hooks [{:id :a :on false} {:id :b :on true}]}", "{:hooks [{:id :a :on true} {:id :b :on true}]}");
    try t("(update (+> [:a] [:a]) inc)", "{:a 1}", "{:a 3}");
    try t("(update it (put {:fresh 1}))", ";; c\n{:a 1}\n", ";; c\n{:fresh 1}\n");
    try t("(update (*> [:hooks] (only {:id :b}) [:n]) inc)",
        \\;; hooks
        \\{:hooks [{:id :a :n 1} ; first
        \\         {:id :b :n 2} ; second
        \\         {:id :c :n 3}]}
        \\
    ,
        \\;; hooks
        \\{:hooks [{:id :a :n 1} ; first
        \\         {:id :b :n 3} ; second
        \\         {:id :c :n 3}]}
        \\
    );
    try fails("(update [:a] frob)", "{}", "no function frob");
    try fails("(update [:a] (put))", "{}", "put takes a value");
    try fails("(update [:a] (put 1) 2)", "{}", "not both");
}

test "lenses: an entry written back renames its key in place" {
    try t("(update (*> (select-entries [:a]) [0]) (put :renamed))", "{:a 1 ; one\n :b 2}", "{:renamed 1 ; one\n :b 2}");
    try t("(update (select-entries [:a]) (put [:z 9]))", "{:a 1 :b 2}", "{:z 9 :b 2}");
    try t("(update (*> [:deps] all-keys (conditionally #{foo/bar})) (put foo/baz))", "{:deps {foo/bar {:v 1}\n        q/r {:v 2}}}", "{:deps {foo/baz {:v 1}\n        q/r {:v 2}}}");
    try t("(view each)", "#:db{:host \"h\" :_/x 1}", "[:db/host \"h\"]\n[:x 1]\n");
    try t("(update (*> (select-entries [:db/port]) [0]) (put :db/p))", "#:db{:host \"h\" :port 1}", "#:db{:host \"h\" :p 1}");
    try t("(update all-keys identity)", "{:a 1 :b 2}", "{:a 1 :b 2}");
    try fails("(update all-keys (put :z))", "{:a 1 :b 2}", ":z would be a key of the map twice");
    // A swap passes through a collision and ends without one.
    try t("(update all-keys (put :t)) (update (*> (select-entries [:t]) [0]) (put :a))", "{:a 1}", "{:a 1}");
    try fails("(update (+> (*> (select-entries [:a]) [0]) (*> (select-entries [:b]) [0])) (put :z))", "{:a 1 :b 2}", ":z would be a key of the map twice");
    // A compound key edited inside, materialized before or not.
    try fails("(update (*> (select-entries [[1]]) [0] (+> [0] [0])) inc)", "{[1] :a [3] :b}", "[3] would be a key of the map twice");
    try fails("(update (*> (select-entries [[1]]) [0] [0]) inc) (update (*> (select-entries [[2]]) [0] [0]) inc)", "{[1] :a [3] :b}", "[3] would be a key");
    try t("(update (*> (select-entries [[1]]) [0] [0]) inc)", "{[1] :a [3] :b}", "{[2] :a [3] :b}");
    // In a namespaced map, the key as it reads there.
    try fails("(update (*> (select-entries [:ns/a]) [0]) (put :_/b))", "#:ns{:_/b 0 :a 1}", "cannot be written as a key of this #:ns map");
    try fails("(update (*> (select-entries [:ns/a]) [0]) (put :b))", "#:ns{:_/b 0 :a 1}", ":b would be a key of the map twice");
    try t("(update (*> (select-entries [:ns/a]) [0]) (put :ns/c))", "#:ns{:_/b 0 :a 1}", "#:ns{:_/b 0 :c 1}");
    try fails("(update each (put 3))", "{:a 1}", "an entry is a [key value] vector, not 3");
    try fails("(update each (put [1]))", "{:a 1}", "an entry is a [key value] vector");
    try fails("(update indexed (put [5 9]))", "[1 2]", "index of an element cannot change");
    try fails("(view indexed)", "{:a 1}", "indexed takes a sequence");
    try fails("(view (xth 0))", "{:a 1}", "xth takes a sequence");
}

test "lenses: delete" {
    try t("(delete (*> [:hooks] (only {:id :b})))", "{:hooks [{:id :a} ; first\n         {:id :b} ; second\n         {:id :c}]}", "{:hooks [{:id :a} ; first\n         {:id :c}]}");
    try t("(delete (*> each [1]))", "{:a 1 :b 2}", "{}");
    try t("(delete (*> each [0]))", "{:a 1 :b 2}", "{}");
    try t("(delete (select-entries [:a]))", "{:a 1 :b 2}", "{:b 2}");
    try t("(delete (only odd?))", "[1 2 3 4]", "[2 4]");
    try t("(delete (only odd?))", "#{1 2}", "#{2}");
    try t("(delete [:zz])", "{:a 1}", "{:a 1}");
    try t("(delete (conditionally :a))", ";; one\n{:a 1}\n;; two\n{:b 2}\n", ";; one\n;; two\n{:b 2}\n");
    try t("(delete it)", "{:a 1}\n", "");
    try t("(delete it) (assoc-in [:x] 1)", "{:a 1}", "");
    try t("(delete (conditionally :a)) (assoc :seen true)", "{:a 1} {:b 2}", "{:b 2 :seen true}");
}

test "lenses: view-single, bindings, errors" {
    try t("(view-single (xth 0))", "[1 2]", "1\n");
    try fails("(view-single each)", "[1 2]", "found 2 foci, but expected exactly 1");
    try fails("(view-single [:zz])", "{}", "found 0 foci");
    try fails("(view (frob))", "{}", "no lens frob");
    try fails("(view frob)", "{}", "no lens frob");
    try fails("(view :a)", "{}", ":a is not a lens");
    try fails("(view each each)", "{}", "view takes a lens");
    try fails("(view (combine each))", "{}", "combine takes two lenses");
    try fails("(view (xth :a))", "{}", "xth takes an index");
    try fails("(view (in :a))", "{}", "a path is a vector");
    try fails("(delete)", "{}", "delete takes a lens");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var e: Engine = .{ .a = arena.allocator() };
    const binds = [_]engine.Bind{.{ .name = "l", .form = try e.atom("(*> each [1])") }};
    e.binds = &binds;
    try testing.expectEqualStrings("{:a 2}", try e.runText("(update $l inc)", "{:a 1}"));
}

test "lenses: (+> ...) branches at each focus" {
    try t("(view (*> each (+> [0] [1])))", "[[:a 1] [:b 2]]", ":a\n1\n:b\n2\n");
    // The predicate before the branch is not asked again between them.
    try t("(update (*> (only {:n 1}) (+> [:n] [:a])) inc)", "[{:n 1 :a 2}]", "[{:n 2 :a 3}]");
    try t("(view (*> (+> [:a] [:b]) (+> [:x] [:y])))", "{:a {:x 1 :y 2} :b {:x 3}}", "1\n2\n3\n");
    try t("(delete (+> [:a] [:b]))", "{:a 1 :b 2 :c 3}", "{:c 3}");
}

test "lenses: a set keeps one of the members a write makes equal" {
    try t("(update each (put 0))", "#{1 2}", "#{0}");
    try t("(update (xth 1) (put 1))", "#{1 2 3}", "#{1 3}");
    try t("(update (*> each [:a]) (put 1))", "#{{:a 1} {:a 2}}", "#{{:a 1}}");
    try t("(update [:old] (put :new))", "#{:old :keep}", "#{:new :keep}");
    try t("(update [:old] (put :keep))", "#{:old :keep}", "#{:keep}");
    try t("(assoc-in [*] 0)", "#{1 2}", "#{0}");
    try fails("(assoc-in [:old] :new)", "#{:old}", "cannot be changed in place");
}

test "lenses: views of one value are edited apart" {
    try t("(assoc :a 1) (view (both it it)) (update [:a] inc)", "{:a 0}", "{:a 2}\n{:a 2}\n");
}

test "lenses: an empty document has nothing to focus on" {
    try t("(update it (put 1))", "", "");
    try t("(update it (put 1))", ";; c\n", ";; c\n");
    try t("(assoc-in [] 1)", "", "1\n");
}

test "lenses: a walk that finds nothing leaves every byte" {
    try t("(update (*> all-values [:missing]) (put 0))", "{:a{}:b 2}", "{:a{}:b 2}");
    try t("(update (*> each (only nil?)) (put 0))", "{:a[1]:b 2}", "{:a[1]:b 2}");
    try t("(update (*> each [0]) identity)", "{[1]{}}", "{[1]{}}");
}

test "lenses: numbers by what they read as" {
    const v = "[2/3 1 1N 0x1F 1.5M 2.5 -3/4]";
    try t("(view (only integer?))", v, "1\n1N\n0x1F\n");
    try t("(view (only int?))", v, "1\n0x1F\n");
    try t("(view (only double?))", v, "2.5\n");
    try t("(view (only (every-pred integer? odd?)))", v, "1\n1N\n0x1F\n");
    try t("(view (only neg?))", v, "-3/4\n");
    try t("(view (only number?))", "[2/3 :k]", "2/3\n");
    try t("(view (only odd?))", "[99999999999999999999999N 2]", "99999999999999999999999N\n");
}

test "lenses: many removals in one collection" {
    try t("(delete (only odd?))", "[1 2 3 4 5]", "[2 4]");
    try t("(delete (only odd?))", "[1\n 2 ; two\n 3\n 4\n 5]", "[2 ; two\n 4]");
    try t("(dissoc-in [*])", "{:a 1 ; one\n :b 2}", "{}");
    try t("(delete (conditionally odd?))", "1 2 3 4\n", "2 4\n");
    try t("(delete (conditionally odd?))", ";; a\n1\n;; b\n2\n3\n", ";; a\n;; b\n2\n");
}

test "lenses: a delete through (+> ...) removes what each path named at the start" {
    try t("(delete (+> [0] [1]))", "[0 1 2]", "[2]");
    try t("(delete (+> [0] [0] (xth 0)))", "[0 1 2]", "[1 2]");
    try t("(delete (+> [:a :b] [:a] [:c]))", "{:a {:b 1} :c 2}", "{}");
    try t("(delete (+> (*> (select-entries [:a]) [0]) (*> each [1])))", "{:a 1 :b 2}", "{}");
    try t("(delete (*> each [:b]))", "#{{:a 1 :b 1} {:a 1}}", "#{{:a 1}}");
    try t("(delete (+> (only odd?) (only #{1 2})))", "[1 2 3 4]", "[4]");
}

test "lenses: keys and members equal as the reader reads them" {
    try fails("(update (*> (select-entries [:a]) [0]) (put +1))", "{1 :keep :a 2}", "+1 would be a key of the map twice");
    try fails("(update (*> (select-entries [\"a\"]) [0]) (put \"b\"))", "{\"a\" 1 \"\\u0062\" 2}", "would be a key of the map twice");
    try t("(update (only #{2}) (put +1))", "#{1 2}", "#{1}");
    try t("(update (only #{2}) (put 0x1))", "#{1 2}", "#{1}");
    try t("(update all-keys (put #:db{:x 1}))", "{:a 2}", "{#:db{:x 1} 2}");
    try t("(view [#:db{:x 1}])", "{#:db{:x 1} :a}", ":a\n");
}

test "lenses: symbol keys of a namespaced map" {
    try t("(view all-keys)", "#:db{host 1 _/other 2}", "db/host\nother\n");
    try t("(update all-keys (put db/host))", "#:db{:a 1}", "#:db{host 1}");
    try t("(update all-keys (put host))", "#:db{:a 1}", "#:db{_/host 1}");
    try t("(get-in [db/host])", "#:db{host 1}", "1\n");
}

test "lenses: an empty document stays for the ops after a lens" {
    try t("(update it identity) (assoc-in [:a] 1)", "", "{:a 1}\n");
    try t("(delete it) (assoc-in [:a] 1)", "", "{:a 1}\n");
}

test "lenses: numbers read exactly" {
    try t("(view (only odd?))", "[3r10 2r11 017 0x10 4]", "3r10\n2r11\n017\n");
    try t("(view (only zero?))", "[1E-400M 0.0 -0 0x0 -2/3 0/5]", "0.0\n-0\n0x0\n0/5\n");
    try t("(view (only neg?))", "[1E-400M -0.0 -2/3 -1.5e3 -1E-400M]", "-2/3\n-1.5e3\n-1E-400M\n");
}

test "lenses: a lens delete inside keys is checked once its removals are made" {
    try fails("(update (*> all-keys [0]) inc) (delete (*> all-keys [0]))", "{[0 9] :a [1 9] :b}", "[9] would be a key of the map twice");
    try t("(delete (*> all-keys [0]))", "{[1 2] :a}", "{[2] :a}");
    try t("(delete (*> all-keys [0]))", "{[1 2]{}}", "{[2]{}}");
}

test "lenses: members and keys by value, nested sets included" {
    try t("(update [:x] (put 36rAN))", "#{10 :x}", "#{10 36rAN}");
    try t("(update (only #{[2]}) (put [+1]))", "#{[1] [2]}", "#{[1]}");
    try t("(update (only #{[2]}) (put (1)))", "#{[1] [2]}", "#{[1]}");
    try t("(update (only #{1.0}) (put -0.0))", "#{0.0 1.0}", "#{0.0}");
    try t("(update (only #{{:a 1}}) (put {:x/b 2}))", "#{{:a 1} #:x{:b 2}}", "#{{:x/b 2}}");
    try t("(delete (+> [:x] (*> (xth 0) each [:b])))", "#{#{{:a 1 :b 1} {:a 1}} :x}", "#{#{{:a 1}}}");
    try t("(update (only #{1}) (put ##NaN))", "#{##NaN 1}", "#{##NaN ##NaN}");
}

test "lenses: ##NaN and the infinities" {
    try t("(delete (only zero?))", "[##NaN ##Inf ##-Inf 0]", "[##NaN ##Inf ##-Inf]");
    try t("(view (only neg?))", "[##NaN ##Inf ##-Inf 0]", "##-Inf\n");
    try t("(view (only pos?))", "[##NaN ##Inf ##-Inf 0]", "##Inf\n");
}

test "lenses: an empty document gives a view nothing" {
    try t("(view (conditionally odd?))", "", "");
    try t("(view it)", ";; c\n", "");
    try fails("(view-single it)", "", "found 0 foci");
}

test "lenses: review round 4" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var e: Engine = .{ .a = arena.allocator() };
    const binds = [_]engine.Bind{.{ .name = "n", .form = try e.atom("0") }};
    e.binds = &binds;
    try testing.expectEqualStrings("[{:n 1} {:n 0}]", try e.runText("(update each (put {:n $n})) (update [0 :n] inc)", "[1 2]"));
    try testing.expectEqualStrings("[[{:n 1}] [{:n 0}]]", try e.runText("(update each (conj {:n $n})) (update [0 0 :n] inc)", "[[] []]"));
    try t("(update each identity)", "[{}{}]", "[{}{}]");
    try t("(update each identity)", "#{8 10r010}", "#{8 10r010}");
    try t("(update each (put ##NaN))", "#{1 2}", "#{##NaN ##NaN}");
}

test "arithmetic refuses the numbers it cannot do exactly" {
    try table(&.{
        .{ .p = "(update-in [:n] inc)", .i = "{:n 0x10}" },
        .{ .p = "(update-in [:n] + 0x10)", .i = "{:n 1}" },
        .{ .p = "(update-in [:n] inc)", .i = "{:n 017}" },
        .{ .p = "(update-in [:n] + 017)", .i = "{:n 1}" },
        .{ .p = "(update-in [:n] inc)", .i = "{:n 08}" },
        .{ .p = "(update-in [:n] + 08)", .i = "{:n 1}" },
        .{ .p = "(update-in [:n] inc)", .i = "{:n 010}" },
        .{ .p = "(update-in [:n] + 010)", .i = "{:n 1}" },
        .{ .p = "(update-in [:n] inc)", .i = "{:n 2r101}" },
        .{ .p = "(update-in [:n] + 2r101)", .i = "{:n 1}" },
        .{ .p = "(update-in [:n] inc)", .i = "{:n 9223372036854775808}" },
        .{ .p = "(update-in [:n] + 9223372036854775808)", .i = "{:n 1}" },
        .{ .p = "(update-in [:n] inc)", .i = "{:n -9223372036854775809}" },
        .{ .p = "(update-in [:n] + -9223372036854775809)", .i = "{:n 1}" },
        .{ .p = "(update-in [:n] inc)", .i = "{:n 1/2}" },
        .{ .p = "(update-in [:n] + 1/2)", .i = "{:n 1}" },
        .{ .p = "(update-in [:n] inc)", .i = "{:n 1N}" },
        .{ .p = "(update-in [:n] + 1N)", .i = "{:n 1}" },
        .{ .p = "(update-in [:n] inc)", .i = "{:n 1.5M}" },
        .{ .p = "(update-in [:n] + 1.5M)", .i = "{:n 1}" },
        .{ .p = "(update-in [:n] inc)", .i = "{:n ##Inf}" },
        .{ .p = "(update-in [:n] + ##Inf)", .i = "{:n 1}" },
        .{ .p = "(update-in [:n] inc)", .i = "{:n ##-Inf}" },
        .{ .p = "(update-in [:n] + ##-Inf)", .i = "{:n 1}" },
        .{ .p = "(update-in [:n] inc)", .i = "{:n ##NaN}" },
        .{ .p = "(update-in [:n] + ##NaN)", .i = "{:n 1}" },
        .{ .p = "(update-in [:n] * 10)", .i = "{:n 1e308}" },
        .{ .p = "(update-in [:n] inc)", .i = "{:n 1e400}" },
        .{ .p = "(+ 1e400)", .i = "1" },
        .{ .p = "(+ 1 0x10)", .i = "1" },
        .{ .p = "(- 1/2)", .i = "1.5" },
        .{ .p = "(inc)", .i = "9007199254740993", .w = "9007199254740994" },
        .{ .p = "(+ 1 0.5)", .i = "9007199254740993", .w = "9007199254740994.0" },
        .{ .p = "(+ 1 0.5)", .i = "9223372036854775807" },
        .{ .p = "(inc)", .i = "08.5", .w = "9.5" },
    });
}

test "a function takes * and {:k v} as plain keys" {
    try table(&.{
        .{ .p = "(merge {* 5})", .i = "{:a 1 :b 2}", .w = "{:a 1 :b 2 * 5}" },
        .{ .p = "(conj [* 5])", .i = "{:a 1 :b 2}", .w = "{:a 1 :b 2 * 5}" },
        .{ .p = "(into {* 5})", .i = "{:a 1 :b 2}", .w = "{:a 1 :b 2 * 5}" },
        .{ .p = "(update-in [:m] merge {* 5})", .i = "{}", .w = "{:m {* 5}}" },
        .{ .p = "(assoc * 5)", .i = "{:a 1 * 2}", .w = "{:a 1 * 5}" },
        .{ .p = "(dissoc *)", .i = "{:a 1 * 2}", .w = "{:a 1}" },
        .{ .p = "(assoc {:id 1} 0)", .i = "[{:id 1}]" },
        .{ .p = "(update-in [:m] assoc * 1)", .i = "{:m {:a 0}}", .w = "{:m {:a 0 * 1}}" },
        .{ .p = "(update each (assoc {:id 1} 2))", .i = "[{{:id 1} 1}]", .w = "[{{:id 1} 2}]" },
        .{ .p = "(dissoc {:id 1})", .i = "#{{:id 1 :n 2} {:id 1}}", .w = "#{{:id 1 :n 2}}" },
        .{ .p = "(dissoc {:id 1})", .i = "[{:id 1}]" },
        .{ .p = "(assoc-in [*] 1)", .i = "{* 0 :a 0}", .w = "{* 1 :a 1}" },
    });
}

test "entries of a #:ns map keep their full keys when they are merged" {
    try table(&.{
        .{ .p = "(merge #:db{:host 1})", .i = "{:a 1}", .w = "{:a 1 :db/host 1}" },
        .{ .p = "(conj #:db{:host 1})", .i = "{:a 1}", .w = "{:a 1 :db/host 1}" },
        .{ .p = "(into #:db{:host 1})", .i = "{:a 1}", .w = "{:a 1 :db/host 1}" },
        .{ .p = "(merge #:db{:host 9})", .i = "{:db/host 1 :host 2}", .w = "{:db/host 9 :host 2}" },
        .{ .p = "(merge #:db{:host 9 :_/x 2})", .i = "#:db{:host 1}", .w = "#:db{:host 9 :_/x 2}" },
        .{ .p = "(merge #:web{:port 1})", .i = "#:db{:host 1}", .w = "#:db{:host 1 :web/port 1}" },
        .{ .p = "(merge #:db{s 1 :_/x 2 \"k\" 3 :o/y 4})", .i = "{}", .w = "{db/s 1 :x 2 \"k\" 3 :o/y 4}" },
        .{ .p = "(update-in [:a] merge #:db{:host 1})", .i = "{}", .w = "{:a {:db/host 1}}" },
    });
}

test "a value put after its neighbour with no space between keeps apart when edited again" {
    try table(&.{
        .{ .p = "(update (conditionally vector?) (put #tag [])) (update (conditionally vector?) conj 1)", .i = "a[]", .w = "a #tag [1]" },
        .{ .p = "(update (conditionally vector?) (put #tag [])) (update (conditionally vector?) (put #tag [1])) (update (conditionally vector?) conj 2)", .i = "a[]", .w = "a #tag [1 2]" },
        .{ .p = "(assoc-in [1] #tag []) (update-in [1] conj 1)", .i = "[a[]]", .w = "[a #tag [1]]" },
        .{ .p = "(update-in [0] conj 3)", .i = "[[1][2]]", .w = "[[1 3][2]]" },
        .{ .p = "(conj 3)", .i = "[1][2]", .w = "[1 3][2 3]" },
        .{ .p = "(update-in [:a] assoc :x 1)", .i = "{:a{}:b{}}", .w = "{:a{:x 1}:b{}}" },
    });
}

test "a new key that reads as one already there is refused" {
    try table(&.{
        .{ .p = "(assoc-in [1] :b)", .i = "{0x1 :a}" },
        .{ .p = "(assoc-in [1] :b)", .i = "{+1 :a}" },
        .{ .p = "(assoc-in [1N] :b)", .i = "{1 :a}" },
        .{ .p = "(assoc-in [\"a\"] :b)", .i = "{\"\\u0061\" :a}" },
        .{ .p = "(assoc-in [(1 2)] :b)", .i = "{[1 2] :a}" },
        .{ .p = "(assoc-in [1.00] :b)", .i = "{1.0 :a}" },
        .{ .p = "(assoc-in [#{+1 2}] :b)", .i = "{#{1 2} :a}" },
        .{ .p = "(assoc 1 :b)", .i = "{0x1 :a}" },
        .{ .p = "(merge {1 :b})", .i = "{0x1 :a}" },
        .{ .p = "(conj {1 :b})", .i = "{0x1 :a}" },
        .{ .p = "(conj [1 :b])", .i = "{0x1 :a}" },
        .{ .p = "(into {1 :b})", .i = "{0x1 :a}" },
        .{ .p = "(merge {1 :x} {+1 :y})", .i = "{}" },
        .{ .p = "(assoc-in [1 :x] :b)", .i = "{0x1 {}}" },
        .{ .p = "(assoc-in [:_/x] 2)", .i = "#:db{:_/x 1}" },
        .{ .p = "(assoc-in [1/2] :b)", .i = "{2/4 :a}" },
        .{ .p = "(assoc-in [\\a] :b)", .i = "{\\u0061 :a}" },
        .{ .p = "(assoc-in [##Inf] :b)", .i = "{1e1000 :a}" },
        .{ .p = "(assoc-in [{:db/x 1}] :b)", .i = "{#:db{:x 1} :a}" },
        .{ .p = "(assoc-in [2/1] :b)", .i = "{2 :a}" },
        .{ .p = "(assoc-in [#a 1] :b)", .i = "{#b 1 :a}", .w = "{#b 1 :a #a 1 :b}" },
        .{ .p = "(assoc-in [\"b\"] :b)", .i = "{\"\\u0061\" :a}", .w = "{\"\\u0061\" :a \"b\" :b}" },
        .{ .p = "(assoc-in [1.0] :b)", .i = "{1 :a}", .w = "{1 :a 1.0 :b}" },
        .{ .p = "(merge {:k0 0 :k1 1 :k2 2 :k3 3 :k4 4 :k5 5 :k6 6 :k7 7 :k8 8 :k9 9 1 :b})", .i = "{0x1 :a}" },
        .{ .p = "(merge {:k0 0 :k1 1 :k2 2 :k3 3 :k4 4 :k5 5 :k6 6 :k7 7 :k8 8 :k9 9 :a 2})", .i = "{:a 1 :k3 :old}", .w = "{:a 2 :k3 3 :k0 0 :k1 1 :k2 2 :k4 4 :k5 5 :k6 6 :k7 7 :k8 8 :k9 9}" },
        .{ .p = "(merge #:db{:k0 0 :k1 1 :k2 2 :k3 3 :k4 4 :k5 5 :k6 6 :k7 7 :k8 8 :k9 9})", .i = "#:db{:k3 :old}", .w = "#:db{:k3 3 :k0 0 :k1 1 :k2 2 :k4 4 :k5 5 :k6 6 :k7 7 :k8 8 :k9 9}" },
        .{ .p = "(assoc-in [+1] :c)", .i = "{1 :a +1 :b}", .w = "{1 :a +1 :c}", .unread = true },
    });
}

test "conj and into add no member the set already holds" {
    try table(&.{
        .{ .p = "(conj +1)", .i = "#{ 1 }", .w = "#{ 1 }" },
        .{ .p = "(conj \"a\")", .i = "#{\"\\u0061\"}", .w = "#{\"\\u0061\"}" },
        .{ .p = "(conj (1 2))", .i = "#{[1 2]}", .w = "#{[1 2]}" },
        .{ .p = "(into [1 0x1])", .i = "#{1N}", .w = "#{1N}" },
        .{ .p = "(into [2 +2])", .i = "#{1}", .w = "#{1 2}" },
        .{ .p = "(conj 1.0)", .i = "#{1}", .w = "#{1 1.0}" },
        .{ .p = "(conj 1/2 \\a)", .i = "#{2/4 \\u0061}", .w = "#{2/4 \\u0061}" },
        .{ .p = "(conj #{+2 1})", .i = "#{#{1 2}}", .w = "#{#{1 2}}" },
        .{ .p = "(into [10 11 12 13 14 15 16 17 18 19 +10 0xB 20])", .i = "#{12 1}", .w = "#{12 1 10 11 13 14 15 16 17 18 19 20}" },
        .{ .p = "(conj 2)", .i = "#{1 +1}", .w = "#{1 +1 2}", .unread = true },
        .{ .p = "(into [10 11 12 13 14 15 16 17 18 19])", .i = "#{1 +1}", .w = "#{1 +1 10 11 12 13 14 15 16 17 18 19}", .unread = true },
    });
}

test "a program value with a key or a member twice is refused once its names are bound" {
    try table(&.{
        .{ .p = "(assoc-in [:m] {$k 1 :a 2})", .i = "{}", .binds = &.{.{ "k", ":a" }} },
        .{ .p = "(assoc-in [:m] #{$k 1})", .i = "{}", .binds = &.{.{ "k", "+1" }} },
        .{ .p = "(assoc-in [:m] {$k 1 $j 2})", .i = "{}", .binds = &.{ .{ "k", "1" }, .{ "j", "0x1" } } },
        .{ .p = "(assoc-in [:m] {1 :a 1N :b})", .i = "{}" },
        .{ .p = "(assoc-in [:m] [{:x #{[1] (1)}}])", .i = "{}" },
        .{ .p = "(assoc-in [:m] {$k 1 :a 2})", .i = "{}", .w = "{:m {:b 1 :a 2}}", .binds = &.{.{ "k", ":b" }} },
        .{ .p = "(assoc-in [:m] {$k 1 $j 2})", .i = "{}", .w = "{:m {1 1 2 2}}", .binds = &.{ .{ "k", "1" }, .{ "j", "2" } } },
    });
}

test "a key or a member twice in the input passes through when nothing touches it" {
    try table(&.{
        .{ .p = "(assoc-in [:b] 2)", .i = "{1 :a +1 :c :b 1}", .w = "{1 :a +1 :c :b 2}", .unread = true },
        .{ .p = "(update [{:id 1}] assoc :x 1)", .i = "#{1 +1 {:id 1}}", .w = "#{1 +1 {:id 1 :x 1}}", .unread = true },
        .{ .p = "(update (*> all-keys (conditionally #{:b})) (put :c))", .i = "{:a 1 :a 2 :b 3}", .w = "{:a 1 :a 2 :c 3}", .unread = true },
        .{ .p = "(update [:x] (put :y))", .i = "#{1 +1 :x}", .w = "#{1 +1 :y}", .unread = true },
        .{ .p = "(update (only string?) str \"x\")", .i = "#{1 +1 :a}", .w = "#{1 +1 :a}", .unread = true },
        .{ .p = "(update each identity)", .i = "#{1 +1}", .w = "#{1 +1}", .unread = true },
        .{ .p = "(delete (only nil?))", .i = "#{1 +1 2}", .w = "#{1 +1 2}", .unread = true },
        .{ .p = "(update (*> all-keys (conditionally string?)) str \"x\")", .i = "{:a 1 :a 2}", .w = "{:a 1 :a 2}", .unread = true },
        .{ .p = "(update all-values identity)", .i = "{[1] 1 [1] 2}", .w = "{[1] 1 [1] 2}", .unread = true },
        .{ .p = "(update [:zz] (put 1))", .i = "#{1 +1}", .w = "#{1 +1}", .unread = true },
        .{ .p = "(update (*> each (conditionally map?) (in [:zz])) inc)", .i = "#{1 +1 {}}", .w = "#{1 +1 {}}", .unread = true },
        .{ .p = "(delete (*> each [:x]))", .i = "#{1 +1 {:x 1 :y 2}}", .w = "#{1 +1 {:y 2}}", .unread = true },
        .{ .p = "(update (only #{+1}) (put 2))", .i = "#{1 +1 2}", .w = "#{1 2}", .unread = true },
    });
}

test "conj onto a list puts the new element after a leading comment, laid out as the others" {
    try table(&.{
        .{ .p = "(conj 0)", .i = "(1 2)", .w = "(0 1 2)" },
        .{ .p = "(conj 0)", .i = "(\n 1\n 2)", .w = "(\n 0\n 1\n 2)" },
        .{ .p = "(conj 0)", .i = "( ; head\n 1 2)", .w = "( ; head\n 0 1 2)" },
        .{ .p = "(conj 0)", .i = "(;; first\n 1\n ;; second\n 2)", .w = "(;; first\n 0\n 1\n ;; second\n 2)" },
        .{ .p = "(conj 0)", .i = "(1\n 2\n 3)", .w = "(0\n 1\n 2\n 3)" },
        .{ .p = "(conj 0)", .i = "(1, 2)", .w = "(0, 1, 2)" },
        .{ .p = "(conj 0)", .i = "(1 ; one\n 2)", .w = "(0\n 1 ; one\n 2)" },
        .{ .p = "(conj 0)", .i = "(\n 1 2)", .w = "(\n 0 1 2)" },
        .{ .p = "(conj 0)", .i = "(1)", .w = "(0 1)" },
        .{ .p = "(conj 0)", .i = "(1\n )", .w = "(0\n 1\n )" },
        .{ .p = "(conj 0)", .i = "(#_x 1)", .w = "(0 #_x 1)" },
        .{ .p = "(conj 1 2)", .i = "()", .w = "(2 1)" },
        .{ .p = "(into [1 2 3])", .i = "(\n  0)", .w = "(\n  3\n  2\n  1\n  0)" },
        .{ .p = "(conj 0)", .i = "( ; head\n 1\n )", .w = "( ; head\n 0\n 1\n )" },
    });
}

test "into, first, last, keys: entries and keys as Clojure gives them" {
    try table(&.{
        .{ .p = "(into [2 3] (4))", .i = "[1]", .w = "[1 2 3 4]" },
        .{ .p = "(into [2 3])", .i = "(1)", .w = "(3 2 1)" },
        .{ .p = "(into [1 2])", .i = "#{1}", .w = "#{1 2}" },
        .{ .p = "(into {:b 2 :c 3})", .i = "{:a 1}", .w = "{:a 1 :b 2 :c 3}" },
        .{ .p = "(into [[:b 2]])", .i = "{:a 1}", .w = "{:a 1 :b 2}" },
        .{ .p = "(into {:b 2 :c 3})", .i = "[1]", .w = "[1 [:b 2] [:c 3]]" },
        .{ .p = "(into {:b 2})", .i = "#{1}", .w = "#{1 [:b 2]}" },
        .{ .p = "(into nil)", .i = "[1]", .w = "[1]" },
        .{ .p = "(into 5)", .i = "[1]" },
        .{ .p = "(keys)", .i = "{:a 1 #_x :b 2}", .w = "[:a :b]" },
        .{ .p = "(vals)", .i = "{:a 1 :b [2]}", .w = "[1 [2]]" },
        .{ .p = "(count)", .i = "{:a 1 :b 2}", .w = "2" },
        .{ .p = "(count)", .i = "[1 #_2 3]", .w = "2" },
        .{ .p = "(count)", .i = "nil", .w = "0" },
        .{ .p = "(first)", .i = "[1 2]", .w = "1" },
        .{ .p = "(last)", .i = "(1 2)", .w = "2" },
        .{ .p = "(first)", .i = "{:a 1 :b 2}", .w = "[:a 1]" },
        .{ .p = "(last)", .i = "{:a 1 :b 2}", .w = "[:b 2]" },
        .{ .p = "(keys)", .i = "#:db{:host 1 :_/x 2 :o/y 3 s 4}", .w = "[:db/host :x :o/y db/s]" },
        .{ .p = "(first)", .i = "#:db{:host 1}", .w = "[:db/host 1]" },
        .{ .p = "(update-in [:a] first)", .i = "{:a []}", .w = "{:a nil}" },
        .{ .p = "(count)", .i = "#q [1 2]", .w = "2" },
        .{ .p = "(keys)", .i = "[1]" },
        .{ .p = "(count)", .i = "5" },
        .{ .p = "(into #:db{:a 1})", .i = "[]", .w = "[[:db/a 1]]" },
        .{ .p = "(update-in [:v] into {:a 1})", .i = "{}", .w = "{:v [[:a 1]]}" },
        .{ .p = "(last)", .i = "#:db{:a 1 s 2}", .w = "[db/s 2]" },
        .{ .p = "(first)", .i = "{}", .w = "nil" },
        .{ .p = "(get-in [:m]) (first) (first)", .i = "{:m {:a 1}}", .w = ":a\n" },
        .{ .p = "(update each last)", .i = "{:a 1}" },
    });
}

test "a function refuses arguments it does not take" {
    try table(&.{
        .{ .p = "(update-in [:a] not 1)", .i = "{:a true}" },
        .{ .p = "(count 1)", .i = "[1]" },
        .{ .p = "(sort >)", .i = "[1 2]" },
        .{ .p = "(keys :a)", .i = "{:a 1}" },
        .{ .p = "(vals 1)", .i = "{:a 1}" },
        .{ .p = "(first 2)", .i = "[1 2]" },
        .{ .p = "(last 2)", .i = "[1 2]" },
        .{ .p = "(identity 1)", .i = "[1 2]" },
        .{ .p = "(update [:zz] sort >)", .i = "{}" },
        .{ .p = "(update [:zz] (count 1))", .i = "{}" },
    });
}

test "a bound name stands anywhere in a program" {
    try table(&.{
        .{ .p = "(assoc-in [:a] #inst $d)", .i = "{}", .w = "{:a #inst \"2020-01-01\"}", .binds = &.{.{ "d", "\"2020-01-01\"" }} },
        .{ .p = "(assoc-in [:a] ^{:doc $d} {:x 1})", .i = "{}", .w = "{:a ^{:doc \"t\"} {:x 1}}", .binds = &.{.{ "d", "\"t\"" }} },
        .{ .p = "(assoc-in [:a] ^$m [1])", .i = "{}", .w = "{:a ^:k [1]}", .binds = &.{.{ "m", ":k" }} },
        .{ .p = "(assoc-in [:a] #tag [$d])", .i = "{}", .w = "{:a #tag [\"t\"]}", .binds = &.{.{ "d", "\"t\"" }} },
        .{ .p = "(assoc-in [:a] $nope)", .i = "{}" },
        .{ .p = "(assoc-in [:a] [1 {:b $nope}])", .i = "{}" },
        .{ .p = "(assoc-in [:a] $v)", .i = "{}", .w = "{:a $x}", .binds = &.{.{ "v", "$x" }} },
        .{ .p = "(assoc-in [:a] \"$v\")", .i = "{}", .w = "{:a \"$v\"}", .binds = &.{.{ "v", "1" }} },
        .{ .p = "(assoc-in [:a] [1 #_$nope])", .i = "{}", .w = "{:a [1 #_$nope]}" },
        .{ .p = "(assoc-in [:a] #inst $nope)", .i = "{}" },
        .{ .p = "(assoc-in [:a] ^{:doc $nope} {:x 1})", .i = "{}" },
        .{ .p = "(assoc-in [:a] #foo [#bar $d])", .i = "{}", .w = "{:a #foo [#bar \"t\"]}", .binds = &.{.{ "d", "\"t\"" }} },
        .{ .p = "(assoc-in [:a] '$x)", .i = "{}", .w = "{:a '1}", .binds = &.{.{ "x", "1" }} },
        .{ .p = "(assoc-in [:a] ^$m x)", .i = "{}", .binds = &.{.{ "m", "5" }} },
        .{ .p = "(assoc-in [:a] ^$m x)", .i = "{}", .w = "{:a ^{:k 1} x}", .binds = &.{.{ "m", "{:k 1}" }} },
        .{ .p = "(assoc-in [:a] #$t [1])", .i = "{}", .binds = &.{.{ "t", "x" }} },
        .{ .p = "(assoc-in [:a] [\"x\"$n\"y\"])", .i = "{}", .w = "{:a [\"x\" 1 \"y\"]}", .binds = &.{.{ "n", "1" }} },
        .{ .p = "(assoc-in [:a] [$n #_($n $nope) ; $nope\n 2])", .i = "{}", .w = "{:a [1 #_($n $nope) ; $nope\n 2]}", .binds = &.{.{ "n", "1" }} },
        .{ .p = "(assoc-in [:a] $v)", .i = "{}", .w = "{:a [1 ; one\n 2]}", .binds = &.{.{ "v", "[1 ; one\n 2]" }} },
        .{ .p = "(assoc-in [$k $k] $k)", .i = "{}", .w = "{x {x x}}", .binds = &.{.{ "k", "x" }} },
    });
}

test "a path of more than 512 segments is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const forms = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "(assoc-in [", ":a ", "] 1)" },
        .{ "(get-in [", ":a ", "])" },
        .{ "(dissoc-in [", ":a ", "])" },
        .{ "(update (*> ", "each ", ") inc)" },
        .{ "(view (+> it (*> ", "[:a] ", ")))" },
        .{ "(view (in [", ":a ", "] 1))" },
    };
    for (forms) |f| for ([_]struct { usize, bool }{ .{ 500, true }, .{ 513, false }, .{ 100_000, false } }) |n| {
        var e: Engine = .{ .a = a };
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(a, f[0]);
        for (0..n[0]) |_| try text.appendSlice(a, f[1]);
        try text.appendSlice(a, f[2]);
        const got = e.runText(text.items, "{}");
        if (n[1]) {
            _ = try got;
        } else {
            if (got) |_| return error.ExpectedFailure else |err| try testing.expectEqual(error.Fail, err);
            try testing.expect(std.mem.find(u8, e.msg, "512") != null);
        }
    };
}

test "lenses: a symbol a #:ns map writes as _/nil is not nil" {
    try table(&.{
        .{ .p = "(delete (select-entries [nil]))", .i = "#:db{_/nil 1 nil 2}", .w = "#:db{_/nil 1}" },
        .{ .p = "(get-in [nil])", .i = "#:db{_/nil 1}", .w = "" },
        .{ .p = "(view (select-entries [nil]))", .i = "#:db{_/nil 1 nil 2}", .w = "[nil 2]\n" },
        .{ .p = "(merge #:db{_/nil 1})", .i = "{}" },
    });
}

test "lenses: renamed keys are checked once the op is done, in what is left" {
    try table(&.{
        .{ .p = "(update (+> (*> all-keys (conditionally #{1})) (*> all-keys (conditionally #{+2}))) inc)", .i = "{1 :a +2 :b}", .w = "{2 :a 3 :b}" },
        .{ .p = "(delete (+> (*> [:x] all-keys [0]) [:x]))", .i = "{:x {[1 9] :a [2 9] :b}}", .w = "{}" },
        .{ .p = "(delete (+> (*> [:x] all-keys [0]) it))", .i = "{:x {[1 9] :a [2 9] :b}}", .w = "" },
        .{ .p = "(delete (+> (*> [:x] each [0]) [:x]))", .i = "{:x #{[1 9] [2 9]} :y 1}", .w = "{:y 1}" },
        .{ .p = "(update (*> all-keys (conditionally #{1})) inc)", .i = "{1 :a +2 :b}" },
    });
}

test "lenses: ratios, characters, infinities and tags compare as the reader does" {
    try table(&.{
        .{ .p = "(update (only string?) (put 1/2))", .i = "#{2/4 \"x\"}", .w = "#{2/4}" },
        .{ .p = "(update (only string?) (put \\a))", .i = "#{\\u0061 \"x\"}", .w = "#{\\u0061}" },
        .{ .p = "(update (only string?) (put ##Inf))", .i = "#{1e1000 \"x\"}", .w = "#{1e1000}" },
        .{ .p = "(update (only string?) (put 1))", .i = "#{#a #b 0 #a#b 0 \"x\"}", .w = "#{#a #b 0 #a#b 0 1}" },
        .{ .p = "(update (only string?) (put #a #b 0))", .i = "#{#a #b 0 \"x\"}", .w = "#{#a #b 0}" },
        .{ .p = "(update (only string?) (put 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF))", .i = "#{340282366920938463463374607431768211455 \"x\"}", .w = "#{340282366920938463463374607431768211455}" },
    });
}

test "lenses: a rename that changes only the key's metadata is written" {
    try table(&.{
        .{ .p = "(update all-keys (put ^:private foo))", .i = "{foo 1}", .w = "{^:private foo 1}" },
        .{ .p = "(update all-keys (put foo))", .i = "{^:private foo 1}", .w = "{foo 1}" },
        .{ .p = "(update all-keys (put ^:private db/foo))", .i = "#:db{foo 1}", .w = "#:db{^:private foo 1}" },
        .{ .p = "(update all-keys (put foo))", .i = "{foo 1}", .w = "{foo 1}" },
        .{ .p = "(view all-keys)", .i = "#:db{^:m a 1}", .w = "^:m db/a\n" },
    });
}

test "lenses: integers by value, whatever their length and base" {
    try table(&.{
        .{ .p = "(view (only integer?))", .i = "[2/1]", .w = "2/1\n" },
        .{ .p = "(view (only int?))", .i = "[9223372036854775808]", .w = "" },
        .{ .p = "(view (only odd?))", .i = "[0x100000000000000000000000000000000000001]", .w = "0x100000000000000000000000000000000000001\n", .unread = true },
        .{ .p = "(view (only int?))", .i = "[1 9223372036854775807 -9223372036854775809 0x7FFFFFFFFFFFFFFF 0xFFFFFFFFFFFFFFFF 1N 2/1 3/2]", .w = "1\n9223372036854775807\n0x7FFFFFFFFFFFFFFF\n" },
        .{ .p = "(view (only (every-pred integer? odd?)))", .i = "[3/1 4/2 3/2 7N]", .w = "3/1\n7N\n" },
        .{ .p = "(view (only even?))", .i = "[0x100000000000000000000000000000000000002 3r11111111111111111111111111111111111111111111111111111111111111111111111111111111111]", .w = "0x100000000000000000000000000000000000002\n", .unread = true },
        .{ .p = "(view (only zero?))", .i = "[0x000000000000000000000000000000000000000 36rZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZ -0xF00000000000000000000000000000000000000]", .w = "0x000000000000000000000000000000000000000\n" },
    });
}

test "lenses: a bound collection is a copy of its own in every place" {
    try table(&.{
        .{ .p = "(assoc-in [[$n]] :v) (update (*> (conditionally :x) all-keys (conditionally vector?)) conj 2)", .i = "{:x 1} {}", .w = "{:x 1 [1 2] :v} {[1] :v}", .binds = &.{.{ "n", "1" }} },
        .{ .p = "(assoc-in [:a] $v) (assoc-in [:b] $v) (update-in [:a] conj 2)", .i = "{:z 0}", .w = "{:z 0 :a [1 2] :b [1]}", .binds = &.{.{ "v", "[1]" }} },
        .{ .p = "(assoc-in [:a] [$v]) (update (*> (conditionally :x) [:a]) conj 2)", .i = "{:x 1} {}", .w = "{:x 1 :a [[1] 2]} {:a [[1]]}", .binds = &.{.{ "v", "[1]" }} },
    });
}

test "lenses: a selector in #:ns form matches by its full keys" {
    try table(&.{
        .{ .p = "(view (only #:db{:x 1}))", .i = "[{:x 1} {:db/x 1}]", .w = "{:db/x 1}\n" },
        .{ .p = "(get-in [#:db{:x 1} :y])", .i = "[{:x 1 :y 2} #:db{:x 1 :_/y 3}]", .w = "3\n" },
    });
}

test "lenses: first and last of an empty collection are nil" {
    try table(&.{
        .{ .p = "(update [:a] first) (view [:a])", .i = "{:a []}", .w = "nil\n" },
        .{ .p = "(update [:a] first) (get-in [:a])", .i = "{:a []}", .w = "nil\n" },
        .{ .p = "(update [:a] last) (update (*> [:a] (conditionally nil?)) (put 1))", .i = "{:a ()}", .w = "{:a 1}" },
        .{ .p = "(update-in [:zz] first)", .i = "{:a 1}", .w = "{:a 1}" },
    });
}

test "an added line ends as the lines around it do" {
    try table(&.{
        .{ .p = "(assoc-in [:c] 3)", .i = "{:a 1\r\n :b 2}\r\n", .w = "{:a 1\r\n :b 2\r\n :c 3}\r\n" },
        .{ .p = "(assoc-in [:c] 3)", .i = "{:a 1\r\n :b 2 ; b\r\n }", .w = "{:a 1\r\n :b 2 ; b\r\n :c 3\r\n }" },
        .{ .p = "(dissoc-in [:b])", .i = "{:a 1\r\n :b 2 ; b\r\n :c 3}", .w = "{:a 1\r\n :c 3}" },
        .{ .p = "(assoc-in [:a] 1)", .i = "; c\r\n", .w = "; c\r\n{:a 1}\r\n" },
        .{ .p = "(conj 0)", .i = "(1\r\n 2)", .w = "(0\r\n 1\r\n 2)" },
        .{ .p = "(conj 1 2)", .i = "[;; a\r\n]", .w = "[;; a\r\n1\r\n2\r\n]" },
        .{ .p = "(dissoc-in [:a])", .i = "{:a 1 ; a\r\n ;; up\r\n :b 2}", .w = "{\r\n ;; up\r\n :b 2}" },
        .{ .p = "(dissoc-in [:c])", .i = "{:b 2 ; b\r\n :c 3}", .w = "{:b 2 ; b\r\n}" },
        .{ .p = "(assoc-in [:a :y] 2)", .i = "{:a {:x\r\n     1}}", .w = "{:a {:x\r\n     1\r\n     :y 2}}" },
        .{ .p = "(assoc-in [:a] 1)", .i = "; c", .w = "; c\n{:a 1}\n" },
    });
}

test "an added entry leaves commas, blank lines and the line of the closer" {
    try table(&.{
        .{ .p = "(assoc-in [:a] 1)", .i = "{}", .w = "{:a 1}" },
        .{ .p = "(conj 1)", .i = "[ ]", .w = "[1]" },
        .{ .p = "(conj 1)", .i = "[ ; none yet\n ]", .w = "[ ; none yet\n 1\n ]" },
        .{ .p = "(conj 1)", .i = "[#_x]", .w = "[#_x 1]" },
        .{ .p = "(conj 1)", .i = "[\n #_x\n ]", .w = "[\n #_x\n 1\n ]" },
        .{ .p = "(assoc-in [:c] 3)", .i = "{:a 1,\n :b 2,\n}", .w = "{:a 1,\n :b 2,\n :c 3\n}" },
        .{ .p = "(assoc-in [:c] 3)", .i = "{:a 1\n :b 2\n\n}", .w = "{:a 1\n :b 2\n :c 3\n\n}" },
        .{ .p = "(conj 1)", .i = "[\n]", .w = "[1\n]" },
        .{ .p = "(conj 1)", .i = "[\n ;; x\n]", .w = "[\n ;; x\n 1\n]" },
        .{ .p = "(conj 3)", .i = "[1, 2,\n]", .w = "[1, 2, 3\n]" },
        .{ .p = "(conj 3)", .i = "[1 2,]", .w = "[1 2 3,]" },
        .{ .p = "(assoc-in [:b] 2)", .i = "{:a 1, ; one\n\n}", .w = "{:a 1, ; one\n :b 2\n\n}" },
        .{ .p = "(conj 3 4)", .i = "[1\n 2,\n\n ]", .w = "[1\n 2,\n 3\n 4\n\n ]" },
    });
}

test "an added line is indented by characters, from where the collection stands" {
    try table(&.{
        .{ .p = "(update-in [:k 0] conj 3) (update-in [:k] conj 4)", .i = "{:k [[1\n      2]]}", .w = "{:k [[1\n      2\n      3]\n     4]}" },
        .{ .p = "(update-in [\"имя\"] assoc :b 2)", .i = "{\"имя\" {:a 1\n        }}", .w = "{\"имя\" {:a 1\n        :b 2\n        }}" },
        .{ .p = "(assoc-in [:b] 2)", .i = "\t{:a 1\n\t}", .w = "\t{:a 1\n\t :b 2\n\t}" },
        .{ .p = "(assoc-in [:kkkkkkk] {:a\n 1}) (assoc-in [:kkkkkkk :b] 2)", .i = "{}", .w = "{:kkkkkkk {:a\n 1\n :b 2}}" },
        .{ .p = "(update-in [:k 0] inc) (update-in [:k] conj 4)", .i = "{:k [1\n    ]}", .w = "{:k [2\n     4\n    ]}" },
        .{ .p = "(update-in [:k] conj 2)", .i = "{:k ^:m #{1\n }}", .w = "{:k ^:m #{1\n          2\n }}" },
    });
}

test "sort takes strings by their characters" {
    try table(&.{
        .{ .p = "(sort)", .i = "[\"a b\" \"a\"]", .w = "[\"a\" \"a b\"]" },
        .{ .p = "(sort)", .i = "[\"a!\" \"a\"]", .w = "[\"a\" \"a!\"]" },
        .{ .p = "(sort)", .i = "[\"a!\" \"a\\tb\"]", .w = "[\"a\\tb\" \"a!\"]" },
        .{ .p = "(sort)", .i = "{\"b c\" 1 \"b\" 2}", .w = "{\"b\" 2 \"b c\" 1}" },
        .{ .p = "(sort)", .i = "[\"b\" :a 2 \"a\"]", .w = "[2 \"a\" \"b\" :a]" },
    });
}

test "an index is a plain decimal integer" {
    try table(&.{
        .{ .p = "(get-in [010])", .i = "[0 1 2 3 4 5 6 7 8 9 10]" },
        .{ .p = "(get-in [0x1])", .i = "[0 1]" },
        .{ .p = "(get-in [1N])", .i = "[0 1]" },
        .{ .p = "(view (xth 010))", .i = "[0 1 2 3 4 5 6 7 8 9 10]" },
        .{ .p = "(get-in [+1])", .i = "[0 1]", .w = "1\n" },
        .{ .p = "(get-in [01])", .i = "[1 2]" },
        .{ .p = "(assoc-in [00] 1)", .i = "[1 2]" },
        .{ .p = "(view (xth 010))", .i = "[1 2]" },
    });
}

test "merge of an empty map makes a map of nothing" {
    try table(&.{
        .{ .p = "(merge {:a 9 :c 3} nil {:c 4})", .i = "{:a 1, :b 2}", .w = "{:a 9, :b 2, :c 4}" },
        .{ .p = "(merge [1])", .i = "{}" },
        .{ .p = "(merge {:a 1})", .i = "[1]" },
        .{ .p = "(update-in [:m] merge {:a 1})", .i = "{}", .w = "{:m {:a 1}}" },
        .{ .p = "(update-in [:m] merge {})", .i = "{:x 1}", .w = "{:x 1 :m {}}" },
        .{ .p = "(update-in [:m] merge nil)", .i = "{:x 1}", .w = "{:x 1}" },
        .{ .p = "(update-in [:m] merge nil {})", .i = "{:x 1}", .w = "{:x 1 :m {}}" },
    });
}

test "adding n elements takes memory in proportion to n" {
    const n = 4000;
    for ([_][2][]const u8{ .{ "(into [", "[]" }, .{ "(into [", "()" }, .{ "(into [", "#{}" }, .{ "(merge {", "{}" }, .{ "(assoc ", "{}" } }) |c| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(a, c[0]);
        for (0..n) |i| try text.print(a, "{d} ", .{i});
        try text.appendSlice(a, if (c[0][1] == 'i') "])" else if (c[0][1] == 'm') "})" else ")");
        var e: Engine = .{ .a = a };
        _ = try e.runText(text.items, c[1]);
        const each = arena.queryCapacity() / n;
        if (each < 2000) continue;
        std.debug.print("{s} on {s}: {d} bytes for each element\n", .{ c[0], c[1], each });
        return error.TooMuchMemory;
    }
}

test "a message quotes one line of the document, 60 characters at most" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = "\"éééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééé\"";
    for ([_][]const u8{ "{:a " ++ long ++ "}", "{:a [1\n 2]}", "{:a [1\r\n 2]}" }) |doc| {
        var e: Engine = .{ .a = a };
        try testing.expectError(error.Fail, e.runText("(update-in [:a] inc)", doc));
        try testing.expect(std.mem.findAny(u8, e.msg, "\r\n") == null);
        try testing.expect(try std.unicode.utf8CountCodepoints(e.msg) < 100);
    }
}

test "conj takes for the same member what the reader takes for a duplicate" {
    const pool = [_][]const u8{
        "1",    "+1",                  "-1",                   "1N",                 "0x1",                  "01",       "2r1",       "2/2",     "1.0",       "1.00",  "1e0",    "10e-1",  "1M",     "1.0M",
        "0",    "-0",                  "0.0",                  "-0.0",               "0N",                   "1/2",      "2/4",       "-1/2",    "-2/4",      "##Inf", "1e999",  "##-Inf", "-1e999", "36rZZ",
        "1295", "9223372036854775808", "9223372036854775808N", "0x8000000000000000", "+9223372036854775808", "\"a\"",    "\"\\141\"", "\"\\t\"", "\"\t\"",    "\\a",   "\\o141", "\\tab",  "nil",    "true",
        ":a",   "a",                   "[1]",                  "(1)",                "[+1]",                 "#{1}",     "#{0x1}",    "{1 2}",   "{+1 2}",    "#a 1",  "#b 1",   "#a 0x1", "[]",     "()",
        "{}",   "#{}",                 ":a/b",                 "a/b",                "#:a{:b 1}",            "{:a/b 1}", "^:m a",     "'a",      "(quote a)",
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bad: usize = 0;
    var dups: usize = 0;
    for (pool) |x| for (pool) |y| {
        _ = arena.reset(.retain_capacity);
        const pair = try std.fmt.allocPrint(a, "#{{{s} {s}}}", .{ x, y });
        const why = doc_mod.describe(a, pair, false) orelse continue;
        if (std.mem.find(u8, why, "Duplicate") == null) continue;
        dups += 1;
        const set = try std.fmt.allocPrint(a, "#{{{s}}}", .{x});
        var e: Engine = .{ .a = a };
        const got = e.runText(try std.fmt.allocPrint(a, "(conj {s})", .{y}), set) catch |err| if (err == error.Fail) e.msg else return err;
        if (std.mem.eql(u8, got, set)) continue;
        bad += 1;
        std.debug.print("conj {s} on {s}: {s}\n", .{ y, set, got });
    };
    try testing.expect(dups > pool.len);
    try testing.expectEqual(0, bad);
}

test "a first form is kept apart from a discarded one before it" {
    try table(&.{
        .{ .p = "(assoc-in [] 1)", .i = "#_x", .w = "#_x 1\n" },
        .{ .p = "(assoc-in [:a] 1)", .i = "#_x\n", .w = "#_x\n{:a 1}\n" },
        .{ .p = "(assoc-in [:a] 1)", .i = "#_[x] ; c", .w = "#_[x] ; c\n{:a 1}\n" },
    });
}

test "a collection with atoms the lexer runs together or splits is refused, and passed through off the path" {
    try table(&.{
        .{ .p = "(dissoc-in [1])", .i = "[:http://x.y/z 1 2]" },
        .{ .p = "(get-in [0])", .i = "[a:b 1]" },
        .{ .p = "(count)", .i = "[1 a:b]" },
        .{ .p = "(dissoc-in [:x])", .i = "{:a:b 1 :x 2}" },
        .{ .p = "(update each str)", .i = "#{x:y}" },
        .{ .p = "(conj 1)", .i = "(a :b nil:c)" },
        .{ .p = "(conj 1)", .i = "[1:b]" },
        .{ .p = "(conj 1)", .i = "[a@b]" },
        .{ .p = "(conj 1)", .i = "[#a:b c]" },
        .{ .p = "(conj 1)", .i = "[#t a:b]" },
        .{ .p = "(conj 1)", .i = "[^a:b c]" },
        .{ .p = "(conj 1)", .i = "[#_a:b 1]" },
        .{ .p = "(conj 1)", .i = "['a:b]" },
        .{ .p = "(str \"x\")", .i = "a:b" },
        .{ .p = "(assoc-in [:k] \\b)", .i = "{:k \\a;why\n}" },
        .{ .p = "(conj 1)", .i = "[\\newline;c\n]" },
        .{ .p = "(conj 1)", .i = "[\\a\"x\"]" },
        .{ .p = "(conj 1)", .i = "[\\a\\b]" },
        .{ .p = "(conj 1)", .i = "[\\\\;x\n]" },
        .{ .p = "(assoc-in [:b] 2)", .i = "{:u [:http://x.y/z] :c [\\a;why\n] :b 1}", .w = "{:u [:http://x.y/z] :c [\\a;why\n] :b 2}", .unread = true },
        .{ .p = "(get-in [:u])", .i = "{:u [a:b]}", .w = "[a:b]\n", .unread = true },
        .{ .p = "(conj \\b)", .i = "[\\; \\\" \\a]", .w = "[\\; \\\" \\a \\b]" },
        .{ .p = "(conj 1)", .i = "[\"a\"b[1]c{}\\a #t\"x\"]", .w = "[\"a\"b[1]c{}\\a #t\"x\" 1]" },
        .{ .p = "(conj 1)", .i = "[a/b :a/b #a#b 0 1.5 -1 ##Inf nil]", .w = "[a/b :a/b #a#b 0 1.5 -1 ##Inf nil 1]" },
        .{ .p = "(assoc-in [:http://x.y/z] 1)", .i = "{}" },
        .{ .p = "(assoc-in [:u] test:jvm)", .i = "{}" },
    });
}

test "a refusal of atoms that touch names them" {
    try fails("(dissoc-in [1])", "[1 :http://x.y/z 2]", ":http://x.y/z");
    try fails("(conj 1)", "[\\a;why\n]", "\\a;why");
}

test "sort puts integers and floats together by value" {
    try table(&.{
        .{ .p = "(sort)", .i = "[10 9 1.5 -3]", .w = "[-3 1.5 9 10]" },
        .{ .p = "(sort)", .i = "[2 -0.5 1e3 1 1.0 :a \"b\" ##Inf 1/2 0x1 1e999]", .w = "[-0.5 1 1.0 2 1e3 \"b\" ##Inf 0x1 1/2 1e999 :a]" },
        .{ .p = "(sort)", .i = "[9007199254740993 9007199254740992.0 9007199254740992]", .w = "[9007199254740992.0 9007199254740992 9007199254740993]" },
        .{ .p = "(sort)", .i = "[9223372036854775807 1e300 9223372036854775808.0 -1e300 -9223372036854775808 -1.5 -1]", .w = "[-1e300 -9223372036854775808 -1.5 -1 9223372036854775807 9223372036854775808.0 1e300]" },
        .{ .p = "(sort)", .i = "{2.5 :a 1 :b}", .w = "{1 :b 2.5 :a}" },
    });
}

test "str takes a character as what it stands for" {
    try table(&.{
        .{ .p = "(str \\a)", .i = "\"x\"", .w = "\"xa\"" },
        .{ .p = "(str)", .i = "\\newline", .w = "\"\\n\"" },
        .{ .p = "(str \\\" \\\\ \\tab)", .i = "\"x\"", .w = "\"x\\\"\\\\\\t\"" },
        .{ .p = "(str \\u00e9 \\o101)", .i = "\"x\"", .w = "\"xéA\"" },
        .{ .p = "(str [\\a])", .i = "\"x\"", .w = "\"x[\\\\a]\"" },
    });
}

test "conj of nil onto a map changes nothing" {
    try table(&.{
        .{ .p = "(conj nil)", .i = "{}", .w = "{}" },
        .{ .p = "(conj nil {:a 1} nil)", .i = "{:b 1}", .w = "{:b 1 :a 1}" },
        .{ .p = "(into [nil])", .i = "{:b 1}", .w = "{:b 1}" },
        .{ .p = "(conj nil)", .i = "[1]", .w = "[1 nil]" },
    });
}

const Path = struct { text: []const u8, index: bool };

/// Every path of f that a program can spell: map keys that are plain atoms and
/// the first indexes of vectors and lists, to a bounded count.
fn walk(e: *Engine, f: engine.Form, prefix: []const u8, out: *std.ArrayList(Path), limit: usize) !void {
    if (out.items.len >= limit) return;
    const kind = engine.kindOf(f);
    var it = engine.Kids.of(e, f) orelse return;
    switch (kind) {
        .map => while (try it.next()) |k| {
            const v = (try it.next()).?;
            if (engine.kindOf(k) != .atom) continue;
            const kt = try e.textOf(k);
            if (std.mem.eql(u8, kt, "*") or std.mem.findAny(u8, kt[0..1], "$#^'~@") != null) continue;
            const p = try std.fmt.allocPrint(e.a, "{s} {s}", .{ prefix, kt });
            try out.append(e.a, .{ .text = p, .index = false });
            try walk(e, v, p, out, limit);
        },
        .vector, .list => {
            var i: usize = 0;
            while (try it.next()) |v| : (i += 1) {
                if (i == 6) break;
                const p = try std.fmt.allocPrint(e.a, "{s} {d}", .{ prefix, i });
                try out.append(e.a, .{ .text = p, .index = true });
                try walk(e, v, p, out, limit);
            }
        },
        else => {},
    }
}

fn tokenCount(arena: std.mem.Allocator, src: []const u8) !usize {
    const d = try doc_mod.Doc.init(arena, src);
    return d.tags.len;
}

/// For every path of a real file: setting and removing there gives text that
/// still parses, reads back as what was written, and differs from the input by
/// exactly the tokens the op is about.
fn property(src: []const u8, at_least: usize) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(?[]const u8, null), doc_mod.describe(a, src, false));
    var e: Engine = .{ .a = a };
    const d = try a.create(doc_mod.Doc);
    d.* = try doc_mod.Doc.init(a, src);
    const forms = try e.top(d);
    var paths: std.ArrayList(Path) = .empty;
    for (forms.items.items) |item| {
        if (!item.discard) try walk(&e, item.form, "", &paths, 600);
    }
    try testing.expect(paths.items.len >= at_least);
    const before = try tokenCount(a, src);
    for (paths.items) |path| {
        const p = path.text;
        const old = try run(a, try std.fmt.allocPrint(a, "(get-in [{s}])", .{p}), src);
        // A key inside #:ns{...} is spelled with its namespace: not this walk's business.
        if (old.len == 0) continue;
        const old_tokens = try tokenCount(a, old) - 1;
        errdefer std.debug.print("at path [{s}]\n", .{p});

        const set = try run(a, try std.fmt.allocPrint(a, "(assoc-in [{s}] :sedn/new)", .{p}), src);
        try testing.expectEqual(@as(?[]const u8, null), doc_mod.describe(a, set, false));
        try testing.expectEqualStrings(":sedn/new\n", try run(a, try std.fmt.allocPrint(a, "(get-in [{s}])", .{p}), set));
        try testing.expectEqual(before - old_tokens + 1, try tokenCount(a, set));

        const gone = try run(a, try std.fmt.allocPrint(a, "(dissoc-in [{s}])", .{p}), src);
        if (doc_mod.describe(a, gone, false)) |why| {
            std.debug.print("dissoc-in [{s}]: {s}\n{s}\n", .{ p, why, gone });
            return error.OutputDoesNotParse;
        }
        try testing.expectEqual(before - old_tokens - @intFromBool(!path.index), try tokenCount(a, gone));

        // The same path as a lens: it reads, writes and removes what the path ops do.
        try testing.expectEqualStrings(old, try run(a, try std.fmt.allocPrint(a, "(view [{s}])", .{p}), src));
        try testing.expectEqualStrings(set, try run(a, try std.fmt.allocPrint(a, "(update [{s}] (put :sedn/new))", .{p}), src));
        try testing.expectEqualStrings(gone, try run(a, try std.fmt.allocPrint(a, "(delete [{s}])", .{p}), src));

        // conj fails on an atom, which is not what is being checked here.
        const grown = quiet(a, try std.fmt.allocPrint(a, "(update-in [{s}] conj [:sedn/k :sedn/v])", .{p}), src) orelse continue;
        if (doc_mod.describe(a, grown, false)) |why| {
            std.debug.print("conj at [{s}]: {s}\n{s}\n", .{ p, why, grown });
            return error.OutputDoesNotParse;
        }
    }
    try testing.expectEqualStrings(src, try run(a, "(identity)", src));
    try testing.expectEqualStrings(src, try run(a, "(dissoc-in [:sedn/absent :x])", src));
    // A lens that changes nothing leaves every byte where it was.
    try testing.expectEqualStrings(src, try run(a, "(update (*> each each each) identity)", src));
    try testing.expectEqualStrings(src, try run(a, "(update (*> each (in [0])) identity)", src));
    try testing.expectEqualStrings(src, try run(a, "(update [:sedn/absent] (put 1))", src));
}

test "property: every path of a hand-written configuration" {
    try property(@embedFile("config.edn"), 30);
}

test "property: every path of clz-reader's grammar.edn" {
    try property(@embedFile("grammar.edn"), 300);
}
