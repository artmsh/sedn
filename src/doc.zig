//! A source text with the two indexes every operation works from: clz-reader's
//! token tape (stage 1 of its reader, SIMD) and its bracket-pair table. Nothing
//! here builds a syntax tree. A form is a token range, found by walking tags and
//! jumping over collections through the pair table.
const std = @import("std");
const reader = @import("clz_reader");
const Allocator = std.mem.Allocator;

pub const Tag = reader.lexer.TokenTag;
const WorkPool = reader.work_pool.WorkPool;

/// A source at least this long is lexed and paired on worker threads
/// (clz-reader's par_tape and pairs.buildRanges). Below it, starting the
/// threads costs more than the lexing they would share.
pub const PAR_BYTES: usize = 1 << 20;

var pool: ?*WorkPool = null;
var pool_tried = false;

/// The process's worker pool, started on first use; null when it cannot be.
fn workers() ?*WorkPool {
    if (!pool_tried) {
        pool_tried = true;
        if (reader.work_pool.SUPPORTED) pool = WorkPool.create(std.heap.page_allocator, reader.work_pool.defaultWorkers()) catch null;
    }
    return pool;
}

pub const Doc = struct {
    src: []const u8,
    tags: []const Tag,
    starts: []const u32,
    ends: []const u32,
    /// `pairs[i]`: the closer of opener token `i`.
    pairs: []const u32,

    pub const Error = error{ OutOfMemory, Syntax };

    /// Lexes `src` and pairs its brackets, both in `arena`. `error.Syntax` for
    /// unbalanced brackets, a token the lexer rejects or a byte order mark
    /// (`describe` says where). O(src) time and O(tokens) space.
    pub fn init(arena: Allocator, src: []const u8) Error!Doc {
        if (std.mem.startsWith(u8, src, BOM)) return error.Syntax;
        // Transient state of the parallel paths needs an allocator that frees.
        const scratch = std.heap.page_allocator;
        const p = if (src.len >= PAR_BYTES) workers() else null;
        const t = (if (p) |w| reader.par_tape.build(arena, scratch, src, w) else reader.tape.Tape.build(arena, src)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SourceTooLarge => return error.Syntax,
        };
        const pt = pt: {
            if (p) |w| if (w.tryAcquire()) {
                defer w.release();
                const ranges: u32 = @max(1, @min(w.parallelism() * 2, t.len() / 1024));
                // In scratch: its working arrays are twice the table, and an arena would keep them.
                break :pt try reader.pairs.buildRanges(scratch, t, ranges, w);
            };
            break :pt try reader.pairs.build(arena, t);
        };
        if (!pt.balanced or pt.has_err) return error.Syntax;
        return .{ .src = src, .tags = t.tags, .starts = t.starts, .ends = t.ends, .pairs = pt.pairs };
    }

    pub fn text(d: *const Doc, i: u32) []const u8 {
        return d.src[d.starts[i]..d.ends[i]];
    }

    /// The token index one past the `n` forms that start at token `i`. A form
    /// carries its prefixes (`^meta`, `#tag`, `'`) and any `#_` form inside them.
    /// `error.Syntax` when a prefix has nothing to apply to. O(prefix tokens).
    pub fn skip(d: *const Doc, from: u32, n: u32) error{Syntax}!u32 {
        var i = from;
        var pending = n;
        while (pending > 0) {
            switch (d.tags[i]) {
                .lparen, .lbracket, .lbrace, .hash_set, .hash_fn => {
                    i = d.pairs[i] + 1;
                    pending -= 1;
                },
                // One more form completes these.
                .quote, .deref, .var_quote, .backtick, .unquote, .splice_unquote, .tagged_literal, .namespaced_map, .hash_cond, .hash_cond_splice => i += 1,
                // Two do: the metadata and its target, the discarded form and the next.
                .meta, .hash_discard => {
                    i += 1;
                    pending += 1;
                },
                .rparen, .rbracket, .rbrace, .eof, .err => return error.Syntax,
                else => {
                    i += 1;
                    pending -= 1;
                },
            }
        }
        return i;
    }
};

