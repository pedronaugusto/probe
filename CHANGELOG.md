# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.5.0] - 2027-01-01

### Breaking

- probe is on strand 0.21: a program that uses strand beside it moves to it.

### Changed

- Pins strand 0.21.0; developed on preflight 0.28.1.

## [0.4.0] - 2026-12-31

### Added

- A range of a keyword field, by its bytes: `path:[src/a TO src/f]`, `at:[2026-12 TO *]`, or `Index(Doc).Query.Builder.between`. On a field declared with `.column` it holds any number of values; on another at most `Limits.expansions` of a segment's. It was `QueryProblem.wrong_kind`.
- `Index(Doc).Query.Builder.oneOf` finds the documents whose keyword is any of a list, as one clause however long the list is.
- `Index(Doc).Reader.terms` gives a field's terms by prefix, each with how many documents hold it, in the order of their bytes or the most held first: what completes a word as it is typed. `Index(Doc).TermOptions`, `Index(Doc).Terms` and `TermsError`.
- `Index(Doc).Reader.explain` says what a query makes of one document: each clause, whether it matches, what it scores and the numbers BM25 made that of; `{f}` prints it. `Explanation` and `Index(Doc).Explained`.
- `Index(Doc).Query.Builder.like` finds the documents most like a text, one of the index or not, by the words that say most about it. `LikeOptions` and `LikeError`.
- Several tasks index at once: `Index(Doc).Writer.part` gives a task a `Part` of its own to fill, and `Writer.take` takes it whole, or not at all where it fails.
- `Index(Doc).SearchOptions.tasks`: the segments of a snapshot are walked by up to that many tasks, for the same hits and total.
- `Index(Doc).Writer.setNote` keeps bytes of the caller's own in every commit that follows, up to `Limits.note_bytes`, and `Index(Doc).Reader.note` gives them back: how far a program had read what it indexes. An index that has them is of format 4, which probe 0.3 does not open; any other stays format 3.
- `probe.analysis.Stem` is a stage that makes of each term its stem, so `houses` finds `housing`: `Chain(.{ Words, Casefold, Stem(.english) })`. `probe.analysis.Language` has 36 languages, the stemmers of Snowball 3.2.1. The start of a word in a query is stemmed too. A program carries only the languages it names.
- `Index(Doc).Reader.facets` counts the documents a query matches by the values of a field and by ranges of them, for a page's list of levels, hosts or prices beside its hits: `r.facets(io, &q, .{ .level = .{ .top = .literal(5) } })`. Every count is exact, across segments too, and one walk of the documents serves all the fields asked. A field is numeric, or a keyword declared with `.column`. `Index(Doc).FacetOptions`, `Index(Doc).Facet`, `Index(Doc).Facets` and `Index(Doc).FacetCounts`; `Schema.sameNumber`.

### Changed

- Pins strand 0.20.0.

### Breaking

- `Index(Doc).Writer.several`, a field that was never a caller's to read, is gone. `probe.analysis.Identifiers.Over(Inner).within`, the state of a stage as it runs, is of a type with a name, `Within`. A program that names neither changes nothing.

## [0.3.0] - 2026-12-30

### Added

