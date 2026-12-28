//! A segment built in memory, document by document, then written as its
//! file through `files.Stream`: each term's postings and positions, the
//! stored fields, the term dictionary, the lengths, the numeric columns and
//! the ids. The sections' writers are shared with the merge.
//!
//! A document comes as its values, one per field of the schema in order,
//! and its id. A text field's value is analyzed (`analysis/Pipeline.zig`)
//! and each token counted against its term: a posting per document, its
//! frequency, and its position and offsets when the field keeps them. The
//! texts of a field of several are analyzed one after the other, each
//! `text_gap` positions past the one before, so only a phrase of that much
//! slop runs from one into the next. A keyword field's value is one term,
//! its bytes cut to the longest term. A
//! document's length in a text field is its count of tokens there.
//!
//! The sections:
//!
//!     lengths   the text fields, a varint; per text field, rising by
//!               place: its place, a varint, the sum of its lengths, u64,
//!               and each document's length, u32, little endian
//!     ids       the documents, a varint; what the ids are, a byte
//!               (`ids.Kind`); for integers each document's id, u64, for
//!               texts where each one's starts, from 0 and rising, and
//!               where the last ends, u64 each, then the texts end to end;
//!               each document added after another with its id, a count, a
//!               varint, then by document, rising, the document and the
//!               one before it with its id, u32 each; all little endian;
//!               then an FST from each id, an integer's eight bytes big
//!               endian so their order is the ids', to its last document
//!     columns   the numeric fields, a varint; per numeric field, rising by
//!               place: its place and its column's length, varints, and
//!               its column (`columns.zig`); one of several values has where
//!               each document's start before them, a column's length and a
//!               column too; then, per searched field that may lack a value
//!               (`Schema.Field.keepsPresence`), rising by place, the
//!               documents that have one (`bitmap.zig`)
//!     store     the stored fields' values (`store.zig`)
//!
//! The term dictionary, postings and positions are `terms.zig`'s,
//! `postings.zig`'s and `positions.zig`'s.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const aegis = @import("aegis");
const Schema = @import("../Schema.zig");
const Pipeline = @import("../analysis/Pipeline.zig");
const words = @import("../analysis/words.zig");
const Analyzer = @import("../Analyzer.zig");
const IdKind = @import("../ids.zig").Kind;
const IdKey = @import("../ids.zig").Key;
const fst = @import("../encoding/fst.zig");
const varint = @import("../encoding/varint.zig");
const bitmap = @import("../encoding/bitmap.zig");
const sorting = @import("../sorting.zig");
const files = @import("files.zig");
const postings = @import("postings.zig");
const positions = @import("positions.zig");
const columns = @import("columns.zig");
const store = @import("store.zig");
const terms = @import("terms.zig");

const Allocator = std.mem.Allocator;

/// The positions between the last token of one text of a field and the first
/// of the next.
pub const text_gap = 100;

/// A field's value in a document, or its values.
pub const Value = union(enum) {
    text: []const u8,
    keyword: []const u8,
    numeric: u64,
    /// Of a field that is only stored: bytes or a number.
    stored: store.Value,
    /// No value, in a field that may have none.
    none,
    /// The values of a field of several, each one of the four above.
    many: []const Value,

    /// The values, none to several.
    pub fn each(v: *const Value) []const Value {
        return switch (v.*) {
            .none => &.{},
            .many => |list| list,
            else => v[0..1],
        };
    }

    /// The value's bytes, or null for a number.
    pub fn bytes(v: Value) ?[]const u8 {
        return switch (v) {
            .text, .keyword => |b| b,
            .numeric, .none, .many => null,
            .stored => |s| switch (s) {
                .bytes => |b| b,
                .numeric, .many => null,
            },
        };
    }

    /// As the store holds it.
    fn kept(v: Value) store.Value {
        return switch (v) {
            .text, .keyword => |b| .{ .bytes = b },
            .numeric => |n| .{ .numeric = n },
            .stored => |s| s,
            .none, .many => aegis.assert.never("one value of a field is not several"),
        };
    }
};

/// A document: its id, and a value for each field of the schema, in order.
pub const Document = struct {
    id: IdKey,
    values: []const Value,
};

