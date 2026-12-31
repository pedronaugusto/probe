# Design

probe is full-text search for Zig: documents of a schema declared on a Zig type, an index of immutable
segments on disk, BM25 ranking with block-max WAND, and a query language for people beside the same
tree built in code. This describes the implementation in this repository; change it with the code.

## Scope

In:

- Text fields (analyzed, with positions and optionally byte offsets), keyword fields (exact terms),
  numeric fields (`u64`, `i64`, `f64`, `bool`, aegis instants: columns for range filters and sorting), an
  external id per document (an integer or a text), any of them stored, and fields only stored.
- A field that holds one value, perhaps none (`?T`) or several (`[]const T`), as its Zig type says.
- Analysis on xenoglyph: UAX #29 words, NFKC_Casefold, and an identifier stage for code and logs
  (`parseSpan` is `parse` and `span`, and also `parseSpan` whole). An identifier's parts take consecutive
  positions from the word's own, the whole word shares its first part's, and the next word follows the
  last part. A query's text goes through the same analysis, so `parse span` and `parseSpan` both find
  `parseSpan`.
- An analysis of the caller's own: a tokenizer and stages after it, given as types, some of them probe's
  (accents, stop words, synonyms, n-grams).
- Queries: terms, phrases with slop, a phrase whose last word is a prefix, prefixes, fuzzy terms, regex
  terms, `and`, `or`, `not`, at least N of, best of, field scoping, ranges of numbers and of keywords, any
  of a set of keywords, documents that have a value, `all`, boosts, a score adjusted by a field, and the
  documents most like a text.
- Ranking: BM25 with `k1` and `b` per field, top-k by block-max WAND (disjunctions) and block-max
  conjunction, counting, sorting by several keys: the score, a numeric field, a keyword's text.
- A hit's snippets, its matches told by position.
- A query's documents counted by the values of a field, and by ranges of them.
- A field's terms, by prefix, each with how many documents hold it, in order or the most held first.
- A document's score explained, clause by clause.
- Bytes of the caller's own kept in a commit.
- Documents gathered by several tasks for one writer, and one search's segments walked by several.
- Updates: add, delete by external id, every document added with it, delete what a query matches, delete
  all, update; `refresh` for visibility in this process, `commit` for durability; merges under a tiered
  policy, run by the program.

Out, by decision:

- Lists of stop words or synonyms: they are a language's or a program's, so the caller gives them.
- A stemmer for Thai, Chinese, Japanese or Korean: their words are not stemmed, and Snowball has none.
- Dictionary segmentation (Thai, Lao, Khmer, Myanmar, Chinese, Japanese): such text is indexed by UAX
  #29 words, code points for ideographs, and a query still finds it as a phrase.
- Marking a snippet's matches up: a snippet is a stranger's text, and only the program knows what it is
  put into and how that is escaped.
- Aggregations, vectors, distribution.

## Index layout

**Segments.** An index is a directory of immutable segments and a manifest naming the live ones. A
writer buffers documents in memory and flushes them as a new segment; a delete marks a document in a
per-segment deletion bitmap, written as a new generation; a commit writes the new files, syncs them,
then publishes the next generation's manifest atomically (airlock). A reader opens one manifest and sees
that snapshot until it reopens. A merge writes a new segment from several and commits a manifest that
swaps them.

**A segment is one file**, `<segment>.seg`, written once in one pass: a header with its format version,
its sections in a fixed order, then a table of each section's offset, length and CRC-32C, and a footer
holding the table's CRC-32C. A format newer than the build's is `VersionTooNew`; an older one is
`VersionTooOld`, told from a damaged file, and the index is built again. One writer writes every segment,
a flush's and a merge's. A deletion generation is a file of its own, `<segment>.del.<gen>` (header,
bitmap, CRC-32C), since it changes while its segment does not. Segment numbers are never reused.

| Section | Holds |
|---|---|
| postings | per term, its document frequency, its doc ids in blocks of 128, delta-coded and bit-packed as SIMD-BP128 lays them (four lanes, one `@Vector(4, u32)`: a target with 128-bit vectors does them at once, and every target writes the same bytes), a skip entry per block with its last doc id and its impacts: the competitive (term frequency, length) pairs, or past 8 of them the block's largest frequency and smallest length; then the term's positions (and offsets) per document |
| store | stored fields in 16 KiB blocks compressed with warp's LZ4, then the blocks' table with a CRC-32C of its own |
| terms | per field, an FST from term bytes to the term's place among them, and a table giving each place its postings' address and its positions' |
| lengths | each document's length per text field (`u32`) and the field totals |
| columns | numeric columns, bit-packed per block with each block's min and max; a column of several values has its starts by document before them; a keyword kept as a column holds its terms' places in the dictionary; then, for each field that may lack a value, a bitmap of the documents that have one |
| ids | what the ids are, integers or texts; each document's id, a `u64`, or a text by its offsets in the texts end to end; each document added again with an id, paired with the one before it; external ids to doc ids (an FST) |

