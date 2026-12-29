//! The README's usage, run with the tests.
const std = @import("std");
const probe = @import("probe");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(io, "probe-usage");
    // A directory left behind is named, not fatal: the example has run.
    defer cwd.deleteTree(io, "probe-usage") catch |err| std.log.warn("probe-usage left behind: {t}", .{err});
    const dir = try cwd.createDirPathOpen(io, "probe-usage", .{ .open_options = .{ .iterate = true } });
    defer dir.close(io);
    // --- README:usage ---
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
    // --- README:usage ---
    try folded(gpa, io);
}

/// A field whose words are found without their case or accents.
fn folded(gpa: std.mem.Allocator, io: std.Io) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(io, "probe-folded");
    defer cwd.deleteTree(io, "probe-folded") catch |err| std.log.warn("probe-folded left behind: {t}", .{err});
    const dir = try cwd.createDirPathOpen(io, "probe-folded", .{ .open_options = .{ .iterate = true } });
    defer dir.close(io);
    // --- README:analysis ---
    const Chain = probe.analysis.Chain;
    const Folded = Chain(.{ probe.analysis.Words, probe.analysis.Casefold, probe.analysis.Accents });
    // In the declaration: .body = .{ .text = .{ .analysis = Folded } }
    // --- README:analysis ---
    const Note = struct {
        number: u64,
        body: []const u8,
        pub const probe = .{
            .id = .number,
            .fields = .{ .body = .{ .text = .{ .analysis = Folded } } },
        };
    };
    const Index = probe.Index(Note);
    const w = try Index.openWriter(gpa, io, dir, .{});
    defer w.deinit(io);
    try w.add(io, .{ .number = 1, .body = "Été à la plage" });
    _ = try w.commit(io);
    const r = try Index.openReader(gpa, io, dir, .{});
    defer r.deinit();
    var q = try Index.Query.parse(gpa, "body:ete", .{});
    defer q.deinit();
    var hits = try r.search(io, &q, .{});
    defer hits.deinit();
    std.debug.assert(hits.hits.len == 1);
}
