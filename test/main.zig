//! Integration tests for the earley library.
//!
//! Unit tests live inside each src/ file.  This file holds tests that exercise
//! the public API as a consumer would — importing `earley` as a module.

const std = @import("std");
const earley = @import("earley");

// Integration tests will be added here as each step is completed.
// For now, a sanity check that the public API is importable.

test "public API is accessible" {
    const Token = enum { x, eof };
    _ = earley.GrammarBuilder(Token);
    _ = earley.Grammar(Token);
    _ = earley.Symbol;
}