/// The ids of a segment's documents, all of one kind, gathered by doc.
pub const Ids = union(IdKind) {
    integer: std.ArrayList(u64),
    text: Text,

    const Text = struct {
        /// Where each document's id ends in `bytes`, by doc: the next one's
        /// starts there.
        ends: std.ArrayList(u64) = .empty,
        bytes: std.ArrayList(u8) = .empty,

        fn at(t: *const Text, doc: usize) []const u8 {
            const start: usize = if (doc == 0) 0 else @intCast(t.ends.items[doc - 1]);
            const end: usize = @intCast(t.ends.items[doc]);
            return t.bytes.items[start..end];
        }

        /// By id, then by doc, so no two documents are equal.
        fn before(t: *const Text, a: u32, b: u32) bool {
            return switch (std.mem.order(u8, t.at(a), t.at(b))) {
                .lt => true,
                .gt => false,
                .eq => a < b,
            };
        }
    };

    pub fn init(kind: IdKind) Ids {
        return switch (kind) {
            .integer => .{ .integer = .empty },
            .text => .{ .text = .{} },
        };
    }

    pub fn deinit(ids: *Ids, gpa: Allocator) void {
        switch (ids.*) {
            .integer => |*list| list.deinit(gpa),
            .text => |*t| {
                t.ends.deinit(gpa);
                t.bytes.deinit(gpa);
            },
        }
    }

    /// Adds the next document's id; a text's bytes are copied.
    pub fn append(ids: *Ids, gpa: Allocator, id: IdKey) Allocator.Error!void {
        aegis.assert.invariant(std.meta.activeTag(id) == std.meta.activeTag(ids.*), "a segment's ids are of one kind");
        switch (ids.*) {
            .integer => |*list| try list.append(gpa, id.integer),
            .text => |*t| {
                try t.ends.ensureUnusedCapacity(gpa, 1);
                try t.bytes.appendSlice(gpa, id.text);
                t.ends.appendAssumeCapacity(t.bytes.items.len);
            },
        }
    }

    /// Drops the ids past the first `docs` documents'.
    fn shrink(ids: *Ids, docs: usize) void {
        if (docs >= ids.len()) return;
        switch (ids.*) {
            .integer => |*list| list.shrinkRetainingCapacity(docs),
            .text => |*t| {
                t.bytes.shrinkRetainingCapacity(if (docs == 0) 0 else @intCast(t.ends.items[docs - 1]));
                t.ends.shrinkRetainingCapacity(docs);
            },
        }
    }

    /// The documents whose ids are held.
    fn len(ids: *const Ids) usize {
        return switch (ids.*) {
            .integer => |*list| list.items.len,
            .text => |*t| t.ends.items.len,
        };
    }

    fn at(ids: *const Ids, doc: usize) IdKey {
        return switch (ids.*) {
            .integer => |*list| .{ .integer = list.items[doc] },
            .text => |*t| .{ .text = t.at(doc) },
        };
    }

    /// Documents by the id they hold, for a map keyed by document.
    const ByDoc = struct {
        ids: *const Ids,

        pub fn hash(c: ByDoc, doc: u32) u64 {
            return ById.hash(.{ .ids = c.ids }, c.ids.at(doc));
        }

        pub fn eql(c: ByDoc, a: u32, b: u32) bool {
            return a == b or c.ids.at(a).eql(c.ids.at(b));
        }
    };

    /// An id sought in a map keyed by document.
    const ById = struct {
        ids: *const Ids,

        pub fn hash(_: ById, id: IdKey) u64 {
            var buffer: [8]u8 = undefined;
            return std.hash.Wyhash.hash(0, id.bytes(&buffer));
        }

        pub fn eql(c: ById, id: IdKey, doc: u32) bool {
            return id.eql(c.ids.at(doc));
        }
    };

    /// Each document, by id then by doc, behind a number the documents of
    /// one id share: each run of a number is an id's documents.
    fn sorted(ids: *const Ids, gpa: Allocator) Allocator.Error![]sorting.Key {
        const pairs = try gpa.alloc(sorting.Key, ids.len());
        errdefer gpa.free(pairs);
        switch (ids.*) {
            .integer => |*list| {
                for (pairs, list.items, 0..) |*p, id, doc| p.* = .{ id, doc };
                sorting.rising(pairs);
            },
            .text => |*t| {
                const order = try gpa.alloc(u32, pairs.len);
                defer gpa.free(order);
                for (order, 0..) |*o, doc| o.* = @intCast(doc);
                std.mem.sortUnstable(u32, order, t, Text.before);
                var rank: u64 = 0;
                for (pairs, order, 0..) |*p, doc, i| {
                    if (i > 0 and !std.mem.eql(u8, t.at(order[i - 1]), t.at(doc))) rank += 1;
                    p.* = .{ rank, doc };
                }
            },
        }
        return pairs;
    }
};

