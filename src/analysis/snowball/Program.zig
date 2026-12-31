//! A stemmer written in Snowball, as tables: what `parse.zig` makes of its
//! source and `machine.zig` runs. A command is a node, and what it holds are
//! nodes after `first`, each joined to the one after it by `next`.
//!
//! This file is internal. `probe.zig` is the package.
const Program = @This();

/// Where a node, a sum or a routine stands in its table.
pub const Index = u16;
/// No node, and none of the rest either.
pub const none: Index = 0xffff;

pub const max_nodes = 4096;
pub const max_sums = 512;
pub const max_cases = 4096;
pub const max_tables = 128;
pub const max_groups = 64;
pub const max_letters = 4096;
pub const max_routines = 128;
pub const max_escaped = 32 * 1024;

/// The source. A text with nothing escaped in it is a part of it.
source: []const u8,
/// The texts that had something escaped, one after another.
escaped: [max_escaped]u8 = undefined,
escaped_len: u32 = 0,

nodes: [max_nodes]Node = undefined,
node_count: Index = 0,
sums: [max_sums]Sum = undefined,
sum_count: Index = 0,
/// The cases of every `among`, each table's together and in order.
cases: [max_cases]Case = undefined,
case_count: Index = 0,
tables: [max_tables]Table = undefined,
table_count: Index = 0,
/// The letters of every grouping, each group's together and rising.
letters: [max_letters]u21 = undefined,
letter_count: Index = 0,
groups: [max_groups]Range = undefined,
group_count: Index = 0,
/// The command each routine is.
routines: [max_routines]Index = undefined,
routine_count: Index = 0,
integer_count: Index = 0,
flag_count: Index = 0,
string_count: Index = 0,
/// The routine a word is given to.
main: Index = none,

/// A text: a part of the source, or of `escaped` past its end.
pub const Text = struct {
    start: u32 = 0,
    len: u32 = 0,
};

pub fn textOf(p: *const Program, text: Text) []const u8 {
    if (text.start < p.source.len) return p.source[text.start..][0..text.len];
    return p.escaped[text.start - p.source.len ..][0..text.len];
}

/// A part of a table.
pub const Range = struct {
    start: Index,
    end: Index,
};

/// One command.
pub const Node = struct {
    does: Does,
    /// Whether it reads the word from its end.
    back: bool,
    first: Index = none,
    next: Index = none,
    /// The number it takes, or the left one of two; of an `among`, the `look`
    /// that has found its text by then.
    left: Index = none,
    right: Index = none,
    /// The group, routine, integer, flag, string or table it names.
    named: Index = none,
    text: Text = .{},

    pub const Does = enum {
        /// Each in turn, until one fails.
        all,
        /// The first that does not fail.
        either,
        /// Each from the same place.
        both,
        not,
        /// Whether it would go through; the place stays.
        would,
        /// Whether it goes through or not; the place stays.
        do,
        /// Whether it goes through or not.
        attempt,
        fail,
        repeat,
        /// So many times, each of which goes through.
        times,
        /// So many times or more.
        at_least,
        /// On to where it would go through.
        go_to,
        /// On past where it goes through.
        go_past,
        /// From the word's end.
        backwards,
        /// The second within the limit that the first goes to.
        within,

        text,
        string,
        letter,
        other_letter,
        call,
        hop,
        to_mark,
        to_limit,
        slice_from,
        slice_to,

        /// The slice becomes this text, or this string.
        replace,
        replace_string,
        /// The slice is kept as this string.
        keep,
        /// A text put in, and gone past.
        insert,
        /// A text put in, and not gone past.
        attach,
        /// This string put in, and gone past.
        insert_string,
        /// This string put in, and not gone past.
        attach_string,

        pass,
        refuse,
        set,
        unset,
        is_set,
        assign,
        add,
        subtract,
        equal,
        unequal,
        less,
        at_most,

        /// The longest of a table's texts that is here, looked for before the
        /// `among` that acts on it.
        look,
        /// The same, and what goes with that text.
        among,
    };
};

/// A number: one of the source's, one the word has, or two of them.
pub const Sum = struct {
    is: enum { number, integer, cursor, limit, letters, negated, sum, difference },
    number: i32 = 0,
    named: Index = none,
    left: Index = none,
    right: Index = none,
};

/// One text of an `among`.
pub const Case = struct {
    text: Text,
    /// Which of the commands of its `among` goes with it, from 1; 0 is none.
    action: u16 = 0,
    /// The routine that has to go through too.
    gate: Index = none,
    /// The longest other case of the table that this one begins with, as the
    /// table reads: its place in the table.
    shorter: Index = none,
};

/// The cases of one `among`, in the order of their bytes as it reads them.
pub const Table = struct {
    cases: Range,
    back: bool,
};
