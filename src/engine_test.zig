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
    /// The input repeats a key or a member, and so does the result.
    dup: bool = false,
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
        const why = if (c.dup or got == null) null else doc_mod.describe(a, got.?, false);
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
    try t("(conj 1)", "[;; nothing yet\n]", "[;; nothing yet\n1]");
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
    try t("(dissoc-in [1])", "[:a:b:c]", "[:a :c]");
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

const Path = struct { text: []const u8, index: bool };

/// Every path of f that a program can spell: map keys that are plain atoms and
/// the first indexes of vectors and lists, to a bounded count.
fn walk(e: *Engine, f: engine.Form, prefix: []const u8, out: *std.ArrayList(Path), limit: usize) !void {
    if (out.items.len >= limit) return;
    const kind = engine.kindOf(f);
    var it = engine.Kids.of(f) orelse return;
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
