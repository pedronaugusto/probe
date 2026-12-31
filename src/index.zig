//! The index of a document type: its writer, its snapshots and its queries,
//! typed by the document. `Index(Doc)` reads `Doc`'s `pub const probe`
//! declaration (`Schema.zig`) once, at compile time; a field is named by
//! `Index(Doc).Field`, so a field that is not declared does not compile.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const aegis = @import("aegis");
const airlock = @import("airlock");
const Schema = @import("Schema.zig");
const Limits = @import("Limits.zig");
const ids = @import("ids.zig");
const Manifest = @import("Manifest.zig");
const committed = @import("committed.zig");
const merge = @import("merge.zig");
const InnerWriter = @import("Writer.zig");
const InnerReader = @import("Reader.zig");
const Segments = @import("Segments.zig");
const query = @import("query.zig");
const segment = @import("segment.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Node = query.Tree.Node;

/// Why an index did not open, and on which file: the ids' kind, the first
/// field or the limit that differs for `SchemaMismatch`, the file a check
/// refused for the others where it is known.
pub const OpenDiagnostics = struct {
    mismatch: Manifest.Mismatch = .{},
    failed: committed.Failed = .{},

    /// The file the open failed on, if known.
    pub fn file(d: *const OpenDiagnostics) ?[]const u8 {
        return if (d.failed.len == 0) null else d.failed.name();
    }
};

/// Which segment of which snapshot a hit is of: the snapshot's commit, the
/// number that tells a writer's snapshot from any other of the process (0
/// for a commit's own), the segment's place in it and its number. A hit is
/// read only by the snapshot it came from, or another of the same commit
/// (`StaleHit` otherwise).
pub const SegmentRef = struct {
    generation: u64,
    snapshot: u64,
    index: u32,
    number: u64,
};

/// How many documents matched: exactly, or at least this many.
pub const Total = struct {
    value: u64,
    relation: enum { exact, at_least },
};

/// `VersionTooOld` is an index written before format 3, to be built again
/// from its documents in an empty directory;
/// `VersionTooNew` one written by a newer probe.
pub const OpenError = error{ NotFound, Locked, Busy, Corrupt, VersionTooOld, VersionTooNew, SchemaMismatch, Canceled, ReadFailed, WriteFailed, OutOfMemory };
/// What adding a document can fail with. `FieldTooLong` is the document's: its
/// text or its id passes `Limits`. `BadToken` is of the caller's own analysis:
/// a token out of order or out of the text (`probe.analysis.Chain`). `Corrupt` and `ReadFailed` come of closing a
/// full segment, which reads those before it for the documents replaced.
pub const AddError = error{ FieldTooLong, BadToken, Corrupt, Canceled, ReadFailed, OutOfMemory };
/// What `refresh` can fail with. `Corrupt` and `ReadFailed` are of the segments
/// already in the index, read for the documents that are replaced.
pub const FlushError = error{ Corrupt, Canceled, ReadFailed, OutOfMemory };
/// What `deleteMatching` can fail with: what `refresh` can, and what a search
/// of the query can.
pub const DeleteError = error{ TooManyTerms, Corrupt, Canceled, ReadFailed, OutOfMemory };
pub const CommitError = InnerWriter.CommitError;
pub const MergeError = InnerWriter.MergeError;
pub const QueryParseError = query.parse.Error;
/// What a search can fail with. `TooManyTerms`: a prefix, a fuzzy term or a
/// regular expression matches more than `Limits.expansions` terms of a segment, or
/// the fuzzy terms take more than `Limits.fuzzy_steps` through them. `StaleHit`: the
/// cursor in `SearchOptions.after` is of another snapshot.
pub const SearchError = error{ TooManyTerms, StaleHit, Canceled, ReadFailed, Corrupt, OutOfMemory };
/// What `Reader.terms` can fail with. `Invalid`: the prefix is no one word of
/// the field.
pub const TermsError = error{ Invalid, Canceled, ReadFailed, Corrupt, OutOfMemory };
/// What reading a hit's stored fields can fail with. `StaleHit`: the hit is of
/// another snapshot than the one asked.
pub const StoredError = error{ StaleHit, Canceled, ReadFailed, Corrupt, OutOfMemory };

/// A merge done: the commit that holds it, the segment it wrote, how many
/// it took the place of, and its documents.
pub const MergeReport = InnerWriter.MergeReport;

pub fn Index(comptime Doc: type) type {
    const S = Schema.Of(Doc);
    const fields = S.all;
    const id_name = S.id_field;
    return struct {
        const Self = @This();

        /// A field of `Doc`; only the declared ones are taken.
        pub const Field = std.meta.FieldEnum(Doc);
        /// The id a document is named by: `aegis.id.Id(Doc, u64)`, or
        /// `[]const u8` where the id field is one.
        pub const Id = ids.Id(Doc);
        /// The fields `Doc` stores, as `Doc` types them: what `stored`
        /// gives back, and nothing it cannot fill.
        pub const Stored = StoredOf(Doc, fields);

        pub const Options = struct {
            limits: Limits = .{},
            /// How far a commit's files reach before it returns.
            durability: airlock.Level = .data,
            /// A segment is flushed once its documents' bytes pass this.
            buffer: aegis.units.Bytes(usize) = .literal("64MiB"),
            /// Which segments `mergeStep` merges.
            merge: merge.Policy = .{},
            /// The commits whose files stay for other processes' readers.
            keep_commits: aegis.int.Ranged(u8, 1, 64) = .literal(2),
            /// Told why the index did not open.
            diagnostics: ?*OpenDiagnostics = null,
        };

        pub const ReadOptions = struct {
            limits: Limits = .{},
            /// How many times a manifest whose files went is read again,
            /// or a listing that saw none is made again.
            retries: u8 = 8,
            /// Told why the index did not open.
            diagnostics: ?*OpenDiagnostics = null,
        };

        /// The place of `field` among the declared ones.
        fn placeOf(comptime field: Field) u32 {
            return @intCast(S.indexOf(@tagName(field)));
        }

        /// Takes the directory's writer lock (`Locked` if another holds it)
        /// and opens the newest commit. `dir` must be open for iteration
        /// (`.iterate = true`): the writer lists it for the temporary files a
        /// dead writer left, and for the files no kept commit names.
        pub fn openWriter(gpa: Allocator, io: Io, dir: Io.Dir, options: Options) OpenError!*Writer {
            const w = try gpa.create(Writer);
            errdefer gpa.destroy(w);
            const d = options.diagnostics;
            w.* = .{
                .gpa = gpa,
                .limits = options.limits,
                .inner = try .open(gpa, io, dir, fields, .{
                    .id = S.id_kind,
                    .term_bytes = options.limits.term_bytes,
                    .document_bytes = options.limits.document_bytes,
                    .durability = options.durability,
                    .buffer_bytes = options.buffer.raw(),
                    .keep_commits = options.keep_commits.raw(),
                    .merge = options.merge,
                    .mismatch = if (d) |x| &x.mismatch else null,
                    .failed = if (d) |x| &x.failed else null,
                }),
            };
            return w;
        }

        /// Opens the newest commit and every file it names.
        pub fn openReader(gpa: Allocator, io: Io, dir: Io.Dir, options: ReadOptions) OpenError!*Reader {
            const d = options.diagnostics;
            const inner = try InnerReader.open(gpa, io, dir, fields, .{
                .id = S.id_kind,
                .term_bytes = options.limits.term_bytes,
                .document_bytes = options.limits.document_bytes,
                .retries = options.retries,
                .mismatch = if (d) |x| &x.mismatch else null,
                .failed = if (d) |x| &x.failed else null,
            });
            return Reader.wrap(gpa, inner, options.limits);
        }

        pub const Writer = struct {
            gpa: Allocator,
            limits: Limits,
            inner: InnerWriter,
            /// Private: a document's values, while it is added.
            values: Values = .{},

            /// Adds `doc`, copying what it keeps; `FieldTooLong` when its
            /// text passes `Limits.document_bytes` (each value of a field of
            /// several counting 10 bytes more) or its text id
            /// `Limits.id_bytes`, before it is analyzed. One that fails adds
            /// nothing.
            pub fn add(w: *Writer, io: Io, doc: Doc) AddError!void {
                var values: [fields.len]segment.write.Value = undefined;
                try w.values.of(w.gpa, w.limits, &doc, &values);
                try w.inner.add(io, .{ .id = keyOf(@field(doc, id_name)), .values = &values });
            }

            /// Deletes every document added with `id` before; nothing of
            /// `id` is kept. One longer than the `Limits.id_bytes` the
            /// documents were added under deletes nothing: none was added.
            /// One that fails deletes nothing.
            pub fn delete(w: *Writer, id: Id) AddError!void {
                try w.inner.delete(keyOf(id));
            }

            /// Deletes every document that `q` matches, those added since the
            /// last `refresh` too, which it does first: how many. Deleting by
            /// a term is this with a query of the term. One that fails
            /// deletes nothing, though what was added may be refreshed.
            pub fn deleteMatching(w: *Writer, io: Io, q: *const Query) DeleteError!u64 {
                try w.inner.refresh(io);
                var snapshot = try w.inner.reader();
                defer snapshot.deinit();
                const found = try query.exec.matching(w.gpa, io, &snapshot, &q.tree.root, w.limits);
                defer query.exec.deinitSets(w.gpa, found);
                return w.inner.deleteEach(found);
            }

            /// Deletes every document. One that fails deletes nothing.
            pub fn deleteAll(w: *Writer) Allocator.Error!void {
                try w.inner.deleteAll();
            }

            /// Deletes the documents of `doc`'s id, then adds `doc` as `add`
            /// does; one that fails does neither.
            pub fn update(w: *Writer, io: Io, doc: Doc) AddError!void {
                var values: [fields.len]segment.write.Value = undefined;
                try w.values.of(w.gpa, w.limits, &doc, &values);
                try w.inner.update(io, .{ .id = keyOf(@field(doc, id_name)), .values = &values });
            }

            /// Closes what was added since into a segment the writer's
            /// snapshots see; not durable. One that fails keeps what was
            /// added, for the next refresh or commit.
            pub fn refresh(w: *Writer, io: Io) FlushError!void {
                try w.inner.refresh(io);
            }

            /// An empty part, for another task to fill while this one does
            /// what it likes with the writer.
            pub fn part(w: *const Writer) Part {
                return .{ .gpa = w.gpa, .limits = w.limits, .inner = w.inner.part() };
            }

            /// Takes everything `from` holds, once its task is done with it:
            /// its documents as if they were added now, in the order they
            /// were added to it, and what it deleted or replaced deleted of
            /// the writer's. Of two parts with a document of one id the one
            /// taken last has the last word, so parts of ids that differ may
            /// be taken in any order. `from` is empty then, and may be
            /// filled again.
            ///
            /// One that fails takes nothing and deletes nothing, and `from`
            /// holds what it held, for another call. What is taken is in
            /// memory until the next `commit` writes it, as what `add`
            /// brings is.
            pub fn take(w: *Writer, io: Io, from: *Part) FlushError!void {
                try w.inner.segments.take(io, &from.inner);
            }

            /// Keeps a copy of `bytes` in the index with what it holds:
            /// every commit from the next on has them, `Reader.note` gives
            /// them back, and a merge leaves them as they are. What a
            /// program says of a commit goes here, such as how far it had
            /// read what it indexes, so that it goes on from there after a
            /// crash. Empty for none; `NoteTooLong` past
            /// `Limits.note_bytes`.
            pub fn setNote(w: *Writer, bytes: []const u8) error{ NoteTooLong, OutOfMemory }!void {
                if (bytes.len > w.limits.note_bytes) return error.NoteTooLong;
                try w.inner.setNote(bytes);
            }

            /// Makes what was added durable: the files synced, then the
            /// manifest that names them published beside the last. Its
            /// generation, which names the commit.
            /// One that fails keeps what was added, for the next.
            pub fn commit(w: *Writer, io: Io) CommitError!u64 {
                return w.inner.commit(io);
            }

            /// One merge the policy chooses: its report, or null when none
            /// is due.
            pub fn mergeStep(w: *Writer, io: Io) MergeError!?MergeReport {
                return w.inner.mergeStep(io, null);
            }

            /// A snapshot of what the writer holds: what `refresh` closed
            /// since the last commit included.
            pub fn reader(w: *const Writer) OpenError!*Reader {
                return Reader.wrap(w.gpa, try w.inner.reader(), w.limits);
            }

            /// Lets the lock go; what is not committed is dropped.
            pub fn deinit(w: *Writer, io: Io) void {
                w.inner.deinit(io);
                w.values.several.deinit(w.gpa);
                w.gpa.destroy(w);
            }
        };

        /// Documents gathered beside the writer, by a task of its own, to be
        /// taken by it (`Writer.take`): several tasks, each filling a part,
        /// index as many documents at once. `Writer.part` gives one. It is
        /// one task's at a time and shares nothing with the writer but its
        /// allocator, which several tasks may use only if it allows it.
        ///
        /// A call that fails, for memory or for the document, leaves out that
        /// document alone: the part holds what it held and goes on.
        pub const Part = struct {
            gpa: Allocator,
            limits: Limits,
            inner: Segments,
            /// Private: as the writer's.
            values: Values = .{},

            /// Adds `doc`, as `Writer.add` does.
            pub fn add(p: *Part, io: Io, doc: Doc) AddError!void {
                var values: [fields.len]segment.write.Value = undefined;
                try p.values.of(p.gpa, p.limits, &doc, &values);
                try p.inner.add(io, .{ .id = keyOf(@field(doc, id_name)), .values = &values });
            }

            /// Deletes every document of `id` added to the part before, and,
            /// when the writer takes the part, every one the writer holds
            /// then. The id is kept until it does.
            pub fn delete(p: *Part, id: Id) AddError!void {
                try p.inner.delete(keyOf(id));
            }

            /// Deletes the documents of `doc`'s id, as `delete` does, then
            /// adds `doc`; one that fails does neither.
            pub fn update(p: *Part, io: Io, doc: Doc) AddError!void {
                var values: [fields.len]segment.write.Value = undefined;
                try p.values.of(p.gpa, p.limits, &doc, &values);
                try p.inner.update(io, .{ .id = keyOf(@field(doc, id_name)), .values = &values });
            }

            /// Frees it; what the writer did not take is dropped.
            pub fn deinit(p: *Part) void {
                p.inner.deinit();
                p.values.several.deinit(p.gpa);
                p.* = undefined;
            }
        };

        /// A document's values as a segment takes them.
        const Values = struct {
            /// Those of its fields of several, while it is added.
            several: std.ArrayList(segment.write.Value) = .empty,

            /// `doc`'s values by field in `out`, valid until the next
            /// document's; `FieldTooLong` when it passes what a document
            /// holds.
            fn of(v: *Values, gpa: Allocator, limits: Limits, doc: *const Doc, out: *[fields.len]segment.write.Value) (error{FieldTooLong} || Allocator.Error)!void {
                var held: u64 = 0;
                // Past the gaps between a field's texts, a place in it is
                // still a `u32`.
                var places: u64 = 0;
                var count: usize = 0;
                inline for (fields) |f| {
                    const value = @field(doc.*, f.name);
                    switch (f.arity) {
                        .one => if (f.value == .bytes) {
                            held += value.len;
                        },
                        .optional => if (value) |one| if (f.value == .bytes) {
                            held += one.len;
                        },
                        .many => {
                            count += value.len;
                            held += @as(u64, value.len) * segment.store.value_bytes;
                            places += @as(u64, value.len) * (segment.write.text_gap + 1);
                            if (f.value == .bytes) for (value) |one| {
                                held += one.len;
                            };
                        },
                    }
                }
                if (held > @min(limits.document_bytes, segment.store.max_document_bytes)) return error.FieldTooLong;
                if (places > std.math.maxInt(u32) - held) return error.FieldTooLong;
                switch (keyOf(@field(doc.*, id_name))) {
                    .integer => {},
                    .text => |id| if (id.len > limits.id_bytes) return error.FieldTooLong,
                }
                // Room first, so the values stay where they are.
                v.several.clearRetainingCapacity();
                try v.several.ensureTotalCapacity(gpa, count);
                inline for (fields, 0..) |f, i| {
                    const value = @field(doc.*, f.name);
                    out[i] = switch (f.arity) {
                        .one => valueOf(f, value),
                        .optional => if (value) |one| valueOf(f, one) else .none,
                        .many => several: {
                            const start = v.several.items.len;
                            for (value) |one| v.several.appendAssumeCapacity(valueOf(f, one));
                            break :several .{ .many = v.several.items[start..] };
                        },
                    };
                }
            }
        };

        /// One value of the field `f`, as a segment takes it.
        fn valueOf(comptime f: Schema.Field, value: anytype) segment.write.Value {
            return switch (f.kind) {
                .text => .{ .text = value },
                .keyword => .{ .keyword = value },
                .numeric => .{ .numeric = Schema.columnValue(value) },
                .stored => .{ .stored = if (f.value == .bytes) .{ .bytes = value } else .{ .numeric = Schema.columnValue(value) } },
            };
        }

        /// `id`, an `Id` or a document's id field, as the index holds it.
        fn keyOf(id: anytype) ids.Key {
            return switch (@TypeOf(id)) {
                []const u8 => .{ .text = id },
                u64 => .{ .integer = id },
                else => .{ .integer = id.raw() },
            };
        }

        /// A document a query matched. A text id is its `Hits`', valid until
        /// `Hits.deinit`; of one from `Reader.find`, the caller's.
        pub const Hit = struct {
            id: Id,
            score: f32,
            segment: SegmentRef,
            doc: ids.DocId,
        };

        /// Where a page of hits ended, so the next goes on from it: valid
        /// only on the snapshot that gave it, or another of the same commit.
        pub const Cursor = struct {
            segment: SegmentRef,
            last: query.exec.Hit,
        };

        /// What hits are ordered by.
        pub const Sort = union(enum) {
            /// Highest first.
            score,
            /// By the value of a numeric field, or of a keyword field
            /// declared with `.column`, whose texts are ordered by their
            /// bytes, as far as `Limits.term_bytes`: a document with several
            /// by its least when ascending and its greatest when descending,
            /// one with none last either way.
            field: struct { by: Field, order: enum { ascending, descending } = .ascending },
        };

        pub const SearchOptions = struct {
            /// The most hits to give.
            top: aegis.int.Ranged(u32, 1, 10_000) = .literal(10),
            /// The first key, then what orders the hits it leaves equal, and
            /// so on; what they all leave equal is ordered by its place in
            /// the snapshot. By anything but the score alone, every document
            /// that matches is scored.
            sort: []const Sort = &.{.score},
            /// The page after this one's last hit, of the same query and
            /// order.
            after: ?Cursor = null,
            /// Matches are counted exactly up to this many, and past it
            /// the total is at least this many (Lucene's total hits
            /// threshold); `maxInt` counts all.
            count_up_to: u64 = 1000,
            /// The most tasks to walk the snapshot's segments with, the
            /// caller's among them: a segment is one task's, so more than
            /// there are segments is as many. The hits and the total are the
            /// same whatever it is. More than 1 is for a search that must
            /// answer sooner, at more work in all, and asks of the reader's
            /// allocator that several tasks may use it. They are the `io`'s
            /// (`Io.Group.async`): where it has none to give, the caller's
            /// walks them all, and none is left when `search` returns.
            tasks: aegis.int.Ranged(u32, 1, 256) = .literal(1),
        };

        /// What `Reader.facets` counts of one field, whose values are `T`s.
        pub fn Facet(comptime T: type) type {
            const Top = aegis.int.Ranged(u32, 0, 10_000);
            if (T == []const u8) return struct {
                /// The most values to give, those of the most documents
                /// first; 0 to count none by value.
                top: Top = .literal(0),
            };
            return struct {
                /// The most values to give, those of the most documents
                /// first; 0 to count none by value.
                top: Top = .literal(0),
                /// Ranges to count the documents of, which may overlap.
                ranges: []const Range = &.{},

                /// From `min` to `max`, both included; null for no bound. A
                /// NaN is in no range.
                pub const Range = struct { min: ?T = null, max: ?T = null };
            };
        }

        /// How many of the documents a query matched have which values in a
        /// field. A document with several counts once for each value, and
        /// once for a range that any of them is in.
        pub fn FacetCounts(comptime T: type) type {
            return struct {
                /// The documents that have a value in the field.
                documents: u64,
                /// How many different values they have; 0 where `top` was 0.
                distinct: u64,
                /// The values of the most documents first, and of as many
                /// the lesser first. A text is as the index holds it, cut to
                /// `Limits.term_bytes`. The zeros of an `f64` are one value,
                /// and so are its NaNs.
                values: []const Valued,
                /// The documents of each range asked for, in their order; of a
                /// keyword, none.
                ranges: []const u64,

                pub const Valued = struct { value: T, documents: u64 };
            };
        }

        /// What to count, a field of this for each of `Doc`'s that is numeric
        /// or a keyword declared with `.column`; null for one not counted.
        pub const FacetOptions = ByColumn(Doc, fields, Facet);

        /// What `Reader.facets` counted.
        pub const Facets = struct {
            /// The documents the query matched, those deleted left out.
            matched: u64,
            /// By field, null where nothing was asked of it.
            by: By,
            /// Private: what holds the counts and the texts.
            arena: std.heap.ArenaAllocator,

            pub const By = ByColumn(Doc, fields, FacetCounts);

            pub fn deinit(f: *Facets) void {
                f.arena.deinit();
                f.* = undefined;
            }
        };

        /// What `Reader.explain` gives.
        pub const Explained = struct {
            /// The query, whose parts are its clauses. `{f}` prints it.
            whole: query.explain.Explanation,
            /// Private: what holds it.
            arena: std.heap.ArenaAllocator,

            pub fn deinit(e: *Explained) void {
                e.arena.deinit();
                e.* = undefined;
            }
        };

        /// Which terms `Reader.terms` gives.
        pub const TermOptions = struct {
            /// What they start with: of a text field one word, folded as the
            /// field folds its terms, `error.Invalid` where it is several.
            prefix: []const u8 = "",
            /// The most terms to give.
            top: aegis.int.Ranged(u32, 1, 10_000) = .literal(10),
            order: Order = .term,

            pub const Order = union(enum) {
                /// The order of their bytes.
                term,
                /// The same, from the first past this one: the next page.
                after: []const u8,
                /// Those of the most documents first, and of as many the
                /// lesser first. Every term with the prefix is counted.
                documents,
            };
        };

        /// What `Reader.terms` gives.
        pub const Terms = struct {
            items: []const Counted,
            /// Private: what holds the terms.
            arena: std.heap.ArenaAllocator,

            pub const Counted = query.dictionary.Counted;

            pub fn deinit(t: *Terms) void {
                t.arena.deinit();
                t.* = undefined;
            }
        };

        pub const Hits = struct {
            gpa: Allocator,
            hits: []const Hit,
            total: Total,
            /// Where the next page starts, when this one is full.
            next: ?Cursor,
            /// Private: the bytes of the hits' text ids, so a hit outlives
            /// its reader.
            keys: []const u8,

            pub fn deinit(h: *Hits) void {
                h.gpa.free(h.hits);
                h.gpa.free(h.keys);
                h.* = undefined;
            }
        };

        pub const Reader = struct {
            gpa: Allocator,
            limits: Limits,
            inner: InnerReader,

            fn wrap(gpa: Allocator, inner: InnerReader, limits: Limits) OpenError!*Reader {
                var held = inner;
                errdefer held.deinit();
                const r = try gpa.create(Reader);
                r.* = .{ .gpa = gpa, .limits = limits, .inner = held };
                return r;
            }

            /// The commit the snapshot is of.
            pub fn generation(r: *const Reader) u64 {
                return r.inner.generation;
            }

            /// What `Writer.setNote` kept in the commit, valid until
            /// `deinit`; empty for none.
            pub fn note(r: *const Reader) []const u8 {
                return r.inner.note;
            }

            /// The best hits of `q`, as `options.sort` orders them. They
            /// are the caller's, and outlive the reader.
            pub fn search(r: *const Reader, io: Io, q: *const Query, options: SearchOptions) SearchError!Hits {
                const order = try r.gpa.alloc(query.order.Key, options.sort.len);
                defer r.gpa.free(order);
                for (options.sort, order) |s, *o| o.* = switch (s) {
                    .score => .score,
                    .field => |f| key: {
                        const place = fieldPlace(f.by);
                        aegis.assert.invariant(place != null and fields[place.?].hasColumn(), "a search is sorted by a declared numeric field, or a keyword's with a column");
                        break :key .{ .column = .{ .field = place.?, .descending = f.order == .descending } };
                    },
                };
                const after: ?query.exec.Hit = if (options.after) |c| a: {
                    try r.check(c.segment);
                    // A sort reads the hit's values again.
                    if (c.last.segment != c.segment.index or c.last.doc >= r.inner.segments[c.segment.index].docs()) return error.StaleHit;
                    break :a c.last;
                } else null;
                var report: query.exec.Report = .{};
                const found = try query.exec.search(r.gpa, io, &r.inner, &q.tree.root, .{ .top = options.top.raw(), .limits = r.limits, .order = order, .after = after, .tasks = options.tasks.raw(), .report = &report });
                defer r.gpa.free(found);
                const n = if (report.pruned)
                    try query.exec.countUpTo(r.gpa, io, &r.inner, &q.tree.root, r.limits, options.count_up_to, options.tasks.raw())
                else
                    report.scored;
                const total: Total = if (n > options.count_up_to) .{ .value = options.count_up_to, .relation = .at_least } else .{ .value = n, .relation = .exact };
                const hits = try r.gpa.alloc(Hit, found.len);
                errdefer r.gpa.free(hits);
                var key_bytes: usize = 0;
                if (S.id_kind == .text) for (found) |f| {
                    key_bytes += r.inner.segments[f.segment].read().idOf(f.doc).text.len;
                };
                const keys = try r.gpa.alloc(u8, key_bytes);
                errdefer r.gpa.free(keys);
                var at: usize = 0;
                for (found, hits) |f, *h| {
                    const s = &r.inner.segments[f.segment];
                    const key = s.read().idOf(f.doc);
                    h.* = .{
                        .id = if (S.id_kind == .text) id: {
                            const own = keys[at..][0..key.text.len];
                            @memcpy(own, key.text);
                            at += own.len;
                            break :id own;
                        } else .fromRaw(key.integer),
                        .score = f.score,
                        .segment = r.refOf(f.segment),
                        .doc = ids.DocId.from(f.doc, s.docs()) catch aegis.assert.never("a hit's doc is in its segment"),
                    };
                }
                // A full page may have one after it; an empty one, below the
                // range, has not.
                const full = if (@TypeOf(options.top).init(@intCast(found.len))) |len| len.eql(options.top) else |_| false;
                const next: ?Cursor = if (full) .{ .segment = r.refOf(found[found.len - 1].segment), .last = found[found.len - 1] } else null;
                return .{ .gpa = r.gpa, .hits = hits, .total = total, .next = next, .keys = keys };
            }

            /// The document of `id`, for `stored`; null when the snapshot
            /// holds none. Of several added with one id it is one of them.
            /// Its score is 0, and its id, where that is a text, is the one
            /// given.
            pub fn find(r: *const Reader, id: Id) error{Corrupt}!?Hit {
                var place = r.inner.segments.len;
                while (place > 0) {
                    place -= 1;
                    const s = &r.inner.segments[place];
                    var docs = try s.read().docsOf(keyOf(id));
                    while (docs.next()) |doc| {
                        if (s.isDeleted(doc)) continue;
                        return .{
                            .id = id,
                            .score = 0,
                            .segment = r.refOf(@intCast(place)),
                            .doc = ids.DocId.from(doc, s.docs()) catch aegis.assert.never("an id's document is in its segment"),
                        };
                    }
                }
                return null;
            }

            /// How many live documents match `q`: matched, never scored.
            pub fn count(r: *const Reader, io: Io, q: *const Query) SearchError!u64 {
                return query.exec.count(r.gpa, io, &r.inner, &q.tree.root, r.limits);
            }

            /// What `q` makes of `hit`, a hit of this snapshot, or a document
            /// from `find`: whether each clause matches it and what it
            /// scores it, the whole's being the score `search` gives. Each
            /// clause is run on its own, so this is for a person or a test
            /// to look at one document, not for every hit of a page.
            pub fn explain(r: *const Reader, io: Io, q: *const Query, hit: Hit) SearchError!Explained {
                try r.check(hit.segment);
                const doc = hit.doc.raw();
                if (doc >= r.inner.segments[hit.segment.index].docs()) return error.StaleHit;
                var arena: std.heap.ArenaAllocator = .init(r.gpa);
                errdefer arena.deinit();
                const whole = try query.explain.explain(r.gpa, arena.allocator(), io, &r.inner, &q.tree.root, r.limits, hit.segment.index, doc);
                return .{ .whole = whole, .arena = arena };
            }

            /// Counts the documents that `q` matches by their values in the
            /// fields `asked` names: what a page lists beside its hits, such
            /// as how many are of each level. Every count is exact. One walk
            /// of the documents serves all the fields. The memory it takes
            /// grows with the different values counted. The counts are the
            /// caller's, and outlive the reader.
            pub fn facets(r: *const Reader, io: Io, q: *const Query, asked: FacetOptions) SearchError!Facets {
                var arena: std.heap.ArenaAllocator = .init(r.gpa);
                errdefer arena.deinit();
                const a = arena.allocator();
                const names = @typeInfo(FacetOptions).@"struct".field_names;
                var asks: [names.len]query.facets.Ask = undefined;
                var n: usize = 0;
                inline for (names) |name| if (@field(asked, name)) |facet| {
                    const place = comptime S.indexOf(name);
                    const T = Schema.ElementOf(@FieldType(Doc, name));
                    const ranges = try a.alloc(?Schema.Bounds, if (T == []const u8) 0 else facet.ranges.len);
                    if (T != []const u8) for (facet.ranges, ranges) |range, *o| {
                        o.* = Schema.Bounds.of(T, range.min, range.max);
                    };
                    asks[n] = .{ .field = place, .top = facet.top.raw(), .ranges = ranges };
                    n += 1;
                };
                var found: [names.len]query.facets.Found = undefined;
                const matched = try query.facets.count(r.gpa, a, io, &r.inner, &q.tree.root, r.limits, asks[0..n], found[0..n]);
                var by: Facets.By = .{};
                n = 0;
                inline for (names) |name| if (@field(asked, name) != null) {
                    const T = Schema.ElementOf(@FieldType(Doc, name));
                    const f = found[n];
                    n += 1;
                    const values = try a.alloc(FacetCounts(T).Valued, f.values.len);
                    for (f.values, values) |v, *o| o.* = .{
                        .value = if (T == []const u8) v.value.text else try Schema.fromColumn(T, v.value.number),
                        .documents = v.documents,
                    };
                    @field(by, name) = .{ .documents = f.documents, .distinct = f.distinct, .values = values, .ranges = f.ranges };
                };
                return .{ .matched = matched, .by = by, .arena = arena };
            }

            /// The terms of a text or keyword `field` as the index holds
            /// them, each with how many live documents hold it: what
            /// completes a word as it is typed, or lists a field's values.
            /// They are the caller's, and outlive the reader.
            pub fn terms(r: *const Reader, io: Io, comptime field: Field, options: TermOptions) TermsError!Terms {
                comptime Query.Builder.hasTerms(field);
                var arena: std.heap.ArenaAllocator = .init(r.gpa);
                errdefer arena.deinit();
                // An empty prefix is no word, and starts every term.
                const prefix = if (options.prefix.len == 0) "" else held: {
                    const node = query.parse.wordClause(&arena, fields, r.limits, placeOf(field), options.prefix, .prefix) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return error.Invalid,
                    };
                    break :held (node orelse return .{ .items = &.{}, .arena = arena }).prefix.bytes;
                };
                const items = try query.dictionary.terms(r.gpa, arena.allocator(), io, &r.inner, placeOf(field), .{
                    .prefix = prefix,
                    .after = if (options.order == .after) options.order.after else null,
                    .top = options.top.raw(),
                    .order = if (options.order == .documents) .documents else .term,
                });
                return .{ .items = items, .arena = arena };
            }

            /// The stored fields of `hit`, a hit of this snapshot, their
            /// bytes on `arena`.
            pub fn stored(r: *const Reader, io: Io, hit: Hit, arena: Allocator) StoredError!Stored {
                try r.check(hit.segment);
                const s = &r.inner.segments[hit.segment.index];
                const doc = hit.doc.raw();
                if (doc >= s.docs()) return error.StaleHit;
                var values: [storedCount(fields)]segment.store.Value = undefined;
                var buffer: std.ArrayList(u8) = .empty;
                defer buffer.deinit(r.gpa);
                try s.read().storedOf(io, r.gpa, doc, &buffer, &values);
                var out: Stored = undefined;
                comptime var n = 0;
                inline for (fields) |f| {
                    if (!f.stored) continue;
                    @field(out, f.name) = try storedAs(@FieldType(Doc, f.name), f, values[n], arena);
                    n += 1;
                }
                return out;
            }

            /// What the store holds of the field `f` as its `T`, on `arena`.
            fn storedAs(comptime T: type, comptime f: Schema.Field, value: segment.store.Value, arena: Allocator) StoredError!T {
                if (f.arity == .one) return storedOne(T, f, value, arena);
                const many = switch (value) {
                    .many => |m| m,
                    .bytes, .numeric => return error.Corrupt,
                };
                const E = Schema.ElementOf(T);
                var each = many.each(f.value);
                if (f.arity == .optional) return try storedOne(E, f, try each.next() orelse return null, arena);
                const list = try arena.alloc(E, @intCast(many.count));
                for (list) |*one| one.* = try storedOne(E, f, try each.next() orelse return error.Corrupt, arena);
                return list;
            }

            fn storedOne(comptime E: type, comptime f: Schema.Field, value: segment.store.Value, arena: Allocator) StoredError!E {
                return switch (value) {
                    .bytes => |b| if (f.value == .bytes) try arena.dupe(u8, b) else error.Corrupt,
                    .numeric => |v| if (f.value == .bytes) error.Corrupt else try Schema.fromColumn(E, v),
                    .many => error.Corrupt,
                };
            }

            /// A snapshot of the newest commit; this one stays as it is.
            pub fn reopen(r: *const Reader, io: Io) OpenError!*Reader {
                return wrap(r.gpa, try r.inner.reopen(io), r.limits);
            }

            pub fn deinit(r: *Reader) void {
                r.inner.deinit();
                r.gpa.destroy(r);
            }

            fn refOf(r: *const Reader, index: u32) SegmentRef {
                return .{ .generation = r.inner.generation, .snapshot = r.inner.serial, .index = index, .number = r.inner.segments[index].number };
            }

            /// `StaleHit` unless `ref` is of this snapshot.
            fn check(r: *const Reader, ref: SegmentRef) error{StaleHit}!void {
                if (ref.generation != r.inner.generation or ref.snapshot != r.inner.serial) return error.StaleHit;
                if (ref.index >= r.inner.segments.len) return error.StaleHit;
                if (r.inner.segments[ref.index].number != ref.number) return error.StaleHit;
            }
        };

        /// The type of one value of `field`: a `T`'s, a `?T`'s or a
        /// `[]const T`'s is `T`.
        pub fn ValueOf(comptime field: Field) type {
            return Schema.ElementOf(@FieldType(Doc, @tagName(field)));
        }

        /// The place of `field` among the declared ones, or null.
        fn fieldPlace(field: Field) ?u32 {
            inline for (fields, 0..) |f, i| if (std.mem.eql(u8, f.name, @tagName(field))) return @intCast(i);
            return null;
        }

        /// A query: parsed from the language, or built in code. Words go
        /// through each field's analysis either way.
        pub const Query = struct {
            tree: query.Tree,

            pub const ParseOptions = struct {
                /// The fields a word with no field searches; every text
                /// field when null.
                fields: ?[]const Field = null,
                /// What each of those fields weighs in the score of such a
                /// word: a title's more than a body's. One not said weighs 1;
                /// one that is not among the fields is `error.Invalid`.
                weights: []const Weight = &.{},
                /// Whether every one of the clauses side by side must match,
                /// any, or some number of them.
                words: query.parse.Words = .all,
                /// Whether a word found in several of the fields scores
                /// their sum or the best of them.
                across: query.parse.Across = .sum,
                /// Whether what does not read is taken for words, for a text
                /// that a person types into a box: only `limits` refuse one
                /// then.
                lenient: bool = false,
                limits: Limits = .{},
                /// Told where and why the query does not read.
                diagnostics: ?*query.parse.Diagnostics = null,
            };

            /// A field searched by words with no field of their own, and what
            /// its score is multiplied by, finite and not below 0.
            pub const Weight = struct { field: Field, by: f32 };

            /// `text` read as a query of the language. Nothing of `text` is
            /// kept: the query holds its own copy of each term.
            pub fn parse(gpa: Allocator, text: []const u8, options: ParseOptions) QueryParseError!Query {
                var named: Named = .{};
                return .{ .tree = try query.parse.parse(gpa, fields, .init(text), try named.of(options)) };
            }

            /// `ParseOptions` with its fields by name.
            const Named = struct {
                fields: [fields.len][]const u8 = undefined,
                weights: [fields.len]query.parse.Weight = undefined,

                fn of(n: *Named, options: ParseOptions) error{Invalid}!query.parse.Options {
                    if (options.weights.len > fields.len) return error.Invalid;
                    for (options.weights, n.weights[0..options.weights.len]) |w, *o| o.* = .{ .field = @tagName(w.field), .by = w.by };
                    if (options.fields) |list| {
                        if (list.len > fields.len) return error.Invalid;
                        for (list, n.fields[0..list.len]) |f, *name| name.* = @tagName(f);
                    }
                    return .{
                        .fields = if (options.fields) |list| n.fields[0..list.len] else null,
                        .weights = n.weights[0..options.weights.len],
                        .words = options.words,
                        .across = options.across,
                        .lenient = options.lenient,
                        .limits = options.limits,
                        .diagnostics = options.diagnostics,
                    };
                }
            };

            pub fn deinit(q: *Query) void {
                q.tree.deinit();
                q.* = undefined;
            }

            /// Pieces of `text`, one text of `field`, that show why the query
            /// finds it: a hit's stored text or the program's own copy. Each
            /// is a slice of `text` and the places of its matches, for the
            /// program to render: nothing in it is escaped, and a stranger's
            /// text may hold anything. In the text's order, and the text's
            /// beginning, with no match, when the query marks nothing.
            ///
            /// The text is analyzed again, and a pattern compiled again, at
            /// each call: `options.analyzed` bounds it. The result is on
            /// `arena`.
            pub fn snippets(q: *const Query, arena: Allocator, comptime field: Field, text: []const u8, options: query.snippet.Options) query.snippet.Error![]const query.snippet.Snippet {
                if (comptime fields[placeOf(field)].kind != .text) @compileError("probe: a snippet is of a text field, and `" ++ @tagName(field) ++ "` is not");
                return query.snippet.of(q.tree.arena.child_allocator, arena, fields, placeOf(field), &q.tree.root, text, options);
            }

            /// A query's clauses, built on one arena and made a query by
            /// `build`. Nothing of the texts given is kept: the query holds
            /// its own copy of each term.
            pub const Builder = struct {
                arena: std.heap.ArenaAllocator,
                limits: Limits = .{},

                pub fn init(gpa: Allocator) Builder {
                    return .{ .arena = .init(gpa) };
                }

                /// Frees what `build` did not take.
                pub fn deinit(b: *Builder) void {
                    b.arena.deinit();
                    b.* = undefined;
                }

                /// The clauses so far as a query, checked against the
                /// schema and the limits; the builder is then spent.
                pub fn build(b: *Builder, root: Clause) query.Tree.CheckError!Query {
                    try query.Tree.check(&root.node, fields, b.limits);
                    const tree: query.Tree = .{ .arena = b.arena, .root = root.node };
                    b.arena = .init(b.arena.child_allocator);
                    return .{ .tree = tree };
                }

                /// A word of a text or keyword field, as the language reads
                /// it: one term, the phrase of its parts, or bytes as they
                /// are; nothing when it analyzes to nothing.
                pub fn term(b: *Builder, comptime field: Field, text: []const u8) QueryParseError!Clause {
                    comptime hasTerms(field);
                    return b.clauseOf(try query.parse.wordClause(&b.arena, fields, b.limits, placeOf(field), text, .whole));
                }

                pub fn phrase(b: *Builder, comptime field: Field, text: []const u8, slop: u32) QueryParseError!Clause {
                    comptime hasTerms(field);
                    return b.clauseOf(try query.parse.phraseClause(&b.arena, fields, b.limits, placeOf(field), text, slop, false));
                }

                /// The phrase of `text`, its last word any that starts with
                /// it: what a person has typed so far. Of one word it is
                /// that prefix; with a blank after its last word, that word
                /// is finished and it is a phrase.
                pub fn phrasePrefix(b: *Builder, comptime field: Field, text: []const u8, slop: u32) QueryParseError!Clause {
                    comptime hasTerms(field);
                    return b.clauseOf(try query.parse.phraseClause(&b.arena, fields, b.limits, placeOf(field), text, slop, true));
                }

                pub fn prefix(b: *Builder, comptime field: Field, text: []const u8) QueryParseError!Clause {
                    comptime hasTerms(field);
                    return b.clauseOf(try query.parse.wordClause(&b.arena, fields, b.limits, placeOf(field), text, .prefix));
                }

                /// The documents holding a term within `edits` of `text`, one
                /// word: a letter added, dropped, changed or swapped with the
                /// next. Null allows none up to two letters, one up to five,
                /// and two past them; more than two is `error.Invalid`. The
                /// nearest term scores a document `1 / (1 + edits)`. A search
                /// is held to `Limits.fuzzy_steps`.
                pub fn fuzzy(b: *Builder, comptime field: Field, text: []const u8, edits: ?u2) QueryParseError!Clause {
                    comptime hasTerms(field);
                    if (edits) |n| if (n > query.fuzzy.most_edits) return error.Invalid;
                    return b.clauseOf(try query.parse.wordClause(&b.arena, fields, b.limits, placeOf(field), text, .{ .fuzzy = edits }));
                }

                /// The documents holding a term of `field` that `pattern`
                /// matches whole, as `/pattern/` reads: folded and
                /// case-insensitive on a text field, bytes as they are on a
                /// keyword field and one with an analysis of the caller's
                /// own. `error.Invalid` where it does not compile,
                /// and `error.TooManyPatterns` where it alone passes
                /// `Limits.pattern_bytes`; `build` checks them together.
                pub fn regex(b: *Builder, comptime field: Field, pattern: []const u8) QueryParseError!Clause {
                    comptime hasTerms(field);
                    return b.clauseOf(try query.parse.patternClause(&b.arena, fields, b.limits, placeOf(field), pattern));
                }

                /// The documents whose `field`, or any of its values, lies
                /// from `min` to `max`, both included; null for no bound. A
                /// NaN is in no range.
                pub fn range(b: *Builder, comptime field: Field, min: ?ValueOf(field), max: ?ValueOf(field)) Clause {
                    _ = b;
                    if (comptime fields[placeOf(field)].kind != .numeric) @compileError("probe: a range is of a numeric field, and `" ++ @tagName(field) ++ "` is not");
                    const bounds = Schema.Bounds.of(ValueOf(field), min, max) orelse return .{ .node = .none };
                    return .{ .node = .{ .range = .{ .field = placeOf(field), .min = bounds.min, .max = bounds.max } } };
                }

                /// The documents whose keyword `field`, or any of its values,
                /// lies from `min` to `max` in the order of their bytes, both
                /// included; null for no bound. A time written the same way
                /// each time, `2026-12-31T08:00`, is ordered so. Of a field
                /// declared with `.column` any number of values may lie
                /// between; of another at most `Limits.expansions` of a
                /// segment's.
                pub fn between(b: *Builder, comptime field: Field, min: ?[]const u8, max: ?[]const u8) Allocator.Error!Clause {
                    comptime isKeyword(field);
                    const a = b.arena.allocator();
                    return .{ .node = .{ .between = .{
                        .field = placeOf(field),
                        .min = if (min) |text| try a.dupe(u8, text) else null,
                        .max = if (max) |text| try a.dupe(u8, text) else null,
                    } } };
                }

                /// The documents whose keyword `field`, or any of its values,
                /// is one of `texts`: one clause, however many they are.
                pub fn oneOf(b: *Builder, comptime field: Field, texts: []const []const u8) Allocator.Error!Clause {
                    comptime isKeyword(field);
                    const a = b.arena.allocator();
                    const terms = try a.alloc([]const u8, texts.len);
                    for (terms, texts) |*t, text| t.* = try a.dupe(u8, text);
                    return .{ .node = .{ .one_of = .{ .field = placeOf(field), .terms = terms } } };
                }

                /// The documents of `r` most like `text` in a text `field`:
                /// any of the words that say most about it, those it repeats
                /// and few documents hold. The text is a stored one, or one
                /// that is in no index. A document it came from is found too,
                /// as a rule first. `BadToken` is of the caller's own
                /// analysis.
                pub fn like(b: *Builder, r: *const Reader, io: Io, comptime field: Field, text: []const u8, options: query.like.Options) query.like.Error!Clause {
                    if (comptime fields[placeOf(field)].kind != .text) @compileError("probe: `" ++ @tagName(field) ++ "` is no text field, and has no words to be alike in");
                    return .{ .node = try query.like.like(r.gpa, b.arena.allocator(), io, &r.inner, placeOf(field), text, options) };
                }

                /// The documents that have a value in `field`: every one
                /// where its type is neither a `?` nor a slice of several.
                /// An empty text is a value.
                pub fn has(_: *Builder, comptime field: Field) Clause {
                    if (comptime fields[placeOf(field)].kind == .stored) @compileError("probe: `" ++ @tagName(field) ++ "` is only stored, and is not searched");
                    return .{ .node = .{ .has = placeOf(field) } };
                }

                pub fn all(_: *Builder) Clause {
                    return .{ .node = .all };
                }

                pub fn none(_: *Builder) Clause {
                    return .{ .node = .none };
                }

                pub fn @"and"(b: *Builder, clauses: []const Clause) Allocator.Error!Clause {
                    return .{ .node = .{ .@"and" = try b.nodes(clauses) } };
                }

                pub fn @"or"(b: *Builder, clauses: []const Clause) Allocator.Error!Clause {
                    return .{ .node = .{ .@"or" = try b.nodes(clauses) } };
                }

                /// The documents that `n` of `clauses` match, or more; `n` is
                /// 1 or more, and more than there are clauses match nothing.
                /// Scored by the sum of those that match, as `or` is.
                pub fn atLeast(b: *Builder, n: u32, clauses: []const Clause) Allocator.Error!Clause {
                    return .{ .node = .{ .at_least = .{ .clauses = try b.nodes(clauses), .n = n } } };
                }

                /// The documents any of `clauses` matches, scored by the
                /// highest of them, and `tie` times each other, from 0 to 1.
                pub fn best(b: *Builder, clauses: []const Clause, tie: f32) Allocator.Error!Clause {
                    return .{ .node = .{ .best = .{ .clauses = try b.nodes(clauses), .tie = tie } } };
                }

                /// What `Query.parse` reads `text` as: what a person typed as
                /// a clause beside the program's own. `options.limits` holds
                /// it alone, and the builder's the whole.
                pub fn parsed(b: *Builder, text: []const u8, options: ParseOptions) QueryParseError!Clause {
                    var named: Named = .{};
                    return .{ .node = try query.parse.textClause(&b.arena, fields, .init(text), try named.of(options)) };
                }

                pub fn not(b: *Builder, clause: Clause) Allocator.Error!Clause {
                    const n = try b.arena.allocator().create(Node);
                    n.* = clause.node;
                    return .{ .node = .{ .not = n } };
                }

                /// `clause` scored `by` times; `by` finite and not below 0.
                pub fn boost(b: *Builder, clause: Clause, by: f32) Allocator.Error!Clause {
                    const n = try b.arena.allocator().create(Node);
                    n.* = clause.node;
                    return .{ .node = .{ .boost = .{ .node = n, .by = by } } };
                }

                /// What a value of `field` adds to a score, from 0 to 1: of
                /// several values, the one that adds most; without one,
                /// nothing.
                pub fn Curve(comptime field: Field) type {
                    return union(enum) {
                        /// The value itself, held to 0 to 1; a `bool`'s
                        /// `true` is 1.
                        value,
                        /// `value / (value + pivot)`, for a number that is
                        /// better when larger: nothing at 0 or below it, a
                        /// half at the pivot. The pivot is above 0.
                        saturation: f64,
                        /// `scale / (scale + distance)`, for a number that is
                        /// better near `origin`: 1 there, a half at `scale`
                        /// away. The scale is above 0, in the field's unit.
                        nearness: struct { origin: ValueOf(field), scale: f64 },
                    };
                }

                /// `clause` scored `1 + weight * gain` times, the gain that of
                /// the document's value in the numeric `field` by `curve`.
                /// `weight` is finite and not below 0; `build` is
                /// `error.Invalid` where it or the curve is not as it says.
                pub fn adjust(b: *Builder, clause: Clause, comptime field: Field, curve: Curve(field), weight: f32) Allocator.Error!Clause {
                    if (comptime fields[placeOf(field)].kind != .numeric) @compileError("probe: a score is adjusted by a numeric field, and `" ++ @tagName(field) ++ "` is not");
                    const n = try b.arena.allocator().create(Node);
                    n.* = clause.node;
                    return .{ .node = .{ .adjust = .{
                        .node = n,
                        .field = placeOf(field),
                        .weight = weight,
                        .curve = switch (curve) {
                            .value => .value,
                            .saturation => |pivot| .{ .saturation = pivot },
                            .nearness => |near| .{ .nearness = .{ .origin = Schema.columnValue(near.origin), .scale = near.scale } },
                        },
                    } } };
                }

                fn nodes(b: *Builder, clauses: []const Clause) Allocator.Error![]const Node {
                    const out = try b.arena.allocator().alloc(Node, clauses.len);
                    for (out, clauses) |*o, c| o.* = c.node;
                    return out;
                }

                fn clauseOf(_: *Builder, n: ?Node) Clause {
                    return .{ .node = n orelse .none };
                }

                fn isKeyword(comptime field: Field) void {
                    if (fields[placeOf(field)].kind != .keyword) @compileError("probe: `" ++ @tagName(field) ++ "` is no keyword field, and has no values to name whole");
                }

                fn hasTerms(comptime field: Field) void {
                    switch (fields[placeOf(field)].kind) {
                        .text, .keyword => {},
                        .numeric => @compileError("probe: `" ++ @tagName(field) ++ "` is numeric: a range names its values"),
                        .stored => @compileError("probe: `" ++ @tagName(field) ++ "` is only stored, and is not searched"),
                    }
                }
            };

            /// A clause of a query being built.
            pub const Clause = struct { node: Node };
        };
    };
}

