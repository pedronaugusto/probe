//! An analysis made of parts: a tokenizer, which cuts a text into tokens,
//! and the stages its tokens go through, composed at compile time into one
//! iterator with no call through a pointer.
//!
//! A part is a type with an `identity`, its name. A tokenizer has `init` of a
//! text and `next`. A stage has one of two things. `map` makes one term of
//! one: it is all a stage may do to a piece of a word, so a prefix goes
//! through the `map`s and no other stage. `Over(Inner)` is an iterator over
//! the one before it, which may drop tokens, add them and move them.
//!
//! Each `map` before the last stage writes to a buffer of its own, so what
//! it is given stays where it is; the last stage writes to the caller's.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const Analyzer = @import("../Analyzer.zig");
const words = @import("words.zig");

const Token = Analyzer.Token;
const Piece = Analyzer.Piece;
const token_bytes = Analyzer.token_bytes;

/// An analysis of `parts`, a tuple of types: a tokenizer, then its stages in
/// order. A text field's `.analysis` may be it. It is made outside the
/// document's own `probe`, inside which that name is the declaration:
///
///     const Folded = probe.analysis.Chain(.{ probe.analysis.Words, probe.analysis.Casefold });
///
/// A tokenizer:
///
///     const Lines = struct {
///         pub const identity = "lines";
///         pub fn init(text: []const u8) Lines { ... }
///         pub fn next(l: *Lines) ?probe.analysis.Token { ... }
///     };
///
/// A stage has an `identity` and either
///
///     /// The term to have in `term`'s place, in `out` or a part of `term`;
///     /// a term with no bytes drops the token.
///     pub fn map(term: []const u8, out: []u8) []const u8 { ... }
///
/// or
///
///     pub fn Over(comptime Inner: type) type {
///         return struct {
///             pub fn init(inner: Inner) @This() { ... }
///             pub fn next(o: *@This()) ?probe.analysis.Token { ... }
///         };
///     }
///
/// An index records the identities, and opened with others it is
/// `error.SchemaMismatch`. So a part whose tokens change changes its
/// `identity` too: probe sees the name alone. It is of printable ASCII, with
/// no comma, quote, backslash or parenthesis.
///
/// Positions and starts never go back, and a token's bytes are the text's:
/// adding a document whose analysis breaks that is `error.BadToken`.
pub fn Chain(comptime parts: anytype) type {
    const list = listOf(parts);
    const last_maps = list.len > 1 and maps(list[list.len - 1]);
    const before = if (last_maps) list.len - 1 else list.len;
    return struct {
        const Self = @This();

        /// The parts' identities, as an index records them.
        pub const name: []const u8 = nameOf(&list);

        /// What a schema holds of it.
        pub const custom: Analyzer.Custom = Erased(Self).custom;

        /// The tokens of a text.
        pub const Iterator = struct {
            inner: Stage(&list, before),
            /// Where the last stage writes each term; its length is the
            /// longest term.
            term: []u8,

            /// The tokens of `text`, each term cut to `term.len` bytes. The
            /// iterator is not moved once `next` is called.
            pub fn init(text: []const u8, term: []u8) Iterator {
                return .{ .inner = stage(&list, before, text), .term = term };
            }

            /// The next token with a term, or null at the end.
            pub fn next(it: *Iterator) ?Token {
                while (it.inner.next()) |given| {
                    var token = given;
                    if (last_maps) token.term = list[list.len - 1].map(token.term, it.term);
                    token.term = words.cut(token.term, it.term.len);
                    if (token.term.len > 0) return token;
                }
                return null;
            }
        };

        /// `text`, a piece of a word, as the chain's terms are written, into
        /// `out`: the tokenizer's one token through every `map`.
        pub fn piece(text: []const u8, out: []u8) Piece {
            var tokens: list[0] = .init(text);
            const first = tokens.next() orelse return .none;
            const mapped = comptime mapsOf(&list);
            var held: [2][token_bytes]u8 = undefined;
            var term = first.term;
            inline for (mapped, 0..) |M, i| {
                const to: []u8 = if (i + 1 == mapped.len) out else &held[i % 2];
                term = put(to, M.map(term, to));
            }
            if (mapped.len == 0) term = put(out, term);
            if (tokens.next() != null) return .several;
            return if (term.len == 0) .none else .{ .term = term };
        }
    };
}

/// `term` at the start of `to`, cut to it.
fn put(to: []u8, term: []const u8) []const u8 {
    const kept = words.cut(term, to.len);
    if (kept.ptr != to.ptr) @memmove(to[0..kept.len], kept);
    return to[0..kept.len];
}