**A text id lives in the ids section**, whole, not in the dictionary of the field it is read from. A
keyword is cut to `Limits.term_bytes` when it is indexed, so two long paths alike in their first bytes
are one term, and a deletion by that term would take both. The ids section is held in memory while its
segment is open, so a delete and a hit read no stored block to name a document. The writer copies an id
it keeps, and a search copies its hits' ids, so neither depends on the caller's bytes or the reader.

**A field's values.** Every fixed-size value is a `u64` whose order is the value's: an `i64` with its sign
bit flipped, an `f64` with all its bits flipped when it is negative and its sign bit alone when it is not,
a `bool` as 0 or 1. The change is undone exactly, so a stored value is the value given, a NaN's bits too.
A field's Zig type says how many values a document has in it: `T` one, `?T` one or none, `[]const T` any
number. A field of one is written as it always was. Any other is stored behind the count of its values and
has its bitmap of documents, since a column alone cannot say that a value is absent. Several texts of one
field are analyzed one after the other with 100 positions between them, so a phrase runs from one into
the next only with a slop of 100 or more, and their lengths sum. A keyword given twice counts once.

A field `stored` and nothing else is in the store alone: no term, no column, and a query on it is refused.

The manifest is JSON through strand, a few lines readable by hand. It records what the ids are and the
schema (fields, kinds, what a field's values are and how many a document has, the analysis of a text), the
term length and the document length
(`Limits.document_bytes`, which bounds what a stored block decodes to), so an index written with ids of
another kind, with other fields or under another of the two limits is `SchemaMismatch`, a healthy index
refused, with a diagnostic naming the first difference. A text field's `k1` and `b` are read when a
query is scored, never stored, so changing them never refuses an index.

**The caller's own bytes** are in the manifest, so they are of the commit they were set before and no
other: a program that writes there how far it had read what it indexes finds, after a crash, the place
its documents go up to. The writer keeps them from commit to commit, and a merge writes the last commit's
again. A manifest with them is of format 4, and any other of format 3, so an index without them opens in
a build of probe that knows none.

**The writer lock** is std's advisory lock on a lock file in the index directory (`flock` on POSIX,
`LockFileEx` on Windows): the kernel releases it when the process dies, so a crashed writer never leaves
the index locked, and a second writer gets `Locked` at once. A writer's open removes the temporary files
a dead writer left.

**Readers in this process and in others.** A reader opens every file its manifest names before it
answers anything and holds those handles until it closes, so an open snapshot never loses a file. The
writer deletes a file only when none of the last `keep_commits` commits (2 by default) names it; a reader
that still finds a file gone opens the newest manifest instead, up to `retries` times (`Busy` past
them), and one whose listing of the directory saw no manifest, as a commit made meanwhile can cause,
lists it again as many times before it is `NotFound`. In one process the writer and its readers hold the
same segments through `aegis.Shared`. On Windows every open shares delete and the writer deletes with
POSIX semantics, so a name goes at once while open handles stay valid; on a volume without them the name
stays until the last handle closes, which is harmless since names are never reused.

## Analysis

An analysis is a type: a tokenizer and the stages after it, `Chain(.{ Words, Casefold, Stop(&words) })`.
A tokenizer cuts a text into tokens, each a term with its position and its bytes in the text. A stage is
of one of two forms. `map` makes one term of one, or none; case folding, accents and
stemming are such. `Over(Inner)` is an iterator over the one before it, and adds or drops tokens; stop
words, synonyms, n-grams and an identifier's parts are such. Only a `map` can be put to a prefix or a
fuzzy term, which are pieces of words and not words, and that is why the two are apart. The two analyses
probe names are chains of the same parts, composed at compile time, so a field that uses one runs the
code it ran before.

A stop word leaves its position empty, so a phrase still knows the distance across it. A synonym is
emitted at its word's position. An n-gram is at the position of its first letter, the longest last, and
of several tokens at one position the last stands for them in a query, as with an identifier's parts.