/// A term's postings and tokens being gathered.
const Term = struct {
    postings: std.ArrayList(postings.Posting) = .empty,
    /// Every token of every posting, in order; a posting's are its freq.
    tokens: std.ArrayList(positions.Token) = .empty,

    fn deinit(t: *Term, gpa: Allocator) void {
        t.postings.deinit(gpa);
        t.tokens.deinit(gpa);
    }
};

/// A field's terms, for a text field its lengths, and for one with a column
/// what goes into it: a keyword's terms by when they were met.
const Field = struct {
    places: std.StringHashMapUnmanaged(u32) = .empty,
    terms: std.ArrayList(Term) = .empty,
    lengths: std.ArrayList(u32) = .empty,
    total: u64 = 0,
    column: Gathered = .{},
};

/// What a segment's columns section holds of a field, gathered document by
/// document: its column's values, where each document's start when it may
/// have several, and which documents have one when they may have none.
pub const Gathered = struct {
    values: std.ArrayList(u64) = .empty,
    /// Of a field of several values: 0, then where each document's end.
    starts: std.ArrayList(u64) = .empty,
    /// Of a field that keeps it, a bit for each document, 64 a word.
    present: std.ArrayList(u64) = .empty,

    pub fn deinit(g: *Gathered, gpa: Allocator) void {
        g.values.deinit(gpa);
        g.starts.deinit(gpa);
        g.present.deinit(gpa);
    }

    /// Starts document `doc`, the next, of a field that may have none or
    /// several: whether it `has` a value. What it has in a column goes to
    /// `values`, then `close`.
    pub fn open(g: *Gathered, gpa: Allocator, field: Schema.Field, doc: u32, has: bool) Allocator.Error!void {
        aegis.assert.invariant(field.keepsPresence(), "a field of one value a document has it always");
        if (doc % 64 == 0) try g.present.append(gpa, 0);
        if (has) g.present.items[doc / 64] |= @as(u64, 1) << @intCast(doc % 64);
        if (field.arity == .many and g.starts.items.len == 0) try g.starts.append(gpa, 0);
    }

    /// Ends the document of a field with a column, `count` values of which
    /// went to `values`. One without a value repeats the one before it, or
    /// is 0, so its place in the column costs nothing.
    pub fn close(g: *Gathered, gpa: Allocator, field: Schema.Field, count: usize) Allocator.Error!void {
        switch (field.arity) {
            .one => aegis.assert.invariant(count == 1, "a document has a value in a field of one"),
            .optional => {
                aegis.assert.invariant(count <= 1, "a document has a value or none in an optional field");
                if (count == 0) try g.values.append(gpa, g.values.last() orelse 0);
            },
            .many => try g.starts.append(gpa, g.values.items.len),
        }
    }

    /// Drops what was gathered of document `doc`, the last.
    fn undo(g: *Gathered, field: Schema.Field, doc: u32) void {
        if (g.present.items.len > doc / 64) {
            if (doc % 64 == 0) g.present.items.len = doc / 64 else g.present.items[doc / 64] &= ~(@as(u64, 1) << @intCast(doc % 64));
        }
        const docs: usize = doc;
        if (field.arity == .many) {
            if (g.starts.items.len == 0) return;
            g.starts.items.len = @min(g.starts.items.len, docs + 1);
            g.values.items.len = @intCast(g.starts.items[g.starts.items.len - 1]);
        } else g.values.items.len = @min(g.values.items.len, docs);
    }
};

/// What adding a document to a segment can fail with: `BadToken` is a token
/// that a caller's analysis gave out of order or out of the text.
pub const AddError = error{BadToken} || Allocator.Error;

