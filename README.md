# probe

probe is a full-text search library for Zig: an inverted index of immutable segments with
BM25 ranking; term, phrase, prefix and regex queries; adds and deletes that a refresh makes
visible; and merges that run when the program asks for them. xenoglyph splits text into
words, and every file is written and committed through airlock, so a crash leaves the
last commit readable.

## Install

Requires Zig 0.17.1. Fetch with
`zig fetch --save "git+https://github.com/pedronaugusto/probe#v0.5.0"`, then obtain the
`probe` module through `b.dependency` and add it to your executable's imports. probe depends
on aegis, xenoglyph, warp, strand, airlock and spectra; the dependency brings them, and
nothing is wired by hand.

## Usage

<!-- BEGIN GENERATED zig build docs -- quickstart -->
```zig
const std = @import("std");
const probe = @import("probe");

const Note = struct {
    id: u64,
    text: []const u8,
    pub const probe = .{ .id = .id, .fields = .{ .text = .{ .text = .{ .positions = true } } } };
};
const Index = probe.Index(Note);

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const dir = try std.Io.Dir.cwd().createDirPathOpen(io, "notes.index", .{ .open_options = .{ .iterate = true } });
    defer dir.close(io);

    const writer = try Index.openWriter(init.gpa, io, dir, .{});
    defer writer.deinit(io);
    try writer.add(io, .{ .id = 1, .text = "The segment merge failed" });
    try writer.add(io, .{ .id = 2, .text = "No merge of a segment is due" });
    _ = try writer.commit(io);

    const reader = try Index.openReader(init.gpa, io, dir, .{});
    defer reader.deinit();
    var query = try Index.Query.parse(init.gpa, "\"segment merge\"", .{});
    defer query.deinit();
    var found = try reader.search(io, &query, .{});
    defer found.deinit();
    var buffer: [64]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    for (found.hits) |hit| try stdout.interface.print("note {d}\n", .{hit.id.raw()});
    try stdout.interface.flush();
}
```
<!-- END GENERATED -->

A document type declares how its fields are indexed, and `Index(Doc)` writes, commits, merges
and searches it:

<!-- BEGIN GENERATED zig build docs -- usage -->
```zig
const probe = @import("probe");

const Entry = struct {
    seq: u64,
    level: []const u8,
    message: []const u8,
    pub const probe = .{
        .id = .seq,
        .fields = .{
            .level = .{ .keyword = .{ .stored = true } },
            .message = .{ .text = .{ .positions = true, .analysis = .words_and_identifiers } },
        },
    };
};
const Index = probe.Index(Entry);

const w = try Index.openWriter(gpa, io, dir, .{});
defer w.deinit(io);
try w.add(io, .{ .seq = 1, .level = "ERR", .message = "segment merge failed in parseSpan" });
try w.add(io, .{ .seq = 2, .level = "INFO", .message = "segment merged" });
const generation = try w.commit(io);

const r = try Index.openReader(gpa, io, dir, .{});
defer r.deinit();
std.debug.assert(r.generation() == generation);
// An identifier's parts find it, as a phrase of words does.
var q = try Index.Query.parse(gpa, "level:ERR \"parse span\"", .{});
defer q.deinit();
var hits = try r.search(io, &q, .{});
defer hits.deinit();
std.debug.assert(hits.hits.len == 1);
std.debug.assert(hits.hits[0].id.raw() == 1);
// The stored fields come back typed.
var arena: std.heap.ArenaAllocator = .init(gpa);
defer arena.deinit();
const stored = try r.stored(io, hits.hits[0], arena.allocator());
std.debug.assert(std.mem.eql(u8, stored.level, "ERR"));
```
<!-- END GENERATED -->

A document's id is a `u64`, an aegis id of `u64`, or a text: `.id = .path` names any
`[]const u8` field, `w.update(io, .{ .path = "notes/zig.md", .body = body })` replaces the
documents of that path, and `w.delete("notes/old.md")` deletes them. A text id is exact at any
length up to `Limits.id_bytes` (4096), however its field is indexed; to search by it, declare
the field a `.keyword` too. A hit's id lives until `Hits.deinit`, after the reader too.
`r.find(id)` gives the document of an id, for `r.stored`. `w.deleteMatching(io, &query)` deletes
what a query matches, and `w.deleteAll()` everything.

A field is `.text` (searched by its words), `.keyword` (by its bytes whole), `.numeric` (`u64`,
`i64`, `f64`, `bool` or an aegis scalar of either integer: ranges and sorting), or only
`.stored`, given back with its document and never searched. Any of the first three is given back
too with `.stored = true`. Any may be a `?T`, for a document that has no value there, or a
`[]const T` for one that has several: `labels: []const []const u8` is searched by any of its
labels, and `labels:*` finds the documents that have one.

