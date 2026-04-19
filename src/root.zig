//! # earley
//!
//! A general-purpose Earley parser for Zig.
//!
//! ## What is an Earley parser?
//!
//! An Earley parser can parse *any* context-free grammar — including ambiguous
//! and left-recursive ones — without requiring you to transform your grammar
//! into a restricted form (as LL or LR parsers do).  This makes it the right
//! choice when:
//!
//!   - You don't want the grammar to drive implementation decisions
//!   - Your language has genuine ambiguity you want to detect and report
//!   - You're building a compiler and want the grammar to be a first-class,
//!     readable artifact
//!
//! ## Quick start
//!
//! ```zig
//! const earley = @import("earley");
//!
//! const Token = enum { plus, star, lparen, rparen, n };
//!
//! // 1. Build a grammar
//! var builder = earley.GrammarBuilder(Token).init(allocator);
//! defer builder.deinit();
//! // ... add nonterminals, terminals, rules ...
//! var grammar = try builder.compile(start_nt, allocator);
//! defer grammar.deinit(allocator);
//!
//! // 2. Parse some tokens
//! var parser = earley.Parser(Token).init(allocator, &grammar);
//! defer parser.deinit();
//! const result = try parser.parse(tokens);
//! defer result.deinit();
//!
//! if (result.isSuccess()) { ... }
//! ```
//!
//! ## Algorithm
//!
//! This library implements:
//!   - **Aycock-Horspool nullable preprocessing** — handles ε-rules correctly
//!   - **Leo's optimization** — O(n) time for right-recursive grammars
//!   - **SPPF construction** — full parse forest; detects ambiguity without
//!     discarding information
//!
//! ## No dependencies
//!
//! This library has zero external dependencies.  It requires Zig ≥ 0.15.0.

pub const Grammar = @import("Grammar.zig").Grammar;
pub const GrammarBuilder = @import("Grammar.zig").GrammarBuilder;
pub const Symbol = @import("Grammar.zig").Symbol;
pub const Rule = @import("Grammar.zig").Rule;

pub const Nullable = @import("Nullable.zig").Nullable;
pub const computeNullable = @import("Nullable.zig").compute;

pub const Chart = @import("Chart.zig").Chart;
pub const EarleyItem = @import("Chart.zig").EarleyItem;

pub const Parser = @import("Parser.zig").Parser;
pub const ParseOutcome = @import("Parser.zig").ParseOutcome;
pub const ParseResult = @import("ParseResult.zig").ParseResult;

pub const GrammarSym    = @import("define.zig").GrammarSym;
pub const GrammarRule   = @import("define.zig").GrammarRule;
pub const defineGrammar = @import("define.zig").defineGrammar;

pub const printGrammar  = @import("print.zig").printGrammar;

pub const PackedRef = @import("Sppf.zig").PackedRef;
pub const TreeSelector = @import("Sppf.zig").TreeSelector;
pub const TreeNode = @import("Sppf.zig").TreeNode;
pub const ParseTree = @import("Sppf.zig").ParseTree;
pub const Sppf = @import("Sppf.zig").Sppf;

// Re-export limits for users who want to validate at comptime.
pub const max_nonterminals = @import("Grammar.zig").max_nonterminals;
pub const max_rules = @import("Grammar.zig").max_rules;
pub const max_rhs_len = @import("Grammar.zig").max_rhs_len;

// These will be exported as they are implemented in subsequent steps:
// pub const Parser      = @import("Parser.zig").Parser;
// pub const ParseResult = @import("ParseResult.zig").ParseResult;
// pub const ParseError  = @import("ParseResult.zig").ParseError;
// pub const Sppf        = @import("Sppf.zig").Sppf;

// Pull in tests from all modules so `zig build test` finds them all.
comptime {
    _ = @import("Grammar.zig");
    _ = @import("Nullable.zig");
    _ = @import("Chart.zig");
    _ = @import("Parser.zig");
    _ = @import("ParseResult.zig");
    _ = @import("Sppf.zig");
    _ = @import("define.zig");
    _ = @import("print.zig");
}