/// A segment being built.
pub const Builder = struct {
    gpa: Allocator,
    /// Holds each term's bytes once.
    arena: std.heap.ArenaAllocator,
    schema: []const Schema.Field,
    fields: []Field,
    term_buffer: []u8,
    /// Where the schema has analyses of the caller's own, what they run in.
    iterator: Analyzer.Memory,
    ids: Ids,
    docs: u32 = 0,
    /// Each id held, by the first document added with it: its documents
    /// below the value are deleted.
    deleted: Deleted = .empty,
    store: store.Writer,
    /// A document's stored values, gathered for the store, and those of its
    /// fields that may have none or several as the store holds them.
    stored: []store.Value,
    encoded: std.ArrayList(u8) = .empty,

    const Deleted = std.HashMapUnmanaged(u32, u32, Ids.ByDoc, std.hash_map.default_max_load_percentage);

    /// A builder for documents of `schema` whose ids are `id_kind`, each
    /// term cut to `term_bytes`.
    pub fn init(gpa: Allocator, schema: []const Schema.Field, id_kind: IdKind, term_bytes: u16) Allocator.Error!Builder {
        const fields = try gpa.alloc(Field, schema.len);
        errdefer gpa.free(fields);
        @memset(fields, .{});
        const term_buffer = try gpa.alloc(u8, term_bytes);
        errdefer gpa.free(term_buffer);
        const stored = try gpa.alloc(store.Value, schema.len);
        errdefer gpa.free(stored);
        const iterator = try gpa.alignedAlloc(u8, Analyzer.alignment, Schema.iteratorBytes(schema));
        errdefer gpa.free(iterator);
        return .{ .gpa = gpa, .arena = .init(gpa), .schema = schema, .fields = fields, .term_buffer = term_buffer, .iterator = iterator, .ids = .init(id_kind), .store = try .init(gpa), .stored = stored };
    }

    pub fn deinit(b: *Builder) void {
        for (b.fields) |*f| {
            for (f.terms.items) |*t| t.deinit(b.gpa);
            f.terms.deinit(b.gpa);
            f.places.deinit(b.gpa);
            f.lengths.deinit(b.gpa);
            f.column.deinit(b.gpa);
        }
        b.gpa.free(b.fields);
        b.gpa.free(b.term_buffer);
        b.gpa.free(b.iterator);
        b.ids.deinit(b.gpa);
        b.deleted.deinit(b.gpa);
        b.store.deinit();
        b.gpa.free(b.stored);
        b.encoded.deinit(b.gpa);
        b.arena.deinit();
    }

    /// Adds `doc`, which becomes the segment's next document; its doc id.
    /// One that fails leaves the builder holding nothing of `doc`.
    pub fn add(b: *Builder, doc: Document) AddError!u32 {
        aegis.assert.invariant(doc.values.len == b.schema.len, "a document has a value for each field");
        aegis.assert.invariant(b.docs < std.math.maxInt(u32), "a segment holds fewer than 2^32 documents");
        const id = b.docs;
        errdefer b.undo();
        const by_doc: Ids.ByDoc = .{ .ids = &b.ids };
        try b.deleted.ensureUnusedCapacityContext(b.gpa, 1, by_doc);
        for (b.schema, b.fields, doc.values) |schema, *field, *value| try b.gather(schema, field, id, value);
        const stored = try b.storedOf(doc.values);
        try b.ids.append(b.gpa, doc.id);
        // The store last: a block it closes is not opened again.
        try b.store.add(stored);
        const first = b.deleted.getOrPutAssumeCapacityContext(id, by_doc);
        if (!first.found_existing) first.value_ptr.* = 0;
        b.docs += 1;
        return id;
    }

    /// Gathers what document `doc` has in `field`.
    fn gather(b: *Builder, schema: Schema.Field, field: *Field, doc: u32, value: *const Value) AddError!void {
        const values = value.each();
        switch (schema.arity) {
            .one => aegis.assert.invariant(values.len == 1, "a document has a value in a field of one"),
            .optional => aegis.assert.invariant(values.len <= 1, "a document has a value or none in an optional field"),
            .many => {},
        }
        if (schema.keepsPresence()) try field.column.open(b.gpa, schema, doc, values.len > 0);
        switch (schema.kind) {
            .text => {
                var at: Start = .{};
                for (values) |v| switch (schema.analysis) {
                    inline .words, .words_and_identifiers => |_, analysis| {
                        var tokens: Pipeline.Of(analysis) = .init(v.text, b.term_buffer);
                        try b.analyze(&tokens, schema, field, doc, v.text, &at);
                    },
                    .custom => |c| {
                        var tokens: Analyzer.Tokens = .init(c, b.iterator, v.text);
                        try b.analyze(&tokens, schema, field, doc, v.text, &at);
                    },
                };
                try field.lengths.append(b.gpa, at.count);
                field.total += at.count;
            },
            .keyword => {
                for (values) |v| {
                    const term = try b.note(field, v.keyword[0..@min(v.keyword.len, b.term_buffer.len)], doc, .once);
                    if (schema.column) try field.column.values.append(b.gpa, term);
                }
                if (schema.column) try field.column.close(b.gpa, schema, values.len);
            },
            .numeric => {
                for (values) |v| try field.column.values.append(b.gpa, v.numeric);
                try field.column.close(b.gpa, schema, values.len);
            },
            .stored => {},
        }
    }

    /// The stored values among `values`, for the store; valid until the
    /// next document's.
    fn storedOf(b: *Builder, values: []const Value) Allocator.Error![]const store.Value {
        // Room first, so what is encoded stays where it is.
        var most: usize = 0;
        for (b.schema, values) |schema, *value| {
            if (!schema.stored or schema.arity == .one) continue;
            for (value.each()) |v| most += store.value_bytes + if (v.bytes()) |bytes| bytes.len else 0;
        }
        b.encoded.clearRetainingCapacity();
        try b.encoded.ensureTotalCapacity(b.gpa, most);
        var n: usize = 0;
        for (b.schema, values) |schema, *value| {
            if (!schema.stored) continue;
            b.stored[n] = if (schema.arity == .one) value.kept() else many: {
                const start = b.encoded.items.len;
                const each = value.each();
                for (each) |v| try store.append(b.gpa, &b.encoded, v.kept());
                break :many .{ .many = .{ .count = each.len, .raw = b.encoded.items[start..] } };
            };
            n += 1;
        }
        return b.stored[0..n];
    }

    /// Deletes the documents of `id` below `docs`, no fewer than an earlier
    /// call for it gave: a later delete covers the ones before it. Nothing is
    /// kept of an id no document here has.
    pub fn delete(b: *Builder, id: IdKey, docs: u32) void {
        const below = b.deleted.getPtrAdapted(id, @as(Ids.ById, .{ .ids = &b.ids })) orelse return;
        below.* = docs;
    }

    /// Each id with a document deleted, once.
    pub fn deletes(b: *const Builder) Deletes {
        return .{ .ids = &b.ids, .each = b.deleted.iterator() };
    }

    pub const Deletes = struct {
        ids: *const Ids,
        each: Deleted.Iterator,

        /// An id, whose documents below `docs` are deleted.
        pub fn next(d: *Deletes) ?struct { id: IdKey, docs: u32 } {
            while (d.each.next()) |e| {
                if (e.value_ptr.* > 0) return .{ .id = d.ids.at(e.key_ptr.*), .docs = e.value_ptr.* };
            }
            return null;
        }
    };

    /// Drops what an `add` that failed gathered of its document, the one
    /// after `docs`: all but the store, which undoes its own.
    fn undo(b: *Builder) void {
        for (b.schema, b.fields) |schema, *field| {
            for (field.terms.items) |*t| {
                const items = t.postings.items;
                if (items.len == 0 or items[items.len - 1].doc != b.docs) continue;
                if (schema.positions) t.tokens.shrinkRetainingCapacity(t.tokens.items.len - items[items.len - 1].freq);
                t.postings.shrinkRetainingCapacity(items.len - 1);
            }
            // The terms first met in the document come after every other,
            // and are the ones left with no posting.
            var kept = field.terms.items.len;
            while (kept > 0 and field.terms.items[kept - 1].postings.items.len == 0) {
                kept -= 1;
                field.terms.items[kept].deinit(b.gpa);
            }
            if (kept < field.terms.items.len) {
                var it = field.places.iterator();
                while (it.next()) |e| if (e.value_ptr.* >= kept) field.places.removeByPtr(e.key_ptr);
                field.terms.shrinkRetainingCapacity(kept);
            }
            if (field.lengths.items.len > b.docs) field.total -= field.lengths.pop().?;
            field.column.undo(schema, b.docs);
        }
        b.ids.shrink(b.docs);
    }

    /// Where a document's next text starts in its field: its first
    /// position and byte, after `count` tokens.
    const Start = struct { count: u32 = 0, position: u32 = 0, byte: u32 = 0 };

    /// Counts the tokens of `text`, which starts at `at.*`, `at` moved to
    /// where a text after it starts. A document's texts and the gaps between
    /// them are counted before it is added, so no place passes a `u32` where
    /// a token has a letter of the text of its own; a caller's analysis may
    /// give more, or number them as it likes.
    fn analyze(b: *Builder, tokens: anytype, schema: Schema.Field, field: *Field, doc: u32, text: []const u8, at: *Start) AddError!void {
        const custom = @TypeOf(tokens) == *Analyzer.Tokens;
        const start = at.*;
        while (if (custom) try tokens.next() else tokens.next()) |given| {
            var t = given;
            if (custom) {
                if (at.count == std.math.maxInt(u32) or start.position +| t.position == std.math.maxInt(u32)) return error.BadToken;
                t.term = words.cut(t.term, b.term_buffer.len);
                if (t.term.len == 0) continue;
            }
            at.count += 1;
            at.position = start.position + t.position + 1;
            const token: Occurrence = if (!schema.positions) .counted else if (schema.offsets)
                .{ .at = .{ .position = start.position + t.position, .start = start.byte + t.start, .end = start.byte + t.end } }
            else
                .{ .at = .{ .position = start.position + t.position } };
            _ = try b.note(field, t.term, doc, token);
        }
        at.position +|= text_gap;
        at.byte += @intCast(text.len + 1);
    }

    /// One occurrence of a term: counted once a document however often it
    /// comes, counted each time, or counted with where it is.
    const Occurrence = union(enum) { once, counted, at: positions.Token };

    /// Counts one occurrence of `term` in `doc`; which of the field's terms
    /// it is, as they were met. A posting's tokens are as many as it counts,
    /// even after a failure.
    fn note(b: *Builder, field: *Field, term: []const u8, doc: u32, occurrence: Occurrence) Allocator.Error!u32 {
        const slot = try field.places.getOrPut(b.gpa, term);
        if (!slot.found_existing) {
            errdefer _ = field.places.remove(term);
            slot.key_ptr.* = try b.arena.allocator().dupe(u8, term);
            slot.value_ptr.* = @intCast(field.terms.items.len);
            try field.terms.append(b.gpa, .{});
        }
        const met = slot.value_ptr.*;
        const t = &field.terms.items[met];
        if (occurrence == .at) try t.tokens.ensureUnusedCapacity(b.gpa, 1);
        const items = t.postings.items;
        if (items.len == 0 or items[items.len - 1].doc != doc) {
            try t.postings.append(b.gpa, .{ .doc = doc, .freq = 0 });
        } else if (occurrence == .once) return met;
        t.postings.items[t.postings.items.len - 1].freq += 1;
        if (occurrence == .at) t.tokens.appendAssumeCapacity(occurrence.at);
        return met;
    }

    /// The segment's file, as segment `segment`: its bytes, the caller's.
    /// The builder holds what it held, whether this fails or not.
    pub fn finish(b: *Builder, segment: u64) Allocator.Error!std.ArrayList(u8) {
        var out: std.Io.Writer.Allocating = .init(b.gpa);
        errdefer out.deinit();
        // An allocating writer fails only for memory.
        b.write(&out.writer, segment) catch return error.OutOfMemory;
        return out.toArrayList();
    }

    /// The segment's file, as segment `segment`, streamed into `out`. The
    /// builder holds what it held, whether this fails or not.
    pub fn write(b: *Builder, out: *std.Io.Writer, segment: u64) WriteError!void {
        const gpa = b.gpa;
        var stream = try files.Stream.begin(out, segment);
        var dictionary: std.ArrayList(u8) = .empty;
        defer dictionary.deinit(gpa);
        var entry: std.ArrayList(u8) = .empty;
        defer entry.deinit(gpa);
        var indexed: u32 = 0;
        for (b.fields) |f| indexed += @intFromBool(f.terms.items.len > 0);
        try terms.begin(gpa, &dictionary, indexed);
        const cols = try gpa.alloc(Gathered, b.schema.len);
        defer gpa.free(cols);
        for (b.fields, cols) |f, *c| c.* = f.column;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        for (b.schema, b.fields, cols, 0..) |schema, *field, *column, place| {
            if (field.terms.items.len == 0) continue;
            // The place each term takes, by when it was met.
            const placed = try arena.allocator().alloc(u32, if (schema.column) field.terms.items.len else 0);
            try b.writeField(schema, field, @intCast(place), &stream, &entry, &dictionary, placed);
            if (schema.column) column.values = try placesOf(arena.allocator(), schema, column, placed);
        }
        stream.end(.postings);

        // The store's blocks stay its own, to be written again.
        try b.store.close();
        try stream.write(b.store.ready());
        entry.clearRetainingCapacity();
        try b.store.appendTable(&entry);
        try stream.write(entry.items);
        stream.end(.store);

        try stream.write(dictionary.items);
        stream.end(.terms);

        const lengths = try gpa.alloc([]const u32, b.schema.len);
        defer gpa.free(lengths);
        const totals = try gpa.alloc(u64, b.schema.len);
        defer gpa.free(totals);
        for (b.fields, lengths, totals) |f, *l, *t| {
            l.* = f.lengths.items;
            t.* = f.total;
        }
        entry.clearRetainingCapacity();
        try appendLengths(gpa, &entry, b.schema, lengths, totals);
        try stream.write(entry.items);
        stream.end(.lengths);
        entry.clearRetainingCapacity();
        try appendColumns(gpa, &entry, b.schema, cols, b.docs);
        try stream.write(entry.items);
        stream.end(.columns);
        entry.clearRetainingCapacity();
        try appendIds(gpa, &entry, &b.ids);
        try stream.write(entry.items);
        stream.end(.ids);
        try stream.finish();
    }

    /// The column of a keyword as it is written: of each of its terms, the
    /// place `placed` gives it.
    fn placesOf(arena: Allocator, schema: Schema.Field, column: *const Gathered, placed: []const u32) Allocator.Error!std.ArrayList(u64) {
        var out: std.ArrayList(u64) = try .initCapacity(arena, column.values.items.len);
        // What stands for no value before the first is 0, not a term.
        var any = schema.arity != .optional;
        for (column.values.items, 0..) |met, doc| {
            any = any or column.present.items[doc / 64] & (@as(u64, 1) << @intCast(doc % 64)) != 0;
            out.appendAssumeCapacity(if (any) placed[@intCast(met)] else 0);
        }
        return out;
    }

    /// Writes the terms of `field`; the place each takes goes to `placed`,
    /// by when it was met, unless that is empty.
    fn writeField(b: *Builder, schema: Schema.Field, field: *Field, place: u32, stream: *files.Stream, entry: *std.ArrayList(u8), dictionary: *std.ArrayList(u8), placed: []u32) WriteError!void {
        const gpa = b.gpa;
        // The terms in byte order: distinct, so no order of equals to keep.
        const order = try gpa.alloc(Order, field.terms.items.len);
        defer gpa.free(order);
        var it = field.places.iterator();
        var n: usize = 0;
        while (it.next()) |e| : (n += 1) order[n] = .{ .term = e.key_ptr.*, .index = e.value_ptr.* };
        std.mem.sortUnstable(Order, order, {}, Order.lessThan);
        if (placed.len > 0) for (order, 0..) |o, at| {
            placed[o.index] = @intCast(at);
        };
        var writer: terms.FieldWriter = .init(gpa);
        defer writer.deinit();
        var slices: std.ArrayList([]const positions.Token) = .empty;
        defer slices.deinit(gpa);
        for (order) |o| {
            const t = &field.terms.items[o.index];
            slices.clearRetainingCapacity();
            if (schema.positions) {
                var at: usize = 0;
                for (t.postings.items) |p| {
                    try slices.append(gpa, t.tokens.items[at..][0..p.freq]);
                    at += p.freq;
                }
            }
            entry.clearRetainingCapacity();
            const address = try appendEntry(gpa, entry, stream.at(), schema, t.postings.items, if (schema.kind == .text) field.lengths.items else null, slices.items);
            try stream.write(entry.items);
            writer.add(o.term, address) catch |err| return rising(err);
        }
        try writer.finish(place, dictionary);
    }

    const Order = struct {
        term: []const u8,
        index: u32,

        fn lessThan(_: void, a: Order, c: Order) bool {
            return std.mem.order(u8, a.term, c.term) == .lt;
        }
    };
};

