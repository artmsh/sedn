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
    /// unbalanced brackets or a token the lexer rejects (`describe` says where).
    /// O(src) time and O(tokens) space.
    pub fn init(arena: Allocator, src: []const u8) Error!Doc {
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

/// `part`, a slice of `src`, extended to the end of the character it ends in: the
/// lexer rejects a character outside ASCII by its first byte.
fn wholeChar(src: []const u8, part: []const u8) []const u8 {
    const from = @intFromPtr(part.ptr) -% @intFromPtr(src.ptr);
    if (part.len == 0 or from > src.len or part.len > src.len - from) return part;
    var end = from + part.len;
    while (end < src.len and src[end] & 0xc0 == 0x80) end += 1;
    return src[from..end];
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
        d.lexeme = quote(arena, wholeChar(src, d.lexeme)) catch return "out of memory";
        var aw: std.Io.Writer.Allocating = .init(arena);
        aw.writer.print("{d}:{d}: ", .{ d.line, d.col }) catch return "out of memory";
        if (d.msg != null) {
            d.writeMessage(&aw.writer) catch return "out of memory";
        } else if (d.lexeme.len == 0) {
            aw.writer.writeAll(if (e == error.UnterminatedCollection) "unterminated collection" else "unexpected end of input") catch return "out of memory";
        } else {
            aw.writer.print("unexpected {s}", .{d.lexeme}) catch return "out of memory";
        }
        return aw.written();
    };
    return null;
}

/// True when `a` and `b` hold the same tokens in the same order, whatever the
/// whitespace and comments between them. Holds for texts the lexer rejects parts
/// of as well: those parts are compared as tokens, and where whitespace beside a
/// token could make another token of it, both must have it or neither. False when
/// in doubt, so also with a token the lexer reads wrongly. O(a + b).
pub fn sameTokens(arena: Allocator, a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    const ta = reader.tape.Tape.build(arena, a) catch return false;
    const tb = reader.tape.Tape.build(arena, b) catch return false;
    if (!std.mem.eql(Tag, ta.tags, tb.tags)) return false;
    for (ta.tags, 0..) |tag, i| {
        if (!std.mem.eql(u8, a[ta.starts[i]..ta.ends[i]], b[tb.starts[i]..tb.ends[i]])) return false;
        if (overruns(tag, a[ta.starts[i]..ta.ends[i]])) return false;
        if (i == 0 or tag == .eof) continue;
        // é#_x is one symbol to Clojure: this #_ discards nothing.
        if (tag == .hash_discard and ta.tags[i - 1] == .err and ta.starts[i] == ta.ends[i - 1]) return false;
        if (!joins(ta.tags[i - 1], tag)) continue;
        if ((ta.starts[i] == ta.ends[i - 1]) != (tb.starts[i] == tb.ends[i - 1])) return false;
    }
    return true;
}

/// Whether an atom holds text that clojure.edn reads as the next form, or as a
/// comment: a character ends at a ; " \ or ^, a number at a #.
pub fn overruns(tag: Tag, text: []const u8) bool {
    return switch (tag) {
        .character => text.len > 2 and std.mem.findAny(u8, text[2..], ";\"\\^") != null,
        .integer, .float => text[0] != '#' and std.mem.findScalar(u8, text, '#') != null,
        else => false,
    };
}

/// Whether `next` right after `tag` can read otherwise than with a space between
/// them: `test:jvm` is one symbol, though the lexer makes two tokens of it.
fn joins(tag: Tag, next: Tag) bool {
    if (tag == .err or next == .err) return true;
    switch (tag) {
        .lparen, .rparen, .lbracket, .rbracket, .lbrace, .rbrace, .hash_set, .hash_fn, .string, .regex => return false,
        // Whatever comes next is a form of its own.
        .hash_discard, .meta => return false,
        else => {},
    }
    return switch (next) {
        // A backslash ends an atom, so it starts the next form.
        .lparen, .rparen, .lbracket, .rbracket, .lbrace, .rbrace, .string, .character => false,
        else => true,
    };
}
