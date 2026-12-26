//! The editor: programs of Clojure-shaped operations applied to a document
//! without parsing it into values and without printing it back.
//!
//! A form is a token range of a Doc (Form.src) until an operation has to change
//! what is inside it. Then that one collection becomes a Coll: its children as a
//! list, each with the source text that stood before it (whitespace, commas,
//! comments). Rendering writes a Coll piece by piece and everything else as the
//! source slice it already was, so the bytes of whatever no operation touched
//! are the input's bytes. Later operations walk the same overlay, so they see
//! the earlier ones without the text being lexed again.
const std = @import("std");
const reader = @import("clz_reader");
const doc_mod = @import("doc.zig");
const Allocator = std.mem.Allocator;
const mem = std.mem;

pub const Doc = doc_mod.Doc;
const Tag = doc_mod.Tag;

pub const Error = error{ OutOfMemory, Syntax, Fail };

pub const Kind = enum { atom, map, vector, list, set, top };

/// Tokens [tok, end) of a Doc: one form with its prefixes.
pub const Src = struct {
    doc: *const Doc,
    tok: u32,
    end: u32,

    pub fn text(s: Src) []const u8 {
        return s.doc.src[s.doc.starts[s.tok]..s.doc.ends[s.end - 1]];
    }
};

pub const Form = union(enum) {
    /// No value: a missing key, or an empty document. Reads as nil.
    none,
    src: Src,
    coll: *Coll,
};

pub const Item = struct {
    /// The text between the previous item (or the opener) and this one.
    gap: []const u8,
    form: Form,
    /// A "#_ form": kept in place, invisible to every operation.
    discard: bool = false,
    /// A member of a set or a key of a map that the running op wrote. Only
    /// these are compared with the others: what was there twice may stay.
    written: bool = false,
};

/// A collection whose child list an operation changed or may change.
pub const Coll = struct {
    kind: Kind,
    /// Everything up to and including the opener: prefixes too.
    head: []const u8,
    close: []const u8,
    /// The ns of a "#:ns{...}" map, whose plain keyword keys are qualified by it.
    ns: ?[]const u8 = null,
    /// Tagged-literal prefixes, for equality.
    tags: []const u8 = "",
    items: std.ArrayList(Item) = .empty,
    /// The text between the last item and the closer.
    tail: []const u8 = "",
    /// Removed or replaced by the running op: its keys need no check.
    dead: bool = false,
    /// Where it was read from, for the column it stands in.
    src: ?Src = null,
};

/// Segments of one path, those of the lenses in it included, and levels of a
/// key compared by value: what the reader takes of nesting.
const MAX_DEPTH = 512;

/// Entries from which a merge, conj or into hashes the keys that are there
/// instead of reading them once for each new one.
const INDEX_FROM = 8;

/// The keys of a map or the members of a set by what they read as.
const KeyIndex = struct {
    c: *const Coll,
    items: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,

    fn add(ix: *KeyIndex, a: Allocator, key: []const u8, item: usize) Allocator.Error!void {
        const slot = try ix.items.getOrPut(a, key);
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.append(a, @intCast(item));
    }
};

/// Output as the slices it is made of; adjacent ones are joined.
pub const Out = struct {
    parts: std.ArrayList([]const u8) = .empty,
    len: usize = 0,

    pub fn add(o: *Out, a: Allocator, s: []const u8) Allocator.Error!void {
        if (s.len == 0) return;
        o.len += s.len;
        if (o.parts.items.len > 0) {
            const last = &o.parts.items[o.parts.items.len - 1];
            if (last.ptr + last.len == s.ptr) {
                last.len += s.len;
                return;
            }
        }
        try o.parts.append(a, s);
    }

    pub fn flatten(o: *const Out, a: Allocator) Allocator.Error![]u8 {
        const buf = try a.alloc(u8, o.len);
        var n: usize = 0;
        for (o.parts.items) |p| {
            @memcpy(buf[n..][0..p.len], p);
            n += p.len;
        }
        return buf;
    }
};

pub const Fn = enum { identity, assoc, dissoc, conj, into, merge, inc, dec, @"+", @"-", @"*", str, not, sort, keys, vals, count, first, last };

/// A predicate of a lens: (conditionally P), (only P).
pub const Named = enum { @"nil?", @"some?", @"true?", @"false?", @"boolean?", @"string?", @"keyword?", @"symbol?", @"number?", @"integer?", @"int?", @"float?", @"double?", @"map?", @"vector?", @"list?", @"seq?", @"set?", @"coll?", @"empty?", @"not-empty", @"odd?", @"even?", @"pos?", @"neg?", @"zero?", identity };

pub const Pred = union(enum) {
    named: Named,
    /// :k: a map whose value at :k is truthy, or a set holding :k.
    key: Form,
    /// #{...}: one of the members.
    member: Form,
    /// {:k v ...}: a map holding these entries, as in a path.
    match: Form,
    /// select-entries: a [k v] whose k is an element of this collection.
    first_in: Form,
    not: *const Pred,
    all: []const Pred,
    any: []const Pred,
};

/// One step of a path. A PATH vector is all .seg; lenses add the rest.
pub const Step = union(enum) {
    /// A PATH segment: a key, an index, *, a {:k v} selector or a set member.
    seg: Form,
    /// Every element; every entry of a map, as a [key value] vector.
    each,
    /// Every element of a sequence as an [index element] vector.
    indexed,
    /// The element at an index, whatever the collection.
    nth: i64,
    /// The focus itself when the predicate holds.
    when: *const Pred,
    /// (in PATH NF), (xth N NF): what path names, or nf when it names nothing.
    /// A write goes to what is there only.
    default: struct { path: []const Step, nf: Form },
    /// (+> A B ...): each path in turn from the one focus, the rest after each.
    /// No paths at all is the lens nothing.
    both: []const []const Step,
};

pub const Op = struct {
    kind: enum { get, set, call, delete },
    path: []const Step,
    value: Form = .none,
    f: Fn = .identity,
    args: []const Form = &.{},
    /// A lens op: it changes what its lens focuses on and creates nothing.
    lens: bool = false,
    /// view-single: exactly one focus.
    single: bool = false,
};

pub const Program = struct {
    ops: []const Op,
    /// Holds a get-in: the output is what it selected, not the document.
    narrows: bool,
};

pub const Bind = struct { name: []const u8, form: Form };

const Leaf = union(enum) {
    set: Form,
    call: struct { f: Fn, args: []const Form },
    delete,
};

const Outcome = enum { keep, replaced, delete };

const Shape = struct { kind: Kind, at: u32, ns: ?[]const u8 = null, tagged: bool = false };

/// What a form is under its prefixes: metadata and tags are stepped over, so a
/// path goes through "^:m {...}" and "#tag {...}" as through the map itself.
fn shapeOf(s: Src) Shape {
    const d = s.doc;
    var sh: Shape = .{ .kind = .atom, .at = s.tok };
    var i = s.tok;
    while (true) {
        switch (d.tags[i]) {
            // Walked once already when the range was found: cannot fail.
            .meta, .hash_discard => i = d.skip(i + 1, 1) catch unreachable,
            .tagged_literal => {
                sh.tagged = true;
                i += 1;
            },
            .namespaced_map => {
                const lex = d.text(i);
                sh.tagged = true;
                // "#:ns": "#::" and "#::alias" resolve against a namespace no file names.
                if (lex.len > 2 and lex[2] != ':') sh.ns = lex[2..];
                i += 1;
            },
            .lbrace => {
                sh.kind = .map;
                break;
            },
            .lbracket => {
                sh.kind = .vector;
                break;
            },
            .lparen => {
                sh.kind = .list;
                break;
            },
            .hash_set => {
                sh.kind = .set;
                break;
            },
            else => break,
        }
    }
    sh.at = i;
    return sh;
}

pub fn kindOf(f: Form) Kind {
    return switch (f) {
        .none => .atom,
        .src => |s| shapeOf(s).kind,
        .coll => |c| c.kind,
    };
}

const AtomToken = struct { tag: Tag, text: []const u8 };

/// The one token of an atom under its metadata and tags, with its tag.
fn bareToken(f: Form) ?AtomToken {
    return if (f == .src) tokenAt(f.src, shapeOf(f.src)) else null;
}

fn tokenAt(s: Src, sh: Shape) ?AtomToken {
    if (sh.kind != .atom or sh.at + 1 != s.end) return null;
    return .{ .tag = s.doc.tags[sh.at], .text = s.doc.text(sh.at) };
}

/// The one token of an untagged atom, with its tag.
fn atomToken(f: Form) ?AtomToken {
    if (f != .src) return null;
    const sh = shapeOf(f.src);
    return if (sh.tagged) null else tokenAt(f.src, sh);
}

/// What can read the same as a form spelled otherwise. An exact one, such as a
/// keyword, reads the same as its own spelling only.
const Class = enum { exact, number, string, char, tagged, map, set, seq };

fn classOf(f: Form) Class {
    switch (kindOf(f)) {
        .map => return .map,
        .set => return .set,
        .vector, .list, .top => return .seq,
        .atom => {},
    }
    if (f == .src and shapeOf(f.src).tagged) return .tagged;
    const t = atomToken(f) orelse return .exact;
    return switch (t.tag) {
        .integer, .float => .number,
        .string => .string,
        .character => .char,
        else => .exact,
    };
}

/// The text before the token of an atom: its metadata, to keep when the token
/// is written another way.
fn atomPrefix(f: Form) []const u8 {
    const s = f.src;
    return s.doc.src[s.doc.starts[s.tok]..s.doc.starts[shapeOf(s).at]];
}

fn isNil(f: Form) bool {
    if (f == .none) return true;
    const t = atomToken(f) orelse return false;
    return t.tag == .kw_nil;
}

fn isSymbol(f: Form, name: []const u8) bool {
    const t = atomToken(f) orelse return false;
    return t.tag == .symbol and mem.eql(u8, t.text, name);
}

fn symbolName(f: Form) ?[]const u8 {
    const t = atomToken(f) orelse return null;
    return if (t.tag == .symbol) t.text else null;
}

/// What a #:ns map qualifies: a keyword (its name after the colon) or a symbol.
const QName = struct { name: []const u8, kw: bool };

fn qnameOf(f: Form) ?QName {
    const t = atomToken(f) orelse return null;
    return switch (t.tag) {
        .keyword => .{ .name = t.text[1..], .kw = true },
        .symbol => .{ .name = t.text, .kw = false },
        else => null,
    };
}

fn keywordName(f: Form) ?[]const u8 {
    const t = atomToken(f) orelse return null;
    return if (t.tag == .keyword) t.text[1..] else null;
}

/// A plain decimal integer in 64 bits: an index, or a number to calculate
/// with. Not 010, which reads as 8, nor 0x1, 1N or 2r1.
fn intOf(f: Form) ?i64 {
    const t = atomToken(f) orelse return null;
    if (t.tag != .integer) return null;
    const digits = if (t.text[0] == '+' or t.text[0] == '-') t.text[1..] else t.text;
    if (digits.len > 1 and digits[0] == '0') return null;
    return std.fmt.parseInt(i64, t.text, 10) catch null;
}

/// A number arithmetic takes: exact, or a finite float.
const Num = union(enum) {
    int: i64,
    float: f64,

    fn of(f: Form) ?Num {
        if (intOf(f)) |n| return .{ .int = n };
        const t = atomToken(f) orelse return null;
        if (t.tag != .float) return null;
        return switch (reader.parser.decodeFloat(t.text)) {
            .float => |x| if (std.math.isFinite(x)) .{ .float = x } else null,
            else => null,
        };
    }

    /// By exact value: 9007199254740993 is more than 9007199254740992.0.
    fn less(x: Num, y: Num) bool {
        switch (x) {
            .int => |i| switch (y) {
                .int => |j| return i < j,
                .float => |g| {
                    if (g >= 0x1p63) return true;
                    if (g < -0x1p63) return false;
                    const whole: i64 = @intFromFloat(@floor(g));
                    return i < whole or (i == whole and g > @floor(g));
                },
            },
            .float => |f| switch (y) {
                .int => |j| {
                    if (f >= 0x1p63) return false;
                    if (f < -0x1p63) return true;
                    return @as(i64, @intFromFloat(@floor(f))) < j;
                },
                .float => |g| return f < g,
            },
        }
    }

    fn asFloat(n: Num) f64 {
        return switch (n) {
            .int => |i| @floatFromInt(i),
            .float => |x| x,
        };
    }
};

fn ratio(f: Form) bool {
    const t = atomToken(f) orelse return false;
    return mem.findScalar(u8, t.text, '/') != null;
}

/// 1N, a BigInt, and 1.5M, a BigDecimal.
fn suffixed(f: Form) bool {
    const t = atomToken(f) orelse return false;
    return t.text.len > 1 and (t.text[t.text.len - 1] == 'N' or t.text[t.text.len - 1] == 'M');
}

/// An integer literal taken apart: 0x1F is the digits 1F in base 16.
const Digits = struct { neg: bool, base: u8, text: []const u8 };

/// An integer as EDN writes it, sign, N, 0x, 017 (octal) and 2r101 included,
/// of any length; null for a ratio.
fn digitsOf(text: []const u8) ?Digits {
    var t = text;
    const neg = t[0] == '-';
    if (neg or t[0] == '+') t = t[1..];
    if (mem.findScalar(u8, t, '/') != null) return null;
    if (mem.findAny(u8, t, "rR")) |k| {
        // 36rAN: N is a digit here, not the BigInt suffix.
        return .{ .neg = neg, .base = std.fmt.parseInt(u8, t[0..k], 10) catch return null, .text = t[k + 1 ..] };
    }
    if (t.len > 1 and t[t.len - 1] == 'N') t = t[0 .. t.len - 1];
    if (t.len > 2 and t[0] == '0' and (t[1] == 'x' or t[1] == 'X')) return .{ .neg = neg, .base = 16, .text = t[2..] };
    if (t.len > 1 and t[0] == '0') return .{ .neg = neg, .base = 8, .text = t[1..] };
    return .{ .neg = neg, .base = 10, .text = t };
}

const Sign = enum { neg, zero, pos, nan };

