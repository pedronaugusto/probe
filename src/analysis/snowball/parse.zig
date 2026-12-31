//! Reads a stemmer's source, in Snowball, into its tables (`Program.zig`).
//! It knows what the languages of `Stem.zig` use and refuses the rest. The
//! language is described at snowballstem.org/compiler/snowman.html.
//!
//! This file is internal. `probe.zig` is the package.
const std = @import("std");
const Program = @import("Program.zig");

const Index = Program.Index;
const Node = Program.Node;
const Text = Program.Text;
const none = Program.none;

/// Why a source does not read.
pub const Error = error{
    /// It is no Snowball, or a part of it no language here uses.
    Syntax,
    /// A name that is not declared, or not of that kind.
    UnknownName,
    /// More of something than `Program` has room for.
    TooLarge,
};

/// Reads `source` into `out`, which is one with the source and nothing else.
pub fn parse(out: *Program) Error!void {
    var parser: Parser = .{ .out = out };
    try parser.advance();
    try parser.program(false, .end);
    if (out.main == none) return error.Syntax;
    for (out.routines[0..out.routine_count]) |routine| if (routine == none) return error.UnknownName;
}

const Kind = enum {
    end,
    name,
    number,
    string,
    open,
    close,
    slice_from,
    slice_to,
    dollar,
    plus,
    minus,
    becomes,
    add,
    subtract,
    equal,
    unequal,
    less,
    at_most,
    greater,
    no_less,
    arrow_in,
    arrow_out,

    all_among,
    all_as,
    all_atleast,
    all_atlimit,
    all_atmark,
    all_attach,
    all_and,
    all_backwardmode,
    all_backwards,
    all_booleans,
    all_cursor,
    all_define,
    all_delete,
    all_do,
    all_externals,
    all_fail,
    all_false,
    all_for,
    all_gopast,
    all_goto,
    all_groupings,
    all_hop,
    all_insert,
    all_integers,
    all_len,
    all_limit,
    all_loop,
    all_next,
    all_non,
    all_not,
    all_or,
    all_repeat,
    all_routines,
    all_set,
    all_setlimit,
    all_setmark,
    all_sizeof,
    all_stringdef,
    all_stringescapes,
    all_strings,
    all_substring,
    all_test,
    all_tolimit,
    all_tomark,
    all_true,
    all_try,
    all_unset,
};

/// The words of the language, each of the kind that has its name.
const words: std.StaticStringMap(Kind) = .initComptime(keys: {
    @setEvalBranchQuota(100_000);
    const prefix = "all_";
    var keys: []const struct { []const u8, Kind } = &.{};
    for (std.enums.values(Kind)) |kind| {
        if (std.mem.startsWith(u8, @tagName(kind), prefix)) keys = keys ++ .{.{ @tagName(kind)[prefix.len..], kind }};
    }
    break :keys keys;
});

const Token = struct {
    kind: Kind,
    text: Text = .{},
    number: i32 = 0,
};

const Name = struct {
    text: []const u8,
    is: enum { routine, external, integer, flag, string, group },
    index: Index,
};

/// A text that has a name, which `{name}` in a string stands for.
const Macro = struct {
    name: []const u8,
    text: Text,
};