pub const WriteError = std.Io.Writer.Error || Allocator.Error;

/// Appends to `entry` a term's entry in the postings section, which starts
/// there at `at`: its postings (`postings_list`, with each document's
/// length in a text field for its impacts), then its positions when its
/// field keeps them (`tokens`, a document's per posting). Its address.
pub fn appendEntry(
    gpa: Allocator,
    entry: *std.ArrayList(u8),
    at: u64,
    schema: Schema.Field,
    postings_list: []const postings.Posting,
    lengths: ?[]const u32,
    tokens: []const []const positions.Token,
) Allocator.Error!terms.Address {
    const start = entry.items.len;
    var address: terms.Address = .{ .postings = at };
    try postings.write(gpa, entry, postings_list, lengths);
    if (schema.positions) {
        aegis.assert.invariant(tokens.len == postings_list.len, "a posting's tokens each");
        address.positions = at + (entry.items.len - start);
        try positions.write(gpa, entry, tokens, schema.offsets);
    }
    return address;
}

/// Appends the lengths section: per text field of `schema`, `totals` and
/// each document's of `lengths`, by place.
pub fn appendLengths(gpa: Allocator, out: *std.ArrayList(u8), schema: []const Schema.Field, lengths: []const []const u32, totals: []const u64) Allocator.Error!void {
    var text: u32 = 0;
    for (schema) |s| text += @intFromBool(s.kind == .text);
    try varint.append(gpa, out, text);
    for (schema, lengths, totals, 0..) |s, each, total, place| {
        if (s.kind != .text) continue;
        try varint.append(gpa, out, place);
        try appendInt(gpa, out, u64, total);
        for (each) |l| try appendInt(gpa, out, u32, l);
    }
}

