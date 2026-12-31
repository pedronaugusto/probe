//! A document type's fields as probe indexes them, read at compile time
//! from the type's `pub const probe` declaration:
//!
//!     pub const probe = .{
//!         .id = .seq,
//!         .fields = .{
//!             .at = .{ .numeric = .{} },
//!             .level = .{ .keyword = .{ .stored = true } },
//!             .message = .{ .text = .{ .positions = true, .offsets = true, .analysis = .words_and_identifiers } },
//!         },
//!     };
//!
//! `id` names the field holding the document's id: a `u64`, an aegis id of
//! `u64`, or a text, any `[]const u8`, held whole however long. To search by
//! a text id, declare its field a keyword too. Each field is a field of the
//! type: `text` and `keyword` of `[]const u8`, `numeric` of `u64`, `i64`,
//! `f64`, `bool` or an aegis scalar of either integer (an instant, a count,
//! an id). A field that is `stored` and nothing else, of any of these types,
//! comes back with its document and is never searched:
//! `.url = .{ .stored = .{} }`. A field of any of these may be a `?T`, whose
//! document may have no value there, or a `[]const T`, of any number of
//! them; of texts, `[]const []const u8`. A keyword that hits are sorted by
//! says `.column = true`, and costs a column beside its terms. A text field may set its BM25 parameters,
//! `.bm25 = .{ .k1 = 1.2, .b = 0.75 }` (those by default): they are read
//! when a query is scored and never stored, so changing them changes
//! scores and never makes an index `SchemaMismatch`. Its `.analysis` is one
//! of the two named, or an analysis of the caller's own, a type made by
//! `probe.analysis.Chain`: `.analysis = Folded`. A declaration that cannot
//! work does not compile, and says why.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const IdKind = @import("ids.zig").Kind;
const Analyzer = @import("Analyzer.zig");

/// How a field is indexed.
pub const Kind = enum {
    /// Analyzed into terms, each with its frequency and, when asked, its
    /// positions and byte offsets.
    text,
    /// One exact term, the field's bytes as they are.
    keyword,
    /// A column value, for ranges and sorting.
    numeric,
    /// Kept with its document and given back with it, not searched.
    stored,
};

/// What a field's values are, as a segment holds them.
pub const ValueKind = enum {
    /// A text's or a keyword's bytes.
    bytes,
    /// A `u64`, or an aegis scalar of one.
    unsigned,
    /// An `i64`, or an aegis scalar of one.
    signed,
    /// An `f64`.
    float,
    /// A `bool`.
    boolean,
};

/// How many values a document has in a field, as its Zig type says.
pub const Arity = enum {
    /// Always one: a `T`.
    one,
    /// One or none: a `?T`.
    optional,
    /// Any number, none among them: a `[]const T`.
    many,
};

/// How a text field is cut into terms.
pub const Analysis = union(enum) {
    /// Unicode words (UAX #29), case-folded.
    words,
    /// Words, and each identifier's parts as well: `parseSpan` is also
    /// `parse` and `span`.
    words_and_identifiers,
    /// The caller's own: in a declaration, a type `probe.analysis.Chain`
    /// makes.
    custom: *const Analyzer.Custom,

    /// What an index records of it.
    pub fn name(a: Analysis) []const u8 {
        return switch (a) {
            .custom => |c| c.name,
            else => @tagName(a),
        };
    }
};

/// A text field's BM25 parameters, read when a query is scored.
pub const Bm25 = struct {
    /// How fast a term's weight saturates with its frequency; at least 0.
    k1: f32 = 1.2,
    /// How much a document's length against the average lowers it; 0 to 1.
    b: f32 = 0.75,
};

