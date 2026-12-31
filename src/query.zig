//! The query layer: a query's tree and its run over a snapshot. Each part
//! is its own file under `query/`.
//!
//! This file is internal. `probe.zig` is the package.

/// A query as a tree of nodes, and what each matches and scores.
pub const Tree = @import("query/Tree.zig");

/// A phrase's frequency in a document, from its terms' positions.
pub const phrase = @import("query/phrase.zig");

/// The terms within a few edits of a word.
pub const fuzzy = @import("query/fuzzy.zig");

/// The pieces of a text that show why a query found it.
pub const snippet = @import("query/snippet.zig");

/// What a field's value adds to a score.
pub const adjust = @import("query/adjust.zig");

/// Hits in the order of several keys.
pub const order = @import("query/order.zig");

/// The query language for people, read into a tree.
pub const parse = @import("query/parse.zig");

/// A regex term query's pattern, folded as a text field folds its terms.
pub const pattern = @import("query/pattern.zig");

/// How many matching documents have each value of a field.
pub const facets = @import("query/facets.zig");

/// A field's terms, and how many live documents hold each.
pub const dictionary = @import("query/dictionary.zig");

/// Why a document scores as it does.
pub const explain = @import("query/explain.zig");

/// A query for the documents like a text.
pub const like = @import("query/like.zig");

/// Upper bounds on scores, for block-max WAND.
pub const wand = @import("query/wand.zig");

/// A query run over a snapshot: its best hits, or its count.
pub const exec = @import("query/exec.zig");
