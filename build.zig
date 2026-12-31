const std = @import("std");
const airlock_build = @import("airlock");

/// What a project that depends on probe builds: the `probe` module, on
/// aegis, xenoglyph, warp, strand, airlock and spectra. The tests, checks and gate are `dev`'s.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = b.addModule("probe", .{ .root_source_file = b.path("src/probe.zig"), .target = target, .optimize = optimize });
    addSourceImports(b, module, target, optimize);
}

/// What probe's sources import: aegis, xenoglyph, warp, strand, airlock and spectra.
fn addSourceImports(p: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) void {
    inline for (.{ "aegis", "xenoglyph", "warp", "strand", "airlock", "spectra" }) |name| {
        module.addImport(name, p.dependency(name, .{ .target = target, .optimize = optimize }).module(name));
    }
}

/// probe's development: its tests and checks under preflight's gate. Run through bay.
pub fn dev(b: *std.Build, tools: type) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Select tests by name");
    const package = b.dependency("probe", .{ .target = target, .optimize = optimize });
    const p = package.builder;
    const filters = if (test_filter) |filter| &.{filter} else &.{};
    const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = optimize });
    const test_module = b.createModule(.{
        .root_source_file = p.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "shakedown", .module = shakedown.module("shakedown") }},
    });
    addSourceImports(p, test_module, target, optimize);
    // airlock's seam on shakedown, for the crash tests.
    test_module.addImport("airlock.testing", airlock_build.testing(p.dependency("airlock", .{ .target = target, .optimize = optimize }), shakedown.module("shakedown")));
    const tests = b.addTest(.{ .name = "probe-tests", .filters = filters, .root_module = test_module });
    const check = b.step("check", "Compile the tests without running them");
    const test_step = b.step("test", "Run the tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    check.dependOn(&tests.step);
    b.getInstallStep().dependOn(&tests.step);
    // A declaration that cannot work does not compile, and says why.
    if (test_filter == null or std.mem.find(u8, "declaration", test_filter.?) != null) {
        for (declaration_rejections, 0..) |message, case| {
            const rejection_options = b.addOptions();
            rejection_options.addOption(usize, "case", case);
            const rejected = b.addObject(.{
                .name = b.fmt("declaration-rejected-{d}", .{case}),
                .root_module = b.createModule(.{
                    .root_source_file = p.path("src/testing/declaration_rejected.zig"),
                    .target = target,
                    .optimize = optimize,
                    .imports = &.{.{ .name = "probe", .module = package.module("probe") }},
                }),
            });
            rejected.root_module.addOptions("rejection_options", rejection_options);
            rejected.expect_errors = .{ .contains = message };
            test_step.dependOn(&rejected.step);
            check.dependOn(&rejected.step);
        }
    }
    // The README's usage, run with the tests.
    const example = b.addExecutable(.{ .name = "usage", .root_module = b.createModule(.{
        .root_source_file = p.path("examples/usage.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "probe", .module = package.module("probe") }},
    }) });
    const examples = b.step("examples", "Build and run the examples");
    examples.dependOn(&b.addRunArtifact(example).step);
    test_step.dependOn(examples);
    check.dependOn(&example.step);
    const quickstart = b.addExecutable(.{
        .name = "quickstart",
        .root_module = b.createModule(.{ .root_source_file = p.path("examples/quickstart.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "probe", .module = package.module("probe") }} }),
    });
    const run_quickstart = b.addRunArtifact(quickstart);
    run_quickstart.setCwd(b.tmpPath());
    run_quickstart.expectStdOutEqual("note 1\n");
    examples.dependOn(&run_quickstart.step);
    check.dependOn(&quickstart.step);
    addStemmers(b, p, tools.preflight.toolTarget(b).query, test_step, check, filters);
    // A project that depends on probe by path, with its dependencies and
    // nothing else to fetch: the build a consumer gets.
    tools.preflight.addConsumerCheck(b, p, .{
        .package = "probe",
        .program = p.path("ci/consumer.zig"),
    });
    // The release tier runs every property under Zig's fuzzer (each shakedown
    // property is a fuzz target) and the suite with safety on.
    tools.preflight.addCi(b, p, .{
        .tests = test_step,
        .hardened = .{ .fuzz_step = "test", .tsan_step = "test" },
    });
}

/// The stemmers' tables are written from Snowball's sources in tools/snowball/algorithms. The
/// writer runs on the build host, for its baseline CPU: in CI a binary built on one runner runs on
/// another.
fn addStemmers(b: *std.Build, p: *std.Build, tool: std.Target.Query, test_step: *std.Build.Step, check: *std.Build.Step, filters: []const []const u8) void {
    var baseline = tool;
    baseline.cpu_model = .baseline;
    const host = b.resolveTargetQuery(baseline);
    const options: std.Build.Module.CreateOptions = .{ .target = host, .optimize = .safe };
    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "aegis", .module = p.dependency("aegis", .{ .target = host, .optimize = .safe }).module("aegis") },
        .{ .name = "Program", .module = moduleOf(b, p, "src/analysis/snowball/Program.zig", options, &.{}) },
    };
    const writer = b.addExecutable(.{ .name = "stemmers", .root_module = moduleOf(b, p, "tools/stemmers.zig", options, imports) });
    const sources_and_tables: []const []const u8 = &.{ "tools/snowball/algorithms", "src/analysis/snowball/programs.zig" };
    const write = b.addRunArtifact(writer);
    write.setCwd(p.path("."));
    write.addArgs(sources_and_tables);
    write.has_side_effects = true;
    b.step("stemmers", "Write src/analysis/snowball/programs.zig from tools/snowball/algorithms").dependOn(&write.step);
    const compare = b.addRunArtifact(writer);
    compare.setCwd(p.path("."));
    compare.addArgs(sources_and_tables);
    compare.addArg("--check");
    compare.has_side_effects = true;
    const check_stemmers = b.step("check-stemmers", "Fail unless src/analysis/snowball/programs.zig is what the writer writes");
    check_stemmers.dependOn(&compare.step);
    test_step.dependOn(check_stemmers);
    const tests = b.addTest(.{ .name = "probe-stemmers-tests", .filters = filters, .root_module = moduleOf(b, p, "tools/stemmers_test.zig", options, imports) });
    test_step.dependOn(&b.addRunArtifact(tests).step);
    check.dependOn(&writer.step);
    check.dependOn(&tests.step);
}

fn moduleOf(b: *std.Build, p: *std.Build, source: []const u8, given: std.Build.Module.CreateOptions, imports: []const std.Build.Module.Import) *std.Build.Module {
    var options = given;
    options.root_source_file = p.path(source);
    options.imports = imports;
    return b.createModule(options);
}

/// What each case of src/testing/declaration_rejected.zig is refused with.
const declaration_rejections = [_][]const u8{
    // A field's declaration.
    ".column is a keyword field's option, and `n` is numeric",
    "the field `name` is only stored, and has no option .stored",
    ".positions is a text field's option, and `name` is keyword",
    "the field `name` is one of .text, .keyword, .numeric or .stored",
    "the text field `n` is a []const u8, a ?[]const u8 or a []const []const u8",
    "the numeric field `name` is a u64, an i64, an f64, a bool or an aegis scalar of either integer, or a ? or a []const of one",
    "the stored field `small` is a []const u8, a u64, an i64, an f64, a bool or an aegis scalar of either integer, or a ? or a []const of one",
    "the field `name` has an analysis that is .words, .words_and_identifiers or a probe.analysis.Chain, and declaration_rejected.Neither is none",
    // A chain's parts.
    "an analysis has a tokenizer",
    "a part of an analysis is a type",
    "declaration_rejected.Unnamed has no `pub const identity`",
    " is empty",
    " is of printable ASCII, with no comma, quote, backslash or parenthesis",
    " has no `init` and `next`",
    "declaration_rejected.Both has both",
    "declaration_rejected.Neither has neither",
    "the identities of an analysis take more than 1024 bytes together",
    "a part of chain(wide) is aligned to more than 16 bytes",
    "the synonym \"tv\" is given twice",
    "an n-gram has at least one letter, and `min` is at most `max`",
    // A clause on a field that cannot take it.
    "a snippet is of a text field, and `name` is not",
    "a range is of a numeric field, and `name` is not",
    "`url` is only stored, and is not searched",
    "a score is adjusted by a numeric field, and `name` is not",
    "`n` is numeric: a range names its values",
    "`url` is only stored, and is not searched",
};
