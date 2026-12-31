//! A stemmer written in Snowball, as tables: what tools/stemmers.zig makes of
//! its source and `machine.zig` runs. A command is a node, and what it holds
//! are nodes after `first`, each joined to the one after it by `next`.
//!
//! This file is internal. `probe.zig` is the package.
/// Where a node, a sum or a case stands in its table.
pub const Index = u16;
/// No node, and none of the rest either.
pub const none: Index = 0xffff;

/// Sixteen hex digits that stand for the source.
source: []const u8,
/// Every text, in no order.
texts: []const u8,
nodes: []const Node,
sums: []const Sum,
/// The cases of every `among`, each table's together and in the order of
/// their bytes as it reads them.
cases: []const Case,
tables: []const Table,
groups: []const Group,
integer_count: Index,
flag_count: Index,
string_count: Index,
/// The command a word is given to.
main: Index,

/// A part of `texts`.
pub const Text = struct {
    start: u32 = 0,
    len: u32 = 0,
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
    /// The group, integer, flag, string or table it names.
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

/// One text of an `among`: `len` bytes of `texts` from `start` on.
pub const Case = struct {
    start: u32,
    len: u8,
    /// Which of the table's `gates` has to go through too, from 1; 0 is none.
    gate: u8 = 0,
    /// Which of the commands of its `among` goes with it, from 1; 0 is none.
    action: u16 = 0,
    /// The longest other case of the table that this one begins with, as the
    /// table reads: its place in the table.
    shorter: Index = none,
};

/// The cases of one `among`.
pub const Table = struct {
    start: Index,
    end: Index,
    back: bool,
    /// The commands that a text of it may ask for too.
    gates: []const Index = &.{},
};

/// The letters of one grouping, a bit each from `least` on.
pub const Group = struct {
    least: u21,
    bits: []const u8,
};
