//! The tables `parse.zig` reads a stemmer's source into, with room for the
//! largest. `../stemmers.zig` writes them out as a `Program`. Here a node that
//! calls a routine has the routine's number in `named`.
const Program = @import("Program");

const Tables = @This();
const Index = Program.Index;
const none = Program.none;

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

nodes: [max_nodes]Program.Node = undefined,
node_count: Index = 0,
sums: [max_sums]Program.Sum = undefined,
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
/// How much of the source was read, where not all of it reads.
read: u32 = 0,

/// The bytes of `text`: a part of the source, or of `escaped` past its end.
pub fn textOf(t: *const Tables, text: Program.Text) []const u8 {
    if (text.start < t.source.len) return t.source[text.start..][0..text.len];
    return t.escaped[text.start - t.source.len ..][0..text.len];
}

/// A part of a table.
pub const Range = struct {
    start: Index,
    end: Index,
};

/// One text of an `among`.
pub const Case = struct {
    text: Program.Text,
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
