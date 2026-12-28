//! What a text field's analysis gives, and an analysis of the caller's own
//! as the schema holds it: its name and its functions, behind pointers, so
//! a schema is a plain value. `analysis/chain.zig` makes one.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const aegis = @import("aegis");

/// One token of a text: a term, its position among the text's tokens, and
/// the byte range of the text it came from.
pub const Token = struct {
    /// Valid until the next call to `next`.
    term: []const u8,
    /// A phrase is terms at positions one after the other. Several tokens may
    /// share one, and a number may be left out.
    position: u32,
    start: u32,
    end: u32,
};

/// The longest term an analysis of the caller's own gives, in bytes: a longer
/// one is cut to it on a code point, and to `Limits.term_bytes` after.
pub const token_bytes = 4096;

/// The longest name of an analysis, in bytes.
pub const max_name_bytes = 1024;

/// What the memory of an iterator is aligned to.
pub const alignment: std.mem.Alignment = .@"16";

pub const Memory = []align(alignment.toByteUnits()) u8;

/// What an analysis makes of a piece of a word, a prefix's bytes: the term
/// the word's own starts with, if the piece is one word.
pub const Piece = union(enum) {
    /// No word, or one that comes to nothing.
    none,
    several,
    term: []const u8,
};

/// An analysis of the caller's own.
pub const Custom = struct {
    /// Its parts in order, `chain(words, casefold)`: what an index records.
    name: []const u8,
    /// The size of its iterator.
    bytes: usize,
    /// Starts its iterator over `text` in `memory`.
    init: *const fn (memory: *anyopaque, text: []const u8) void,
    next: *const fn (memory: *anyopaque) ?Token,
    /// `text`, a piece of a word, as its terms are written, into `out`.
    piece: *const fn (text: []const u8, out: *[token_bytes]u8) Piece,
};

/// The tokens of a text by a caller's analysis, each checked: code that
/// probe did not write gives them.
pub const Tokens = struct {
    custom: *const Custom,
    memory: *anyopaque,
    text_bytes: usize,
    position: u32 = 0,
    start: u32 = 0,

    /// `memory` holds at least `custom.bytes`, and is the iterator's until its
    /// last token.
    pub fn init(custom: *const Custom, memory: Memory, text: []const u8) Tokens {
        aegis.assert.invariant(memory.len >= custom.bytes, "an analysis runs in memory of its size");
        custom.init(memory.ptr, text);
        return .{ .custom = custom, .memory = memory.ptr, .text_bytes = text.len };
    }

    /// The next token with a term; `BadToken` when its position or its start
    /// is before the last one's, or its bytes are not in the text.
    pub fn next(t: *Tokens) error{BadToken}!?Token {
        while (t.custom.next(t.memory)) |token| {
            if (token.position < t.position or token.start < t.start or token.end < token.start or token.end > t.text_bytes) return error.BadToken;
            t.position = token.position;
            t.start = token.start;
            if (token.term.len > 0) return token;
        }
        return null;
    }
};