/// One field as declared.
pub const Field = struct {
    name: []const u8,
    kind: Kind,
    positions: bool = false,
    offsets: bool = false,
    analysis: Analysis = .words,
    stored: bool = false,
    /// Of a keyword: whether it is kept as a column too, to sort by.
    column: bool = false,
    /// `bytes` for a text and a keyword, a number (`columnValue`) for a
    /// numeric field, either for one that is only stored.
    value: ValueKind = .bytes,
    arity: Arity = .one,
    /// Never stored: an index is opened with any.
    bm25: Bm25 = .{},

    /// Whether the field has terms, so a word finds it.
    pub fn hasTerms(f: Field) bool {
        return f.kind == .text or f.kind == .keyword;
    }

    /// Whether a regex term's literals are folded as the field folds its
    /// terms: probe knows how for the analyses it names alone.
    pub fn foldsPatterns(f: Field) bool {
        return f.kind == .text and f.analysis != .custom;
    }

    /// Whether the field has a column: a numeric field's values, or the
    /// places of a keyword's terms in its segment's dictionary. What has one
    /// can be sorted by.
    pub fn hasColumn(f: Field) bool {
        return f.kind == .numeric or f.column;
    }

    /// Whether a segment keeps which documents have a value in the field:
    /// it is searched, and a document may have none.
    pub fn keepsPresence(f: Field) bool {
        return f.kind != .stored and f.arity != .one;
    }
};

/// The most memory an iterator of an analysis of the caller's own takes
/// among `fields`; 0 when they have none.
pub fn iteratorBytes(fields: []const Field) usize {
    var most: usize = 0;
    for (fields) |f| switch (f.analysis) {
        .custom => |c| most = @max(most, c.bytes),
        .words, .words_and_identifiers => {},
    };
    return most;
}

/// The schema `Doc` declares.
pub fn Of(comptime Doc: type) type {
    if (!@hasDecl(Doc, "probe")) @compileError("probe: " ++ @typeName(Doc) ++ " declares no `pub const probe = .{ .id = ..., .fields = .{ ... } }`");
    const declared = Doc.probe;
    if (!@hasField(@TypeOf(declared), "id") or !@hasField(@TypeOf(declared), "fields")) @compileError("probe: " ++ @typeName(Doc) ++ ".probe names an `id` and its `fields`");
    const id_name = @tagName(declared.id);
    if (!@hasField(Doc, id_name)) @compileError("probe: the id `" ++ id_name ++ "` is not a field of " ++ @typeName(Doc));
    const IdField = @FieldType(Doc, id_name);
    if (IdField != []const u8 and ColumnRepr(IdField) != u64) @compileError("probe: the id `" ++ id_name ++ "` is a u64, an aegis id of u64 or a []const u8");
    const entries = @typeInfo(@TypeOf(declared.fields)).@"struct".field_names;
    if (entries.len == 0) @compileError("probe: " ++ @typeName(Doc) ++ " declares no field");
    comptime var list: [entries.len]Field = undefined;
    inline for (entries, 0..) |entry, i| list[i] = fieldOf(Doc, entry, @field(declared.fields, entry));
    const fields = list;
    return struct {
        pub const id_field = id_name;
        pub const id_kind: IdKind = if (IdField == []const u8) .text else .integer;
        pub const all: []const Field = &fields;

        /// The place of field `name` in `all`.
        pub fn indexOf(comptime name: []const u8) usize {
            inline for (fields, 0..) |f, i| if (comptime std.mem.eql(u8, f.name, name)) return i;
            @compileError("probe: no field \"" ++ name ++ "\" is declared on " ++ @typeName(Doc));
        }
    };
}