/// The sign of any number token, exactly: no conversion to a float, so
/// 1E-400M is not zero. ##NaN has none.
fn signOf(f: Form) ?Sign {
    const t = atomToken(f) orelse return null;
    if (t.tag != .integer and t.tag != .float) return null;
    if (mem.find(u8, t.text, "NaN") != null) return .nan;
    if (mem.find(u8, t.text, "Inf") != null) return if (mem.findScalar(u8, t.text, '-') != null) .neg else .pos;
    var s = t.text;
    var neg = false;
    if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
        neg = s[0] == '-';
        s = s[1..];
    }
    if (mem.findScalar(u8, s, '/')) |k| s = s[0..k];
    var nonzero = false;
    if (t.tag == .integer) {
        const d = digitsOf(s) orelse return null;
        nonzero = mem.findNone(u8, d.text, "0") != null;
    } else {
        // The digits before the exponent decide.
        const mant = s[0 .. mem.findAny(u8, s, "eE") orelse s.len];
        for (mant) |ch| {
            if (ch >= '1' and ch <= '9') nonzero = true;
        }
    }
    if (!nonzero) return .zero;
    return if (neg) .neg else .pos;
}

/// Whether an integer is odd; null for what is not an integer.
fn oddOf(f: Form) ?bool {
    const t = atomToken(f) orelse return null;
    if (t.tag != .integer) return null;
    const d = digitsOf(t.text) orelse return switch (reader.parser.decodeInteger(t.text)) {
        // 4/2 is the integer 2.
        .integer => |v| @mod(v, 2) == 1,
        .big_int_mag => |m| m.mag % 2 == 1,
        else => null,
    };
    // In an even base the last digit says, in an odd one the sum of them all.
    var odd = false;
    for (if (d.base % 2 == 0) d.text[d.text.len - 1 ..] else d.text) |ch| {
        const v = std.fmt.charToDigit(ch, 36) catch return null;
        if (v % 2 == 1) odd = !odd;
    }
    return odd;
}

/// Whether a number reads as an integer: 2/1 does.
fn isInteger(f: Form) bool {
    const t = atomToken(f) orelse return false;
    if (t.tag != .integer) return false;
    return !ratio(f) or reader.parser.decodeInteger(t.text) != .ratio;
}

/// Whether an integer reads as one of 64 bits: not 1N, nor 2/1.
fn isInt(f: Form) bool {
    const t = atomToken(f) orelse return false;
    return t.tag == .integer and !ratio(f) and reader.parser.decodeInteger(t.text) == .integer;
}

/// The character a character literal stands for.
fn charOf(f: Form) ?u21 {
    const t = atomToken(f) orelse return null;
    return if (t.tag == .character) charIn(t.text) else null;
}

/// What the literal text stands for, one of more than 16 bits too, for which Clojure has no character.
fn charIn(text: []const u8) ?u21 {
    if (reader.parser.decodeCharacter(text)) |ch| return ch;
    if (text.len < 3 or text[1] < 0x80) return null;
    const n = std.unicode.utf8ByteSequenceLength(text[1]) catch return null;
    return if (n == text.len - 1) std.unicode.utf8Decode(text[1..]) catch null else null;
}

fn stringBody(f: Form) ?[]const u8 {
    const t = atomToken(f) orelse return null;
    return if (t.tag == .string) t.text[1 .. t.text.len - 1] else null;
}

/// The values of a collection, in order, discards left out.
pub const Kids = union(enum) {
    src: struct { eng: *Engine, d: *const Doc, i: u32, close: u32 },
    coll: struct { c: *const Coll, i: usize = 0 },

    pub fn of(eng: *Engine, f: Form) ?Kids {
        switch (f) {
            .none => return null,
            .coll => |c| return .{ .coll = .{ .c = c } },
            .src => |s| {
                const sh = shapeOf(s);
                if (sh.kind == .atom) return null;
                return .{ .src = .{ .eng = eng, .d = s.doc, .i = sh.at + 1, .close = s.doc.pairs[sh.at] } };
            },
        }
    }

    pub fn next(k: *Kids) Error!?Form {
        switch (k.*) {
            .src => |*it| {
                while (it.i < it.close and it.d.tags[it.i] == .hash_discard) it.i = try it.eng.childEnd(it.d, it.i + 1);
                if (it.i >= it.close) return null;
                const e = try it.eng.childEnd(it.d, it.i);
                defer it.i = e;
                return .{ .src = .{ .doc = it.d, .tok = it.i, .end = e } };
            },
            .coll => |*it| {
                while (it.i < it.c.items.items.len) {
                    const item = it.c.items.items[it.i];
                    it.i += 1;
                    if (!item.discard) return item.form;
                }
                return null;
            },
        }
    }
};

/// Whether atom i and the token after it are two forms to Clojure, as whose the
/// lexer divides them, and to clojure.edn none: a@b, 1'b and 1%2 are errors.
fn splits(d: *const Doc, i: u32) bool {
    if (d.ends[i] != d.starts[i + 1]) return false;
    switch (d.tags[i]) {
        .symbol, .keyword, .auto_keyword, .integer, .float, .kw_nil, .kw_true, .kw_false, .tagged_literal, .namespaced_map => {},
        else => return false,
    }
    return switch (d.tags[i + 1]) {
        // A # ends a number for both.
        .symbol, .keyword, .auto_keyword, .integer, .float, .kw_nil, .kw_true, .kw_false => d.src[d.starts[i + 1]] != '#',
        .quote, .deref, .backtick, .unquote, .splice_unquote => true,
        else => false,
    };
}

/// Whether token i is a ## or #: with a blank before its name, which is then a
/// token of its own: ## Inf is one form and so is #: a{}, unlike what skip says.
pub fn apart(d: *const Doc, i: u32) bool {
    return switch (d.tags[i]) {
        .float, .namespaced_map => d.ends[i] - d.starts[i] == 2 and d.src[d.starts[i]] == '#',
        else => false,
    };
}

/// Whether a and b are the one form, not two equal ones.
fn same(a: Form, b: Form) bool {
    return switch (a) {
        .none => b == .none,
        .src => |x| b == .src and b.src.doc == x.doc and b.src.tok == x.tok and b.src.end == x.end,
        .coll => |x| b == .coll and b.coll == x,
    };
}

fn truthy(f: Form) bool {
    if (f == .none) return false;
    const t = atomToken(f) orelse return true;
    return t.tag != .kw_nil and t.tag != .kw_false;
}

/// Item ranges a traversal removes, last first, for removeRanges.
const Gone = std.ArrayList([2]u32);

const Pending = struct { c: *Coll, r: [2]u32 };

fn textLess(_: void, x: []const u8, y: []const u8) bool {
    return mem.lessThan(u8, x, y);
}

fn pendingLess(_: void, x: Pending, y: Pending) bool {
    if (x.c != y.c) return @intFromPtr(x.c) < @intFromPtr(y.c);
    return x.r[0] > y.r[0];
}

/// Whether x is orig turned into a Coll or edited inside: it starts and ends
/// with the same text, so the gaps around it need no repair.
fn materializedFrom(x: Form, orig: Form) bool {
    if (x != .coll or x.coll.head.len == 0) return false;
    return switch (orig) {
        .none => false,
        .src => |o| x.coll.head.ptr == o.doc.src.ptr + o.doc.starts[o.tok],
        .coll => |o| x.coll.head.ptr == o.head.ptr,
    };
}

/// Whether the first line of s ends in CR LF; null when s has no line end.
fn crlfIn(s: []const u8) ?bool {
    const k = mem.findScalar(u8, s, '\n') orelse return null;
    return k > 0 and s[k - 1] == '\r';
}

/// Where a gap goes over to the lines after what stands beside the form before
/// it: at the end of its last comment, else at its first line end.
fn cutOf(gap: []const u8) usize {
    var from: usize = 0;
    while (mem.findScalarPos(u8, gap, from, ';')) |k| {
        from = mem.findScalarPos(u8, gap, k, '\n') orelse return gap.len;
    }
    const k = mem.findScalarPos(u8, gap, from, '\n') orelse return gap.len;
    return if (k > 0 and gap[k - 1] == '\r') k - 1 else k;
}

fn hasNl(s: []const u8) bool {
    return mem.findScalar(u8, s, '\n') != null;
}

fn lastLine(s: []const u8) []const u8 {
    return if (mem.findScalarLast(u8, s, '\n')) |k| s[k + 1 ..] else s;
}

/// A gap holds whitespace, commas and comments only, so a ';' on its last line
/// is a comment that would swallow whatever is written after the gap.
fn openComment(gap: []const u8) bool {
    return mem.findScalar(u8, lastLine(gap), ';') != null;
}

/// Whether gap s is whitespace alone, by what else a gap can hold: Clojure
/// has more blanks than a space, a tab and the line ends.
fn isSpace(s: []const u8) bool {
    return mem.findAny(u8, s, ";,") == null;
}

fn isBlank(s: []const u8) bool {
    return mem.findScalar(u8, s, ';') == null;
}

