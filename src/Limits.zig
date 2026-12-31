//! The bounds on what probe takes from outside: a document, its id, a term,
//! a query and what a query may expand to. Each is checked before the work it
//! bounds, and passing one is an error named for it, never a slow call.
//!
//! This file is internal. `probe.zig` is the package.

/// The most bytes of text one document's fields hold together
/// (`error.FieldTooLong` past it, before it is analyzed), each value of a
/// field of several counting 10 bytes more, and never 2 GiB.
/// An index records it and is opened with the same (`error.SchemaMismatch`
/// otherwise).
document_bytes: u32 = 16 * 1024 * 1024,
/// The longest text id (`error.FieldTooLong` past it). A path is at most
/// 4096 bytes on Linux.
id_bytes: u32 = 4096,
/// The most bytes of the caller's own a commit keeps (`error.NoteTooLong` past
/// it): each commit writes them again.
note_bytes: u32 = 64 * 1024,
/// The longest term an index holds, in bytes: a longer word is indexed cut
/// to it, and searched for cut to it, whatever limits the query was read
/// under. An index records it and is opened with the same
/// (`error.SchemaMismatch` otherwise).
term_bytes: u16 = 255,
/// The most terms of a segment a prefix, a fuzzy term or a regex expands to, and the
/// most the last words of a query's phrases do together
/// (`error.TooManyTerms` past it).
expansions: u32 = 1024,
/// The most steps a search's fuzzy terms take through the segments'
/// dictionaries together, each one byte of a term compared
/// (`error.TooManyTerms` past it): how many a word needs grows with its edits
/// and with the dictionary, not with its length.
fuzzy_steps: u32 = 16 * 1024 * 1024,
/// The most clauses a query holds (`error.TooManyClauses`), each term of a
/// phrase one.
clauses: u32 = 1024,
/// The most memory a query's regex terms take together while it is searched
/// (`error.TooManyPatterns` past it, when it is read or built): each pattern
/// compiled, and the stores its search may use, some 7 MiB for an ordinary
/// one and more for one with large counts.
pattern_bytes: u32 = 256 * 1024 * 1024,
/// The deepest a query nests (`error.TooDeep`).
depth: u16 = 64,