fn fieldOf(comptime Doc: type, comptime name: []const u8, comptime spec: anytype) Field {
    if (!@hasField(Doc, name)) @compileError("probe: the field `" ++ name ++ "` is not a field of " ++ @typeName(Doc));
    const kinds = @typeInfo(@TypeOf(spec)).@"struct".field_names;
    if (kinds.len != 1) @compileError("probe: the field `" ++ name ++ "` is one of .text, .keyword, .numeric or .stored");
    const kind = std.meta.stringToEnum(Kind, kinds[0]) orelse @compileError("probe: the field `" ++ name ++ "` is one of .text, .keyword, .numeric or .stored, not ." ++ kinds[0]);
    const options = @field(spec, kinds[0]);
    const T = @FieldType(Doc, name);
    const value_kind = valueKind(ElementOf(T));
    switch (kind) {
        .text, .keyword => if (value_kind != .bytes) @compileError("probe: the " ++ @tagName(kind) ++ " field `" ++ name ++ "` is a []const u8, a ?[]const u8 or a []const []const u8"),
        .numeric => if (value_kind == null or value_kind == .bytes) @compileError("probe: the numeric field `" ++ name ++ "` is a u64, an i64, an f64, a bool or an aegis scalar of either integer, or a ? or a []const of one"),
        .stored => if (value_kind == null) @compileError("probe: the stored field `" ++ name ++ "` is a []const u8, a u64, an i64, an f64, a bool or an aegis scalar of either integer, or a ? or a []const of one"),
    }
    var field: Field = .{ .name = name, .kind = kind, .value = value_kind.?, .arity = arityOf(T), .stored = kind == .stored };
    inline for (@typeInfo(@TypeOf(options)).@"struct".field_names) |option| {
        const value = @field(options, option);
        if (kind == .stored) {
            @compileError("probe: the field `" ++ name ++ "` is only stored, and has no option ." ++ option);
        } else if (comptime std.mem.eql(u8, option, "stored")) {
            field.stored = value;
        } else if (comptime std.mem.eql(u8, option, "column")) {
            if (kind != .keyword) @compileError("probe: .column is a keyword field's option, and `" ++ name ++ "` is " ++ @tagName(kind));
            field.column = value;
        } else if (kind != .text) {
            @compileError("probe: ." ++ option ++ " is a text field's option, and `" ++ name ++ "` is " ++ @tagName(kind));
        } else if (comptime std.mem.eql(u8, option, "positions")) {
            field.positions = value;
        } else if (comptime std.mem.eql(u8, option, "offsets")) {
            field.offsets = value;
        } else if (comptime std.mem.eql(u8, option, "analysis")) {
            field.analysis = if (@TypeOf(value) != type) value else if (@hasDecl(value, "custom") and @TypeOf(value.custom) == Analyzer.Custom)
                .{ .custom = &value.custom }
            else
                @compileError("probe: the field `" ++ name ++ "` has an analysis that is .words, .words_and_identifiers or a probe.analysis.Chain, and " ++ @typeName(value) ++ " is none");
        } else if (comptime std.mem.eql(u8, option, "bm25")) {
            // A declaration's literal has a type of its own: read it field
            // by field, so `.{ .k1 = 0.9 }` keeps `b`'s default.
            inline for (@typeInfo(@TypeOf(value)).@"struct".field_names) |param| {
                if (comptime std.mem.eql(u8, param, "k1")) {
                    field.bm25.k1 = @field(value, param);
                } else if (comptime std.mem.eql(u8, param, "b")) {
                    field.bm25.b = @field(value, param);
                } else @compileError("probe: the field `" ++ name ++ "` has a .bm25 of .k1 and .b, not ." ++ param);
            }
            if (!(std.math.isFinite(field.bm25.k1) and field.bm25.k1 >= 0)) @compileError("probe: the field `" ++ name ++ "` has a .bm25 k1 that is finite and at least 0");
            if (!(field.bm25.b >= 0 and field.bm25.b <= 1)) @compileError("probe: the field `" ++ name ++ "` has a .bm25 b from 0 to 1");
        } else @compileError("probe: the field `" ++ name ++ "` has no option ." ++ option);
    }
    if (field.offsets and !field.positions) @compileError("probe: the field `" ++ name ++ "` keeps offsets only with its positions");
    return field;
}

/// How many values a field of `T` has.
fn arityOf(comptime T: type) Arity {
    if (T == ElementOf(T)) return .one;
    return if (@typeInfo(T) == .optional) .optional else .many;
}

/// The type of one value of a field of `T`: what a `?` or a slice is of, or
/// `T` itself. A `[]const u8` is one text.
pub fn ElementOf(comptime T: type) type {
    if (T == []const u8) return T;
    return switch (@typeInfo(T)) {
        .optional => |o| o.child,
        .pointer => |p| if (T == []const p.child) p.child else T,
        else => T,
    };
}

/// What a value of `T` is held as, or null when no field is of `T`.
fn valueKind(comptime T: type) ?ValueKind {
    if (T == []const u8) return .bytes;
    return switch (ColumnRepr(T)) {
        u64 => .unsigned,
        i64 => .signed,
        f64 => .float,
        bool => .boolean,
        else => null,
    };
}