/// Appends the columns section of `docs` documents: per field of `schema`
/// with a column, what `gathered` holds of it, by place, then per field
/// that keeps it, which documents have a value.
pub fn appendColumns(gpa: Allocator, out: *std.ArrayList(u8), schema: []const Schema.Field, gathered: []const Gathered, docs: u32) Allocator.Error!void {
    var column: std.ArrayList(u8) = .empty;
    defer column.deinit(gpa);
    var numeric: u32 = 0;
    for (schema) |s| numeric += @intFromBool(s.hasColumn());
    try varint.append(gpa, out, numeric);
    for (schema, gathered, 0..) |s, g, place| {
        if (!s.hasColumn()) continue;
        try varint.append(gpa, out, place);
        // With no document, nothing was started: the last ends at 0.
        if (s.arity == .many) try appendColumn(gpa, out, &column, if (g.starts.items.len == 0) &.{0} else g.starts.items);
        try appendColumn(gpa, out, &column, g.values.items);
    }
    for (schema, gathered) |s, g| {
        if (!s.keepsPresence()) continue;
        const set: bitmap.Bitmap = .{ .docs = docs, .words = g.present.items };
        set.write(try out.addManyAsSlice(gpa, bitmap.bytesFor(docs)));
    }
}

/// Appends the length of the column of `values` and the column, built in
/// `scratch`.
fn appendColumn(gpa: Allocator, out: *std.ArrayList(u8), scratch: *std.ArrayList(u8), values: []const u64) Allocator.Error!void {
    scratch.clearRetainingCapacity();
    try columns.write(gpa, scratch, values);
    try varint.append(gpa, out, scratch.items.len);
    try out.appendSlice(gpa, scratch.items);
}