**Stemming.** `Stem(.english)` runs Snowball's stemmer for the language, from Snowball's own source: the
files under tools/snowball/algorithms are its version 3.2.1 as it was published, and none is changed.
`bay stemmers` reads them into the tables of src/analysis/snowball/programs.zig, and the tests hold that
file to what it writes. The compiler could read the sources itself, but took half a minute and gigabytes
for a language. It makes a function of each command of the one a chain names, so nothing is interpreted
while a word is stemmed, and a program carries the languages it names and no other. Porter's first English stemmer, Lovins' and the older Dutch
one are left out for what replaced them, and Azerbaijani, which Snowball does not build by default.

It is a `map`, so the start of a word is stemmed as a word is: otherwise `houses*` would miss `hous`,
which is what `houses` was indexed as. A word never fails: one of more than 255 bytes, one that
would grow past 512 and one of which nothing would be left stay as they are. Its identity has a hash of
the source, so an index written with another version of a stemmer is not opened with this one.

A chain names itself: its parts' names in order, a list's with a hash of its words. The manifest records
the name, and an index written with another is `SchemaMismatch` that gives both. A caller's own part
gives its name as `identity` and changes it when what it does changes; probe cannot see that it did.

A term of a caller's chain is cut to 4096 bytes between stages, and to `Limits.term_bytes` after them, so a
text and a query are cut alike. A regex on such a field reads its terms as they are: probe knows how to
fold a pattern only as its own two analyses fold.

A caller's part is code probe did not write. A token whose position or start goes back, or that lies
outside the text, is `BadToken`, and its document is not added.

Accents are taken off Latin and Greek letters only: in most other scripts a mark is part of the letter.

## Queries

A query tree compiles to iterators over postings with `advance(target)`, passing blocks by their skip
entries. Conjunctions lead with the rarest term, a `not` checked last; phrases intersect, then check
positions; prefixes expand through each segment's FST up to `Limits.expansions` terms (more is
`TooManyTerms`, before any postings are read); numeric ranges skip column blocks by their min and max.
Deleted documents are dropped as hits are collected.

**A phrase whose last word is a prefix** expands that word like a prefix, then checks it only in the
documents that hold the words before it, its terms' positions merged. It scores by the words given whole.
Every term it expands to keeps a place in its postings while the query runs, so the phrases of a query share
one `Limits.expansions`.

**Keywords by range and by set.** A segment's dictionary gives a keyword its place among the field's in
the order of their bytes, so the keywords between two are the places between two, found without a walk. A
field with a column has each document's places in it, and the range is one of numbers, however many
keywords lie in it; one without reads those terms' postings into a set, at most `Limits.expansions` of
them. Both bounds are included, as a number's are. Any of a set of keywords is one clause and one lookup
each: a list of ten thousand names whose documents may be seen is what it is for, so its length is the
caller's to bound.

**A field's terms** are read from the segments' dictionaries, walked side by side from the prefix on. A
term's documents are counted at the head of its postings, and in a segment with deletions by reading them,
so a count is of live documents and a term of none is not given.

**Explaining a score** runs each clause on its own, by the iterator a search runs, on the one document, so
what is told is what was scored, to the bit. A clause that does not match is told too: the question is as
often why a document was not found.

**The documents like a text** are those that hold any of its terms with the most weight: how often the text
has the term, times its idf. Terms of one document, or of more than half of them, are left out unless the
caller says otherwise. The text is given, not a document's id, so one that is in no index will do and the
field need not be stored.

**Fuzzy terms.** A fuzzy term matches the terms within 1 or 2 edits of it, an edit being a code point added,
dropped, changed or swapped with the next. The walk of the dictionary keeps a row of the edit table for each
byte of its path, five cells wide at most, and leaves a branch once its row has no cell within the edits. The
rows a search works out, over all its segments, are counted against `Limits.fuzzy_steps` and a segment's
terms against `Limits.expansions`; past either the search is `TooManyTerms`. A term scores `1 / (1 + edits)`:
how rare a misspelling is says nothing about how good a match it is.

**Documents that have a value** in a field are its bitmap, or all of them where a field has one always.

**Several values.** A range matches a document any of whose values is in it. Sorted by such a field, a
document stands by its least value going up and its greatest going down.

**Deleting by query.** `deleteMatching` publishes what was added, as `refresh` does, finds every live
document the query matches in all segments, then marks them: an error on the way marks none. Deleting by
a term is that with a query of a term. `deleteAll` reads nothing.

