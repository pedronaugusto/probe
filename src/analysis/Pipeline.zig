//! The two analyses probe names, as chains of its own parts (`chain.zig`):
//! a field that names one runs code composed for it at compile time, and
//! one of the caller's own runs behind pointers (`Analyzer.zig`).
//!
//! `.words`: each word (`words.zig`) is one token, its NFKC_Casefold.
//!
//! `.words_and_identifiers`: as `.words`, and a word with parts
//! (`identifier.zig`) is also each part.
//!
//! A term is cut to the caller's buffer, never inside a code point; a word
//! whose fold is empty gives no token but keeps its position.
//!
//! This file is internal. `probe.zig` is the package.
const Schema = @import("../Schema.zig");
const Analyzer = @import("../Analyzer.zig");
const Chain = @import("chain.zig").Chain;
const stages = @import("stages.zig");

pub const Token = Analyzer.Token;

/// The chain `analysis` names.
fn Named(comptime analysis: Schema.Analysis) type {
    return switch (analysis) {
        .words => Chain(.{ stages.Words, stages.Casefold }),
        .words_and_identifiers => Chain(.{ stages.Words, stages.Identifiers, stages.Casefold }),
        .custom => @compileError("a caller's analysis is run by Analyzer.Tokens"),
    };
}

/// The tokens of a text under `analysis`, one of the two named.
pub fn Of(comptime analysis: Schema.Analysis) type {
    return Named(analysis).Iterator;
}

/// `text`, a piece of a word, as `analysis` writes its terms, into `out`,
/// which holds the longest term it is to give, and `Analyzer.token_bytes` at
/// least where the analysis is the caller's.
pub fn piece(analysis: Schema.Analysis, text: []const u8, out: []u8) Analyzer.Piece {
    return switch (analysis) {
        .custom => |c| c.piece(text, out[0..Analyzer.token_bytes]),
        inline .words, .words_and_identifiers => |_, named| Named(named).piece(text, out),
    };
}
