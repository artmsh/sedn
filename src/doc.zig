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
        const d = p.diag orelse return @errorName(e);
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
/// whitespace and comments between them. O(a + b).
pub fn sameTokens(arena: Allocator, a: []const u8, b: []const u8) bool {
    const ta = reader.tape.Tape.build(arena, a) catch return false;
    const tb = reader.tape.Tape.build(arena, b) catch return false;
    if (ta.tags.len != tb.tags.len) return false;
    for (0..ta.tags.len) |i| {
        if (!std.mem.eql(u8, a[ta.starts[i]..ta.ends[i]], b[tb.starts[i]..tb.ends[i]])) return false;
    }
    return true;
}