/// To Clojure it is a letter: a file that begins with it reads as one symbol, whatever follows.
pub const BOM = "\xef\xbb\xbf";

/// How many characters of a document a message quotes at most.
const QUOTED: usize = 60;

/// `text` with U+FFFD for each byte that is not part of a UTF-8 character.
pub fn lossy(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(text)) return text;
    var buf: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const ch = text[i..@min(i + n, text.len)];
        const whole = std.unicode.utf8ValidateSlice(ch);
        try buf.appendSlice(arena, if (whole) ch else "\xef\xbf\xbd");
        i += if (whole) ch.len else 1;
    }
    return buf.items;
}

/// A piece of a document as a message quotes it: valid UTF-8, no further than
/// the end of its line, and at most `QUOTED` characters.
pub fn quote(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const line = text[0 .. std.mem.findAny(u8, text, "\r\n") orelse text.len];
    // No character is longer than four bytes, so what is cut here is cut below too.
    const s = try lossy(arena, line[0..@min(line.len, 4 * (QUOTED + 1))]);
    var it: std.unicode.Utf8Iterator = .{ .bytes = s, .i = 0 };
    for (0..QUOTED) |_| if (it.nextCodepointSlice() == null) return s;
    return if (it.i == s.len) s else std.mem.concat(arena, u8, &.{ s[0..it.i], "..." });
}

/// True when nothing but discarded forms follows token `from`.
pub fn atEnd(d: *const Doc, from: u32) error{Syntax}!bool {
    var i = from;
    while (d.tags[i] == .hash_discard) i = try d.skip(i + 1, 1);
    return d.tags[i] == .eof;
}

/// What a full parse of `src` reports first, as `LINE:COL: message`; null when it
/// parses. `strict` reads as EDN (no quote, deref, regex, reader conditionals);
/// otherwise as Clojure source, which is what a document that is merely passed
/// through may hold. O(src); allocates the tree in `arena`.
pub fn describe(arena: Allocator, src: []const u8, strict: bool) ?[]const u8 {
    if (std.mem.startsWith(u8, src, BOM)) return "1:1: a byte order mark";
    const P = reader.parser;
    var p = P.Parser.init(arena, src, .{
        .dialect = if (strict) .edn else .source,
        .read_cond = if (strict) .reject else .preserve,
        .read_eval = if (strict) .reject else .pass,
        // A tag is data here, so #{#a 1 #a 1} is a duplicate, as it is to clojure.edn.
        .tagged_data = true,
        .borrow_source = true,
    }) catch |e| return @errorName(e);
    _ = p.parseAllAst() catch |e| {
        var d = p.diag orelse return @errorName(e);
        d.lexeme = quote(arena, d.lexeme) catch return "out of memory";
        var aw: std.Io.Writer.Allocating = .init(arena);
        aw.writer.print("{d}:{d}: ", .{ d.line, d.col }) catch return "out of memory";
        if (d.msg != null) {
            d.writeMessage(&aw.writer) catch return "out of memory";
        } else if (d.lexeme.len == 0) {
            aw.writer.writeAll(if (e == error.UnterminatedCollection) "unterminated collection" else "unexpected end of input") catch return "out of memory";
            if (e == error.UnterminatedCollection) if (openBracket(arena, src)) |b| {
                aw.writer.print(", {s} at {d}:{d} is not closed", .{ b.text, b.line, b.col }) catch return "out of memory";
            };
        } else {
            aw.writer.print("unexpected {s}", .{d.lexeme}) catch return "out of memory";
        }
        return aw.written();
    };
    return null;
}