pub const Engine = struct {
    /// An arena: nothing is freed one by one.
    a: Allocator,
    /// What went wrong, after error.Fail.
    msg: []const u8 = "",
    binds: []const Bind = &.{},
    /// Off under a lens op: a missing key or index is not there to change.
    create: bool = true,
    /// Under a lens delete: removals wait here until the op is done, so each
    /// path of a (+> ...) finds the indexes it was written for.
    pending: ?*std.ArrayList(Pending) = null,
    /// Under a lens delete: the sets written into, deduped after the removals.
    sets: ?*std.ArrayList(*Coll) = null,
    /// Tells ##NaN occurrences apart: each equals nothing.
    nans: u64 = 0,
    /// The key being made is that of a member of a set (valueKey).
    hashed: bool = false,
    /// Under a lens op: the maps whose keys it wrote, checked after.
    maps: ?*std.ArrayList(*Coll) = null,
    /// How many writes there were: what tells a walk that changed nothing.
    writes: u64 = 0,
    /// The keys of the collection a merge, conj or into adds to.
    index: ?*KeyIndex = null,
    /// The document, as against the program and what its names are bound to.
    input: ?*const Doc = null,
    /// Whether its first line ends in CR LF, once asked: finding it can take the whole text.
    input_crlf: ?bool = null,

    fn fail(self: *Engine, comptime f: []const u8, args: anytype) Error {
        self.msg = try std.fmt.allocPrint(self.a, f, args);
        return error.Fail;
    }

    fn oddMap(self: *Engine) Error {
        return self.fail("a map literal holds an odd number of forms", .{});
    }

    fn cat(self: *Engine, parts: []const []const u8) Error![]const u8 {
        return mem.concat(self.a, u8, parts);
    }

    /// The text as a form of its own: lexed, so later operations can walk it.
    pub fn atom(self: *Engine, text: []const u8) Error!Form {
        const d = try self.a.create(Doc);
        d.* = try Doc.init(self.a, text);
        return .{ .src = .{ .doc = d, .tok = 0, .end = try d.skip(0, 1) } };
    }

    fn newColl(self: *Engine, kind: Kind) Error!*Coll {
        const c = try self.a.create(Coll);
        c.* = switch (kind) {
            .map => .{ .kind = kind, .head = "{", .close = "}" },
            .vector => .{ .kind = kind, .head = "[", .close = "]" },
            .list => .{ .kind = kind, .head = "(", .close = ")" },
            .set => .{ .kind = kind, .head = "#{", .close = "}" },
            .atom, .top => unreachable,
        };
        return c;
    }

    fn seqOf(self: *Engine, kind: Kind, forms: []const Form) Error!Form {
        const c = try self.newColl(kind);
        for (forms, 0..) |f, i| try c.items.append(self.a, .{ .gap = if (i == 0) "" else " ", .form = f });
        return .{ .coll = c };
    }

    pub fn render(self: *Engine, f: Form, out: *Out) Error!void {
        switch (f) {
            .none => try out.add(self.a, "nil"),
            .src => |s| try out.add(self.a, s.text()),
            .coll => |c| {
                try out.add(self.a, c.head);
                const items = c.items.items;
                for (items) |it| {
                    try out.add(self.a, it.gap);
                    try self.render(it.form, out);
                }
                try out.add(self.a, c.tail);
                try out.add(self.a, c.close);
            },
        }
    }

    /// A copy of f that later edits to f do not reach. O(what is materialized).
    fn clone(self: *Engine, f: Form) Error!Form {
        const c = switch (f) {
            .coll => |c| c,
            else => return f,
        };
        const n = try self.a.create(Coll);
        n.* = c.*;
        n.items = .empty;
        try n.items.ensureTotalCapacity(self.a, c.items.items.len);
        for (c.items.items) |it| n.items.appendAssumeCapacity(.{ .gap = it.gap, .form = try self.clone(it.form), .discard = it.discard });
        return .{ .coll = n };
    }

    pub fn textOf(self: *Engine, f: Form) Error![]const u8 {
        switch (f) {
            .none => return "nil",
            .src => |s| return s.text(),
            .coll => {
                var out: Out = .{};
                try self.render(f, &out);
                return out.flatten(self.a);
            },
        }
    }

    /// textOf for a message.
    fn show(self: *Engine, f: Form) Error![]const u8 {
        return doc_mod.quote(self.a, try self.textOf(f));
    }

    /// The token after the form at token i, a child of a collection the op reads.
    /// Fails when EDN divides an atom of it otherwise, for then this collection has
    /// other children than the ones seen here. O(tokens outside its brackets).
    inline fn childEnd(self: *Engine, d: *const Doc, i: u32) Error!u32 {
        // Nearly every child is a bare collection or one token.
        switch (d.tags[i]) {
            .lparen, .lbracket, .lbrace, .hash_set, .hash_fn => return d.pairs[i] + 1,
            .string => return i + 1,
            .symbol, .keyword, .kw_nil, .kw_true, .kw_false, .integer => if (d.ends[i] != d.starts[i + 1]) return i + 1,
            else => {},
        }
        return self.prefixedEnd(d, i);
    }

    /// childEnd of a form with prefixes, or of an atom that touches the next token.
    noinline fn prefixedEnd(self: *Engine, d: *const Doc, i: u32) Error!u32 {
        const end = try d.skip(i, 1);
        var k = i;
        while (k < end) switch (d.tags[k]) {
            .lparen, .lbracket, .lbrace, .hash_set, .hash_fn => k = d.pairs[k] + 1,
            else => {
                if (apart(d, k)) return self.fail("a blank after {s}: sedn cannot work in what holds it", .{d.text(k)});
                if (splits(d, k)) {
                    var last = k;
                    while (splits(d, last)) last += 1;
                    return self.fail("{s} is no EDN, though two forms to Clojure: sedn cannot work in what holds it", .{try doc_mod.quote(self.a, d.src[d.starts[k]..d.ends[last]])});
                }
                k += 1;
            },
        };
        return end;
    }

    /// Appends the forms of tokens [from, stop) to c, each with the text before it.
    fn fill(self: *Engine, c: *Coll, d: *const Doc, from: u32, stop: u32, start: u32) Error!u32 {
        var prev = start;
        var i = from;
        while (i < stop) {
            const disc = d.tags[i] == .hash_discard;
            const e = try self.childEnd(d, if (disc) i + 1 else i);
            try c.items.append(self.a, .{
                .gap = d.src[prev..d.starts[i]],
                .form = .{ .src = .{ .doc = d, .tok = i, .end = e } },
                .discard = disc,
            });
            prev = d.ends[e - 1];
            i = e;
        }
        return prev;
    }

    /// The document as a collection of its top-level forms. O(top-level forms).
    pub fn top(self: *Engine, d: *const Doc) Error!*Coll {
        const c = try self.a.create(Coll);
        c.* = .{ .kind = .top, .head = "", .close = "" };
        const eof: u32 = @intCast(d.tags.len - 1);
        const prev = try self.fill(c, d, 0, eof, 0);
        c.tail = d.src[prev..];
        return c;
    }

    /// Turns the collection in slot into a Coll, once. O(its children).
    fn materialize(self: *Engine, slot: *Form) Error!*Coll {
        const s = switch (slot.*) {
            .coll => |c| return c,
            .none => unreachable,
            .src => |s| s,
        };
        const sh = shapeOf(s);
        std.debug.assert(sh.kind != .atom);
        const d = s.doc;
        const close = d.pairs[sh.at];
        const c = try self.a.create(Coll);
        c.* = .{
            .kind = sh.kind,
            .head = d.src[d.starts[s.tok]..d.ends[sh.at]],
            .close = d.text(close),
            .ns = sh.ns,
            .tags = try self.tagsOf(slot.*),
            .src = s,
        };
        const prev = try self.fill(c, d, sh.at + 1, close, d.ends[sh.at]);
        c.tail = d.src[prev..d.starts[close]];
        slot.* = .{ .coll = c };
        return c;
    }

    /// Indexes of the items that are values.
    fn vals(self: *Engine, c: *const Coll) Error![]u32 {
        const list = try self.a.alloc(u32, c.items.items.len);
        var n: usize = 0;
        for (c.items.items, 0..) |it, i| {
            if (it.discard) continue;
            list[n] = @intCast(i);
            n += 1;
        }
        return list[0..n];
    }

    /// The tagged-literal prefixes of a form, joined: "#inst", "#:ns".
    fn tagsOf(self: *Engine, f: Form) Error![]const u8 {
        const s = switch (f) {
            .none => return "",
            .coll => |c| return c.tags,
            .src => |s| s,
        };
        const sh = shapeOf(s);
        if (!sh.tagged) return "";
        const d = s.doc;
        var buf: std.ArrayList(u8) = .empty;
        var i = s.tok;
        while (i < sh.at) {
            switch (d.tags[i]) {
                .meta, .hash_discard => i = d.skip(i + 1, 1) catch unreachable,
                else => {
                    // Ended each, or #a #b would be #a#b, by what no name can hold.
                    try buf.appendSlice(self.a, d.text(i));
                    try buf.append(self.a, ' ');
                    i += 1;
                },
            }
        }
        return buf.items;
    }

    /// The text of an atom from its own first token, prefixes of quote kind included.
    fn atomText(f: Form) []const u8 {
        const s = switch (f) {
            .none => return "nil",
            .coll => unreachable,
            .src => |s| s,
        };
        return s.doc.src[s.doc.starts[shapeOf(s).at]..s.doc.ends[s.end - 1]];
    }

    /// Equality of forms as written: the same atoms, tags and nesting, map
    /// entries and set members in any order, metadata and layout ignored.
    /// Numbers compare by spelling, so 1 and 1.0 differ and so do 10 and 0xA.
    fn eql(self: *Engine, a: Form, b: Form) Error!bool {
        const kind = kindOf(a);
        if (kind != kindOf(b)) return false;
        if (!mem.eql(u8, try self.tagsOf(a), try self.tagsOf(b))) return false;
        switch (kind) {
            .atom => return mem.eql(u8, atomText(a), atomText(b)),
            .vector, .list, .top => {
                var x = Kids.of(self, a).?;
                var y = Kids.of(self, b).?;
                while (true) {
                    const p = try x.next();
                    const q = try y.next();
                    if (p == null or q == null) return p == null and q == null;
                    if (!try self.eql(p.?, q.?)) return false;
                }
            },
            .set => {
                var n: usize = 0;
                var x = Kids.of(self, a).?;
                while (try x.next()) |p| : (n += 1) {
                    if (!try self.hasMember(b, p)) return false;
                }
                var y = Kids.of(self, b).?;
                while (try y.next()) |_| {
                    if (n == 0) return false;
                    n -= 1;
                }
                return n == 0;
            },
            .map => {
                var n: usize = 0;
                var x = Kids.of(self, a).?;
                while (try x.next()) |k| : (n += 1) {
                    const v = (try x.next()) orelse return self.oddMap();
                    const w = (try self.getKey(b, try self.qualified(nsOf(a), k))) orelse return false;
                    if (!try self.eql(v, w)) return false;
                }
                var y = Kids.of(self, b).?;
                while (try y.next()) |_| {
                    _ = (try y.next()) orelse return self.oddMap();
                    if (n == 0) return false;
                    n -= 1;
                }
                return n == 0;
            },
        }
    }

    fn hasMember(self: *Engine, set: Form, x: Form) Error!bool {
        var it = Kids.of(self, set).?;
        while (try it.next()) |m| {
            if (try self.eql(m, x)) return true;
        }
        return false;
    }

    fn nsOf(f: Form) ?[]const u8 {
        return switch (f) {
            .none => null,
            .src => |s| shapeOf(s).ns,
            .coll => |c| c.ns,
        };
    }

    /// Whether key names the map key cand, in a map whose plain keyword and
    /// symbol keys the namespace ns qualifies (":a" inside "#:ns{...}" is :ns/a).
    fn keyEql(self: *Engine, key: Form, cand: Form, ns: ?[]const u8) Error!bool {
        if (ns) |n| if (qnameOf(cand)) |c| {
            const want = qnameOf(key) orelse return false;
            if (want.kw != c.kw) return false;
            if (mem.startsWith(u8, c.name, "_/")) return mem.eql(u8, want.name, c.name[2..]);
            if (mem.findScalar(u8, c.name, '/') == null) {
                return want.name.len == n.len + 1 + c.name.len and mem.startsWith(u8, want.name, n) and
                    want.name[n.len] == '/' and mem.endsWith(u8, want.name, c.name);
            }
        };
        return self.eql(key, cand);
    }

    /// The key as it has to be written inside c to mean what it means outside.
    fn keyFor(self: *Engine, c: *const Coll, key: Form) Error!Form {
        const n = c.ns orelse return key;
        const q = qnameOf(key) orelse return key;
        const colon: []const u8 = if (q.kw) ":" else "";
        const name = q.name;
        var stored = key;
        if (name.len > n.len + 1 and mem.startsWith(u8, name, n) and name[n.len] == '/' and
            mem.findScalar(u8, name[n.len + 1 ..], '/') == null)
        {
            stored = try self.atom(try self.cat(&.{ atomPrefix(key), colon, name[n.len + 1 ..] }));
        } else if (mem.findScalar(u8, name, '/') == null) {
            // clojure.edn takes :1, but no name that begins with a digit after a namespace.
            if (name.len > 0 and std.ascii.isDigit(name[0])) return self.fail("{s} cannot be written as a key of this #:{s} map", .{ try self.show(key), n });
            stored = try self.atom(try self.cat(&.{ atomPrefix(key), colon, "_/", name }));
        }
        if (!try self.eql(try self.qualified(n, stored), key))
            return self.fail("{s} cannot be written as a key of this #:{s} map", .{ try self.show(key), n });
        return stored;
    }

    /// A key of a map with namespace ns as it reads outside it: ":host" in
    /// "#:db{...}" is :db/host, "host" is db/host, and ":_/x" is :x. The symbol
    /// "_/nil" stays as it is: outside, nil would be no symbol.
    fn qualified(self: *Engine, ns: ?[]const u8, key: Form) Error!Form {
        const n = ns orelse return key;
        const q = qnameOf(key) orelse return key;
        const colon: []const u8 = if (q.kw) ":" else "";
        if (mem.startsWith(u8, q.name, "_/")) {
            const f = try self.atom(try self.cat(&.{ atomPrefix(key), colon, q.name[2..] }));
            return if (qnameOf(f) == null) key else f;
        }
        if (mem.findScalar(u8, q.name, '/') != null) return key;
        return self.atom(try self.cat(&.{ atomPrefix(key), colon, n, "/", q.name }));
    }

    /// qualified for a key that leaves its map.
    fn outside(self: *Engine, ns: ?[]const u8, key: Form) Error!Form {
        const f = try self.qualified(ns, key);
        if (ns) |n| if (same(f, key)) if (qnameOf(key)) |q| if (mem.startsWith(u8, q.name, "_/"))
            return self.fail("{s} has no spelling outside its #:{s} map", .{ try self.show(key), n });
        return f;
    }

    fn intAtom(self: *Engine, n: anytype) Error!Form {
        return self.atom(try std.fmt.allocPrint(self.a, "{d}", .{n}));
    }

    fn getKey(self: *Engine, map: Form, key: Form) Error!?Form {
        var it = Kids.of(self, map) orelse return null;
        const ns = nsOf(map);
        while (try it.next()) |k| {
            const v = (try it.next()) orelse return self.oddMap();
            if (try self.keyEql(key, k, ns)) return v;
        }
        return null;
    }

    const Seg = union(enum) { wildcard, match, key, index: i64, member };

    /// What a path segment means inside a collection of this kind. As data, the
    /// key a function was given, * and a map are keys like any other.
    fn classify(self: *Engine, seg: Form, kind: Kind, data: bool) Error!Seg {
        if (!data and isSymbol(seg, "*")) return .wildcard;
        const selector = !data and kindOf(seg) == .map;
        switch (kind) {
            .map => return .key,
            .set => return if (selector) .match else .member,
            .vector, .list, .top => {
                if (selector) return .match;
                if (intOf(seg)) |n| return .{ .index = n };
                return self.fail("{s} is not an index into a {t}", .{ try self.show(seg), kind });
            },
            .atom => unreachable,
        }
    }

    /// Whether elem is a map holding every entry of the selector map.
    fn matches(self: *Engine, elem: Form, sel: Form) Error!bool {
        if (kindOf(elem) != .map) return false;
        var it = Kids.of(self, sel).?;
        while (try it.next()) |k| {
            const want = (try it.next()) orelse return self.oddMap();
            const got = (try self.getKey(elem, try self.qualified(nsOf(sel), k))) orelse return false;
            if (!try self.eql(want, got)) return false;
        }
        return true;
    }

    /// Appends what path selects under f. Reads only: nothing is materialized.
    /// O(the siblings passed on the way to each match).
    pub fn select(self: *Engine, f: Form, path: []const Step, out: *std.ArrayList(Form)) Error!void {
        if (path.len == 0) {
            if (f != .none) try out.append(self.a, f);
            return;
        }
        const rest = path[1..];
        switch (path[0]) {
            .seg => |seg| return self.selectSeg(f, seg, rest, out),
            .when => |p| if (try self.holds(p, f)) try self.select(f, rest, out),
            .default => |d| {
                var found: std.ArrayList(Form) = .empty;
                try self.select(f, d.path, &found);
                if (found.items.len == 0) return self.select(d.nf, rest, out);
                for (found.items) |x| try self.select(x, rest, out);
            },
            .both => |branches| for (branches) |b| {
                try self.select(f, try mem.concat(self.a, Step, &.{ b, rest }), out);
            },
            .each, .indexed, .nth => {
                const kind = kindOf(f);
                if (kind == .atom) return;
                var it = Kids.of(self, f).?;
                switch (path[0]) {
                    .each => if (kind == .map) {
                        const ns = nsOf(f);
                        while (try it.next()) |k| {
                            const v = (try it.next()) orelse return self.oddMap();
                            try self.select(try self.seqOf(.vector, &.{ try self.qualified(ns, k), v }), rest, out);
                        }
                    } else {
                        while (try it.next()) |v| try self.select(v, rest, out);
                    },
                    .indexed => {
                        if (kind == .map) return self.fail("indexed takes a sequence, not a map", .{});
                        var n: usize = 0;
                        while (try it.next()) |v| : (n += 1) {
                            try self.select(try self.seqOf(.vector, &.{ try self.intAtom(n), v }), rest, out);
                        }
                    },
                    .nth => |n| {
                        if (kind == .map) return self.fail("xth takes a sequence, not a map", .{});
                        var idx = n;
                        if (idx < 0) {
                            var counter = Kids.of(self, f).?;
                            while (try counter.next()) |_| idx += 1;
                            if (idx < 0) return;
                        }
                        var i: i64 = 0;
                        while (try it.next()) |v| : (i += 1) {
                            if (i == idx) return self.select(v, rest, out);
                        }
                    },
                    else => unreachable,
                }
            },
        }
    }

    fn selectSeg(self: *Engine, f: Form, seg: Form, rest: []const Step, out: *std.ArrayList(Form)) Error!void {
        const kind = kindOf(f);
        if (kind == .atom) return;
        var it = Kids.of(self, f).?;
        const cls = self.classify(seg, kind, false) catch |e| {
            // A lens over what is not there names nothing.
            if (e == error.Fail and !self.create) return;
            return e;
        };
        switch (cls) {
            .wildcard => if (kind == .map) {
                while (try it.next()) |_| {
                    const v = (try it.next()) orelse return self.oddMap();
                    try self.select(v, rest, out);
                }
            } else {
                while (try it.next()) |v| try self.select(v, rest, out);
            },
            .match => while (try it.next()) |v| {
                if (try self.matches(v, seg)) try self.select(v, rest, out);
            },
            .key => if (try self.getKey(f, seg)) |v| try self.select(v, rest, out),
            .index => |n| {
                var idx = n;
                if (idx < 0) {
                    var counter = Kids.of(self, f).?;
                    while (try counter.next()) |_| idx += 1;
                    if (idx < 0) return;
                }
                var i: i64 = 0;
                while (try it.next()) |v| : (i += 1) {
                    if (i == idx) return self.select(v, rest, out);
                }
            },
            .member => while (try it.next()) |v| {
                if (try self.eql(v, seg)) return self.select(v, rest, out);
            },
        }
    }

    fn fixGaps(c: *Coll, idx: usize) void {
        const items = c.items.items;
        if (idx > 0 and items[idx].gap.len == 0) items[idx].gap = " ";
        if (idx + 1 < items.len and items[idx + 1].gap.len == 0) items[idx + 1].gap = " ";
    }

    /// The whitespace that puts a new line's entry under the existing ones.
    fn indentOf(self: *Engine, c: *const Coll) Error![]const u8 {
        const items = c.items.items;
        const stride: usize = if (c.kind == .map) 2 else 1;
        var n: usize = 0;
        var i = items.len;
        while (i > 0) {
            i -= 1;
            if (items[i].discard) continue;
            n += 1;
            if (n % stride == 0 and hasNl(items[i].gap)) return lastLine(items[i].gap);
        }
        // Every entry sits on the opener's line: the column of the first one.
        var out: std.ArrayList(u8) = .empty;
        if (c.src) |s| if (s.doc == self.input) try self.blanked(&out, lastLine(s.doc.src[0..s.doc.starts[s.tok]]));
        const before = try self.cat(&.{ c.head, items[0].gap });
        if (hasNl(before)) out.clearRetainingCapacity();
        try self.blanked(&out, lastLine(before));
        return out.items;
    }

    /// Adds a space for each character of text; tabs stay tabs.
    fn blanked(self: *Engine, out: *std.ArrayList(u8), text: []const u8) Error!void {
        for (text) |ch| if (ch & 0xC0 != 0x80) try out.append(self.a, if (ch == '\t') '\t' else ' ');
    }

    /// The line end to write in c after its first n items, when those after them
    /// are being removed: that of the lines around, else the document's first.
    fn lineEnd(self: *Engine, c: *const Coll, n: usize) []const u8 {
        const items = c.items.items[0..n];
        if (crlfIn(c.tail)) |crlf| return if (crlf) "\r\n" else "\n";
        for (0..@min(items.len, 4)) |k| {
            if (crlfIn(items[items.len - 1 - k].gap)) |crlf| return if (crlf) "\r\n" else "\n";
        }
        const d = self.input orelse return "\n";
        if (self.input_crlf == null) self.input_crlf = crlfIn(d.src) orelse false;
        return if (self.input_crlf.?) "\r\n" else "\n";
    }

    /// Whether the first entry of c runs over more than one line.
    fn spansLines(self: *Engine, c: *const Coll) Error!bool {
        var left: usize = if (c.kind == .map) 2 else 1;
        for (c.items.items) |it| {
            if (it.discard) continue;
            if (left < 2 and c.kind == .map and hasNl(it.gap)) return true;
            if (hasNl(try self.textOf(it.form))) return true;
            left -= 1;
            if (left == 0) break;
        }
        return false;
    }

    /// Adds one entry at the end of c (a key and a value, or an element), laid
    /// out as the entries already there are: on a line of its own under them
    /// when they are, after a separator like theirs when they share a line.
    /// Commas and a comment after the last entry stay with it; blank lines and
    /// the closer's own line stay after the new one. O(1) but for the indent.
    fn appendEntry(self: *Engine, c: *Coll, forms: []const Form) Error!void {
        const items = c.items.items;
        const stride: usize = if (c.kind == .map) 2 else 1;
        // The start of the last entry, and whether there is another.
        var last: ?usize = null;
        var n: usize = 0;
        var i = items.len;
        while (i > 0 and n <= stride) {
            i -= 1;
            if (items[i].discard) continue;
            n += 1;
            if (n == stride) last = i;
        }
        const cut = cutOf(c.tail);
        const before = c.tail[0..cut];
        const after = c.tail[cut..];
        const comment = mem.findScalar(u8, before, ';') != null;
        const nl = self.lineEnd(c, items.len);
        var gap: []const u8 = undefined;
        if (last) |at| {
            const last_gap = items[at].gap;
            // A lone entry has no gap to copy: it is on lines of its own when the
            // closer is, or when the entry itself runs over several lines.
            const multiline = hasNl(last_gap) or (n == stride and (hasNl(c.tail) or try self.spansLines(c)));
            if (multiline or comment) {
                const kept = if (after.len > 0 and (comment or !isSpace(before))) before else "";
                gap = try self.cat(&.{ kept, nl, try self.indentOf(c) });
            } else {
                gap = if (n > stride and last_gap.len > 0 and isBlank(last_gap)) last_gap else " ";
                if (after.len > 0 and !isSpace(before)) {
                    // The comma that ends the last entry stays, with the text before it.
                    const own = if (mem.findScalarLast(u8, gap, ',')) |k| gap[k + 1 ..] else gap;
                    gap = try self.cat(&.{ mem.trimEnd(u8, before, " \t"), own });
                }
            }
            if (after.len > 0) c.tail = after;
        } else {
            // Comments and #_ forms only: after them, in their column.
            const beside: []const u8 = if (items.len > 0) items[items.len - 1].gap else "";
            if (comment) {
                const own = if (mem.findScalarLast(u8, before, '\n')) |k| before[k + 1 ..] else "";
                const indent = if (own.len > 0) own[0..mem.findNone(u8, own, " \t").?] else lastLine(after);
                gap = try self.cat(&.{ before, nl, indent });
            } else if (hasNl(beside)) {
                gap = try self.cat(&.{ nl, lastLine(beside) });
            } else gap = if (items.len > 0) " " else "";
            c.tail = after;
        }
        try c.items.append(self.a, .{ .gap = gap, .form = forms[0] });
        for (forms[1..]) |f| try c.items.append(self.a, .{ .gap = " ", .form = f });
    }

    /// Adds the elements at the front of list c, the last one first, laid out
    /// as those there: a comment before the first element stays before it.
    fn prepend(self: *Engine, c: *Coll, xs: []const Form) Error!void {
        const vi = try self.vals(c);
        const new = try self.a.alloc(Item, xs.len);
        for (new, 0..) |*it, i| it.* = .{ .gap = "", .form = try self.clone(xs[xs.len - 1 - i]) };
        if (vi.len == 0) {
            for (new) |it| try self.appendEntry(c, &.{it.form});
            return;
        }
        const items = c.items.items;
        const second: []const u8 = if (vi.len > 1) items[vi[1]].gap else "";
        const multiline = if (vi.len > 1) hasNl(second) else hasNl(items[0].gap) or hasNl(c.tail) or try self.spansLines(c);
        const sep = if (multiline) try self.cat(&.{ self.lineEnd(c, items.len), try self.indentOf(c) }) else if (second.len > 0 and isBlank(second)) second else " ";
        for (new[1..]) |*it| it.gap = sep;
        new[0].gap = items[0].gap;
        items[0].gap = sep;
        try c.items.insertSlice(self.a, 0, new);
    }

    /// Removes items a..b (one entry) and joins the text around them. Comments
    /// stay, except one that ends the removed entry's own line.
    fn removeRange(self: *Engine, c: *Coll, a: usize, b: usize) Error!void {
        try self.unlink(c, a, b, if (b + 1 < c.items.items.len) b + 1 else null);
        try c.items.replaceRange(self.a, a, b - a + 1, &.{});
    }

    /// Removes the item ranges, given last first, in one pass: what
    /// removeRange one after another from the last would leave, in O(items).
    fn removeRanges(self: *Engine, c: *Coll, ranges: []const [2]u32) Error!void {
        if (ranges.len == 0) return;
        const len = c.items.items.len;
        var after: ?usize = null;
        var prev_start: usize = len;
        for (ranges) |r| {
            // The first item after the range that stays.
            const next: ?usize = if (r[1] + 1 >= len) null else if (r[1] + 1 == prev_start) after else r[1] + 1;
            try self.unlink(c, r[0], r[1], next);
            after = next;
            prev_start = r[0];
        }
        var w: usize = 0;
        var i: usize = 0;
        var k = ranges.len;
        while (i < len) {
            if (k > 0 and i == ranges[k - 1][0]) {
                i = ranges[k - 1][1] + 1;
                k -= 1;
                continue;
            }
            c.items.items[w] = c.items.items[i];
            w += 1;
            i += 1;
        }
        c.items.shrinkRetainingCapacity(w);
    }

    /// The text around items a..b joined as it reads once they are gone,
    /// written to item next (the first after them that stays) or the tail.
    /// Items before a are still there.
    fn unlink(self: *Engine, c: *Coll, a: usize, b: usize, next: ?usize) Error!void {
        const items = c.items.items;
        const gb = items[a].gap;
        const has_next = next != null;
        var ga = if (next) |n| items[n].gap else c.tail;
        const own_line = hasNl(gb) or a == 0;
        if (own_line) {
            const line = mem.trimEnd(u8, ga[0 .. mem.findScalar(u8, ga, '\n') orelse ga.len], "\r");
            if (mem.findScalar(u8, line, ';') != null) ga = ga[line.len..];
        }
        var joined: []const u8 = undefined;
        if (!hasNl(gb)) {
            if (a > 0) {
                joined = ga;
            } else if (has_next and isBlank(ga)) {
                joined = gb;
            } else {
                joined = try self.cat(&.{ gb, ga });
            }
        } else {
            // Its comment is cut off above, so only blanks can stand before a line end.
            if (mem.findScalar(u8, ga, '\n')) |nl| {
                // The entry had its line to itself: the line goes.
                joined = try self.cat(&.{ gb[0 .. mem.findScalarLast(u8, gb, '\n').? + 1], ga[nl + 1 ..] });
            } else if (has_next) {
                // A sibling shared the line and takes over its indentation.
                joined = gb;
            } else {
                // The closer shared the line and moves up to what is left.
                const kept = if (isBlank(gb)) "" else gb[0..cutOf(gb)];
                joined = if (kept.len == 0) ga else try self.cat(&.{ kept, self.lineEnd(c, b + 1), ga });
            }
        }
        if (next) |n| {
            items[n].gap = if (a > 0 and joined.len == 0) " " else joined;
        } else {
            c.tail = if (a == 0 and isBlank(joined)) "" else joined;
        }
    }

    /// Removes the members of set c that a write made equal to another: the
    /// set keeps the first of them, as conj would. Members that were there
    /// twice before the op stay. O(members), hashing what each reads as.
    fn dedupe(self: *Engine, c: *Coll) Error!void {
        var seen: std.StringHashMapUnmanaged(bool) = .empty;
        var gone: Gone = .empty;
        for (try self.vals(c)) |idx| {
            const it = &c.items.items[idx];
            const written = it.written;
            it.written = false;
            const key = (try self.valueKey(it.form, .set)) orelse {
                if (written) return self.tooDeep(it.form);
                continue;
            };
            const first = try seen.getOrPut(self.a, key);
            if (!first.found_existing) {
                first.value_ptr.* = written;
            } else if (written or first.value_ptr.*) try gone.append(self.a, .{ idx, idx });
        }
        mem.reverse([2]u32, gone.items);
        try self.removeRanges(c, gone.items);
    }

    fn tooDeep(self: *Engine, f: Form) Error {
        return self.fail("{s} is nested more than {d} levels deep: too deep to compare with the others", .{ try self.show(f), MAX_DEPTH });
    }

    /// Fails when a key the op wrote reads the same as another key of map c.
    fn checkKeys(self: *Engine, c: *Coll) Error!void {
        const vi = try self.vals(c);
        const any = for (vi) |i| {
            if (c.items.items[i].written) break true;
        } else false;
        if (c.dead or !any) return;
        var seen: std.StringHashMapUnmanaged(bool) = .empty;
        var k: usize = 0;
        while (k < vi.len) : (k += 2) {
            const it = &c.items.items[vi[k]];
            const written = it.written;
            it.written = false;
            const f = try self.qualified(c.ns, it.form);
            const key = (try self.valueKey(f, .map)) orelse {
                if (written) return self.tooDeep(f);
                continue;
            };
            const first = try seen.getOrPut(self.a, key);
            if (!first.found_existing) {
                first.value_ptr.* = written;
            } else if (written or first.value_ptr.*) return self.fail("{s} would be a key of the map twice", .{try self.show(f)});
        }
    }

    /// What an atom reads as, for telling equal ones apart the way the reader
    /// does, with the reader's own decoding: an integer by its value (1, +1,
    /// 1N, 0x1 and 2/2 are one), a ratio reduced, a float and a decimal by
    /// value (1M and 1.0M are one), a string and a character by what they
    /// stand for, the rest by spelling. Under a tag (strict) Clojure compares
    /// with Java's equals: 1N is not 1 there, 1.0M not 1M, -0.0 not 0.0, and
    /// one ##NaN is another.
    fn atomKey(self: *Engine, f: Form, outer: Under) Error![]const u8 {
        const tags = try self.tagsOf(f);
        const under: Under = if (tags.len > 0) .tag else outer;
        const strict = under == .tag;
        const scaled = strict or (under == .key_under_tag and self.hashed);
        const p = reader.parser;
        const big: []const u8 = if (strict) "n" else "i";
        const read: ?[]const u8 = if (bareToken(f)) |t| switch (t.tag) {
            .integer => switch (p.decodeInteger(t.text)) {
                .integer => |v| try std.fmt.allocPrint(self.a, "i{d}", .{v}),
                .big_int => |s| try self.cat(&.{ big, if (mem.eql(u8, s, "-0")) "0" else mem.trimStart(u8, s, "+") }),
                .big_int_mag => |m| try self.cat(&.{ big, try m.format(self.a) }),
                .ratio => |r| try std.fmt.allocPrint(self.a, "r{d}/{d}", .{ r.numerator, r.denominator }),
                .invalid => null,
            },
            .float => switch (p.decodeFloat(t.text)) {
                .float => |v| if (std.math.isNan(v)) nan: {
                    // ##NaN equals nothing, itself included.
                    if (under != .nothing) break :nan "nan";
                    self.nans += 1;
                    break :nan try std.fmt.allocPrint(self.a, "nan{d}", .{self.nans});
                } else try std.fmt.allocPrint(self.a, "f{d}", .{if (v == 0 and !scaled) 0 else v}),
                .big_decimal => |s| try self.decimalKey(s, scaled),
                .invalid => null,
            },
            .character => if (charIn(t.text)) |ch| try std.fmt.allocPrint(self.a, "c{d}", .{ch}) else null,
            .string => if (p.Parser.unescape(self.a, t.text[1 .. t.text.len - 1])) |u| try self.cat(&.{ "s", u }) else |_| null,
            else => null,
        } else null;
        // Marked, or the symbol i1 would be the integer 1.
        return self.cat(&.{ tags, if (read == null) "=" else "~", read orelse atomText(f) });
    }

    /// A decimal, written without its M, as its digits between the outer zeros
    /// and the place of the point before them: 1, 1.0 and 10e-1 are "m1@1".
    /// strict adds the scale, which tells 1.0 from 1.
    fn decimalKey(self: *Engine, text: []const u8, strict: bool) Error![]const u8 {
        const neg = text[0] == '-';
        const body = if (neg or text[0] == '+') text[1..] else text;
        const e = mem.findAny(u8, body, "eE") orelse body.len;
        // The reader takes no exponent of more than 32 bits.
        const exp = if (e < body.len) std.fmt.parseInt(i64, body[e + 1 ..], 10) catch return self.cat(&.{ "m", text }) else 0;
        const dot = mem.findScalar(u8, body[0..e], '.') orelse e;
        const digits = try self.cat(&.{ body[0..dot], body[@min(dot + 1, e)..e] });
        const cut = mem.trimStart(u8, digits, "0");
        const scale = if (strict) try std.fmt.allocPrint(self.a, "/{d}", .{@as(i64, @intCast(digits.len - dot)) - exp}) else "";
        if (cut.len == 0) return self.cat(&.{ "m0", scale });
        const point = @as(i64, @intCast(dot)) - @as(i64, @intCast(digits.len - cut.len)) + exp;
        return std.fmt.allocPrint(self.a, "m{s}{s}@{d}{s}", .{ if (neg) "-" else "", mem.trimEnd(u8, cut, "0"), point, scale });
    }

    /// A text that forms equal as the reader compares them share: atoms by
    /// atomKey, vectors and lists alike by their elements in order, maps (by
    /// their keys as they read) and sets by their entries in any order. Null
    /// for a form nested deeper than any the reader takes, which equals none
    /// that it does. As a member of a set (holder) a form is hashed as well, and a
    /// tagged one by Java's hashCode, which differs for 1M and 1.0M and for 0.0 and
    /// -0.0 deep inside it. O(the form, and a sort per collection).
    fn valueKey(self: *Engine, f: Form, holder: Kind) Error!?[]const u8 {
        self.hashed = holder == .set;
        return self.keyOf(f, 0, .nothing);
    }

    /// What a form stands under, which decides how Clojure compares it: a tag, or a key or
    /// member of a collection under one, which is looked up with = again.
    const Under = enum { nothing, tag, key_under_tag };

    fn keyOf(self: *Engine, f: Form, depth: usize, outer: Under) Error!?[]const u8 {
        const kind = kindOf(f);
        if (kind == .atom) return try self.atomKey(f, outer);
        if (depth >= MAX_DEPTH) return null;
        const ns = nsOf(f);
        var tags = try self.tagsOf(f);
        if (ns) |n| {
            // #:db{:x 1} is {:db/x 1}: the prefix, the last of the tags, is in the keys.
            const pre = try self.cat(&.{ "#:", n, " " });
            if (mem.endsWith(u8, tags, pre)) tags = tags[0 .. tags.len - pre.len];
        }
        const under: Under = if (tags.len > 0) .tag else outer;
        const looked_up: Under = if (under == .tag and (kind == .map or kind == .set)) .key_under_tag else under;
        var parts: std.ArrayList([]const u8) = .empty;
        var it = Kids.of(self, f).?;
        while (try it.next()) |x| {
            if (kind == .map) {
                const k = (try self.keyOf(try self.qualified(ns, x), depth + 1, looked_up)) orelse return null;
                // An odd map is not this op's to report.
                const v = if (try it.next()) |v| (try self.keyOf(v, depth + 1, under)) orelse return null else "";
                try parts.append(self.a, try std.fmt.allocPrint(self.a, "{d}:{s}{s}", .{ k.len, k, v }));
            } else try parts.append(self.a, (try self.keyOf(x, depth + 1, looked_up)) orelse return null);
        }
        if (kind == .map or kind == .set) {
            mem.sort([]const u8, parts.items, {}, textLess);
            if (kind == .set) {
                // A set's members as a set: duplicates inside it count once.
                var w: usize = 0;
                for (parts.items, 0..) |p, i| {
                    if (i > 0 and mem.eql(u8, p, parts.items[w - 1])) continue;
                    parts.items[w] = p;
                    w += 1;
                }
                parts.shrinkRetainingCapacity(w);
            }
        }
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(self.a, tags);
        try out.appendSlice(self.a, switch (kind) {
            .vector, .list => "(",
            .set => "#{",
            .map => "{",
            .atom, .top => unreachable,
        });
        for (parts.items) |p| try out.print(self.a, "{d}:{s}", .{ p.len, p });
        try out.append(self.a, ')');
        return out.items;
    }

    const Found = struct {
        /// The key spelled as the one asked for: a path's, and what assoc replaces.
        item: ?usize = null,
        /// Else one the reader takes for the same.
        alike: ?usize = null,
    };

    /// Looks key, as it reads outside c, up among the keys of map c or the
    /// members of set c. O(items), or O(key) in an indexed collection.
    fn find(self: *Engine, c: *const Coll, key: Form) Error!Found {
        const items = c.items.items;
        var found: Found = .{};
        if (self.index) |ix| if (ix.c == c) {
            const nans = self.nans;
            const k = (try self.valueKey(key, c.kind)) orelse return self.tooDeep(key);
            // ##NaN has a new key each time: found by its spelling below.
            if (self.nans == nans) {
                const hits = ix.items.get(k) orelse return found;
                for (hits.items) |i| {
                    if (try self.keyEql(key, items[i].form, c.ns)) return .{ .item = i };
                    if (found.alike == null) found.alike = i;
                }
                return found;
            }
        };
        var class: ?Class = null;
        var value: ?[]const u8 = null;
        var is_key = true;
        for (items, 0..) |it, i| {
            if (it.discard) continue;
            defer is_key = c.kind != .map or !is_key;
            if (!is_key) continue;
            if (try self.keyEql(key, it.form, c.ns)) return .{ .item = i };
            if (found.alike != null) continue;
            if (class == null) class = classOf(key);
            if (class == .exact or classOf(it.form) != class) continue;
            if (class == .string and mem.findScalar(u8, atomText(key), '\\') == null and mem.findScalar(u8, atomText(it.form), '\\') == null) continue;
            if (value == null) value = (try self.valueKey(key, c.kind)) orelse return self.tooDeep(key);
            const other = (try self.valueKey(it.form, c.kind)) orelse continue;
            if (mem.eql(u8, value.?, other)) found.alike = i;
        }
        return found;
    }

    /// Hashes the keys of c for the n entries to come, when that pays.
    fn indexFor(self: *Engine, ix: *KeyIndex, c: *const Coll, n: usize) Error!void {
        if (n < INDEX_FROM) return;
        if (c.kind == .map) try self.checkEven(c);
        ix.* = .{ .c = c };
        var is_key = true;
        for (c.items.items, 0..) |it, i| {
            if (it.discard) continue;
            defer is_key = c.kind != .map or !is_key;
            if (is_key) if (try self.valueKey(try self.qualified(c.ns, it.form), c.kind)) |k| try ix.add(self.a, k, i);
        }
        self.index = ix;
    }

    /// Records the key or member key, last added to c, in the index of c.
    fn indexed(self: *Engine, c: *const Coll, key: Form) Error!void {
        const ix = self.index orelse return;
        if (ix.c != c) return;
        const back: usize = if (c.kind == .map) 2 else 1;
        if (try self.valueKey(key, c.kind)) |k| try ix.add(self.a, k, c.items.items.len - back);
    }

    /// Fails for a map with a key and no value.
    fn checkEven(self: *Engine, c: *const Coll) Error!void {
        var n: usize = 0;
        for (c.items.items) |it| n += @intFromBool(!it.discard);
        if (n % 2 != 0) return self.oddMap();
    }

    /// The item of the value after key item i of a map.
    fn valueAfter(c: *const Coll, i: usize) usize {
        var k = i + 1;
        while (c.items.items[k].discard) k += 1;
        return k;
    }

    /// The item of element n of c, counted from the end when negative.
    fn itemAt(c: *const Coll, n: i64) ?usize {
        const items = c.items.items;
        var left = if (n < 0) -(n + 1) else n;
        for (0..items.len) |k| {
            const i = if (n < 0) items.len - 1 - k else k;
            if (items[i].discard) continue;
            if (left == 0) return i;
            left -= 1;
        }
        return null;
    }

    /// Marks member i of set c when it was written into since the count was
    /// before. Returns whether it was.
    fn mark(self: *Engine, c: *Coll, i: usize, before: u64) bool {
        if (c.kind != .set or self.writes == before) return false;
        c.items.items[i].written = true;
        return true;
    }

    /// The op takes f out of the document: no key in it has to be checked.
    fn markDead(f: Form) void {
        if (f != .coll or f.coll.dead) return;
        f.coll.dead = true;
        for (f.coll.items.items) |it| markDead(it.form);
    }

    /// Applies leaf to what path names under slot. A PATH op creates the maps a
    /// missing key needs, as assoc-in does; a lens op (create off) changes only
    /// what is there. O(the children of each collection on the path).
    fn transform(self: *Engine, slot: *Form, path: []const Step, leaf: Leaf) Error!Outcome {
        if (path.len == 0) switch (leaf) {
            .set => |v| {
                // Each focus its own copy: a later edit to one is not an edit to all.
                markDead(slot.*);
                slot.* = try self.clone(v);
                self.writes += 1;
                return .replaced;
            },
            .call => |call_| {
                if (call_.f == .identity) return .keep;
                // What the function does (assoc, conj) creates what it needs.
                const saved = self.create;
                self.create = true;
                defer self.create = saved;
                try self.call(call_.f, slot, call_.args);
                self.writes += 1;
                return .replaced;
            },
            .delete => return .delete,
        };
        const rest = path[1..];
        switch (path[0]) {
            .seg => |seg| return self.transformSeg(slot, seg, rest, leaf, false),
            .when => |p| return if (try self.holds(p, slot.*)) self.transform(slot, rest, leaf) else .keep,
            .default => |d| return self.transform(slot, try mem.concat(self.a, Step, &.{ d.path, rest }), leaf),
            .both => |branches| {
                var outcome: Outcome = .keep;
                for (branches) |b| switch (try self.transform(slot, try mem.concat(self.a, Step, &.{ b, rest }), leaf)) {
                    .keep => {},
                    .replaced => outcome = .replaced,
                    .delete => return .delete,
                };
                return outcome;
            },
            .each, .indexed, .nth => {},
        }
        if (isNil(slot.*) or kindOf(slot.*) == .atom) return .keep;
        const c = try self.materialize(slot);
        const vi = try self.vals(c);
        var gone: Gone = .empty;
        var renamed = false;
        var wrote = false;
        // Backwards, so the removals come last first.
        switch (path[0]) {
            .each => if (c.kind == .map) {
                if (vi.len % 2 != 0) return self.oddMap();
                var k = vi.len / 2;
                while (k > 0) {
                    k -= 1;
                    if (!try self.applyPair(c, vi[2 * k], 0, vi[2 * k + 1], rest, leaf, &gone)) continue;
                    c.items.items[vi[2 * k]].written = true;
                    renamed = true;
                }
            } else {
                var k = vi.len;
                while (k > 0) {
                    k -= 1;
                    const before = self.writes;
                    try self.applyAt(c, vi[k], vi[k], rest, leaf, &gone);
                    if (self.mark(c, vi[k], before)) wrote = true;
                }
            },
            .indexed => {
                if (c.kind == .map) return self.fail("indexed takes a sequence, not a map", .{});
                var k = vi.len;
                while (k > 0) {
                    k -= 1;
                    const before = self.writes;
                    _ = try self.applyPair(c, null, k, vi[k], rest, leaf, &gone);
                    if (self.mark(c, vi[k], before)) wrote = true;
                }
            },
            .nth => |n| {
                if (c.kind == .map) return self.fail("xth takes a sequence, not a map", .{});
                const count: i64 = @intCast(vi.len);
                const idx = if (n < 0) n + count else n;
                if (idx >= 0 and idx < count) {
                    const vidx = vi[@intCast(idx)];
                    const before = self.writes;
                    try self.applyAt(c, vidx, vidx, rest, leaf, &gone);
                    if (self.mark(c, vidx, before)) wrote = true;
                }
            },
            else => unreachable,
        }
        try self.removeRanges(c, gone.items);
        if (renamed) try self.maps.?.append(self.a, c);
        if (wrote) try self.settle(c);
        return .keep;
    }

    /// transform through a [key value] focus: the entry of map c whose key is
    /// item ki, or (ki null) element vidx of a sequence as [n element]. What
    /// comes back is written to the entry: a new key renames it, and a pair a
    /// delete left short removes it. The index of an element cannot change.
    /// Returns whether the key may have changed, which checkKeys settles once
    /// the op is done.
    fn applyPair(self: *Engine, c: *Coll, ki: ?usize, n: usize, vidx: usize, rest: []const Step, leaf: Leaf, gone: *Gone) Error!bool {
        const raw: Form = if (ki) |i| c.items.items[i].form else .none;
        const key: Form = if (ki != null) try self.qualified(c.ns, raw) else try self.intAtom(n);
        const val = c.items.items[vidx].form;
        var pair = try self.seqOf(.vector, &.{ key, val });
        const pc = pair.coll;
        const range: [2]u32 = .{ @intCast(ki orelse vidx), @intCast(vidx) };
        const start = if (self.pending) |p| p.items.len else 0;
        const writes = self.writes;
        if (try self.transform(&pair, rest, leaf) == .delete) {
            try self.drop(c, range, gone);
            return false;
        }
        if (self.pending) |p| {
            // A removal of the key or the value waits like the rest, as the entry's.
            var hit = false;
            var k = start;
            while (k < p.items.len) {
                if (p.items[k].c == pc) {
                    _ = p.swapRemove(k);
                    hit = true;
                } else k += 1;
            }
            if (hit) {
                try self.drop(c, range, gone);
                return false;
            }
        }
        const bad = "an entry is a [key value] vector, not {s}";
        if (kindOf(pair) != .vector) return self.fail(bad, .{try self.show(pair)});
        var it = Kids.of(self, pair).?;
        const nk = try it.next();
        const nv = try it.next();
        if (nv == null or (try it.next()) != null) {
            if (leaf == .delete and nv == null) {
                try self.drop(c, range, gone);
                return false;
            }
            return self.fail(bad, .{try self.show(pair)});
        }
        var moved = false;
        if (try self.differs(nk.?, key)) {
            const i = ki orelse return self.fail("indexed: the index of an element cannot change", .{});
            const stored = try self.keyFor(c, nk.?);
            c.items.items[i].form = stored;
            if (!materializedFrom(stored, raw)) fixGaps(c, i);
            moved = true;
        } else if (nk.? == .coll and ki != null) {
            // The key is a collection that may have been edited in place, or
            // will be once a lens delete removes what it collected in it.
            if (!same(nk.?, raw) and materializedFrom(nk.?, raw)) c.items.items[ki.?].form = nk.?;
            moved = self.writes != writes;
        }
        if (!same(nv.?, val)) {
            c.items.items[vidx].form = nv.?;
            if (!materializedFrom(nv.?, val)) fixGaps(c, vidx);
        }
        return moved;
    }

    /// Whether a key written back is another one than was read: equal but for
    /// its metadata is another one too.
    fn differs(self: *Engine, new: Form, old: Form) Error!bool {
        if (same(new, old)) return false;
        if (!try self.eql(new, old)) return true;
        return !materializedFrom(new, old) and !mem.eql(u8, try self.textOf(new), try self.textOf(old));
    }

    /// transform where the next step is a PATH segment, or, as data, the key a
    /// function was given.
    fn transformSeg(self: *Engine, slot: *Form, seg: Form, rest: []const Step, leaf: Leaf, data: bool) Error!Outcome {
        if (isNil(slot.*)) {
            if (leaf == .delete or !self.create or (!data and isSymbol(seg, "*"))) return .keep;
            var v: Form = .none;
            _ = try self.transform(&v, rest, leaf);
            if (v == .none) return .keep;
            const m = try self.newColl(.map);
            try self.appendEntry(m, &.{ seg, v });
            slot.* = .{ .coll = m };
            return .replaced;
        }
        if (kindOf(slot.*) == .atom) {
            // Nothing under an atom to remove, or for a lens to change.
            if (leaf == .delete or !self.create) return .keep;
            return self.fail("cannot look up {s} in {s}: not a collection", .{ try self.show(seg), try self.show(slot.*) });
        }
        const c = try self.materialize(slot);
        const cls = self.classify(seg, c.kind, data) catch |e| {
            if (e == error.Fail and !self.create) return .keep;
            return e;
        };
        if (c.kind == .map and (self.index == null or self.index.?.c != c)) try self.checkEven(c);
        switch (cls) {
            .wildcard, .match => {
                const vi = try self.vals(c);
                const stride: usize = if (c.kind == .map) 2 else 1;
                // Backwards, so the removals come last first.
                var gone: Gone = .empty;
                var wrote = false;
                var k = vi.len / stride;
                while (k > 0) {
                    k -= 1;
                    const first = vi[k * stride];
                    const vidx = vi[k * stride + stride - 1];
                    if (cls == .match and !try self.matches(c.items.items[vidx].form, seg)) continue;
                    const before = self.writes;
                    try self.applyAt(c, first, vidx, rest, leaf, &gone);
                    if (self.mark(c, vidx, before)) wrote = true;
                }
                try self.removeRanges(c, gone.items);
                if (wrote) try self.settle(c);
            },
            .key => {
                const found = try self.find(c, seg);
                if (found.item) |i| {
                    try self.applyAt(c, i, valueAfter(c, i), rest, leaf, null);
                    return .keep;
                }
                if (leaf == .delete or !self.create) return .keep;
                if (found.alike) |i| return self.fail("{s} reads the same as the key {s} that is there: name it as it is written", .{ try self.show(seg), try self.show(c.items.items[i].form) });
                var v: Form = .none;
                _ = try self.transform(&v, rest, leaf);
                if (v == .none) return .keep;
                try self.appendEntry(c, &.{ try self.keyFor(c, seg), v });
                try self.indexed(c, seg);
            },
            .index => |n| {
                if (itemAt(c, n)) |i| {
                    try self.applyAt(c, i, i, rest, leaf, null);
                    return .keep;
                }
                if (leaf == .delete or !self.create) return .keep;
                var count: usize = 0;
                for (c.items.items) |it| count += @intFromBool(!it.discard);
                if (n != count) return self.fail("index {d} is out of range for a {t} of {d}", .{ n, c.kind, count });
                var v: Form = .none;
                _ = try self.transform(&v, rest, leaf);
                if (v != .none) try self.appendEntry(c, &.{v});
            },
            .member => {
                const i = (try self.find(c, seg)).item orelse {
                    if (leaf == .delete or !self.create) return .keep;
                    return self.fail("{s} is not in the set", .{try self.show(seg)});
                };
                if (!self.create) {
                    // A lens writes a member in place; the set keeps one of equal ones.
                    const before = self.writes;
                    try self.applyAt(c, i, i, rest, leaf, null);
                    if (self.mark(c, i, before)) try self.settle(c);
                    return .keep;
                }
                if (leaf != .delete or rest.len != 0)
                    return self.fail("a set member cannot be changed in place: dissoc-in it and conj the new one", .{});
                try self.removeRange(c, i, i);
                self.writes += 1;
            },
        }
        return .keep;
    }

    /// Removes items r of c: when the lens delete is done if one is running,
    /// else with the rest of gone when there is one, else now.
    fn drop(self: *Engine, c: *Coll, r: [2]u32, gone: ?*Gone) Error!void {
        self.writes += 1;
        if (self.pending) |p| return p.append(self.a, .{ .c = c, .r = r });
        if (gone) |g| return g.append(self.a, r);
        return self.removeRange(c, r[0], r[1]);
    }

    /// After a write into members of set c: keep one of equal members, now or
    /// once a lens delete has made its removals.
    fn settle(self: *Engine, c: *Coll) Error!void {
        if (self.sets) |l| return l.append(self.a, c);
        try self.dedupe(c);
    }

    /// Makes the removals a lens delete collected, collection by collection,
    /// then settles the sets it wrote into.
    fn sweep(self: *Engine, pend: []Pending, sets: []const *Coll) Error!void {
        mem.sort(Pending, pend, {}, pendingLess);
        var ranges: Gone = .empty;
        var i: usize = 0;
        while (i < pend.len) {
            const c = pend[i].c;
            ranges.clearRetainingCapacity();
            while (i < pend.len and pend[i].c == c) : (i += 1) {
                // Two paths of a (+> ...) can name one entry.
                if (ranges.items.len > 0 and ranges.items[ranges.items.len - 1][0] == pend[i].r[0]) continue;
                try ranges.append(self.a, pend[i].r);
                for (c.items.items[pend[i].r[0] .. pend[i].r[1] + 1]) |it| markDead(it.form);
            }
            try self.removeRanges(c, ranges.items);
        }
        // Each set after its last write, so a set after the sets inside it.
        var last: std.AutoHashMapUnmanaged(*Coll, usize) = .empty;
        for (sets, 0..) |c, k| try last.put(self.a, c, k);
        for (sets, 0..) |c, k| if (last.get(c).? == k and !c.dead) try self.dedupe(c);
    }

    /// transform on the value at item vidx of c, whose entry starts at item
    /// first. A removal goes through drop.
    fn applyAt(self: *Engine, c: *Coll, first: usize, vidx: usize, rest: []const Step, leaf: Leaf, gone: ?*Gone) Error!void {
        const was = c.items.items[vidx].form;
        switch (try self.transform(&c.items.items[vidx].form, rest, leaf)) {
            .keep => {},
            .replaced => if (!materializedFrom(c.items.items[vidx].form, was)) fixGaps(c, vidx),
            .delete => try self.drop(c, .{ @intCast(first), @intCast(vidx) }, gone),
        }
    }

    /// assoc or dissoc of one key.
    fn one(self: *Engine, slot: *Form, key: Form, leaf: Leaf) Error!void {
        _ = try self.transformSeg(slot, key, &.{}, leaf, true);
    }

    /// Sets the entries in the map in slot, in order.
    fn putAll(self: *Engine, slot: *Form, entries: []const [2]Form) Error!void {
        const outer = self.index;
        defer self.index = outer;
        var ix: KeyIndex = undefined;
        try self.indexFor(&ix, try self.materialize(slot), entries.len);
        for (entries) |e| try self.one(slot, e[0], .{ .set = e[1] });
    }

    /// The entries of a map, with the keys as they read outside it.
    fn entriesOf(self: *Engine, m: Form, out: *std.ArrayList([2]Form)) Error!void {
        const ns = nsOf(m);
        var it = Kids.of(self, m).?;
        while (try it.next()) |k| {
            const v = (try it.next()) orelse return self.oddMap();
            try out.append(self.a, .{ try self.outside(ns, k), v });
        }
    }

    fn conj(self: *Engine, slot: *Form, xs: []const Form) Error!void {
        if (xs.len == 0) return;
        if (isNil(slot.*)) slot.* = .{ .coll = try self.newColl(.vector) };
        const kind = kindOf(slot.*);
        if (kind == .atom) return self.fail("cannot conj onto {s}", .{try self.show(slot.*)});
        const c = try self.materialize(slot);
        switch (kind) {
            .atom, .top => unreachable,
            .vector => for (xs) |x| try self.appendEntry(c, &.{try self.clone(x)}),
            .list => try self.prepend(c, xs),
            .set => {
                const outer = self.index;
                defer self.index = outer;
                var ix: KeyIndex = undefined;
                try self.indexFor(&ix, c, xs.len);
                for (xs) |x| {
                    const found = try self.find(c, x);
                    if (found.item != null or found.alike != null) continue;
                    try self.appendEntry(c, &.{try self.clone(x)});
                    try self.indexed(c, x);
                }
            },
            .map => {
                var entries: std.ArrayList([2]Form) = .empty;
                for (xs) |x| if (!isNil(x)) switch (kindOf(x)) {
                    .map => try self.entriesOf(x, &entries),
                    .vector => {
                        var it = Kids.of(self, x).?;
                        const k = try it.next();
                        const v = try it.next();
                        if (v == null or (try it.next()) != null) return self.fail("conj onto a map takes a map or a [key value] pair", .{});
                        try entries.append(self.a, .{ k.?, v.? });
                    },
                    else => return self.fail("conj onto a map takes a map or a [key value] pair", .{}),
                };
                try self.putAll(slot, entries.items);
            },
        }
    }

    const Arith = enum { add, sub, mul };

    fn arith(self: *Engine, slot: *Form, op: Arith, args: []const Form, unit: ?i64, name: []const u8) Error!void {
        var acc = try self.numOf(slot.*, name);
        if (unit) |u| {
            acc = try self.step(op, acc, .{ .int = u }, name);
        } else for (args) |x| acc = try self.step(op, acc, try self.numOf(x, name), name);
        const text = switch (acc) {
            .int => |n| try std.fmt.allocPrint(self.a, "{d}", .{n}),
            .float => |x| text: {
                const s = try std.fmt.allocPrint(self.a, "{d}", .{x});
                // A float stays one: "3" would read back as an integer.
                break :text if (mem.findScalar(u8, s, '.') == null) try self.cat(&.{ s, ".0" }) else s;
            },
        };
        slot.* = try self.atom(text);
    }

    fn numOf(self: *Engine, f: Form, name: []const u8) Error!Num {
        if (Num.of(f)) |n| return n;
        const t = atomToken(f);
        if (t != null and (t.?.tag == .integer or t.?.tag == .float))
            return self.fail("{s}: {s} is neither a decimal integer in 64 bits nor a finite float", .{ name, try self.show(f) });
        return self.fail("{s}: {s} is not a number", .{ name, try self.show(f) });
    }

    /// Exact while both are integers, as Clojure's: a float makes the rest floats.
    fn step(self: *Engine, op: Arith, x: Num, y: Num, name: []const u8) Error!Num {
        if (x == .int and y == .int) {
            const n = switch (op) {
                .add => std.math.add(i64, x.int, y.int),
                .sub => std.math.sub(i64, x.int, y.int),
                .mul => std.math.mul(i64, x.int, y.int),
            } catch return self.fail("{s}: integer overflow", .{name});
            return .{ .int = n };
        }
        const v = switch (op) {
            .add => x.asFloat() + y.asFloat(),
            .sub => x.asFloat() - y.asFloat(),
            .mul => x.asFloat() * y.asFloat(),
        };
        if (!std.math.isFinite(v)) return self.fail("{s}: the result is past what a float holds", .{name});
        return .{ .float = v };
    }

    fn strOf(self: *Engine, slot: *Form, args: []const Form) Error!void {
        var buf: std.ArrayList(u8) = .empty;
        try buf.append(self.a, '"');
        for (0..args.len + 1) |i| {
            const f = if (i == 0) slot.* else args[i - 1];
            if (isNil(f)) continue;
            if (stringBody(f)) |body| {
                try buf.appendSlice(self.a, body);
            } else if (charOf(f)) |ch| {
                var utf8: [4]u8 = undefined;
                // A character of the reader is no surrogate, so it has an encoding.
                try escapeInto(self.a, &buf, utf8[0 .. std.unicode.utf8Encode(ch, &utf8) catch unreachable]);
            } else {
                try escapeInto(self.a, &buf, try self.textOf(f));
            }
        }
        try buf.append(self.a, '"');
        slot.* = try self.atom(buf.items);
    }

    const SortKey = struct { num: ?Num, text: []const u8, forms: [2]Form };

    fn sortLess(_: void, x: SortKey, y: SortKey) bool {
        if (x.num != null and y.num != null) return x.num.?.less(y.num.?);
        if ((x.num == null) != (y.num == null)) return x.num != null;
        return mem.lessThan(u8, x.text, y.text);
    }

    /// What a form sorts by when it is no Num: a string by its characters.
    fn sortText(self: *Engine, f: Form) Error![]const u8 {
        const body = stringBody(f) orelse return self.textOf(f);
        const plain = reader.parser.Parser.unescape(self.a, body) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadEscape => return self.textOf(f),
        };
        return self.cat(&.{ "\"", plain });
    }

    /// Sorts the elements of a vector, list or set, or the entries of a map by
    /// key: decimal integers and finite floats by value and before everything
    /// else, strings by their characters, the rest by their text. The layout stays
    /// where it was and the forms move through it, so a comment keeps its line,
    /// not its entry.
    fn sort(self: *Engine, slot: *Form) Error!void {
        if (isNil(slot.*)) return;
        if (kindOf(slot.*) == .atom) return self.fail("cannot sort {s}", .{try self.show(slot.*)});
        const c = try self.materialize(slot);
        const vi = try self.vals(c);
        const stride: usize = if (c.kind == .map) 2 else 1;
        if (vi.len % stride != 0) return self.oddMap();
        const keys = try self.a.alloc(SortKey, vi.len / stride);
        for (keys, 0..) |*k, i| {
            const f = c.items.items[vi[i * stride]].form;
            const num = Num.of(f);
            k.* = .{ .num = num, .text = if (num == null) try self.sortText(f) else "", .forms = .{ f, c.items.items[vi[i * stride + stride - 1]].form } };
        }
        mem.sort(SortKey, keys, {}, sortLess);
        for (keys, 0..) |k, i| {
            c.items.items[vi[i * stride]].form = k.forms[0];
            c.items.items[vi[i * stride + stride - 1]].form = k.forms[1];
            fixGaps(c, vi[i * stride]);
            fixGaps(c, vi[i * stride + stride - 1]);
        }
    }

    fn call(self: *Engine, f: Fn, slot: *Form, args: []const Form) Error!void {
        switch (f) {
            .identity => {},
            .assoc => {
                const entries = try self.a.alloc([2]Form, args.len / 2);
                for (entries, 0..) |*e, i| e.* = .{ args[2 * i], args[2 * i + 1] };
                if (kindOf(slot.*) == .map) return self.putAll(slot, entries);
                for (entries) |e| try self.one(slot, e[0], .{ .set = e[1] });
            },
            .dissoc => for (args) |k| try self.one(slot, k, .delete),
            .conj => try self.conj(slot, args),
            .into => {
                var xs: std.ArrayList(Form) = .empty;
                for (args) |x| {
                    if (isNil(x)) continue;
                    if (kindOf(x) == .map) {
                        // A map is its entries.
                        var entries: std.ArrayList([2]Form) = .empty;
                        try self.entriesOf(x, &entries);
                        for (entries.items) |e| try xs.append(self.a, try self.seqOf(.vector, &e));
                        continue;
                    }
                    var it = Kids.of(self, x) orelse return self.fail("into takes collections, not {s}", .{try self.show(x)});
                    while (try it.next()) |e| try xs.append(self.a, e);
                }
                try self.conj(slot, xs.items);
            },
            .merge => {
                var entries: std.ArrayList([2]Form) = .empty;
                var any = false;
                for (args) |m| {
                    if (isNil(m)) continue;
                    any = true;
                    if (kindOf(m) != .map) return self.fail("merge takes maps, not {s}", .{try self.show(m)});
                    if (!isNil(slot.*) and kindOf(slot.*) != .map) return self.fail("cannot merge into {s}", .{try self.show(slot.*)});
                    try self.entriesOf(m, &entries);
                }
                if (!any) return;
                if (isNil(slot.*)) slot.* = .{ .coll = try self.newColl(.map) };
                try self.putAll(slot, entries.items);
            },
            .inc => try self.arith(slot, .add, args, 1, "inc"),
            .dec => try self.arith(slot, .sub, args, 1, "dec"),
            .@"+" => try self.arith(slot, .add, args, null, "+"),
            .@"-" => try self.arith(slot, .sub, args, null, "-"),
            .@"*" => try self.arith(slot, .mul, args, null, "*"),
            .str => try self.strOf(slot, args),
            .not => {
                const t = atomToken(slot.*);
                const falsy = slot.* == .none or (t != null and (t.?.tag == .kw_nil or t.?.tag == .kw_false));
                slot.* = try self.atom(if (falsy) "true" else "false");
            },
            .sort => try self.sort(slot),
            .keys, .vals => {
                if (isNil(slot.*)) return;
                if (kindOf(slot.*) != .map) return self.fail("{t} takes a map, not {s}", .{ f, try self.show(slot.*) });
                const ns = nsOf(slot.*);
                var list: std.ArrayList(Form) = .empty;
                var it = Kids.of(self, slot.*).?;
                while (try it.next()) |k| {
                    const v = (try it.next()) orelse return self.oddMap();
                    try list.append(self.a, if (f == .keys) try self.outside(ns, k) else v);
                }
                slot.* = try self.seqOf(.vector, list.items);
            },
            .count => {
                var n: usize = 0;
                if (!isNil(slot.*)) {
                    var it = Kids.of(self, slot.*) orelse return self.fail("cannot count {s}", .{try self.show(slot.*)});
                    while (try it.next()) |_| n += 1;
                    if (kindOf(slot.*) == .map) n /= 2;
                }
                slot.* = try self.atom(try std.fmt.allocPrint(self.a, "{d}", .{n}));
            },
            .first, .last => {
                if (isNil(slot.*)) return;
                var it = Kids.of(self, slot.*) orelse return self.fail("{t} takes a collection, not {s}", .{ f, try self.show(slot.*) });
                const map = kindOf(slot.*) == .map;
                var found: [2]Form = .{ .none, .none };
                while (try it.next()) |x| {
                    found = .{ x, if (map) (try it.next()) orelse return self.oddMap() else .none };
                    if (f == .first) break;
                }
                if (found[0] == .none) {
                    slot.* = try self.atom("nil");
                } else if (map) {
                    found[0] = try self.outside(nsOf(slot.*), found[0]);
                    slot.* = try self.seqOf(.vector, &found);
                } else slot.* = found[0];
            },
        }
    }

    /// The program with what each $NAME in it is bound to in its place, under
    /// tags, quotes and metadata too; #_ forms, strings and comments keep
    /// theirs. The text itself when it names nothing.
    fn bindNames(self: *Engine, d: *const Doc) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var done: usize = 0;
        var i: u32 = 0;
        while (d.tags[i] != .eof) {
            if (d.tags[i] == .hash_discard) {
                i = try d.skip(i + 1, 1);
                continue;
            }
            defer i += 1;
            const lex = d.text(i);
            if (mem.startsWith(u8, lex, "#$") or mem.startsWith(u8, lex, "#:$")) return self.fail("program: {s}: a tag cannot be bound", .{lex});
            if (d.tags[i] != .symbol or lex[0] != '$') continue;
            const form = for (self.binds) |b| {
                if (mem.eql(u8, b.name, lex[1..])) break b.form;
            } else return self.fail("{s} is not bound: pass --arg {s} TEXT or --edn {s} EDN", .{ lex, lex[1..], lex[1..] });
            if (i > 0 and d.tags[i - 1] == .meta and !isMeta(form)) return self.fail("{s}: {s} cannot be metadata", .{ lex, try self.show(form) });
            const start = d.starts[i];
            const end = d.ends[i];
            try out.appendSlice(self.a, d.src[done..start]);
            if (start > 0 and mem.findScalar(u8, " \t\r\n,([{^'`~@", d.src[start - 1]) == null) try out.append(self.a, ' ');
            try out.appendSlice(self.a, try self.textOf(form));
            if (end < d.src.len and mem.findScalar(u8, " \t\r\n,)]};", d.src[end]) == null) try out.append(self.a, ' ');
            done = end;
        }
        if (done == 0) return d.src;
        try out.appendSlice(self.a, d.src[done..]);
        return out.items;
    }

    /// What the reader takes after ^.
    fn isMeta(f: Form) bool {
        if (kindOf(f) == .map or kindOf(f) == .vector) return true;
        const t = atomToken(f) orelse return false;
        return t.tag == .keyword or t.tag == .symbol or t.tag == .string;
    }

    /// Fails when a map or a set anywhere in a program form holds a key or a
    /// member twice: written, it would not read back.
    fn distinct(self: *Engine, f: Form) Error!void {
        const kind = kindOf(f);
        if (kind == .atom) return;
        const ns = nsOf(f);
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var is_key = true;
        var it = Kids.of(self, f).?;
        while (try it.next()) |x| {
            try self.distinct(x);
            defer is_key = kind != .map or !is_key;
            if ((kind != .map and kind != .set) or !is_key) continue;
            const key = (try self.valueKey(try self.qualified(ns, x), kind)) orelse return self.tooDeep(x);
            if ((try seen.getOrPut(self.a, key)).found_existing) return self.fail("program: {s} is twice in one {t}", .{ try self.show(x), kind });
        }
    }

    /// Segments of a path, the longest branch of each lens in it counted.
    fn reach(path: []const Step) usize {
        var n: usize = 0;
        for (path) |s| switch (s) {
            .both => |branches| {
                var most: usize = 0;
                for (branches) |b| most = @max(most, reach(b));
                n += most;
            },
            .default => |d| n += reach(d.path),
            else => n += 1,
        };
        return n;
    }

    /// Fails for arguments f does not take, whatever the document holds.
    fn checkArgs(self: *Engine, f: Fn, args: []const Form) Error!void {
        switch (f) {
            .identity, .inc, .dec, .not, .sort, .keys, .vals, .count, .first, .last => if (args.len != 0) return self.fail("{t} takes no arguments", .{f}),
            .@"+", .@"-", .@"*" => if (args.len == 0) return self.fail("{t} takes a number", .{f}),
            .assoc => if (args.len == 0 or args.len % 2 != 0) return self.fail("assoc takes key value pairs", .{}),
            .dissoc, .conj, .into, .merge, .str => {},
        }
    }

    fn pathOf(self: *Engine, f: Form) Error![]const Step {
        if (kindOf(f) != .vector) return self.fail("a path is a vector, not {s}", .{try self.show(f)});
        var list: std.ArrayList(Step) = .empty;
        var it = Kids.of(self, f).?;
        while (try it.next()) |x| try list.append(self.a, .{ .seg = x });
        return list.items;
    }

    fn steps(self: *Engine, path: []const Step) Error![]const Step {
        return self.a.dupe(Step, path);
    }

    fn formsOf(self: *Engine, f: Form) Error![]const Form {
        var list: std.ArrayList(Form) = .empty;
        var it = Kids.of(self, f).?;
        while (try it.next()) |x| try list.append(self.a, x);
        return list.items;
    }

    /// A lens form as the paths it walks. The names are traversy's
    /// (github.com/ctford/traversy); a vector is (in VECTOR).
    fn lensOf(self: *Engine, f: Form) Error![]const Step {
        if (kindOf(f) == .vector) return self.pathOf(f);
        if (symbolName(f)) |name| {
            if (mem.eql(u8, name, "it")) return &.{};
            if (mem.eql(u8, name, "nothing")) return self.steps(&.{.{ .both = &.{} }});
            if (mem.eql(u8, name, "each") or mem.eql(u8, name, "all-entries")) return self.steps(&.{.each});
            if (mem.eql(u8, name, "all-values")) return self.steps(&.{ .each, .{ .seg = try self.intAtom(1) } });
            if (mem.eql(u8, name, "all-keys")) return self.steps(&.{ .each, .{ .seg = try self.intAtom(0) } });
            if (mem.eql(u8, name, "indexed")) return self.steps(&.{.indexed});
            if (mem.eql(u8, name, "maybe")) {
                const p = try self.a.create(Pred);
                p.* = .{ .named = .@"some?" };
                return self.steps(&.{.{ .when = p }});
            }
            return self.fail("no lens {s} (see sedn --help)", .{name});
        }
        if (kindOf(f) != .list) return self.fail("{s} is not a lens (see sedn --help)", .{try self.show(f)});
        const all = try self.formsOf(f);
        if (all.len == 0) return self.fail("() is not a lens", .{});
        const name = symbolName(all[0]) orelse return self.fail("{s} is not a lens (see sedn --help)", .{try self.show(f)});
        const r = all[1..];
        if (mem.eql(u8, name, "in") or mem.eql(u8, name, "xth")) {
            if (r.len < 1 or r.len > 2) return self.fail("({s} {s} [NOT-FOUND]) takes one or two forms", .{ name, if (name[0] == 'i') "PATH" else "N" });
            const path: []const Step = if (name[0] == 'i') try self.pathOf(r[0]) else try self.a.dupe(Step, &.{.{
                .nth = intOf(r[0]) orelse return self.fail("xth takes an index, not {s}", .{try self.show(r[0])}),
            }});
            if (r.len == 1) return path;
            return self.steps(&.{.{ .default = .{ .path = path, .nf = r[1] } }});
        }
        if (mem.eql(u8, name, "conditionally") or mem.eql(u8, name, "only") or mem.eql(u8, name, "select-entries")) {
            if (r.len != 1) return self.fail("{s} takes one form", .{name});
            var p: *const Pred = undefined;
            if (name[0] == 's') {
                const k = kindOf(r[0]);
                if (k != .vector and k != .list and k != .set) return self.fail("select-entries takes a collection of keys, not {s}", .{try self.show(r[0])});
                const q = try self.a.create(Pred);
                q.* = .{ .first_in = r[0] };
                p = q;
            } else p = try self.predOf(r[0]);
            if (name[0] == 'c') return self.steps(&.{.{ .when = p }});
            return self.steps(&.{ .each, .{ .when = p } });
        }
        const seq = mem.eql(u8, name, "combine") or mem.eql(u8, name, "*>");
        const par = mem.eql(u8, name, "both") or mem.eql(u8, name, "+>");
        if (seq or par) {
            if (name.len > 2 and r.len != 2) return self.fail("{s} takes two lenses", .{name});
            const parts = try self.a.alloc([]const Step, r.len);
            for (r, parts) |x, *p| p.* = try self.lensOf(x);
            // One inside the other is one path; side by side branches at the focus.
            if (seq) return mem.concat(self.a, Step, parts);
            return self.steps(&.{.{ .both = parts }});
        }
        return self.fail("no lens {s} (see sedn --help)", .{name});
    }

    /// A predicate form: a keyword, a set, a {:k v} selector, a named
    /// predicate, or complement, every-pred, some-fn of those.
    fn predOf(self: *Engine, f: Form) Error!*const Pred {
        const p = try self.a.create(Pred);
        if (keywordName(f) != null) {
            p.* = .{ .key = f };
            return p;
        }
        switch (kindOf(f)) {
            .set => p.* = .{ .member = f },
            .map => p.* = .{ .match = f },
            .list => {
                const all = try self.formsOf(f);
                const name = if (all.len > 0) symbolName(all[0]) orelse "" else "";
                const args = try self.a.alloc(Pred, if (all.len > 0) all.len - 1 else 0);
                for (args, 1..) |*q, i| q.* = (try self.predOf(all[i])).*;
                if (mem.eql(u8, name, "complement")) {
                    if (args.len != 1) return self.fail("complement takes a predicate", .{});
                    p.* = .{ .not = &args[0] };
                } else if (mem.eql(u8, name, "every-pred") or mem.eql(u8, name, "some-fn")) {
                    if (args.len == 0) return self.fail("{s} takes predicates", .{name});
                    p.* = if (name[0] == 'e') .{ .all = args } else .{ .any = args };
                } else return self.fail("{s} is not a predicate (see sedn --help)", .{try self.show(f)});
            },
            else => {
                const name = symbolName(f) orelse return self.fail("{s} is not a predicate (see sedn --help)", .{try self.show(f)});
                p.* = .{ .named = std.meta.stringToEnum(Named, name) orelse return self.fail("no predicate {s} (see sedn --help)", .{name}) };
            },
        }
        return p;
    }

    fn holds(self: *Engine, p: *const Pred, f: Form) Error!bool {
        switch (p.*) {
            .not => |q| return !try self.holds(q, f),
            .all => |qs| {
                for (qs) |*q| if (!try self.holds(q, f)) return false;
                return true;
            },
            .any => |qs| {
                for (qs) |*q| if (try self.holds(q, f)) return true;
                return false;
            },
            .key => |k| return switch (kindOf(f)) {
                .map => if (try self.getKey(f, k)) |v| truthy(v) else false,
                .set => self.hasMember(f, k),
                else => false,
            },
            .member => |set| return self.hasMember(set, f),
            .match => |m| return self.matches(f, m),
            .first_in => |ks| {
                const k = kindOf(f);
                if (k != .vector and k != .list) return false;
                var it = Kids.of(self, f).?;
                const x = (try it.next()) orelse return false;
                return self.hasMember(ks, x);
            },
            .named => |n| return self.named(n, f),
        }
    }

    fn named(self: *Engine, n: Named, f: Form) Error!bool {
        const tag: Tag = if (atomToken(f)) |t| t.tag else .eof;
        return switch (n) {
            .@"nil?" => isNil(f),
            .@"some?" => !isNil(f),
            .@"true?" => tag == .kw_true,
            .@"false?" => tag == .kw_false,
            .@"boolean?" => tag == .kw_true or tag == .kw_false,
            .@"string?" => tag == .string,
            .@"keyword?" => tag == .keyword or tag == .auto_keyword,
            .@"symbol?" => tag == .symbol,
            .@"number?" => tag == .integer or tag == .float,
            // The lexer's integers include ratios and 1N, its floats 1.5M.
            .@"integer?" => isInteger(f),
            .@"int?" => isInt(f),
            .@"float?", .@"double?" => tag == .float and !suffixed(f),
            .@"map?" => kindOf(f) == .map,
            .@"vector?" => kindOf(f) == .vector,
            .@"list?", .@"seq?" => kindOf(f) == .list,
            .@"set?" => kindOf(f) == .set,
            .@"coll?" => kindOf(f) != .atom,
            .@"empty?", .@"not-empty" => (try self.isEmpty(f)) == (n == .@"empty?"),
            .identity => truthy(f),
            .@"odd?", .@"even?" => {
                const odd = oddOf(f) orelse return self.fail("{t} takes an integer, not {s}", .{ n, try self.show(f) });
                return odd == (n == .@"odd?");
            },
            .@"pos?", .@"neg?", .@"zero?" => {
                const x = signOf(f) orelse return self.fail("{t} takes a number, not {s}", .{ n, try self.show(f) });
                return switch (n) {
                    .@"pos?" => x == .pos,
                    .@"neg?" => x == .neg,
                    else => x == .zero,
                };
            },
        };
    }

    fn isEmpty(self: *Engine, f: Form) Error!bool {
        if (isNil(f)) return true;
        if (stringBody(f)) |b| return b.len == 0;
        var it = Kids.of(self, f) orelse return self.fail("empty? takes a collection or a string, not {s}", .{try self.show(f)});
        return (try it.next()) == null;
    }

    fn fnOf(self: *Engine, op: []const u8, f: Form) Error!Fn {
        const name = symbolName(f) orelse return self.fail("{s}: {s} is not a function", .{ op, try self.show(f) });
        return std.meta.stringToEnum(Fn, name) orelse self.fail("{s}: no function {s} (see sedn --help)", .{ op, name });
    }

    /// Reads a program: one or more (op ...) forms, run in order.
    pub fn compile(self: *Engine, text: []const u8, binds: []const Bind) Error!Program {
        self.binds = binds;
        if (doc_mod.describe(self.a, text, true)) |why| return self.fail("program: {s}", .{why});
        const d = try self.a.create(Doc);
        d.* = Doc.init(self.a, text) catch |e| switch (e) {
            error.Syntax => return self.fail("program: unbalanced brackets", .{}),
            error.OutOfMemory => return e,
        };
        const bound = try self.bindNames(d);
        if (bound.ptr != d.src.ptr) {
            if (doc_mod.describe(self.a, bound, true)) |why| return self.fail("program, its names bound: {s}", .{why});
            d.* = try Doc.init(self.a, bound);
        }
        const forms = try self.top(d);
        var ops: std.ArrayList(Op) = .empty;
        var narrows = false;
        for (forms.items.items) |item| {
            if (item.discard) continue;
            if (kindOf(item.form) != .list) return self.fail("program: expected (op ...), found {s}", .{try self.show(item.form)});
            var it = Kids.of(self, item.form).?;
            const head = (try it.next()) orelse return self.fail("program: () names no op", .{});
            const name = symbolName(head) orelse return self.fail("program: {s} is not an op", .{try self.show(head)});
            var list: std.ArrayList(Form) = .empty;
            while (try it.next()) |x| try list.append(self.a, x);
            try self.distinct(item.form);
            const r = list.items;
            if (mem.eql(u8, name, "get-in")) {
                if (r.len != 1) return self.fail("get-in takes a path", .{});
                try ops.append(self.a, .{ .kind = .get, .path = try self.pathOf(r[0]) });
                narrows = true;
            } else if (mem.eql(u8, name, "view") or mem.eql(u8, name, "view-single")) {
                if (r.len != 1) return self.fail("{s} takes a lens", .{name});
                try ops.append(self.a, .{ .kind = .get, .path = try self.lensOf(r[0]), .lens = true, .single = name.len > 4 });
                narrows = true;
            } else if (mem.eql(u8, name, "update")) {
                if (r.len < 2) return self.fail("update takes a lens and a function", .{});
                const lens = try self.lensOf(r[0]);
                if (kindOf(r[1]) != .list) {
                    try ops.append(self.a, .{ .kind = .call, .path = lens, .f = try self.fnOf("update", r[1]), .args = r[2..], .lens = true });
                    continue;
                }
                // (update LENS (put V)), (update LENS (F ARG...))
                if (r.len != 2) return self.fail("update takes F ARG... or (F ARG...), not both", .{});
                const call_ = try self.formsOf(r[1]);
                if (call_.len == 0) return self.fail("update: () is not a function", .{});
                if (isSymbol(call_[0], "put")) {
                    if (call_.len != 2) return self.fail("put takes a value", .{});
                    try ops.append(self.a, .{ .kind = .set, .path = lens, .value = call_[1], .lens = true });
                } else {
                    try ops.append(self.a, .{ .kind = .call, .path = lens, .f = try self.fnOf("update", call_[0]), .args = call_[1..], .lens = true });
                }
            } else if (mem.eql(u8, name, "delete")) {
                if (r.len != 1) return self.fail("delete takes a lens", .{});
                try ops.append(self.a, .{ .kind = .delete, .path = try self.lensOf(r[0]), .lens = true });
            } else if (mem.eql(u8, name, "assoc-in")) {
                if (r.len != 2) return self.fail("assoc-in takes a path and a value", .{});
                try ops.append(self.a, .{ .kind = .set, .path = try self.pathOf(r[0]), .value = r[1] });
            } else if (mem.eql(u8, name, "dissoc-in")) {
                if (r.len != 1) return self.fail("dissoc-in takes a path", .{});
                const path = try self.pathOf(r[0]);
                if (path.len == 0) return self.fail("dissoc-in takes a path that names something", .{});
                try ops.append(self.a, .{ .kind = .delete, .path = path });
            } else if (mem.eql(u8, name, "update-in")) {
                if (r.len < 2) return self.fail("update-in takes a path and a function", .{});
                try ops.append(self.a, .{ .kind = .call, .path = try self.pathOf(r[0]), .f = try self.fnOf("update-in", r[1]), .args = r[2..] });
            } else {
                const f = std.meta.stringToEnum(Fn, name) orelse return self.fail("program: no op {s} (see sedn --help)", .{name});
                try ops.append(self.a, .{ .kind = .call, .path = &.{}, .f = f, .args = r });
            }
        }
        if (ops.items.len == 0) return self.fail("program: no op", .{});
        for (ops.items) |op| {
            if (op.kind == .call) try self.checkArgs(op.f, op.args);
            const n = reach(op.path);
            if (n > MAX_DEPTH) return self.fail("a path of {d} segments: it can have {d}", .{ n, MAX_DEPTH });
        }
        return .{ .ops = ops.items, .narrows = narrows };
    }

    /// Runs prog on one value and appends what comes of it: the value as changed,
    /// or whatever its get-in and view ops selected. A value a delete removed
    /// whole is gone, and later ops do not see it.
    fn run(self: *Engine, prog: Program, root: Form, outs: *std.ArrayList(Form)) Error!Outcome {
        var cur: std.ArrayList(Form) = .empty;
        try cur.append(self.a, root);
        var outcome: Outcome = .keep;
        // Selected values can share collections: (view (both it it)).
        var shared = false;
        defer self.create = true;
        for (prog.ops) |op| {
            self.create = !op.lens;
            switch (op.kind) {
                .get => {
                    var next: std.ArrayList(Form) = .empty;
                    for (cur.items) |f| {
                        const before = next.items.len;
                        // The placeholder of an empty document is no focus for a lens.
                        if (!(op.lens and f == .none)) try self.select(f, op.path, &next);
                        const n = next.items.len - before;
                        if (op.single and n != 1) return self.fail("view-single found {d} foci, but expected exactly 1", .{n});
                    }
                    cur = next;
                    shared = cur.items.len > 1;
                },
                .set, .call, .delete => {
                    const leaf: Leaf = switch (op.kind) {
                        .set => .{ .set = op.value },
                        .call => .{ .call = .{ .f = op.f, .args = op.args } },
                        else => .delete,
                    };
                    if (shared) {
                        for (cur.items) |*x| x.* = try self.clone(x.*);
                        shared = false;
                    }
                    var pend: std.ArrayList(Pending) = .empty;
                    var sets: std.ArrayList(*Coll) = .empty;
                    var maps: std.ArrayList(*Coll) = .empty;
                    if (op.lens) self.maps = &maps;
                    if (op.lens and op.kind == .delete) {
                        self.pending = &pend;
                        self.sets = &sets;
                    }
                    defer {
                        self.pending = null;
                        self.sets = null;
                        self.maps = null;
                    }
                    var kept: usize = 0;
                    for (cur.items) |*slot| {
                        // The placeholder of an empty document is no focus for a
                        // lens, and stays for the ops after it.
                        if (op.lens and slot.* == .none) {
                            cur.items[kept] = slot.*;
                            kept += 1;
                            continue;
                        }
                        switch (try self.transform(slot, op.path, leaf)) {
                            .keep => {},
                            .replaced => outcome = .replaced,
                            .delete => {
                                outcome = .delete;
                                markDead(slot.*);
                                continue;
                            },
                        }
                        cur.items[kept] = slot.*;
                        kept += 1;
                    }
                    cur.shrinkRetainingCapacity(kept);
                    if (self.pending != null) {
                        self.pending = null;
                        self.sets = null;
                        try self.sweep(pend.items, sets.items);
                    }
                    for (maps.items) |c| try self.checkKeys(c);
                },
            }
        }
        try outs.appendSlice(self.a, cur.items);
        return outcome;
    }

    /// Runs prog on every top-level form of src and writes the result to out:
    /// the document, or one selected value per line when the program narrows.
    /// raw writes a selected string as its characters. Returns how many values
    /// were written. O(src) to lex, then O(what the paths walk).
    pub fn process(self: *Engine, prog: Program, src: []const u8, out: *Out, raw: bool) Error!usize {
        const d = try self.a.create(Doc);
        d.* = try Doc.init(self.a, src);
        self.input = d;
        self.input_crlf = null;
        const t = try self.top(d);
        const vi = try self.vals(t);
        var outs: std.ArrayList(Form) = .empty;
        if (prog.narrows) {
            if (vi.len == 0) {
                _ = try self.run(prog, .none, &outs);
            } else for (vi) |i| {
                _ = try self.run(prog, t.items.items[i].form, &outs);
            }
            for (outs.items) |f| {
                if (raw) if (stringBody(f)) |body| {
                    const plain = reader.parser.Parser.unescape(self.a, body) catch |e| switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.BadEscape => return self.fail("{s} has an escape that cannot be decoded", .{try self.show(f)}),
                    };
                    try out.add(self.a, plain);
                    try out.add(self.a, "\n");
                    continue;
                };
                try self.render(f, out);
                try out.add(self.a, "\n");
            }
            return outs.items.len;
        }
        if (vi.len == 0) {
            // Nothing to edit yet: the program builds the first form.
            _ = try self.run(prog, .none, &outs);
            if (outs.items.len > 0 and outs.items[0] != .none) {
                try t.items.append(self.a, .{
                    .gap = if (openComment(t.tail)) try self.cat(&.{ t.tail, self.lineEnd(t, t.items.items.len) }) else if (t.tail.len == 0 and t.items.items.len > 0) " " else t.tail,
                    .form = outs.items[0],
                });
                t.tail = self.lineEnd(t, t.items.items.len);
            }
        } else {
            var gone: Gone = .empty;
            for (vi) |i| {
                outs.clearRetainingCapacity();
                const was = t.items.items[i].form;
                const outcome = try self.run(prog, was, &outs);
                if (outs.items.len == 0) {
                    // A delete took the whole form.
                    try gone.append(self.a, .{ i, i });
                    continue;
                }
                t.items.items[i].form = outs.items[0];
                if (outcome == .replaced and !materializedFrom(outs.items[0], was)) fixGaps(t, i);
            }
            mem.reverse([2]u32, gone.items);
            try self.removeRanges(t, gone.items);
        }
        try self.render(.{ .coll = t }, out);
        return 1;
    }

    /// process, to one string.
    pub fn runText(self: *Engine, program: []const u8, src: []const u8) Error![]const u8 {
        const prog = try self.compile(program, self.binds);
        var out: Out = .{};
        _ = try self.process(prog, src, &out, false);
        return out.flatten(self.a);
    }
};

/// Appends text as the body of a string literal.
pub fn escapeInto(a: Allocator, buf: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |ch| switch (ch) {
        '"' => try buf.appendSlice(a, "\\\""),
        '\\' => try buf.appendSlice(a, "\\\\"),
        '\n' => try buf.appendSlice(a, "\\n"),
        '\r' => try buf.appendSlice(a, "\\r"),
        '\t' => try buf.appendSlice(a, "\\t"),
        else => try buf.append(a, ch),
    };
}

test {
    _ = @import("engine_test.zig");
}