/// The number a column holds a value of `T` as: `u64`, `i64`, `f64` or
/// `bool`, or void when `T` is none of them nor an aegis scalar of either
/// integer.
pub fn ColumnRepr(comptime T: type) type {
    if (T == u64 or T == i64 or T == f64 or T == bool) return T;
    const container = switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union" => true,
        else => false,
    };
    if (container and @hasDecl(T, "aegis_scalar")) {
        const R = T.aegis_scalar.representation;
        if (R == u64 or R == i64) return R;
    }
    return void;
}

const sign_bit: u64 = 1 << 63;

/// A numeric value as its column's `u64`, keeping its order: an unsigned
/// value as it is, a signed one with its sign bit flipped, a `bool` as 0 or
/// 1, and a float with its sign bit flipped when it is positive and every bit
/// when it is negative, so -0 is just below 0, and a NaN below or above every
/// number by its sign.
pub fn columnValue(value: anytype) u64 {
    const T = @TypeOf(value);
    const raw = if (comptime ColumnRepr(T) == T) value else value.raw();
    return switch (@TypeOf(raw)) {
        u64 => raw,
        i64 => @as(u64, @bitCast(raw)) ^ sign_bit,
        f64 => float: {
            const bits: u64 = @bitCast(raw);
            break :float if (bits & sign_bit != 0) ~bits else bits ^ sign_bit;
        },
        bool => @intFromBool(raw),
        else => comptime unreachable,
    };
}

/// The `T` whose column value is `v`, `columnValue`'s inverse; `Corrupt`
/// when there is none.
pub fn fromColumn(comptime T: type, v: u64) error{Corrupt}!T {
    const R = ColumnRepr(T);
    const raw: R = switch (R) {
        u64 => v,
        i64 => @bitCast(v ^ sign_bit),
        f64 => @bitCast(if (v & sign_bit != 0) v ^ sign_bit else ~v),
        bool => switch (v) {
            0 => false,
            1 => true,
            else => return error.Corrupt,
        },
        else => comptime unreachable,
    };
    if (T == R) return raw;
    const made = T.fromRaw(raw);
    return if (@typeInfo(@TypeOf(made)) == .error_union) made catch error.Corrupt else made;
}

/// The column value that stands for `v` where numbers are told apart, `v` of a
/// field of `kind`: the zeros are one number, and so is every NaN.
pub fn sameNumber(kind: ValueKind, v: u64) u64 {
    if (kind != .float) return v;
    const numbers: Bounds = .open(kind);
    if (v < numbers.min or v > numbers.max) return columnValue(std.math.nan(f64));
    return if (v == columnValue(@as(f64, -0.0))) columnValue(@as(f64, 0.0)) else v;
}

/// Column values, both included.
pub const Bounds = struct {
    min: u64,
    max: u64,

    /// Every number of a field of `kind`: a NaN is none.
    pub fn open(kind: ValueKind) Bounds {
        return switch (kind) {
            .float => .{ .min = columnValue(-std.math.inf(f64)), .max = columnValue(std.math.inf(f64)) },
            else => .{ .min = 0, .max = std.math.maxInt(u64) },
        };
    }

    /// From `min` to `max`, null for no bound; null when either is a NaN,
    /// which no value is beside. A zero takes the zero of the other sign.
    pub fn of(comptime T: type, min: ?T, max: ?T) ?Bounds {
        const R = ColumnRepr(T);
        var out: Bounds = .open(comptime valueKind(R).?);
        if (R == f64) {
            if (min) |v| {
                if (std.math.isNan(v)) return null;
                out.min = columnValue(if (v == 0) @as(f64, -0.0) else v);
            }
            if (max) |v| {
                if (std.math.isNan(v)) return null;
                out.max = columnValue(if (v == 0) @as(f64, 0.0) else v);
            }
            return out;
        }
        if (min) |v| out.min = columnValue(v);
        if (max) |v| out.max = columnValue(v);
        return out;
    }
};