/// Appends the ids section of the documents whose ids are `ids`.
pub fn appendIds(gpa: Allocator, out: *std.ArrayList(u8), ids: *const Ids) Allocator.Error!void {
    try varint.append(gpa, out, ids.len());
    try out.append(gpa, @backingInt(std.meta.activeTag(ids.*)));
    switch (ids.*) {
        .integer => |*list| for (list.items) |id| try appendInt(gpa, out, u64, id),
        .text => |*t| {
            try appendInt(gpa, out, u64, 0);
            for (t.ends.items) |end| try appendInt(gpa, out, u64, end);
            try out.appendSlice(gpa, t.bytes.items);
        },
    }
    const pairs = try ids.sorted(gpa);
    defer gpa.free(pairs);
    // Each document added after another with its id, and that one, by doc.
    var earlier: std.ArrayList(sorting.Key) = .empty;
    defer earlier.deinit(gpa);
    var later: usize = 1;
    while (later < pairs.len) : (later += 1) {
        const one = pairs[later - 1];
        const two = pairs[later];
        if (one[0] == two[0]) try earlier.append(gpa, .{ two[1], one[1] });
    }
    sorting.rising(earlier.items);
    try varint.append(gpa, out, earlier.items.len);
    for (earlier.items) |e| {
        try appendInt(gpa, out, u32, @intCast(e[0]));
        try appendInt(gpa, out, u32, @intCast(e[1]));
    }
    // Each id to its last document: the last of each run.
    var map: fst.Builder = .init(gpa);
    defer map.deinit();
    for (pairs, 0..) |p, i| {
        if (i + 1 < pairs.len and pairs[i + 1][0] == p[0]) continue;
        var key: [8]u8 = undefined;
        map.add(ids.at(@intCast(p[1])).bytes(&key), p[1]) catch |err| return rising(err);
    }
    // `finish` writes into a list of its own, which it clears first.
    var keys: std.ArrayList(u8) = .empty;
    defer keys.deinit(gpa);
    try map.finish(&keys);
    try out.appendSlice(gpa, keys.items);
}

/// An FST add's error where the keys are distinct and sorted by
/// construction: only running out of memory.
pub fn rising(err: fst.Builder.AddError) Allocator.Error {
    return switch (err) {
        error.NotRising => aegis.assert.never("a field's terms and a segment's ids are added distinct and sorted"),
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn appendInt(gpa: Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) Allocator.Error!void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try out.appendSlice(gpa, &bytes);
}