- A numeric field may be of `f64` or `bool`. A range takes `-0.0` and `0.0` for the same number, and no range holds a NaN; sorted, a NaN is past the infinity of its sign. The language reads `price:[-1.5 TO 2e3]` and `open:true`.
- A field may be stored and nothing else: `.url = .{ .stored = .{} }`, of `[]const u8`, any numeric type or `bool`. It comes back in `Stored`, costs no term and no column, and a clause on it does not compile, or is `QueryProblem.wrong_kind` in a query's text.
- A field may be a `?T`, whose document may have no value there, or a `[]const T` of several: `labels: []const []const u8`, `grade: ?f64`. A word or a range matches a document any of whose values it does, a phrase runs from one text into the next only with a slop of 100 or more, a sort takes the least value going up and the greatest going down, and a stored field comes back as its type. Each value of a field of several counts 10 bytes in what `Limits.document_bytes` bounds.
- `labels:*` in a query, and `Index(Doc).Query.Builder.has`, are the documents that have a value in the field.
- `Index(Doc).ValueOf(field)`, the type of one value of a field, and `Schema.Arity`, `Schema.ElementOf`, `Schema.Field.hasColumn` and `Schema.Field.keepsPresence`.
- `Index(Doc).Reader.find` gives the document of an id as a hit, for `stored`.
- `Index(Doc).Writer.deleteMatching` deletes every document a query matches and says how many, and `Index(Doc).Writer.deleteAll` deletes them all. `DeleteError` is what the first can fail with.
- A phrase whose last word is a prefix, for a search as a person types: `"segment mer"*`, or `Index(Doc).Query.Builder.phrasePrefix`. It scores by the words before the last. The last words of a query's phrases expand to `Limits.expansions` terms of a segment together, and `error.TooManyTerms` past it.
- An analysis of the caller's own for a text field, `.analysis = Folded`, where `const Folded = probe.analysis.Chain(.{ ... })` is a tokenizer and the stages after it, each a type. `probe.analysis` has the tokenizers `Words` and `Whitespace` and the stages `Casefold`, `Accents`, `Identifiers`, `Stop`, `Synonyms`, `Ngrams` and `EdgeNgrams`. A part of the caller's own gives `probe.analysis.Token`s, each term cut to `probe.analysis.token_bytes`. The index records the parts' names, and opened with others it is `error.SchemaMismatch`, which tells both. A token that a caller's part gives out of order or out of the text is `error.BadToken`, and its document is not added.
- Fuzzy terms: `word~1` and `word~2` find the terms within one and two edits of a word (a letter added, dropped, changed or swapped with the next), and `word~` as many as suit its length; in code, `Index(Doc).Query.Builder.fuzzy`. The nearest term scores a document `1 / (1 + edits)`. `Limits.fuzzy_steps` bounds a search's walks of the dictionaries for them, and `error.TooManyTerms` is past it or `Limits.expansions`.
- `Index(Doc).Query.snippets` gives the pieces of a text that show why the query finds it, each a slice of the text with its matches told by position; nothing in it is escaped, and the program renders it. `Snippet`, `SnippetOptions` (how long, how many, how much of the text is read) and `SnippetError`.
- A search sorts by several keys, each where those before it are equal, and by a keyword's text: `.sort = &.{ .score, .{ .field = .{ .by = .path } } }`, the field declared `.path = .{ .keyword = .{ .column = true } }`. Texts are ordered by their bytes; a document with no value is last either way. A keyword without `.column` costs nothing more than before.
- `Index(Doc).Query.Builder.adjust` raises a clause's score by a numeric field's value, along one of three curves (`Builder.Curve`): the value itself, one that levels off as it grows, one that falls with the distance from a point, such as today.
- `Index(Doc).Query.ParseOptions` says how a text is read: `.words`, whether clauses side by side all match, any, or at least some number; `.across`, whether a word found in several default fields scores their sum or the best of them; `.weights`, what each of those fields weighs; and `.lenient`, for a text typed into a box, where what does not read is taken for words and only the limits refuse. `QueryWords`, `QueryAcross` and `Index(Doc).Query.Weight`.
- `Index(Doc).Query.Builder.atLeast` (the documents that some number of the clauses match), `Index(Doc).Query.Builder.best` (scored by the highest of the clauses) and `Index(Doc).Query.Builder.parsed` (what a person typed, as a clause beside the program's own).
- `Schema.Field.column`, `Schema.Field.arity`, `Manifest.Field.column` and `Manifest.Field.arity`.
- `Schema.ValueKind`, `Schema.Bounds`, `Schema.fromColumn`, `Schema.iteratorBytes`, `Schema.Field.hasTerms` and `Schema.Field.foldsPatterns`.
- `fst.Fst.keyOf` gives the key of a value where the values rise with the keys, and `fst.Fst.rank`, where each value is its key's place, how many keys are before one and whether it is held (`fst.Fst.Rank`).

### Changed

- `field:*` on a text field was a prefix of nothing, and matched nothing; on a numeric field it was `QueryProblem.wrong_kind`. On a keyword field it expanded every term, and was `error.TooManyTerms` past `Limits.expansions`.
- A `~` that ends a word, or a digit after one, makes it fuzzy and was part of the word: written `\~`, it still is.
- `"..."*` was the phrase and, beside it, every document: the phrase alone.
- Pins aegis 0.7.0, xenoglyph 0.8.0, warp 0.8.0, strand 0.19.0, airlock 0.11.0 and spectra 0.3.0.

### Breaking

- An index is of format 3. One written by 0.2 is `VersionTooOld`: build it again from its documents, in an empty directory.
- `Schema.Analysis` is a tagged union with a member `custom`, and was an enum: a `switch` over it takes one more prong. `Schema.Analysis.words` and `Schema.Analysis.words_and_identifiers` are written as before.
- `Index(Doc).Query.Builder.range` takes its bounds in the type of one value: `?f64` for a field of `f64`, of `?f64` and of `[]const f64`.
- `Manifest.Field.analysis`, reached through `OpenDiagnostics.mismatch`, is the analysis's name, a `[]const u8`.
- `AddError` has `error.BadToken`, so `Index(Doc).Writer.add`, `Index(Doc).Writer.update` and `Index(Doc).Writer.delete` can return it, and `QueryProblem` has a member `bad_token`.
- `Index(Doc).SearchOptions.sort` is a list, `[]const Index(Doc).Sort`: write `.sort = &.{.{ .field = .{ .by = .at } }}` for `.sort = .{ .field = .{ .by = .at } }`.
- `Index(Doc).Cursor.last` has no `key` and no `absent`: a sort reads the values of the hit's document again. One that names a document its segment has not is `error.StaleHit`.
- `Schema.Kind` has a member `stored`: a `switch` over it takes one more prong.
- `Schema.Field.signed` is `Schema.Field.value`, and `Manifest.Field.signed` is `Manifest.Field.value`, each a `Schema.ValueKind`: write `.value = .signed` for `.signed = true`, and `.value = .unsigned` for a numeric field without it.

## [0.2.2] - 2026-12-27

### Changed

- The README opens its usage with a short whole program, `examples/quickstart.zig`, which the tests run.
- Every name a module exports has a doc comment.
- Pins warp 0.7.0.

## [0.2.1] - 2026-12-26

### Changed

- Pins spectra 0.2.1.

### Fixed

- A query whose pattern has a class that ends in a comment under `x` (`/(?x)[a-#z/`) is refused as `QueryProblem.invalid_pattern`, and `Index(Doc).Query.Builder.regex` fails with `error.Invalid`. It was a panic in a safe build.

## [0.2.0] - 2026-12-25

### Added

- A document's id may be a text: `.id = .path` names any `[]const u8` field, and `probe.Id(Doc)` is then `[]const u8`, so `w.delete("notes/old.md")` deletes by it. A text id is held whole at any length up to `Limits.id_bytes` (4096, `FieldTooLong` past it), however its field is indexed; declare the field `.keyword` too to search by it. `add` and `update` copy the id, and a hit's lives until `Hits.deinit`, after the reader too.
- `Limits.id_bytes`, the longest text id.
- `Limits.pattern_bytes` (256 MiB), the most memory a query's regex terms take together while it is searched: a query past it is `TooManyPatterns`, read or built, and `QueryProblem.too_many_patterns` says at which.

### Breaking

- `Index(Doc).Writer.commit` returns `u64`, the commit's generation: `const generation = try w.commit(io);`.
- `Index(Doc).Writer.mergeStep` returns `?MergeReport`: null when no merge is due.
- `Index(Doc).Query.parse` takes `[]const u8`: `Index.Query.parse(gpa, "level:ERR disk", .{})`.
- `OpenDiagnostic` is `OpenDiagnostics`, with the members it had, and `Index(Doc).Options.diagnostic` and `Index(Doc).ReadOptions.diagnostic` are `diagnostics` (`OpenDiagnostic.mismatch`, `OpenDiagnostic.failed`, `OpenDiagnostic.file`).
- `QueryDiagnostic` is `QueryDiagnostics`, with the fields it had, and `Index(Doc).Query.ParseOptions.diagnostic` is `diagnostics` (`QueryDiagnostic.offset`, `QueryDiagnostic.problem`).
- `OpenDiagnostics.mismatch.what` gains `id`, the ids' kind as recorded and as asked: a switch over it needs an arm.
- An index is opened with the `Limits.document_bytes` it was written with, as with its `term_bytes`: another is `SchemaMismatch`, and `OpenDiagnostics.mismatch.what` gains `document_bytes`, as recorded and as asked. To change the limit, build the index again.
- `QueryParseError` and the errors of `Index(Doc).Query.Builder.build` gain `TooManyPatterns`, and `QueryProblem` gains `too_many_patterns`: a switch over them needs an arm, one over what a builder's clauses fail with too (`Index(Doc).Query.Builder.term`, `Index(Doc).Query.Builder.phrase`, `Index(Doc).Query.Builder.prefix`, `Index(Doc).Query.Builder.regex`).
- `OpenError` gains `VersionTooOld`, an index written before format 2, to be built again: a switch over it needs an arm (`Index(Doc).openWriter`, `Index(Doc).openReader`, `Index(Doc).Reader.reopen`, `Index(Doc).Writer.reader`).
- Segments and manifests are format 2, which records what the documents' ids are and the `Limits.document_bytes` the index was written with; an index of 0.1 is refused as `VersionTooOld` and is built again.
- `probe.Id(Doc)` reads the type of `Doc`'s id field, so that field is declared `aegis.id.Id(Doc, u64)`, `u64` or `[]const u8`, not `probe.Id(Doc)`.
- `SegmentRef` gains `snapshot`, the number that tells a writer's snapshot from any other of the process, 0 for a commit's own: one written out by hand names it. A hit or a cursor of one `Writer.reader` snapshot is `StaleHit` on every other; one of a commit is good on any snapshot of that commit.
- `Index(Doc).Hits` and `fst.Fst.Walk` have a private field more each, `keys` and `left`: take them from `search` and `Fst.walk`, as before.

### Changed

- Pins aegis 0.6.0, xenoglyph 0.7.0, warp 0.6.0, strand 0.18.0, airlock 0.9.0 and spectra 0.2.0.

### Fixed

- `refresh` and `commit` that run out of memory keep every document added and deleted since the last segment closed, for the next call to close.
- A writer and any number of readers share one directory handle: each listing of the directory reads through a handle of its own, and a writer removes no file unless its listing holds its last commit.
- A `commit` or `mergeStep` that fails part way, a cancel among the causes, leaves the writer able to make it again: the next one takes up a commit that reached the directory, and writes over the files of one that did not. So does a writer opened after one that died.
- A cancel that comes after a commit or a merge is made, while its new segment is reopened or old files are removed, is returned at the task's next cancelation point.
- A stored document as long as `Limits.document_bytes` allows, at any value of it, is committed and read back. A document of 2 GiB of text is `FieldTooLong` whatever the limit.
- Each term of a phrase is one of a query's `Limits.clauses`, read or built in code: a longer phrase is `TooManyClauses`.
- A query's terms and prefixes are cut to the `term_bytes` of the index they are searched in, whatever `ParseOptions.limits` says, so a long keyword is found in an index of any `term_bytes`.
- A search checks for a cancel as it walks an index's terms for a prefix or a regex, not only as it reads what they match.
- A manifest whose generation or next segment number is past the last a writer can count on from, 2^63 - 1, is `Corrupt`.
- A term dictionary with a node that leads to no key, or that gives more keys than it says it holds, is `Corrupt`: a prefix, a regex or a merge over any bytes ends.
- A regex's literals fold together where they compose, as the field's text does, not only a character and the marks on it: `/각/` typed as its separate letters finds `각`, and so does an Indic vowel sign typed in two parts.
- Updating one id any number of times between two refreshes costs a step for each of its documents, where `refresh` and `commit` took one for each pair of them; and an id's deleted documents are not walked again by its next update.
- A delete keeps no memory in the writer: a run of them, of ids the segment being built does not hold among them, is bounded however long it is.
- `Query.Builder`'s `term`, `prefix` and `phrase` copy the text given for a keyword field, as for a text field: it need not outlive the call.
- A prefix of a text field whose word folds to nothing (an invisible blank, U+3164, before the `*`) matches nothing, as the word does, where it matched every document with a term in the field.
- `.words_and_identifiers` keeps an acronym whole before letters of a script with no case: `KBS뉴스` is one word, not also `kb` and `s뉴스`. Text of such words is indexed again to be found by the new terms.
- A phrase over a term with many positions reads each byte of them about once from a committed segment, where it read about 1.9 KB for every 128.
- `openReader` and `reopen` of an index whose writer commits while the directory is listed find a commit, where they could be `NotFound`.
- A query with regex terms keeps their patterns, not the automata they were compiled to when it was read.
- `add`, `delete` and `update` are done whole or not at all: one that runs out of memory holds nothing of its document and deletes nothing. A document that fills the buffer is held whether its segment can be closed at once or not; the next call closes it.

## [0.1.1] - 2026-12-20

### Changed

- Pins xenoglyph 0.6.3 and warp 0.5.2 and strand 0.16.1 and airlock 0.8.2 and spectra 0.1.1 and aegis 0.5.1.
- Development on preflight 0.23.1, the workflow generated for it; `site` in ci/preflight.json says what the package
  is in a release's `site.json`.
- Development on preflight 0.21.1, the workflow generated for it. ci/workflow.json gives the Linux release legs' measured seconds (`legs_seconds`, from the latest nightly) in place of `release_legs`, which preflight 0.21 refuses; each tier folds the legs into the fewest jobs they fit.

## [0.1.0] - 2026-12-20

### Added

- `Index(Doc)`: the index of a document type. `openWriter` takes the directory's writer lock and opens the newest commit; the writer adds, deletes by `Id`, updates, `refresh`es for its own snapshots (`reader`), `commit`s (the generation, `MustUse`) and runs `mergeStep` (a `MergeReport`, `MustUse`). `openReader` opens the newest commit; a snapshot `search`es with `SearchOptions` (`top`, `sort` by score or a numeric `Field` either way, `after` a `Cursor` for the next page, `count_up_to` for the total: exact up to it and `at_least` past it, counted by matching, never by scoring what WAND passed), `count`s, reads a hit's stored fields as `Index(Doc).Stored` (a struct of `Doc`'s stored fields alone, typed as `Doc` types them) and `reopen`s. A hit carries its `Id`, score, `SegmentRef` and `DocId`; a hit or cursor of another snapshot is `StaleHit`. `Index(Doc).Query` is parsed from the query language (`ParseOptions`: default fields, limits, a `QueryDiagnostic`) or built in code (`Query.Builder`: `term`, `phrase`, `prefix`, `range` in the field's own type, `all`, `none`, `and`, `or`, `not`, `boost`), its words analyzed as the language does; a field is named by `Index(Doc).Field`, so one not declared does not compile. `OpenDiagnostic` says why an index did not open: the first field or limit that differs, or the file a check refused. A document whose text passes `Limits.document_bytes` is `FieldTooLong` before it is analyzed. Closed error sets: `OpenError`, `AddError`, `FlushError`, `CommitError`, `MergeError`, `QueryParseError`, `SearchError`, `StoredError`.
- `Schema.Of(Doc)`: a document type's fields as probe indexes them, read at compile time from its `pub const probe = .{ .id = ..., .fields = .{ ... } }`: each field `.text` (with `positions`, `offsets` and `analysis`), `.keyword` or `.numeric` (a `u64`, an `i64` or an aegis scalar of either), any of them `stored`; a declaration that cannot work does not compile, and says why. A numeric field records whether its values are signed (`i64`), which the manifest keeps, so an index is not opened with a field's sign changed. A text field may set its BM25 parameters, `.bm25 = .{ .k1 = 1.2, .b = 0.75 }` by default, read when a query is scored and never stored, so changing them never makes an index `SchemaMismatch`. `Schema.columnValue` gives a numeric value as its column's `u64`, in order. `DocId` (a document's place in its segment, an aegis index), `Id(Doc)` (the program's id for a document, an aegis id of `u64`) and `Limits` (document bytes, term bytes, prefix expansions, query clauses and depth).

- `bitpack`: integers in blocks of 128 packed to the fewest bits that hold the block's largest (`bitsFor`, `pack`, `unpack`, `packedBytes`), in SIMD-BP128's layout of four interleaved lanes, little endian, so every target writes and reads the same bytes; and doc ids as gaps less one (`gaps`, `ungap`), `ungap` refusing gaps that pass the largest doc id with `error.Overflow`.
- `fst`: a minimal finite state transducer from byte strings to `u64`s, built from keys in strictly rising order (`Builder.add`, `error.NotRising` otherwise; `Builder.finish`), each node written once and shared by every key it serves; read with `Fst.parse`, `Fst.get` and `Fst.walk`, which gives the keys with a prefix in order, iteratively, within the caller's key buffer (`error.KeyTooLong` past it). Every node leads only to nodes written before it, so a walk over any bytes ends, and bytes that break a rule are `error.Corrupt`.
- Analysis of a text field (internal; the index reaches it): its words by UAX #29, the segments that hold a letter, a digit or a connector, each indexed as its NFKC_Casefold (xenoglyph); with `.words_and_identifiers`, an identifier also as its parts, cut at what lies between letters and digits and where the case turns (`parseSpan`, `max_record_bytes`, `std.mem.eql`, `HTTPServer`), at consecutive positions from its own, so a phrase of the parts finds it. A term longer than `Limits.term_bytes` is cut on a code point. The stages a field's `Analysis` names are composed at compile time. Depends on xenoglyph.
- A segment's files (internal): a segment is one file (`<segment in hex>.seg`), written once in one pass: a header (magic, format, kind, segment, little endian), its sections in a fixed order (each term's postings with its positions after them, the stored fields, the term dictionary, lengths, columns, ids), written in one pass by one writer (`Stream`), what is produced as it goes first and what is built in memory after, a table of each section's offset, length and CRC-32C, and a footer holding the table's CRC-32C (Lucene's compound file, its entries table inside it). A deletion generation is a file of its own (`.del.<generation>`), its header, its bitmap and a CRC-32C of both. A file is read back only once its header says it is the file asked for, in a format this build reads (`VersionTooNew` otherwise), and its table or checksum is whole, the sections lying end to end from the header to the table (`Corrupt` otherwise). Depends on warp.
- A term's postings (internal): its documents and frequencies in blocks of 128, doc gaps and frequencies bit-packed, a short last block as varints, with a skip entry per block holding its last doc, its length and its impacts, the competitive (frequency, length) pairs, or past eight its highest frequency and shortest length. A reader goes forward by `next` and `advance(target)`, passes a block by its skip entry without decoding it, and checks what it reads: doc ids rise inside the segment, each block ends at the doc its entry names, every length stays inside the bytes (`Corrupt` otherwise).
- A term's positions (internal), and their byte offsets when the field keeps them: a chunk per postings block, its tokens in groups of 128 bit-packed (each position's distance from the one before in its document; with offsets each start's distance and each length), a short last group as varints. A reader moves in step with the postings (`enter`, `document`), reads a document's tokens or passes them, a whole group by its bits bytes without unpacking, and checks what it reads (`Corrupt` otherwise).
- A segment's term dictionary (internal): per indexed field an FST from each term to its ordinal, and a table of each ordinal's postings and positions addresses; checked whole when parsed (lengths against the bytes, each FST's key count against its terms), a term's ordinal against its table when looked up (`Corrupt` otherwise).
- A segment built from documents and read back (internal): each document's values, one per field, analyzed into its terms (a keyword's bytes one term), written as the term dictionary, postings, positions, lengths (each document's count of tokens per text field, and their sum) and ids (each document's, an FST from each id to its last document, and each document added after another with its id paired with that one, so every document of an id is found, the last first), as one segment file; read back with every address checked against the section it points into and positions present exactly where the schema keeps them.
- Numeric columns (internal): each numeric field's values in blocks of 128 documents, each block with its least and greatest value so a range can pass it whole, its values as their distance from the least packed to 32 bits or fewer, or as they are when the block spans more; read through a cursor that holds a block decoded and checks its values inside its bounds. A segment writes them as its columns file.
- Stored fields (internal): each document's values of the fields the schema stores, in blocks of about 16 KiB compressed with LZ4 (warp), written as they close and their table after them, read a document at a time by decompressing its block; the block table is checked whole when read (first documents rising from zero, blocks contiguous, none decoding past the caller's bound), each block's decoded length and every value inside it. A segment writes them as its store file.
- A segment's postings, positions and stored blocks are read from its file positionally (internal), each reader through windows of its own over its section, so a search reads the blocks it walks and no more; the term dictionary, lengths, ids, columns and the store's block table are held in memory, each checked whole by its CRC-32C when read (the store's table by one of its own). A segment is opened once its header and table are checked (`openSegment`), and read whole for every section's CRC-32C by `verify`; a file cut short under an open reader is `Corrupt`, a read that fails `ReadFailed`, or `Canceled`. Postings carry their skip entries' length and positions their chunk lengths' length, each checked where the entries end.
- An index's writer (internal): the directory's lock (std's advisory lock on its `.lock` file; a second writer is `Locked`, and a dead writer's lock goes with its process), the temporary files a dead writer left removed at open, the newest manifest's segments opened (`SchemaMismatch` for an index written with other fields). Documents are added, deleted (every document of the id added before the delete) and updated, gathered into a segment closed in memory by `refresh` or past `buffer_bytes`. `commit` writes each new segment's file and each changed deletion bitmap, then after a fence the manifest, in one airlock batch at the writer's durability, so a crash leaves the last commit or this one whole; a segment whose every document is deleted leaves the manifest; the manifests past `keep_commits` and every file the kept ones do not name are removed after, what a removal leaves going at the next commit or open. A commit or merge that fails at any call (an I/O error, a full disk, a short write, a cancel) leaves the index at one commit whole, every file it names verifying, once a writer opens it again.
- Merges (internal): `Writer.mergeStep` merges the segments its policy chooses (`Options.merge`, Lucene's tiered policy: a cap on a merged segment's live bytes, `segments_per_tier` and `max_merge_at_once`, a floor size, a deletes allowance, candidates among segments not necessarily adjacent scored by skew, size and deletes reclaimed, a segment past half the cap written again alone only to reclaim its deletes) among the committed ones, their deleted documents dropped and the rest kept in order, then commits a manifest naming the merged segment in their place in one batch, the segment before a fence; what the writer has not committed stays for its next commit. The merged segment is streamed as it is made through the one segment writer, each field's terms walked across the sources in order, so a merge holds the largest term's entry and the sections built in memory, never the segment, and checks for cancelation every MiB written. Each source's postings and stored blocks are read whole and in order, their CRC-32C checked from those reads; a source whose bytes are not what its table says refuses the merge, `merge.Diagnostic` naming the segment and section.
- Snapshots of an index (internal): `Reader.open` holds the newest commit, every segment its manifest names opened before it answers anything, each with its deletions as of that commit; one that finds a file gone reads the newest manifest again, up to `retries` times (`Busy` past them), and a directory with no commit is `NotFound`. `Writer.reader` holds the writer's segments as they stand, what `refresh` closed since the last commit included. A snapshot never changes: its segments are counted, shared with the writer and with other snapshots, so they stay open until it closes, a file the writer removes included; `reopen` holds the newest commit, sharing the segments it has in common with the snapshot before. A snapshot searched while the writer commits and merges, removing the files the search reads, answers as it did before the writer began, bit for bit, proved in every order within two preemptions.
- An index's manifest (internal): a commit's generation, the fields and term length it was written with, the number the next segment takes, and its live segments with their documents and deletion generations, as JSON (strand) a person can read, one file per commit named by its generation. Read back checked: a format this build reads (`VersionTooNew` otherwise), the schema the index is opened with (`SchemaMismatch` otherwise, its `Mismatch` naming the first field or limit that differs, as recorded and as asked), the generation its name says, segment numbers rising and below the next, deletions counting at least one document and fewer than their segment's (`Corrupt` otherwise). Depends on strand and airlock.
- Queries over a snapshot (internal): a query tree (`term`, `phrase` with its terms' positions in the query and a slop, `prefix`, `range` over a numeric column, `all`, `none`, `and`, `or`, `not`, `boost`), checked against the schema and `Limits` (`Invalid`, `TooManyClauses`, `TooDeep`), run over every segment of a snapshot for its best hits or its count. A term walks its postings, galloping inside a block; a conjunction leads with its cheapest child and checks a `not` child last; a phrase meets its terms, then takes for each start of its first term the shortest match through their positions; a prefix expands through each segment's dictionary to at most `Limits.expansions` terms (`TooManyTerms` past them, before any postings are read); a range passes a column block outside it whole. Hits are ranked by BM25 (Lucene's, from the whole snapshot's statistics, a deleted document counted until a merge drops it), an `f32` computed in a fixed order from statistics rounded the same way on every target (a logarithm of IEEE basic operations, within two units in the last place of the platform's), equal scores ordered by segment and document. Prefixes, ranges, `all` and a lone `not` score a constant 1; a phrase scores its terms' idfs summed with a frequency of `1 / (1 + extra)` per matching start; `and` and `or` sum their children in order, and `boost` multiplies. A search checks for cancelation every 64 postings blocks and every 8192 documents. A disjunction at the root runs block-max WAND for its best hits: each postings block bounded by BM25 over its impacts with the snapshot's statistics, a stretch whose bounds cannot pass the worst hit held passed unscored, the bounds computed in `f64` and raised past every rounding the `f32` score can add, so the hits are those of every document scored, bit for bit. A conjunction's best hits skip by block bounds too (Lucene's block-max conjunction): a window up to the least last document of the blocks its required clauses stand in is passed unscored when their bounds summed cannot pass the worst hit held. Over a segment whose bytes are damaged past its checksums, a query answers within the segment or is `Corrupt`; a length the segment holds is bounded by the bytes after it.
- The query language (internal; `Query.parse` will reach it): clauses side by side all match (`AND` says the same), `OR` binds looser, `NOT x` or `-x` excludes, parentheses group; a word searches the default fields (every text field unless named) through each field's analysis, an identifier as the phrase of its parts and words joined by punctuation likewise; `field:word`, `field:(...)`, `"..."~slop`, `word*`, `field:[a TO b]` with `*` for an open bound, `field:5`, `*` and `*:*`, `^boost`, `\` escapes the next byte. The text is `input.Untrusted`; what does not read is `Invalid`, past the limits `TooManyClauses` or `TooDeep`, each with a `Diagnostic` naming the byte and the problem.
- Regex term queries: `/pattern/` in the query language (`\/` a slash in it) and `Query.Builder.regex`, the documents holding a term of the field that the pattern matches whole, in spectra's syntax. Each segment's dictionary is walked by spectra's stepping automaton, a dead branch passed over, to at most `Limits.expansions` terms (`TooManyTerms` past them); where the automaton gives up, every term is taken by a whole-term search, so the terms are the same. On a text field the pattern's literals fold as the field folds its terms (NFKC_Casefold, so `/strasse/` finds `Straße`) and it matches case-insensitive; on a keyword field it reads bytes as they are. A pattern that does not compile, or has a lookaround that cannot search a whole term, is `QueryProblem.invalid_pattern`. `fst`'s walk takes a visitor asked before each branch. Depends on spectra.
- `bitmap`: a set of a segment's doc ids, one bit each, as a deletion generation keeps them (`Bitmap` to write, started empty or from the generation before; `View.parse` to read, refusing bytes of another length or with a bit set past the segment's last doc).

### Changed

- Pins warp 0.5.1, strand 0.16.0, airlock 0.8.1 and spectra 0.1.0, with aegis 0.5.0 and xenoglyph 0.6.2, the family's released lines, so a program on probe and those packages links one of each; development on preflight 0.20.1 and shakedown 0.8.0.
- The manifest is read through strand 0.16.0's JSON parse, its accepted input named apart from its options: the format's header ignores fields it does not know, the manifest refuses them and any member given twice, as before.
- Requires Zig 0.17.1 (`minimum_zig_version`), the family's Zig.

[Unreleased]: https://github.com/pedronaugusto/probe/compare/v0.5.0...HEAD
[0.5.0]: https://github.com/pedronaugusto/probe/compare/v0.4.0...v0.5.0
[0.3.0]: https://github.com/pedronaugusto/probe/compare/v0.2.2...v0.3.0
[0.1.1]: https://github.com/pedronaugusto/probe/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/pedronaugusto/probe/releases/tag/v0.1.0
