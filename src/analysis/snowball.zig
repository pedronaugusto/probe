//! Snowball's stemmers: their tables, one for a language, and what runs them.
//!
//! This file is internal. `probe.zig` is the package.
const machine = @import("snowball/machine.zig");

/// A stemmer's tables, each under its language's name.
pub const programs = @import("snowball/programs.zig");
/// The stemmer that a program is.
pub const Stemmer = machine.Stemmer;
/// The longest word that is stemmed, in bytes.
pub const max_word = machine.max_word;
/// The room a word has to grow in.
pub const room = machine.room;
