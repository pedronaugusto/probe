//! probe: full-text search. An inverted index of immutable segments with
//! BM25 ranking, built in layers; this is the package's root, and it names
//! what is public.
//!
//! `Index(Doc)` is the index of a document type: its writer, its snapshots
//! and its queries.
const encoding = @import("encoding.zig");
const ids = @import("ids.zig");
const index = @import("index.zig");
const query = @import("query.zig");

/// The index of a document type: `Index(Doc).openWriter`, `.openReader`,
/// `.Query`.
pub const Index = index.Index;

/// Why an index did not open, and on which file.
pub const OpenDiagnostics = index.OpenDiagnostics;

/// Which segment of which snapshot a hit is of.
pub const SegmentRef = index.SegmentRef;

/// How many documents a search matched: exactly, or at least.
pub const Total = index.Total;

/// A merge done.
pub const MergeReport = index.MergeReport;

/// Where and why a query does not read.
pub const QueryDiagnostics = query.parse.Diagnostics;

/// Why a query does not read.
pub const QueryProblem = query.parse.Problem;

/// A piece of a text that shows why a query found it, its matches told by
/// where they are: `Index(Doc).Query.snippets`.
pub const Snippet = query.snippet.Snippet;

/// How long snippets are, how many, and how much of a text they are sought in.
pub const SnippetOptions = query.snippet.Options;

/// What a query makes of one document, clause by clause:
/// `Index(Doc).Reader.explain`.
pub const Explanation = query.explain.Explanation;

/// Which words of a text a query for others like it has:
/// `Index(Doc).Query.Builder.like`.
pub const LikeOptions = query.like.Options;

/// Which segments a merge takes: Lucene's tiered policy.
pub const MergePolicy = @import("merge.zig").Policy;

pub const OpenError = index.OpenError;
pub const AddError = index.AddError;
pub const FlushError = index.FlushError;
pub const DeleteError = index.DeleteError;
pub const CommitError = index.CommitError;
pub const MergeError = index.MergeError;
pub const QueryParseError = index.QueryParseError;
pub const SearchError = index.SearchError;
pub const StoredError = index.StoredError;
pub const TermsError = index.TermsError;
pub const LikeError = query.like.Error;
pub const SnippetError = query.snippet.Error;

/// A document's place in its segment.
pub const DocId = ids.DocId;

/// The id documents of type `Doc` are named by: `aegis.id.Id(Doc, u64)`, or
/// `[]const u8` where the id field is one.
pub const Id = ids.Id;

/// How the clauses side by side in a query's text are joined
/// (`Index(Doc).Query.ParseOptions.words`).
pub const QueryWords = query.parse.Words;

/// How a word scores that several fields are searched for
/// (`Index(Doc).Query.ParseOptions.across`).
pub const QueryAcross = query.parse.Across;

/// The bounds on documents, terms and queries.
pub const Limits = @import("Limits.zig");

/// A document type's fields as probe indexes them, from its `pub const
/// probe` declaration.
pub const Schema = @import("Schema.zig");

/// How a text becomes terms, for a field whose `.analysis` is the caller's
/// own: `Chain(.{ Words, Casefold, Accents })`.
pub const analysis = struct {
    const stages = @import("analysis.zig").stages;

    /// An analysis of a tokenizer and the stages after it, a tuple of types.
    pub const Chain = @import("analysis.zig").chain.Chain;

    /// One token of a text.
    pub const Token = @import("Analyzer.zig").Token;

    /// The longest term a chain gives, in bytes.
    pub const token_bytes = @import("Analyzer.zig").token_bytes;

    /// A tokenizer: Unicode words.
    pub const Words = stages.Words;
    /// A tokenizer: what stands between white space.
    pub const Whitespace = stages.Whitespace;
    /// A stage: letters without their case (NFKC_Casefold).
    pub const Casefold = stages.Casefold;
    /// A stage: Latin and Greek letters without their accents.
    pub const Accents = stages.Accents;
    /// A stage: a word's stem in its language, `hous` of `houses`.
    pub const Stem = stages.Stem;
    /// The languages `Stem` has.
    pub const Language = stages.Language;
    /// A stage: a word's parts beside it, `parse` and `span` of `parseSpan`.
    pub const Identifiers = stages.Identifiers;
    /// A stage that drops the words of a list.
    pub const Stop = stages.Stop;
    /// A stage: a word's synonyms at its place.
    pub const Synonyms = stages.Synonyms;
    /// A stage: every run of some letters of a word.
    pub const Ngrams = stages.Ngrams;
    /// A stage: the first letters of a word.
    pub const EdgeNgrams = stages.EdgeNgrams;
};

/// Integers in blocks of 128 packed to the fewest bits (SIMD-BP128's
/// layout), and doc ids as gaps.
pub const bitpack = encoding.bitpack;

/// A finite state transducer from byte strings to `u64`s, minimal and
/// built from keys in rising order: the term dictionary's and the external
/// ids' map.
pub const fst = encoding.fst;

/// A set of a segment's doc ids, one bit each: a deletion generation.
pub const bitmap = encoding.bitmap;