fn storedCount(comptime fields: []const Schema.Field) usize {
    var n: usize = 0;
    for (fields) |f| n += @intFromBool(f.stored);
    return n;
}

/// The struct of `Doc`'s stored fields, each of `Doc`'s type.
fn StoredOf(comptime Doc: type, comptime fields: []const Schema.Field) type {
    const n = storedCount(fields);
    var names: [n][]const u8 = undefined;
    var types: [n]type = undefined;
    var i: usize = 0;
    for (fields) |f| {
        if (!f.stored) continue;
        names[i] = f.name;
        types[i] = @FieldType(Doc, f.name);
        i += 1;
    }
    return @Struct(.auto, null, &names, &types, &@splat(.{}));
}

/// A struct with a `?Of(T)`, null by default, for each of `fields` that has a
/// column, `T` one value of the field's.
fn ByColumn(comptime Doc: type, comptime fields: []const Schema.Field, comptime Of: fn (type) type) type {
    var n: usize = 0;
    for (fields) |f| n += @intFromBool(f.hasColumn());
    var names: [n][]const u8 = undefined;
    var types: [n]type = undefined;
    var attributes: [n]std.lang.Type.Struct.FieldAttributes = undefined;
    var i: usize = 0;
    for (fields) |f| {
        if (!f.hasColumn()) continue;
        const T = ?Of(Schema.ElementOf(@FieldType(Doc, f.name)));
        const none: T = null;
        names[i] = f.name;
        types[i] = T;
        attributes[i] = .{ .default_value_ptr = &none };
        i += 1;
    }
    return @Struct(.auto, null, &names, &types, &attributes);
}