/// The innermost bracket still open where src ends. O(src).
fn openBracket(arena: Allocator, src: []const u8) ?struct { text: []const u8, line: usize, col: usize } {
    const t = reader.tape.Tape.build(arena, src) catch return null;
    var open: std.ArrayList(u32) = .empty;
    for (t.tags, 0..) |tag, i| switch (tag) {
        .lparen, .lbracket, .lbrace, .hash_set, .hash_fn => open.append(arena, @intCast(i)) catch return null,
        .rparen, .rbracket, .rbrace => _ = open.pop(),
        else => {},
    };
    if (open.items.len == 0) return null;
    const k = open.items[open.items.len - 1];
    const before = src[0..t.starts[k]];
    const line = if (std.mem.findScalarLast(u8, before, '\n')) |nl| nl + 1 else 0;
    return .{ .text = src[t.starts[k]..t.ends[k]], .line = std.mem.countScalar(u8, before, '\n') + 1, .col = before.len - line + 1 };
}

/// True when `a` and `b` hold the same tokens in the same order, whatever the
/// whitespace and comments between them. Holds for texts the lexer rejects parts
/// of as well: those parts are compared as tokens, and where whitespace beside a
/// token could make another token of it, both must have it or neither. O(a + b).
pub fn sameTokens(arena: Allocator, x: []const u8, y: []const u8) bool {
    if (std.mem.eql(u8, x, y)) return true;
    const a = closed(arena, x) catch return false;
    const b = closed(arena, y) catch return false;
    // It is an error only where a file begins.
    if (std.mem.startsWith(u8, a, BOM) != std.mem.startsWith(u8, b, BOM)) return false;
    const ta = reader.tape.Tape.build(arena, a) catch return false;
    const tb = reader.tape.Tape.build(arena, b) catch return false;
    if (!std.mem.eql(Tag, ta.tags, tb.tags)) return false;
    for (ta.tags, 0..) |tag, i| {
        if (!std.mem.eql(u8, a[ta.starts[i]..ta.ends[i]], b[tb.starts[i]..tb.ends[i]])) return false;
        if (i == 0 or tag == .eof or !joins(ta.tags[i - 1], tag, a[ta.starts[i]])) continue;
        if ((ta.starts[i] == ta.ends[i - 1]) != (tb.starts[i] == tb.ends[i - 1])) return false;
    }
    return true;
}

/// text with each ## moved up to its name: ## Inf and ##Inf are one form, but two
/// tokens and one. O(text), and text itself when there is nothing to move.
fn closed(arena: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.find(u8, text, "##") == null) return text;
    const t = try reader.tape.Tape.build(arena, text);
    var out: std.ArrayList(u8) = .empty;
    var done: usize = 0;
    for (t.tags, 0..) |tag, i| {
        if (tag != .float or !std.mem.eql(u8, text[t.starts[i]..t.ends[i]], "##") or t.tags[i + 1] != .symbol) continue;
        try out.appendSlice(arena, text[done..t.ends[i]]);
        done = t.starts[i + 1];
    }
    if (done == 0) return text;
    try out.appendSlice(arena, text[done..]);
    return out.items;
}

/// Whether `next` right after `tag` can read otherwise than with a space between
/// them. The lexer divides as Clojure does; to clojure.edn 'x is one symbol, and
/// a@b and 1'b are errors. first is what next begins with.
fn joins(tag: Tag, next: Tag, first: u8) bool {
    if (tag == .err or next == .err) return true;
    switch (tag) {
        .lparen, .rparen, .lbracket, .rbracket, .lbrace, .rbrace, .hash_set, .hash_fn, .string, .regex => return false,
        // Whatever comes next is a form of its own.
        .hash_discard, .meta => return false,
        // A # ends a number.
        .integer, .float => if (first == '#') return false,
        else => {},
    }
    return switch (next) {
        // These end an atom, so they start the next form.
        .lparen, .rparen, .lbracket, .rbracket, .lbrace, .rbrace, .string, .character, .meta => false,
        else => true,
    };
}
