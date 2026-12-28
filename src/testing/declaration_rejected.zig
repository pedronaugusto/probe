//! Compile-error fixtures: a declaration that cannot work, a chain of parts
//! that are none, and a clause that its field cannot take. What each case is
//! refused with is in build.zig.
const std = @import("std");
const probe = @import("probe");
const options = @import("rejection_options");

const a = probe.analysis;
const Chain = a.Chain;

/// How many fields a document has whose fields are declared as `spec`.
fn fieldsOf(comptime spec: anytype) usize {
    const Doc = struct {
        id: u64,
        n: u64,
        name: []const u8,
        small: u32,
        pub const probe = .{ .id = .id, .fields = spec };
    };
    return comptime probe.Schema.Of(Doc).all.len;
}

const Page = struct {
    id: u64,
    n: u64,
    name: []const u8,
    url: []const u8,
    pub const probe = .{ .id = .id, .fields = .{
        .n = .{ .numeric = .{} },
        .name = .{ .keyword = .{} },
        .url = .{ .stored = .{} },
    } };
};
const Pages = probe.Index(Page);

/// A tokenizer that gives nothing, named `name`.
fn Empty(comptime name: []const u8) type {
    return struct {
        pub const identity: []const u8 = name;

        pub fn init(_: []const u8) @This() {
            return .{};
        }

        pub fn next(_: *@This()) ?a.Token {
            return null;
        }
    };
}

const Unnamed = struct {
    pub fn map(term: []const u8, _: []u8) []const u8 {
        return term;
    }
};

const Neither = struct {
    pub const identity = "neither";
};

const Both = struct {
    pub const identity = "both";
    pub const map = Unnamed.map;
    pub const Over = a.Identifiers.Over;
};

const Wide = struct {
    pub const identity = "wide";
    given: bool align(32) = false,

    pub fn init(_: []const u8) Wide {
        return .{};
    }

    pub fn next(_: *Wide) ?a.Token {
        return null;
    }
};

fn clauseOf(comptime case: usize) !void {
    var b: Pages.Query.Builder = .init(std.heap.page_allocator);
    defer b.deinit();
    switch (case) {
        20 => {
            var q = try b.build(b.all());
            defer q.deinit();
            _ = try q.snippets(std.heap.page_allocator, .name, "", .{});
        },
        21 => _ = b.range(.name, null, null),
        22 => _ = b.has(.url),
        23 => _ = try b.adjust(b.all(), .name, .value, 1),
        24 => _ = try b.term(.n, "1"),
        25 => _ = try b.term(.url, "a"),
        else => comptime unreachable,
    }
}

export fn rejected() usize {
    return switch (options.case) {
        0 => fieldsOf(.{ .n = .{ .numeric = .{ .column = true } } }),
        1 => fieldsOf(.{ .name = .{ .stored = .{ .stored = true } } }),
        2 => fieldsOf(.{ .name = .{ .keyword = .{ .positions = true } } }),
        3 => fieldsOf(.{ .name = .{ .keyword = .{}, .stored = .{} } }),
        4 => fieldsOf(.{ .n = .{ .text = .{} } }),
        5 => fieldsOf(.{ .name = .{ .numeric = .{} } }),
        6 => fieldsOf(.{ .small = .{ .stored = .{} } }),
        7 => fieldsOf(.{ .name = .{ .text = .{ .analysis = Neither } } }),
        8 => Chain(.{}).name.len,
        9 => Chain(.{ a.Words, 3 }).name.len,
        10 => Chain(.{ a.Words, Unnamed }).name.len,
        11 => Chain(.{Empty("")}).name.len,
        12 => Chain(.{Empty("one, two")}).name.len,
        13 => Chain(.{a.Casefold}).name.len,
        14 => Chain(.{ a.Words, Both }).name.len,
        15 => Chain(.{ a.Words, Neither }).name.len,
        16 => Chain(.{Empty(&@as([1024]u8, @splat('x')))}).name.len,
        17 => Chain(.{Wide}).custom.bytes,
        18 => a.Synonyms(&.{ &.{ "tv", "television" }, &.{ "telly", "tv" } }).identity.len,
        19 => a.Ngrams(0, 2).identity.len,
        else => {
            clauseOf(options.case) catch return 1;
            return 0;
        },
    };
}
