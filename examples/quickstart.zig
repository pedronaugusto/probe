//! Notes indexed on disk, and found by a phrase.
// --- README:quickstart ---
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
// --- README:quickstart ---