A text field's `.analysis` is how its text becomes terms: `.words` by default, `.words_and_identifiers`,
or your own, a tokenizer and the stages after it:

<!-- BEGIN GENERATED zig build docs -- analysis -->
```zig
const Chain = probe.analysis.Chain;
const Folded = Chain(.{ probe.analysis.Words, probe.analysis.Casefold, probe.analysis.Accents });
// In the declaration: .body = .{ .text = .{ .analysis = Folded } }
```
<!-- END GENERATED -->

There are stages for stems in 36 languages (`Stem(.english)`: `houses` finds `housing`), stop words,
synonyms, n-grams and the starts of words, and a stage of your own is
a type with a `map` or an `Over` (`Chain` says how). An index records the names of its stages, and is
not opened with others.

A query is read from the query language (`Query.parse`) or built in code (`Query.Builder`):
terms, phrases with slop, prefixes, fuzzy terms, regex terms, ranges, and, or, not and boosts.
`"segment mer"*` is a phrase whose last word is still being typed, and `segmnet~` finds `segment`. A
search ranks by BM25 with block-max WAND, or sorts by any of the score, numeric fields and keywords
declared with `.column = true`, and pages by cursor:
`.sort = &.{ .{ .field = .{ .by = .level } }, .score }`. `Builder.adjust` raises a score by a
field's value, a date near today or a count of readers.

`r.facets(io, &q, .{ .level = .{ .top = .literal(5) } })` counts the documents a query matches by the values
of a field, and by ranges of a number: the list beside a page's hits. `r.terms(io, .message, .{ .prefix =
typed, .order = .documents })` gives the words that start with what was typed, those of the most documents
first. `Builder.like` finds the documents most like a text, and `r.explain(io, &q, hit)` says what each
clause made of a hit.

To index on several tasks, give each a `w.part()` to fill and take it with `w.take(io, &part)`: a part has
`add`, `update` and `delete` as the writer does. A search with `.tasks = .literal(4)` walks a large index's
segments on as many tasks, for the same hits. Both need an allocator that several tasks may use.

`w.setNote(bytes)` keeps bytes of your own in the commits that follow, up to `Limits.note_bytes`, and
`r.note()` gives them back: how far you had read what you index, to go on from there after a crash.

For a search box, `.{ .lenient = true, .words = .any }` reads whatever is typed: what is no clause
is words, and only the limits refuse it. `.weights` makes a title count for more than a body, and
`Builder.parsed` puts the text beside clauses of the program's own, such as whose documents may be
seen.

`query.snippets(arena, .message, stored.message, .{})` gives the piece of a hit's text where the
query matches, and the matches' places in it: the text is as it was stored, so escape it for what
you put it into.
[The design](docs/design.md) says how it is built and what is left out.

## Scoring

Hits are ranked by BM25 as Lucene computes it, with `k1` and `b` set per text field in its
declaration (`.bm25 = .{ .k1 = 1.2, .b = 0.75 }` by default). These are read when a query is
scored and never stored, so changing them changes scores and nothing else. The statistics
are those of the whole snapshot, and as in Lucene a deleted document counts in them until a
merge drops it, so a score can move after a merge although no document changed. Prefixes,
regex terms, numeric ranges and a match of every document score a constant 1, a fuzzy
term a half when one edit away and a third when two, and a phrase scores by how many times it occurs, a looser occurrence counting less. A score is an `f32`
computed in a fixed order from statistics rounded the same way on every target, so the same
query on the same snapshot ranks the same hits with the same scores everywhere; equal scores
are ordered by the hit's place in the snapshot.

## Testing

Development runs through [bay](https://github.com/pedronaugusto/bay). `bay test` runs the
suite; its properties, run by [shakedown](https://github.com/pedronaugusto/shakedown),
pack and unpack any block at every width and read any bytes as a block within its bounds,
give every query the same best hits, bit for bit, as an exact reference that scores
each document by the definition, and run queries over segments with damaged bytes, each
answering within the segment or refusing it as corrupt. In every order within two
preemptions, a snapshot searched while the writer commits and merges answers as it did
before the writer began.

## Stability

probe is 0.x and tracks Zig 0.17.x. A breaking change comes only in a minor release (0.1 to
0.2), with a CHANGELOG entry saying what changed and what to write instead; a patch release
never breaks. Each file of an index records its format. A build refuses a format newer than
it reads as `VersionTooNew`, and an older one as `VersionTooOld`: that index is built again
from its documents.

It does not build for 32-bit x86.

## Licence

MIT. See [LICENSE](LICENSE). The stemmers in src/analysis/snowball/programs.zig are
[Snowball](https://snowballstem.org)'s, version 3.2.1, under its BSD licence
(LICENSES/snowball-BSD.txt).