const Parser = struct {
    out: *Program,
    at: u32 = 0,
    /// The next one, not taken yet.
    token: Token = .{ .kind = .end },
    names: [192]Name = undefined,
    name_count: usize = 0,
    macros: [256]Macro = undefined,
    macro_count: usize = 0,
    /// What stands round an escape in a string.
    opens: u8 = 0,
    closes: u8 = 0,
    /// The `substring` that waits for its `among`.
    waiting: Index = none,

    // What a source is made of.

    fn program(p: *Parser, back: bool, until: Kind) Error!void {
        while (true) {
            const token = try p.take();
            if (token.kind == until) return;
            switch (token.kind) {
                .all_routines => try p.declare(.routine),
                .all_externals => try p.declare(.external),
                .all_integers => try p.declare(.integer),
                .all_booleans => try p.declare(.flag),
                .all_strings => try p.declare(.string),
                .all_groupings => try p.declare(.group),
                .all_define => try p.define(back),
                .all_backwardmode => {
                    if (back) return error.Syntax;
                    try p.expect(.open);
                    try p.program(true, .close);
                },
                else => return error.Syntax,
            }
        }
    }

    fn declare(p: *Parser, is: @FieldType(Name, "is")) Error!void {
        try p.expect(.open);
        while (p.token.kind == .name) {
            if (p.name_count == p.names.len) return error.TooLarge;
            const o = p.out;
            const index = switch (is) {
                .routine, .external => routine: {
                    const index = try place(&o.routine_count, o.routines.len);
                    o.routines[index] = none;
                    break :routine index;
                },
                .integer => try place(&o.integer_count, none),
                .flag => try place(&o.flag_count, none),
                .string => try place(&o.string_count, none),
                .group => group: {
                    const index = try place(&o.group_count, o.groups.len);
                    o.groups[index] = .{ .start = 0, .end = 0 };
                    break :group index;
                },
            };
            p.names[p.name_count] = .{ .text = p.textOf(p.token.text), .is = is, .index = index };
            p.name_count += 1;
            try p.advance();
        }
        try p.expect(.close);
    }

    fn define(p: *Parser, back: bool) Error!void {
        const name = try p.named();
        switch (name.is) {
            .group => return p.group(name.index),
            .routine, .external => {
                if (p.out.routines[name.index] != none) return error.Syntax;
                try p.expect(.all_as);
                p.out.routines[name.index] = try p.command(back);
                if (p.waiting != none) return error.Syntax;
                if (name.is == .external) {
                    if (back or p.out.main != none) return error.Syntax;
                    p.out.main = name.index;
                }
            },
            .integer, .flag, .string => return error.UnknownName,
        }
    }

    /// A grouping: the letters of texts and of other groupings, put in and
    /// taken out from left to right.
    fn group(p: *Parser, index: Index) Error!void {
        const o = p.out;
        const start = o.letter_count;
        if (o.groups[index].end != 0) return error.Syntax;
        var out = false;
        while (true) {
            const token = try p.take();
            switch (token.kind) {
                .string => {
                    const text = p.textOf(token.text);
                    var at: usize = 0;
                    while (at < text.len) {
                        const len = std.unicode.utf8ByteSequenceLength(text[at]) catch return error.Syntax;
                        if (at + len > text.len) return error.Syntax;
                        try p.letter(start, std.unicode.utf8Decode(text[at..][0..len]) catch return error.Syntax, out);
                        at += len;
                    }
                },
                .name => {
                    const other = try p.find(token.text, .group);
                    // Of itself it has nothing yet.
                    const range = o.groups[other];
                    if (range.start == range.end) return error.UnknownName;
                    for (range.start..range.end) |at| try p.letter(start, o.letters[at], out);
                },
                else => return error.Syntax,
            }
            switch (p.token.kind) {
                .plus => out = false,
                .minus => out = true,
                else => break,
            }
            try p.advance();
        }
        if (o.letter_count == start) return error.Syntax;
        o.groups[index] = .{ .start = start, .end = o.letter_count };
    }

    /// Puts `cp` in its place among the letters from `start` on, once, or
    /// takes it out.
    fn letter(p: *Parser, start: Index, cp: u21, out: bool) Error!void {
        const o = p.out;
        var at = o.letter_count;
        while (at > start and o.letters[at - 1] > cp) at -= 1;
        const there = at > start and o.letters[at - 1] == cp;
        if (there == !out) return;
        if (out) {
            for (at..o.letter_count) |i| o.letters[i - 1] = o.letters[i];
            o.letter_count -= 1;
            return;
        }
        _ = try place(&o.letter_count, o.letters.len);
        var i = o.letter_count - 1;
        while (i > at) : (i -= 1) o.letters[i] = o.letters[i - 1];
        o.letters[at] = cp;
    }

    // Commands.

    fn command(p: *Parser, back: bool) Error!Index {
        const token = try p.take();
        switch (token.kind) {
            .open => return p.list(back),
            .string => {
                if (token.text.len == 0) return p.node(.pass, back);
                const made = try p.node(.text, back);
                p.out.nodes[made].text = token.text;
                return made;
            },
            .name => {
                const name = try p.lookup(token.text);
                return p.naming(switch (name.is) {
                    .routine, .external => .call,
                    .flag => .is_set,
                    .string => .string,
                    .group => .letter,
                    .integer => return error.Syntax,
                }, back, name.index);
            },
            .all_non => {
                if (p.token.kind == .minus) try p.advance();
                return p.naming(.other_letter, back, try p.nameOf(.group));
            },
            .all_not => return p.around(.not, back),
            .all_test => return p.around(.would, back),
            .all_do => return p.around(.do, back),
            .all_try => return p.around(.attempt, back),
            .all_fail => return p.around(.fail, back),
            .all_repeat => return p.around(.repeat, back),
            .all_goto => return p.around(.go_to, back),
            .all_gopast => return p.around(.go_past, back),
            .all_backwards => {
                if (back) return error.Syntax;
                const made = try p.node(.backwards, back);
                p.out.nodes[made].first = try p.command(true);
                return made;
            },
            .all_loop, .all_atleast => {
                const made = try p.taking(if (token.kind == .all_loop) .times else .at_least, back);
                p.out.nodes[made].first = try p.command(back);
                return made;
            },
            .all_setlimit => {
                const made = try p.node(.within, back);
                const to = try p.command(back);
                try p.expect(.all_for);
                p.out.nodes[to].next = try p.command(back);
                p.out.nodes[made].first = to;
                return made;
            },
            .all_hop => return p.taking(.hop, back),
            .all_next => {
                const made = try p.node(.hop, back);
                p.out.nodes[made].left = try p.sum(.{ .is = .number, .number = 1 });
                return made;
            },
            .all_tomark => return p.taking(.to_mark, back),
            .all_tolimit => return p.node(.to_limit, back),
            .all_atmark => {
                const made = try p.taking(.equal, back);
                p.out.nodes[made].right = try p.sum(.{ .is = .cursor });
                return made;
            },
            .all_atlimit => {
                // The cursor is never past the limit.
                const made = try p.node(.equal, back);
                p.out.nodes[made].left = try p.sum(.{ .is = .cursor });
                p.out.nodes[made].right = try p.sum(.{ .is = .limit });
                return made;
            },
            .all_setmark => {
                const made = try p.naming(.assign, back, try p.nameOf(.integer));
                p.out.nodes[made].left = try p.sum(.{ .is = .cursor });
                return made;
            },
            .slice_from => return p.node(.slice_from, back),
            .slice_to => return p.node(.slice_to, back),
            .all_delete => return p.node(.replace, back),
            .arrow_in => {
                const from = try p.take();
                switch (from.kind) {
                    .string => {
                        const made = try p.node(.replace, back);
                        p.out.nodes[made].text = from.text;
                        return made;
                    },
                    .name => return p.naming(.replace_string, back, try p.find(from.text, .string)),
                    else => return error.Syntax,
                }
            },
            .arrow_out => return p.naming(.keep, back, try p.nameOf(.string)),
            .all_insert, .all_attach => {
                const goes_past = token.kind == .all_insert;
                const what = try p.take();
                switch (what.kind) {
                    .string => {
                        const made = try p.node(if (goes_past) .insert else .attach, back);
                        p.out.nodes[made].text = what.text;
                        return made;
                    },
                    .name => return p.naming(if (goes_past) .insert_string else .attach_string, back, try p.find(what.text, .string)),
                    else => return error.Syntax,
                }
            },
            .all_true => return p.node(.pass, back),
            .all_false => return p.node(.refuse, back),
            .all_set => return p.naming(.set, back, try p.nameOf(.flag)),
            .all_unset => return p.naming(.unset, back, try p.nameOf(.flag)),
            .dollar => return p.arithmetic(back),
            .all_substring => {
                if (p.waiting != none) return error.Syntax;
                p.waiting = try p.node(.look, back);
                return p.waiting;
            },
            .all_among => return p.among(back),
            else => return error.Syntax,
        }
    }

    /// Commands up to the bracket that closes them, `or` and `and` between two
    /// taken from the left.
    fn list(p: *Parser, back: bool) Error!Index {
        const made = try p.node(.all, back);
        var last: Index = none;
        while (p.token.kind != .close) {
            var one = try p.command(back);
            while (true) {
                const joint = p.token.kind;
                if (joint != .all_or and joint != .all_and) break;
                const joined = try p.node(if (joint == .all_or) .either else .both, back);
                p.out.nodes[joined].first = one;
                while (p.token.kind == joint) {
                    try p.advance();
                    const other = try p.command(back);
                    p.out.nodes[one].next = other;
                    one = other;
                }
                one = joined;
            }
            if (last == none) p.out.nodes[made].first = one else p.out.nodes[last].next = one;
            last = one;
        }
        try p.advance();
        return made;
    }

    fn arithmetic(p: *Parser, back: bool) Error!Index {
        if (p.token.kind == .open) {
            try p.advance();
            const left = try p.expression();
            const made = try p.comparison(back, left);
            try p.expect(.close);
            return made;
        }
        const name = try p.nameOf(.integer);
        const does: Node.Does = switch (p.token.kind) {
            .becomes => .assign,
            .add => .add,
            .subtract => .subtract,
            else => return p.comparison(back, try p.sum(.{ .is = .integer, .named = name })),
        };
        try p.advance();
        const made = try p.taking(does, back);
        p.out.nodes[made].named = name;
        return made;
    }

    fn comparison(p: *Parser, back: bool, left: Index) Error!Index {
        const token = try p.take();
        const made = try p.node(switch (token.kind) {
            .equal => .equal,
            .unequal => .unequal,
            .less, .greater => .less,
            .at_most, .no_less => .at_most,
            else => return error.Syntax,
        }, back);
        const right = try p.expression();
        const turned = token.kind == .greater or token.kind == .no_less;
        p.out.nodes[made].left = if (turned) right else left;
        p.out.nodes[made].right = if (turned) left else right;
        return made;
    }

    fn expression(p: *Parser) Error!Index {
        var left = try p.term();
        while (p.token.kind == .plus or p.token.kind == .minus) {
            const token = try p.take();
            const right = try p.term();
            left = try p.sum(.{ .is = if (token.kind == .plus) .sum else .difference, .left = left, .right = right });
        }
        return left;
    }

    fn term(p: *Parser) Error!Index {
        const token = try p.take();
        switch (token.kind) {
            .minus => return p.sum(.{ .is = .negated, .left = try p.term() }),
            .open => {
                const made = try p.expression();
                try p.expect(.close);
                return made;
            },
            .number => return p.sum(.{ .is = .number, .number = token.number }),
            .name => return p.sum(.{ .is = .integer, .named = try p.find(token.text, .integer) }),
            .all_cursor => return p.sum(.{ .is = .cursor }),
            .all_limit => return p.sum(.{ .is = .limit }),
            .all_len => return p.sum(.{ .is = .letters }),
            .all_sizeof => {
                const text = try p.take();
                if (text.kind != .string) return error.Syntax;
                return p.sum(.{ .is = .number, .number = std.math.cast(i32, text.text.len) orelse return error.TooLarge });
            },
            else => return error.Syntax,
        }
    }

    /// The texts of an `among`, each run of them with the command after it.
    fn among(p: *Parser, back: bool) Error!Index {
        const o = p.out;
        const made = try p.node(.among, back);
        const table = try place(&o.table_count, o.tables.len);
        o.nodes[made].named = table;
        if (p.waiting != none) {
            o.nodes[p.waiting].named = table;
            // Its text is found by then: nothing is looked for again.
            o.nodes[made].left = p.waiting;
            p.waiting = none;
        }
        const start = o.case_count;
        // The first case that has no command yet.
        var idle = start;
        var actions: u16 = 0;
        var last: Index = none;
        try p.expect(.open);
        while (true) {
            const token = try p.take();
            switch (token.kind) {
                .string => {
                    const at = try place(&o.case_count, o.cases.len);
                    o.cases[at] = .{ .text = token.text };
                    if (p.token.kind == .name) o.cases[at].gate = try p.nameOf(.routine);
                },
                .open => {
                    if (idle == o.case_count) return error.Syntax;
                    const action = try p.list(back);
                    if (o.nodes[action].first != none) {
                        actions += 1;
                        for (idle..o.case_count) |at| o.cases[at].action = actions;
                        if (last == none) o.nodes[made].first = action else o.nodes[last].next = action;
                        last = action;
                    }
                    idle = o.case_count;
                },
                .close => break,
                else => return error.Syntax,
            }
        }
        if (start == o.case_count) return error.Syntax;
        o.tables[table] = .{ .cases = .{ .start = start, .end = o.case_count }, .back = back };
        try p.order(o.cases[start..o.case_count], back);
        return made;
    }

    /// Puts `cases` in the order of their bytes as they are read, and joins
    /// each to the longest one it begins with.
    fn order(p: *Parser, cases: []Program.Case, back: bool) Error!void {
        const Order = struct {
            out: *const Program,
            cases: []Program.Case,
            back: bool,

            fn byte(o: @This(), text: Text, i: usize) u8 {
                const bytes = o.out.textOf(text);
                return bytes[if (o.back) bytes.len - 1 - i else i];
            }

            pub fn swap(o: @This(), a: usize, b: usize) void {
                std.mem.swap(Program.Case, &o.cases[a], &o.cases[b]);
            }

            pub fn lessThan(o: @This(), at: usize, other_at: usize) bool {
                const a = o.cases[at];
                const b = o.cases[other_at];
                for (0..@min(a.text.len, b.text.len)) |i| {
                    const one = o.byte(a.text, i);
                    const other = o.byte(b.text, i);
                    if (one != other) return one < other;
                }
                return a.text.len < b.text.len;
            }

            fn begins(o: @This(), whole: Text, with: Text) bool {
                if (with.len > whole.len) return false;
                for (0..with.len) |i| if (o.byte(whole, i) != o.byte(with, i)) return false;
                return true;
            }
        };
        const o: Order = .{ .out = p.out, .cases = cases, .back = back };
        // By places: the compiler sorts, and a sort of values cannot hold what it is still making.
        std.sort.pdqContext(0, cases.len, o);
        for (cases, 0..) |*case, i| {
            if (i == 0) continue;
            // One that it begins with is before it, and is one the case before
            // begins with or is that case.
            var shorter: Index = @intCast(i - 1);
            while (shorter != none and !o.begins(case.text, cases[shorter].text)) shorter = cases[shorter].shorter;
            if (shorter != none and cases[shorter].text.len == case.text.len) return error.Syntax;
            case.shorter = shorter;
        }
    }

    // The parts of a command.

    fn node(p: *Parser, does: Node.Does, back: bool) Error!Index {
        const at = try place(&p.out.node_count, p.out.nodes.len);
        p.out.nodes[at] = .{ .does = does, .back = back };
        return at;
    }

    fn naming(p: *Parser, does: Node.Does, back: bool, index: Index) Error!Index {
        const made = try p.node(does, back);
        p.out.nodes[made].named = index;
        return made;
    }

    fn around(p: *Parser, does: Node.Does, back: bool) Error!Index {
        const made = try p.node(does, back);
        p.out.nodes[made].first = try p.command(back);
        return made;
    }

    fn taking(p: *Parser, does: Node.Does, back: bool) Error!Index {
        const made = try p.node(does, back);
        p.out.nodes[made].left = try p.expression();
        return made;
    }

    fn sum(p: *Parser, value: Program.Sum) Error!Index {
        const at = try place(&p.out.sum_count, p.out.sums.len);
        p.out.sums[at] = value;
        return at;
    }

    fn place(count: *Index, room: usize) error{TooLarge}!Index {
        const at = count.*;
        if (at >= room) return error.TooLarge;
        count.* = at + 1;
        return at;
    }

    // Names.

    fn named(p: *Parser) Error!Name {
        const token = try p.take();
        if (token.kind != .name) return error.Syntax;
        return p.lookup(token.text);
    }

    fn nameOf(p: *Parser, is: @FieldType(Name, "is")) Error!Index {
        const token = try p.take();
        if (token.kind != .name) return error.Syntax;
        return p.find(token.text, is);
    }

    fn find(p: *Parser, text: Text, is: @FieldType(Name, "is")) Error!Index {
        const name = try p.lookup(text);
        return if (name.is == is) name.index else error.UnknownName;
    }

    fn lookup(p: *Parser, text: Text) Error!Name {
        const wanted = p.textOf(text);
        for (p.names[0..p.name_count]) |name| if (std.mem.eql(u8, name.text, wanted)) return name;
        return error.UnknownName;
    }

    fn textOf(p: *Parser, text: Text) []const u8 {
        return p.out.textOf(text);
    }

    // The source's own letters.

    fn take(p: *Parser) Error!Token {
        const token = p.token;
        try p.advance();
        return token;
    }

    fn expect(p: *Parser, kind: Kind) Error!void {
        if (p.token.kind != kind) return error.Syntax;
        try p.advance();
    }

    /// Reads the next token. What says how strings are written is taken in on
    /// the way: it holds for the text from there on.
    fn advance(p: *Parser) Error!void {
        while (true) {
            p.token = try p.read();
            switch (p.token.kind) {
                .all_stringescapes => {
                    p.opens = try p.sign();
                    p.closes = try p.sign();
                },
                .all_stringdef => {
                    _ = try p.sign();
                    const start = p.at - 1;
                    while (p.at < p.out.source.len and !isSpace(p.out.source[p.at])) p.at += 1;
                    const name = p.out.source[start..p.at];
                    const text = try p.read();
                    if (text.kind != .string) return error.Syntax;
                    if (p.macro_count == p.macros.len) return error.TooLarge;
                    p.macros[p.macro_count] = .{ .name = name, .text = text.text };
                    p.macro_count += 1;
                },
                else => return,
            }
        }
    }

    /// The next byte that is no space.
    fn sign(p: *Parser) Error!u8 {
        const source = p.out.source;
        while (p.at < source.len) {
            const byte = source[p.at];
            p.at += 1;
            if (!isSpace(byte)) return byte;
        }
        return error.Syntax;
    }

    fn read(p: *Parser) Error!Token {
        const source = p.out.source;
        while (true) {
            const start = p.at;
            if (start >= source.len) return .{ .kind = .end };
            const byte = source[start];
            const after: u8 = if (start + 1 < source.len) source[start + 1] else 0;
            p.at += 1;
            switch (byte) {
                ' ', '\t', '\r', '\n' => continue,
                'a'...'z', 'A'...'Z' => {
                    while (p.at < source.len and (std.ascii.isAlphanumeric(source[p.at]) or source[p.at] == '_')) p.at += 1;
                    const word = source[start..p.at];
                    return .{ .kind = words.get(word) orelse .name, .text = .{ .start = start, .len = p.at - start } };
                },
                '0'...'9' => {
                    while (p.at < source.len and std.ascii.isDigit(source[p.at])) p.at += 1;
                    return .{ .kind = .number, .number = std.fmt.parseInt(i32, source[start..p.at], 10) catch return error.Syntax };
                },
                '\'' => return .{ .kind = .string, .text = try p.string() },
                '/' => switch (after) {
                    '/' => while (p.at < source.len and source[p.at] != '\n') {
                        p.at += 1;
                    },
                    '*' => {
                        p.at += 1;
                        while (true) : (p.at += 1) {
                            if (p.at + 1 >= source.len) return error.Syntax;
                            if (source[p.at] == '*' and source[p.at + 1] == '/') break;
                        }
                        p.at += 2;
                    },
                    else => return error.Syntax,
                },
                '(' => return .{ .kind = .open },
                ')' => return .{ .kind = .close },
                '[' => return .{ .kind = .slice_from },
                ']' => return .{ .kind = .slice_to },
                '$' => return .{ .kind = .dollar },
                '+' => return p.either(after, &.{.{ '=', .add }}, .plus),
                '-' => return p.either(after, &.{ .{ '=', .subtract }, .{ '>', .arrow_out } }, .minus),
                '<' => return p.either(after, &.{ .{ '-', .arrow_in }, .{ '=', .at_most } }, .less),
                '>' => return p.either(after, &.{.{ '=', .no_less }}, .greater),
                '=' => return p.either(after, &.{.{ '=', .equal }}, .becomes),
                '!' => return p.either(after, &.{.{ '=', .unequal }}, null),
                else => return error.Syntax,
            }
        }
    }

    /// A sign of two bytes where the second is one of `longer`, else the one
    /// of the first alone.
    fn either(p: *Parser, after: u8, longer: []const struct { u8, Kind }, alone: ?Kind) Error!Token {
        for (longer) |sign_of| if (after == sign_of[0]) {
            p.at += 1;
            return .{ .kind = sign_of[1] };
        };
        return .{ .kind = alone orelse return error.Syntax };
    }

    /// A string, from after its first quote.
    fn string(p: *Parser) Error!Text {
        const source = p.out.source;
        const start = p.at;
        while (true) : (p.at += 1) {
            if (p.at >= source.len or source[p.at] == '\n') return error.Syntax;
            if (source[p.at] == '\'') {
                defer p.at += 1;
                return .{ .start = start, .len = p.at - start };
            }
            if (p.opens != 0 and source[p.at] == p.opens) break;
        }
        // From here on it is written anew.
        const o = p.out;
        const written = o.escaped_len;
        for (source[start..p.at]) |byte| try p.write(byte);
        while (true) {
            if (p.at >= source.len or source[p.at] == '\n') return error.Syntax;
            const byte = source[p.at];
            p.at += 1;
            if (byte == '\'') break;
            if (byte == p.opens) try p.escape() else try p.write(byte);
        }
        return .{ .start = @intCast(source.len + written), .len = o.escaped_len - written };
    }

    /// What stands for something else in a string, from after its first sign.
    fn escape(p: *Parser) Error!void {
        const source = p.out.source;
        const start = p.at;
        var lines = false;
        var blank = true;
        while (true) : (p.at += 1) {
            if (p.at >= source.len) return error.Syntax;
            const byte = source[p.at];
            if (byte == p.closes) break;
            if (byte == '\n') lines = true;
            if (!isSpace(byte)) blank = false;
            if (lines and !blank) return error.Syntax;
        }
        const name = source[start..p.at];
        p.at += 1;
        // A string goes on in the next line so.
        if (lines) return;
        var i = p.macro_count;
        while (i > 0) {
            i -= 1;
            const macro = p.macros[i];
            if (!std.mem.eql(u8, macro.name, name)) continue;
            for (0..macro.text.len) |at| try p.write(p.textOf(macro.text)[at]);
            return;
        }
        if (name.len == 1 and (name[0] == '\'' or name[0] == p.opens)) return p.write(name[0]);
        if (name.len < 3 or !std.mem.startsWith(u8, name, "U+")) return error.UnknownName;
        const cp = std.fmt.parseInt(u21, name[2..], 16) catch return error.Syntax;
        var encoded: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &encoded) catch return error.Syntax;
        for (encoded[0..len]) |byte| try p.write(byte);
    }

    fn write(p: *Parser, byte: u8) Error!void {
        const o = p.out;
        if (o.escaped_len == o.escaped.len) return error.TooLarge;
        o.escaped[o.escaped_len] = byte;
        o.escaped_len += 1;
    }

    fn isSpace(byte: u8) bool {
        return switch (byte) {
            ' ', '\t', '\r', '\n' => true,
            else => false,
        };
    }
};