/// The chain `C` behind pointers: its iterator, with room for its terms.
fn Erased(comptime C: type) type {
    return struct {
        const Held = @This();

        iterator: C.Iterator,
        term: [token_bytes]u8,

        const custom: Analyzer.Custom = .{ .name = C.name, .bytes = @sizeOf(Held), .init = start, .next = next, .piece = piece };

        fn start(memory: *anyopaque, text: []const u8) void {
            const h: *Held = @ptrCast(@alignCast(memory));
            h.iterator = .init(text, &h.term);
        }

        fn next(memory: *anyopaque) ?Token {
            const h: *Held = @ptrCast(@alignCast(memory));
            return h.iterator.next();
        }

        fn piece(text: []const u8, out: *[token_bytes]u8) Piece {
            return C.piece(text, out);
        }

        comptime {
            if (@alignOf(Held) > Analyzer.alignment.toByteUnits()) @compileError("probe: a part of " ++ C.name ++ " is aligned to more than 16 bytes");
        }
    };
}

/// The iterator of the first `n` parts of `list`.
fn Stage(comptime list: []const type, comptime n: usize) type {
    const Part = list[n - 1];
    if (n == 1) return Part;
    return if (maps(Part)) Mapped(Part, Stage(list, n - 1)) else Part.Over(Stage(list, n - 1));
}

fn stage(comptime list: []const type, comptime n: usize, text: []const u8) Stage(list, n) {
    if (n == 1) return .init(text);
    if (comptime maps(list[n - 1])) return .{ .inner = stage(list, n - 1, text) };
    return .init(stage(list, n - 1, text));
}

/// The tokens of `Inner`, each term as `Part` maps it.
fn Mapped(comptime Part: type, comptime Inner: type) type {
    return struct {
        inner: Inner,
        term: [token_bytes]u8 = undefined,

        pub fn next(m: *@This()) ?Token {
            while (m.inner.next()) |given| {
                var token = given;
                token.term = words.cut(Part.map(given.term, &m.term), token_bytes);
                if (token.term.len > 0) return token;
            }
            return null;
        }
    };
}

fn maps(comptime Part: type) bool {
    return @hasDecl(Part, "map");
}

/// The parts that map a term, in order.
fn mapsOf(comptime list: []const type) []const type {
    comptime var out: []const type = &.{};
    inline for (list) |Part| if (comptime maps(Part)) {
        out = out ++ .{Part};
    };
    return out;
}

/// The parts of a chain, checked.
fn listOf(comptime parts: anytype) [parts.len]type {
    // Each byte of an identity takes some branches, and one declaration may
    // hold several chains.
    @setEvalBranchQuota(1_000_000);
    if (parts.len == 0) @compileError("probe: an analysis has a tokenizer");
    comptime var list: [parts.len]type = undefined;
    inline for (&list, 0..) |*out, i| {
        const Part = parts[i];
        if (@TypeOf(Part) != type) @compileError("probe: a part of an analysis is a type");
        if (!@hasDecl(Part, "identity")) @compileError("probe: " ++ @typeName(Part) ++ " has no `pub const identity`");
        const identity: []const u8 = Part.identity;
        if (identity.len == 0) @compileError("probe: the identity of " ++ @typeName(Part) ++ " is empty");
        for (identity) |c| if (c < 0x20 or c > 0x7e or std.mem.findScalar(u8, ",\"\\()", c) != null) @compileError("probe: the identity of " ++ @typeName(Part) ++ " is of printable ASCII, with no comma, quote, backslash or parenthesis");
        if (i == 0) {
            if (!@hasDecl(Part, "init") or !@hasDecl(Part, "next")) @compileError("probe: an analysis begins with a tokenizer, and " ++ @typeName(Part) ++ " has no `init` and `next`");
        } else if (@hasDecl(Part, "map") == @hasDecl(Part, "Over")) @compileError("probe: a stage of an analysis has a `map` or an `Over`, and " ++ @typeName(Part) ++ (if (@hasDecl(Part, "map")) " has both" else " has neither"));
        out.* = Part;
    }
    return list;
}

fn nameOf(comptime list: []const type) []const u8 {
    comptime var out: []const u8 = "chain(";
    inline for (list, 0..) |Part, i| out = out ++ (if (i > 0) ", " else "") ++ Part.identity;
    out = out ++ ")";
    if (out.len > Analyzer.max_name_bytes) @compileError("probe: the identities of an analysis take more than 1024 bytes together");
    return out;
}