**At least N of** some clauses counts, on each document, those that match, and scores their sum. **Best of**
takes the highest, and `tie` times the rest; a word sought in a title and a body is then not counted
twice. A bound on either is made of its clauses' bounds, as a disjunction's is.

**Regex terms.** A `/pattern/` walks each segment's FST with spectra's stepping automaton: a branch whose
state is dead is passed over, and a term is taken where the state at its end is a match, up to
`Limits.expansions` terms like a prefix. Where a pattern has no such automaton (a Unicode word boundary), or
once its store gives up, the walk prunes nothing and takes each term by a whole-term search, so the terms are
always those the pattern matches whole. On a text field the pattern's literals are folded as the field folds
its terms (NFKC_Casefold, which spectra's case-insensitive mode alone does not give: `ß` and `ss`, ligatures,
fullwidth forms) and it matches case-insensitive; on a keyword field it reads bytes as they are. A pattern is
compiled once per search. Its syntax is Rust regex's, which has no lookaround. A query keeps each pattern's
source and the memory a search of it takes, measured by compiling it once as the query is read or built;
together they are held to `Limits.pattern_bytes` (`TooManyPatterns` past it), so a short query of large
patterns is refused before any search.

**Scoring** is Lucene's. A term scores BM25 with `idf = ln(1 + (N - df + 0.5) / (df + 0.5))` and
`idf * f / (f + k1 * (1 - b + b * length / average))` (1.2 and 0.75 by default). A phrase matches its
terms in order within `slop` extra positions and scores with its terms' idfs summed and a sloppy
frequency, `1 / (1 + extra)` per match. Prefixes, regex terms, ranges, `all` and a lone `not` score a
constant 1 times their boost; `and` and `or` sum their matching children. The statistics are the whole
snapshot's, read exactly from the segments, and count deleted documents until a merge drops them, so a
merge can move scores although no live document changed.

**Block-max bounds come from impacts at query time.** A block stores only its competitive pairs; a query
computes each block's bound from them with the snapshot's statistics, so the bound is exact for the
snapshot and WAND is an optimization, never an approximation. Bounds are computed in `f64` and raised
past every rounding the `f32` score can add. The block-max conjunction does the same under `and`: a
window from a document to the least last document of the blocks holding it is passed unscored when its
summed bounds do not beat the worst hit held.

**Adjusted by a field.** `adjust` multiplies a clause's score by `1 + weight * f(value)`, `f` one of three
curves from 0 to 1: `value / (value + pivot)` for a number that is better when larger, `scale / (scale +
|value - origin|)` for one that is better near a point, a date near today, and the value itself held to 0 to
1. A document without the value keeps its score, and of several values the one that adds most counts. Because
`f` ends at 1, `1 + weight` times the clause's bound is a bound, so a clause adjusted inside a disjunction is
still passed over by its blocks; a query adjusted as a whole scores all it matches. The curves are IEEE basic
operations, so the bits are the same on every target; an exponential would not be.

**Scores and ties.** A score is an `f32` computed in a fixed order, so a query on a snapshot gives the
same bits on every target. The logarithm is probe's own, made of IEEE basic operations, since a C
library's `log` differs in its last bit between targets; it is within two units in the last place of the
platform's. Equal scores order by place in the snapshot (segment, then doc id), so a top-k is one
deterministic list and a `Cursor` resumes it exactly.

**Sorting by other than the score.** A sort is a list of keys: the score, a numeric field, a keyword field
declared with `.column`. A keyword's column holds each document's place in its segment's dictionary, and
places rise with the text, so inside a segment texts sort as numbers. Places of two segments do not
compare: each segment gives its own best, the texts of those alone are read back from the dictionary, and
the lists are merged. A document without a value is last whichever way the key goes. A `Cursor` holds
its hit's document and not its keys, which are read again from the snapshot. A search by the score alone
does none of this.

**Counts by value and by range.** `facets` walks a query's documents once, unscored, for every field asked,
over the fields' columns, and each count is exact: nothing is estimated from a segment's best. A keyword is
counted by its place in the segment's dictionary, in an array; numbers in a map. Between segments the terms
counted are read back in the order of their bytes and those alike summed, so what it costs beyond the walk
is the different values met, and in one segment only the terms given are read back. A document counts once
for a value or a range however many of its values are that. Values of as many documents go by the lesser.
There is a field in `FacetOptions` for each that has a column, so another does not compile.

**Totals and pages.** `count_up_to` (1000) matches are counted exactly, past them the total is
`at_least`. `after` resumes from a `Cursor`; a cursor or hit of another commit, or of another snapshot
of a writer, is `StaleHit`, told by its `SegmentRef`. `stored` returns `Index(Doc).Stored`, generated from
`Doc`'s stored fields alone.

**The query language.** Clauses side by side all match (`AND` says the same), `OR` binds looser, `NOT x`
or `-x` excludes, parentheses group. A word with no field searches the default fields, each through its
own analysis: one term, or when it splits, the phrase of its parts. `field:word`, `field:(...)`,
`"..."~slop`, `word*`, `/pattern/` with `\/` a slash, `field:[a TO b]` with `*` open, `field:5`, `*`,
`^boost`, `\` escaping a byte. `"... word"*` is a phrase whose last word is a prefix, `word~`, `word~1` and
`word~2` are fuzzy, `field:*` is the documents that have a value. A query that does not read fails with a
`QueryProblem` at its byte.

The program chooses how a text is read, and the person who typed it cannot: whether clauses side by side
all match, any or at least N; what each default field weighs, and whether their scores are summed or the
best is taken; whether the reading is lenient. Read leniently, what is no syntax is words: a run of bytes
that does not read is taken up to the next blank, quote or `)` as words, an open quote or group ends with
the text, an operator with nothing beside it is passed over. The limits refuse as ever, and each run read
again counts against `Limits.clauses`, so a text is read a bounded number of times.

**Snippets** are cut from a text, not from the index: `snippets` analyzes a hit's stored text, or the
program's own copy, again, marks the tokens the query's leaves match, and chooses the windows with the
most of the query's terms. So nothing is kept on disk for them, and they cost by the length of the text
of the few hits shown, up to `analyzed` bytes. A clause a query repeats is put to the text once, and each
distinct term of the text once to each clause, so the work is at most the text's times the query's
clauses, and the memory the text's own. A phrase marks its words only where it matches; what is under a
`not` marks nothing. A snippet gives slices of the text and the matches' places in it.

## Merges

The policy is Lucene's tiered one. A segment's size is its bytes in proportion to its live documents,
at least `floor_bytes` (2 MiB). Each tier may hold `segments_per_tier` (10) segments, a tier's size the
previous one's times the merge factor, up to `max_merged_bytes` (5 GiB); a segment past half the cap with
few enough deletes counts in no budget. A merge is due when the segments are more than the tiers allow or
their deletes pass `deletes_pct_allowed` (20%). The candidate with the lowest score wins: skew times
merged size to the power 0.05 times the squared ratio of live to total bytes. `mergeStep` makes one
merge a call; the program calls it on its own `Io`, as often as it wants. A merge reads each source in
order where it can, so the sections' CRC-32C ride its reads, and refuses to publish on a mismatch; it
streams the merged segment, holding the largest term's postings and what it builds in memory, never the
whole segment.

## Several tasks

**Indexing.** A `Part` is what a writer holds of documents, without the writer: a segment being built, those
it closed, and the ids it deleted. A task fills one with no lock and no word to another, analysis and
building being where the time goes, and the writer takes it whole in one call: its segments are added to the
writer's, and its ids deleted of what the writer held. Nothing is merged or built again.

- **A segment has no number until it is taken.** What a part closes is in memory until a commit, as what the
  writer closes is, and the number is in the file's header alone, which the commit writes. So no file ever
  has another's number, a commit syncs each file once, and a crash finds the commit before or this one, as
  without parts. The crash tests stop such a commit at every write.
- **A call on a part that fails leaves out its document alone.** The part goes on: a program that lost one
  document to memory has the rest.
- **A take is whole or did not happen.** It closes the part's last segment, finds what its ids delete and
  makes room, all of which may fail and changes nothing the writer shows; then it deletes and adds, which
  cannot.
- **The order between parts is the order they are taken in.** A document two parts hold under one id, each by
  `update`, is the last one's. A program that needs an order of its own gives each id to one part, by its
  hash or its source.

**Merging beside the writer** is not offered. A merge reads committed segments and names what it wrote in a
manifest, and only the writer writes manifests: a merge in another task would have to hand its segment back,
with what was deleted of its sources meanwhile, for the writer to commit. That is worth its price where merges
are long and commits cannot wait for one; until a program shows it, `mergeStep` between two commits is one
way to do it, not two.

**Searching.** With `SearchOptions.tasks`, tasks take the snapshot's segments one after another, the longest
first, each with iterators, stores and a list of best hits of its own over one plan, and the lists are joined.
The hits are those of one task, bit for bit: a score reads the snapshot's statistics, never another segment.

- **What a task may pass by its own hits and by another's differ by a tie.** Once a task's list is full, a
  document that only ties the worst of it ranks after it if its segment comes later, so it must score more.
  Another task's worst score says only that enough hits score that much: a document that ties it may come
  earlier in the snapshot, so it is passed only when it scores less.
- **They are started with `async`, not `concurrent`**: where the `Io` has no other task to give, the caller's
  walks every segment. On an error or a cancel the others stop at their next check, and all have ended when
  the call returns.
- **The limits are the search's**, not a task's: the steps of fuzzy terms are counted together.

One search is answered sooner this way at more work in all, since a task passes less by what it has not yet
heard of. A server with as many searches as cores has nothing to gain, so it is 1 unless asked.

## Io, memory, cancellation

Every call that reads or writes takes `io` and is canceled at its reads and writes; a search also checks for
a cancel every 64 postings blocks, every 8192 documents it collects and every 4096 steps through a segment's
terms, and a merge every MiB written. Files are read positionally, never memory-mapped, so every wait is
cancelable. There is no shared block cache: each iterator holds its current block in a buffer of its own, so
concurrent searches share nothing mutable and take no lock; the tasks of one search share a few counters. The sections read whole at open (terms, lengths,
ids, columns) have their CRC-32C checked then; postings, positions and stored blocks are read as needed, with
structural checks on every read. One writer per directory; any number of readers, each a snapshot. Merging is
never a thread of probe's.

## Safety

Every file read is untrusted: headers, FST nodes, block lengths, bit widths, doc ids and positions are
checked as they are read, and a length a segment holds is bounded by the bytes after it; a violation is
`Corrupt`, naming the file. The FST walk is iterative, every path in it comes to a key, and it comes to
no more keys than the FST says it holds, which its segment bounds. A `Hit` carries its `SegmentRef`,
checked before any read, so a doc id of one segment or snapshot never indexes another's. External ids
are `aegis.id.Id(Doc, u64)`, or `[]const u8` where the id field is one; a text's offsets are checked to
rise inside their section when it is opened. A document past `Limits.document_bytes`, or a text id past
`Limits.id_bytes`, is `FieldTooLong` before analysis. The parser bounds a query's clauses, each term of
a phrase one, its depth and the memory its patterns take together, and a search bounds the terms a
prefix, a fuzzy term or a regex expands to and the steps a fuzzy term takes through a dictionary. A
column's starts are checked to rise to its last value when the segment is opened.

## Proof

- **Ranking:** an exact BM25 reference in `src/testing/reference.zig` computes the same `f32` expression
  in the same order: every query's top hits (top 1000 among them) equal bit for bit in score and order,
  counts equal, scores within 1e-5 of BM25 in `f64`, over multi-segment snapshots with skewed statistics
  (averages differing tenfold, a term common in one segment and rare in the rest), segments added and
  merged between queries, and reopened snapshots, with ids of either kind. WAND and the block-max
  conjunction equal the exhaustive top-k bit for bit, pages after any hit too.
- **Crash:** every crash point of three commits, and of two commits and a merge, on shakedown's simulated
  disk with airlock's crash model, and every state the disk could come back in: a writer reopens the
  index, which holds exactly one commit's documents, no older than the last acknowledged, every file it
  names verifying, no temporary file left.
- **Faults:** every single fault (an error, a short write, a cancel) at every call of a commit and a merge,
  each run on a fresh simulation of one seed: the same holds once a writer reopens the index.
- **Concurrency:** searches beside a writer that commits and merges, removing the files the search
  reads, in every order within two preemptions: a snapshot's hits and count never change. Readers in
  other processes are covered by the retention above, not yet by a test with real processes.
- **Damage:** segments damaged many ways and every query run over them answer within the segment or
  `Corrupt`; a damaged ids section is refused, or gives ids and documents within it; the query parser
  reads any bytes as a tree within the limits or fails at a byte inside them, and any tree printed reads
  back as itself; the merge policy keeps segments within the tier budget and deletes within the allowance.

## Dependencies

xenoglyph (words, NFKC_Casefold, categories), airlock (atomic files, batches, the directory sync), warp
(CRC-32C, LZ4), strand (the manifest), spectra (regex term queries), aegis. A consumer
fetches those and nothing else: probe has no optional module.
