const std = @import("std");
const Allocator = std.mem.Allocator;
const zlexer = @import("zlexer");
const Lexer = zlexer.Lexer;
const Token = zlexer.Token;
const TokenType = zlexer.TokenType;
const LexContext = zlexer.LexContext;
const ast = @import("ast.zig");
const Node = ast.Node;
const NodeData = ast.NodeData;

/// Syntax and nesting errors, combined with lexer errors and allocator failure.
pub const ParseError = error{
    UnexpectedToken,
    UnexpectedEnd,
    InvalidAssignmentTarget,
    /// `a ?? b || c` / `a || b ?? c` without parens -- ECMA-262 forbids
    /// mixing `??` directly with `&&`/`||` at the same nesting level.
    NullishMixedWithLogical,
    /// `-a ** b` without parens -- the left operand of `**` may not be an
    /// un-parenthesized unary expression (`(-a) ** b` is fine).
    InvalidExponentiationOperand,
    /// Native-stack-depth guard tripped (see `Parser.stack_limit`) --
    /// adversarial input with unbounded nesting (deeply nested parens,
    /// `new`-chains, prefix-operator chains) would otherwise segfault the
    /// whole process instead of failing as a catchable parse error.
    MaxNestingDepthExceeded,
} || zlexer.LexError;

const ArgList = struct { args: []const *Node, end: usize };

/// Result of a `FunctionHooks` callback: an opaque, arena-allocated node
/// plus its precise end position (z-parser can't read `.end` off the
/// opaque node itself without dereferencing it, which it must never do).
pub const FunctionHookResult = struct { node: *anyopaque, end: usize };

/// Which object-literal method form a `parseMethod` hook call is for --
/// the hook validates arity accordingly (getters take no parameters,
/// setters exactly one).
pub const MethodKind = enum { method, get, set };

/// Hooks a dependent repo (z-functions) installs so this parser can produce
/// function and class expressions without depending on statement grammar.
/// `Parser.function_hooks` defaults to null; hook-owned nodes share the arena.
pub const FunctionHooks = struct {
    ctx: *anyopaque,
    /// Called once `parseAssignment` has already confirmed (via its own
    /// lookahead) that an arrow function follows. `parser.current` is
    /// positioned at the first token of the parameter list (either the
    /// lone identifier of `a => ...`, or the `(` of `(...) => ...`).
    parseArrowFunction: *const fn (ctx: *anyopaque, parser: *Parser) ParseError!FunctionHookResult,
    /// Called from `parsePrimary` when `parser.current.type == .keyword_function`.
    parseFunctionExpression: *const fn (ctx: *anyopaque, parser: *Parser) ParseError!FunctionHookResult,
    /// Called from `parseObjectProperty` for `m() {}` / `get x() {}` /
    /// `set x(v) {}` / `*m() {}` / `async m() {}`, with `parser.current`
    /// positioned at the `(` of the parameter list (the key -- and
    /// `get`/`set`/`async`/`*` -- already consumed). `name` is the
    /// property key's source text ("" for computed keys).
    parseMethod: *const fn (ctx: *anyopaque, parser: *Parser, kind: MethodKind, name: []const u8, is_generator: bool, is_async: bool) ParseError!FunctionHookResult,
    /// Called from `parsePrimary` when `parser.current.type == .keyword_class`.
    parseClassExpression: *const fn (ctx: *anyopaque, parser: *Parser) ParseError!FunctionHookResult,
};

/// `/` is either division or the start of a RegExpLiteral depending on
/// grammar position (ECMA-262 12.1's InputElementRegExp vs InputElementDiv).
/// False (division) after anything that can end a complete expression;
/// true (regex) everywhere else. `}` falls into the `true` (regex) default:
/// most `}` occurrences close a block/switch/try-catch-finally, after which
/// a fresh statement begins and a leading `/` is a regex. The one place `}`
/// closes an object literal instead (where division should follow) is
/// disambiguated explicitly at that call site via `advanceWithContext`
/// (see `parseObjectLiteral`), not through this default.
fn regexAllowedAfter(t: TokenType) bool {
    return switch (t) {
        .identifier,
        .private_identifier,
        .numeric_literal,
        .bigint_literal,
        .string_literal,
        .regex_literal,
        .template_no_substitution,
        .template_tail,
        .punct_rparen,
        .punct_rbracket,
        .punct_plusplus,
        .punct_minusminus,
        .keyword_this,
        .keyword_true,
        .keyword_false,
        .keyword_null,
        => false,
        else => true,
    };
}

fn isValidAssignmentTarget(node: *Node) bool {
    return switch (node.data) {
        .identifier, .member => true,
        .paren => |inner| isValidAssignmentTarget(inner),
        else => false,
    };
}

/// ECMA-262's cover-grammar reinterpretation, as a validator instead of a
/// second parse: an array/object *literal* on the left of plain `=` is
/// re-checked element by element for AssignmentPattern shape. Only `=`
/// destructures -- compound ops (`[a] += x`) stay InvalidAssignmentTarget,
/// per the real spec. `pub` because z-statements reuses this to validate
/// `for ([a, b] of x)` / `for ([a, b] in o)` heads over existing bindings.
pub fn isValidAssignmentPattern(node: *Node) bool {
    switch (node.data) {
        .array_literal => |elements| {
            for (elements, 0..) |maybe_el, i| {
                const el = maybe_el orelse continue; // elision hole
                if (el.data == .spread) {
                    // Rest: must be last, no default (`[...a = []] = x` is
                    // a real SyntaxError), target or nested pattern.
                    if (i != elements.len - 1) return false;
                    if (!isValidPatternElement(el.data.spread, false)) return false;
                    continue;
                }
                if (!isValidPatternElement(el, true)) return false;
            }
            return true;
        },
        .object_literal => |elements| {
            for (elements, 0..) |el, i| {
                switch (el) {
                    .property => |prop| {
                        // Methods/accessors can never be assignment
                        // targets (`({ m() {} } = x)` is a real
                        // SyntaxError).
                        if (prop.kind != .init) return false;
                        // Shorthand `{a}` -- key and value are the same
                        // identifier node, already a valid target.
                        if (!isValidPatternElement(prop.value, true)) return false;
                    },
                    .spread => |sp| {
                        // Object rest: identifier/member only, must be
                        // last. (The element holds a `.spread` node
                        // wrapping the argument, same as evaluation sees.)
                        if (i != elements.len - 1) return false;
                        const arg = sp.data.spread;
                        if (arg.data != .identifier and arg.data != .member) return false;
                    },
                }
            }
            return true;
        },
        else => return false,
    }
}

/// One target position inside an assignment pattern. Parenthesized simple
/// targets (`[(a)] = x`) are legal; parenthesized *patterns* (`([a]) = x`)
/// are not -- so `.paren` unwraps to the simple-target rule only.
fn isValidPatternElement(node: *Node, allow_default: bool) bool {
    return switch (node.data) {
        .identifier, .member => true,
        .paren => isValidAssignmentTarget(node),
        .array_literal, .object_literal => isValidAssignmentPattern(node),
        .assignment => |a| allow_default and a.op == .assign and isValidPatternElement(a.target, false),
        else => false,
    };
}

fn assignOpFor(t: TokenType) ?ast.AssignOp {
    return switch (t) {
        .punct_assign => .assign,
        .punct_plus_assign => .add,
        .punct_minus_assign => .sub,
        .punct_star_assign => .mul,
        .punct_slash_assign => .div,
        .punct_percent_assign => .mod,
        .punct_starstar_assign => .pow,
        .punct_shl_assign => .shl,
        .punct_shr_assign => .shr,
        .punct_ushr_assign => .ushr,
        .punct_amp_assign => .bitand,
        .punct_pipe_assign => .bitor,
        .punct_caret_assign => .bitxor,
        .punct_ampamp_assign => .logical_and,
        .punct_pipepipe_assign => .logical_or,
        .punct_question_question_assign => .nullish,
        else => null,
    };
}

fn unaryOpFor(t: TokenType) ?ast.UnaryOp {
    return switch (t) {
        .punct_bang => .not,
        .punct_tilde => .bitnot,
        .punct_plus => .plus,
        .punct_minus => .minus,
        .keyword_typeof => .typeof,
        .keyword_void => .void_op,
        .keyword_delete => .delete,
        else => null,
    };
}

fn multiplicativeOp(t: TokenType) ?ast.BinaryOp {
    return switch (t) {
        .punct_star => .mul,
        .punct_slash => .div,
        .punct_percent => .mod,
        else => null,
    };
}
fn additiveOp(t: TokenType) ?ast.BinaryOp {
    return switch (t) {
        .punct_plus => .add,
        .punct_minus => .sub,
        else => null,
    };
}
fn shiftOp(t: TokenType) ?ast.BinaryOp {
    return switch (t) {
        .punct_shl => .shl,
        .punct_shr => .shr,
        .punct_ushr => .ushr,
        else => null,
    };
}
fn relationalOp(t: TokenType) ?ast.BinaryOp {
    return switch (t) {
        .punct_lt => .lt,
        .punct_gt => .gt,
        .punct_le => .le,
        .punct_ge => .ge,
        .keyword_instanceof => .instanceof,
        .keyword_in => .in,
        else => null,
    };
}
fn equalityOp(t: TokenType) ?ast.BinaryOp {
    return switch (t) {
        .punct_eq => .eq,
        .punct_ne => .ne,
        .punct_eqeqeq => .eqeqeq,
        .punct_noteqeq => .noteqeq,
        else => null,
    };
}
fn bitandOp(t: TokenType) ?ast.BinaryOp {
    return if (t == .punct_amp) .bitand else null;
}
fn bitxorOp(t: TokenType) ?ast.BinaryOp {
    return if (t == .punct_caret) .bitxor else null;
}
fn bitorOp(t: TokenType) ?ast.BinaryOp {
    return if (t == .punct_pipe) .bitor else null;
}

fn containsCoverInitName(node: *const Node) bool {
    return switch (node.data) {
        .object_literal => |elements| blk: {
            for (elements) |el| switch (el) {
                .property => |prop| {
                    if (prop.shorthand and prop.value.data == .assignment) break :blk true;
                    if (prop.computed and containsCoverInitName(prop.key)) break :blk true;
                    if (containsCoverInitName(prop.value)) break :blk true;
                },
                .spread => |sp| if (containsCoverInitName(sp.data.spread)) break :blk true,
            };
            break :blk false;
        },
        .array_literal => |elements| blk: {
            for (elements) |maybe_el| if (maybe_el) |el| {
                if (el.data == .spread) {
                    if (containsCoverInitName(el.data.spread)) break :blk true;
                } else if (containsCoverInitName(el)) break :blk true;
            };
            break :blk false;
        },
        .paren => |inner| containsCoverInitName(inner),
        .spread, .await_expr => |op| containsCoverInitName(op),
        .unary => |u| containsCoverInitName(u.operand),
        .binary => |b| containsCoverInitName(b.left) or containsCoverInitName(b.right),
        .logical => |l| containsCoverInitName(l.left) or containsCoverInitName(l.right),
        .conditional => |c| containsCoverInitName(c.test_expr) or containsCoverInitName(c.consequent) or containsCoverInitName(c.alternate),
        .sequence => |items| blk: {
            for (items) |it| if (containsCoverInitName(it)) break :blk true;
            break :blk false;
        },
        .assignment => |a| containsCoverInitName(a.value),
        .member => |m| containsCoverInitName(m.object) or (m.computed and containsCoverInitName(m.property)),
        .call => |c| blk: {
            if (containsCoverInitName(c.callee)) break :blk true;
            for (c.args) |a| if (containsCoverInitName(a)) break :blk true;
            break :blk false;
        },
        .new_expr => |n| blk: {
            if (containsCoverInitName(n.callee)) break :blk true;
            if (n.args) |args| for (args) |a| if (containsCoverInitName(a)) break :blk true;
            break :blk false;
        },
        .template_literal => |t| blk: {
            for (t.expressions) |e| if (containsCoverInitName(e)) break :blk true;
            break :blk false;
        },
        .tagged_template => |t| blk: {
            if (containsCoverInitName(t.tag)) break :blk true;
            for (t.expressions) |e| if (containsCoverInitName(e)) break :blk true;
            break :blk false;
        },
        .yield_expr => |y| if (y.argument) |a| containsCoverInitName(a) else false,
        else => false,
    };
}

pub fn formatBigIntKey(arena: Allocator, raw: []const u8) ParseError![]const u8 {
    var s = raw;
    if (s.len > 0 and (s[s.len - 1] == 'n' or s[s.len - 1] == 'N')) {
        s = s[0 .. s.len - 1];
    }
    var radix: u8 = 10;
    if (s.len >= 2 and s[0] == '0') {
        if (s[1] == 'x' or s[1] == 'X') {
            radix = 16;
            s = s[2..];
        } else if (s[1] == 'b' or s[1] == 'B') {
            radix = 2;
            s = s[2..];
        } else if (s[1] == 'o' or s[1] == 'O') {
            radix = 8;
            s = s[2..];
        }
    }
    var clean: std.ArrayList(u8) = .empty;
    for (s) |ch| {
        if (ch != '_') clean.append(arena, ch) catch return ParseError.OutOfMemory;
    }
    if (clean.items.len == 0) return ParseError.UnexpectedToken;
    var bi = std.math.big.int.Managed.init(arena) catch return ParseError.OutOfMemory;
    bi.setString(radix, clean.items) catch return ParseError.UnexpectedToken;
    return bi.toString(arena, 10, .lower) catch return ParseError.OutOfMemory;
}

/// Recursive-descent parser over a shared lexer stream and arena-owned AST.
pub const Parser = struct {
    lexer: Lexer,
    arena: Allocator,
    current: Token,
    function_hooks: ?FunctionHooks = null,
    /// `yield` is grammatical only inside generator bodies; z-functions
    /// sets this around each body parse (nested non-generator bodies
    /// turn it back off -- the real scoping rule).
    yield_allowed: bool = false,
    /// Same contract for `await` inside async function bodies. Off, the
    /// contextual `await` stays an ordinary identifier.
    await_allowed: bool = false,
    /// `new.target` is valid only inside non-arrow function/method/class
    /// field/static-block scopes (and arrows/direct eval nested in them).
    new_target_allowed: bool = false,
    /// `import.meta` is valid only when parsing with Module goal symbol.
    import_meta_allowed: bool = false,
    /// Nesting depth inside array/object literals where `CoverInitializedName`
    /// (`{ x = def }`) may temporarily appear until resolved by `=` or `for-of`/`for-in`.
    cover_depth: u32 = 0,
    /// True when `self.current` is a template head/no-sub token whose raw
    /// source contains an escape sequence rejected by z-lexer (valid only
    /// inside a tagged template, where `cooked[i]` becomes `null`).
    current_template_invalid_escape: bool = false,
    /// Byte-based native-stack-overflow guard, `@frameAddress()`-based --
    /// same idiom as z-interpreter's `evalExpression` stack guard (see
    /// `/home/sweb/.plans/z-parser-improve.md`). `0` (the default)
    /// disables the check entirely -- standalone/test usage doesn't need
    /// it. Deliberately NOT self-computed by `init`: when this parser runs
    /// nested inside an already-recursed caller (e.g. `eval()` called from
    /// deep inside a running script), only the caller knows how much real
    /// stack is left, so the caller must compute and pass this in.
    stack_limit: usize = 0,

    /// Borrows `source`, uses `arena` for tokens and AST nodes, and reads the
    /// first token. Both must remain alive while the parse result is used.
    /// Returns lexer errors or allocator failure if tokenization fails.
    pub fn init(arena: Allocator, source: []const u8) ParseError!Parser {
        var self: Parser = .{
            .lexer = Lexer.init(arena, source),
            .arena = arena,
            .current = undefined,
        };
        self.current = try self.lexer.nextToken(.regex_allowed);
        return self;
    }

    /// Checked at every genuinely self-recursive entry point
    /// (`parseAssignment`, `parseUnary`, `parseMemberExpressionImpl`) --
    /// NOT at every precedence-level function, since those loop rather
    /// than recurse unboundedly on their own.
    fn checkStackDepth(self: *Parser) ParseError!void {
        if (self.stack_limit != 0 and @frameAddress() < self.stack_limit) {
            return ParseError.MaxNestingDepthExceeded;
        }
    }

    /// Reads the next token, inferring regex versus division from `current`.
    /// Returns lexer errors or allocator failure.
    pub fn advance(self: *Parser) ParseError!void {
        const ctx: LexContext = if (regexAllowedAfter(self.current.type)) .regex_allowed else .div_allowed;
        try self.advanceWithContext(ctx);
    }

    /// Same as `advance`, but with an explicit `LexContext` instead of the
    /// one `regexAllowedAfter` infers from the outgoing token. Needed at the
    /// handful of call sites where the outgoing token's regex-vs-division
    /// context is ambiguous from its type alone (see `parseObjectLiteral`'s
    /// closing `}`) or where a caller in a dependent repo (e.g. a future
    /// statement parser) needs to drive the lexer through a context this
    /// parser has no way to infer on its own.
    pub fn advanceWithContext(self: *Parser, ctx: LexContext) ParseError!void {
        const saved = self.lexer.checkpoint();
        self.current_template_invalid_escape = false;
        self.current = self.lexer.nextToken(ctx) catch |err| switch (err) {
            error.InvalidEscapeSequence, error.InvalidUnicodeEscape => blk: {
                self.lexer.restore(saved);
                if (try self.tryScanRawTemplateHead()) |tok| {
                    self.current_template_invalid_escape = true;
                    break :blk tok;
                }
                return err;
            },
            else => return err,
        };
    }

    /// Consumes and returns `current` when its type matches `t`, otherwise
    /// returns `UnexpectedToken`. Advancing can also return lexer errors.
    pub fn expect(self: *Parser, t: TokenType) ParseError!Token {
        if (self.current.type != t) return ParseError.UnexpectedToken;
        const tok = self.current;
        try self.advance();
        return tok;
    }

    /// Peeks the type of the token *after* `self.current` without consuming
    /// it, via the lexer-position rewind idiom (checkpoint the lexer +
    /// `current`, advance once, read, restore everything).
    pub fn peekNextType(self: *Parser) ParseError!TokenType {
        return (try self.peekNextToken()).type;
    }

    /// Peeks the full `Token` *after* `self.current` without consuming
    /// it, via the lexer-position rewind idiom (checkpoint the lexer +
    /// `current`, advance once, read, restore everything).
    pub fn peekNextToken(self: *Parser) ParseError!Token {
        const saved_lexer = self.lexer.checkpoint();
        const saved_current = self.current;
        const saved_inv = self.current_template_invalid_escape;
        defer {
            self.lexer.restore(saved_lexer);
            self.current = saved_current;
            self.current_template_invalid_escape = saved_inv;
        }
        try self.advance();
        return self.current;
    }

    /// Pure token-skipping scan (not a real parse): from `self.current ==
    /// .punct_lparen`, counts paren depth to find the matching `)`, then
    /// checks whether the token right after it is `=>`. Fully rewound
    /// regardless of outcome -- this only *disambiguates*; the real
    /// parameter-list parsing happens afterward, for real, via a
    /// `FunctionHooks.parseArrowFunction` call starting fresh from the
    /// original `(`.
    fn scanConfirmsArrow(self: *Parser) ParseError!bool {
        const saved_lexer = self.lexer.checkpoint();
        const saved_current = self.current;
        const saved_inv = self.current_template_invalid_escape;
        defer {
            self.lexer.restore(saved_lexer);
            self.current = saved_current;
            self.current_template_invalid_escape = saved_inv;
        }
        var depth: i32 = 1;
        var tmpl_braces: [32]i32 = undefined;
        var tmpl_depth: usize = 0;
        try self.advance(); // past the opening '('
        while (depth > 0) {
            switch (self.current.type) {
                .punct_lparen => depth += 1,
                .punct_rparen => depth -= 1,
                .template_head => {
                    if (tmpl_depth < tmpl_braces.len) {
                        tmpl_braces[tmpl_depth] = 0;
                        tmpl_depth += 1;
                    }
                    try self.advanceWithContext(.regex_allowed);
                    continue;
                },
                .punct_lbrace => {
                    if (tmpl_depth > 0) tmpl_braces[tmpl_depth - 1] += 1;
                },
                .punct_rbrace => {
                    if (tmpl_depth > 0) {
                        if (tmpl_braces[tmpl_depth - 1] > 0) {
                            tmpl_braces[tmpl_depth - 1] -= 1;
                        } else {
                            self.lexer.pos = self.current.start;
                            self.lexer.line = self.current.line;
                            self.lexer.column = self.current.column;
                            const saved_cont = self.lexer.checkpoint();
                            const tok = self.lexer.continueTemplate() catch |err| switch (err) {
                                error.InvalidEscapeSequence, error.InvalidUnicodeEscape => blk: {
                                    self.lexer.restore(saved_cont);
                                    break :blk try self.scanRawTemplatePart(false, false);
                                },
                                else => return false,
                            };
                            if (tok.type == .template_tail) {
                                tmpl_depth -= 1;
                                const ctx: LexContext = if (regexAllowedAfter(tok.type)) .regex_allowed else .div_allowed;
                                try self.advanceWithContext(ctx);
                            } else {
                                try self.advanceWithContext(.regex_allowed);
                            }
                            continue;
                        }
                    }
                },
                .eof => return false,
                else => {},
            }
            try self.advance();
        }
        return self.current.type == .punct_arrow;
    }

    /// Current token is the contextual `async`. Confirms it heads an
    /// async arrow: the next token (same line -- no ASI break) begins an
    /// arrow head, either `ident =>` or `( ... ) =>`.
    fn scanConfirmsAsyncArrow(self: *Parser) ParseError!bool {
        const saved_lexer = self.lexer.checkpoint();
        const saved_current = self.current;
        defer {
            self.lexer.restore(saved_lexer);
            self.current = saved_current;
        }
        try self.advance(); // past `async`
        if (self.current.had_line_terminator_before) return false; // `async\n x =>` is not an async arrow
        if (self.current.type == .identifier) {
            return (try self.peekNextType()) == .punct_arrow;
        }
        if (self.current.type == .punct_lparen) {
            return self.scanConfirmsArrow();
        }
        return false;
    }

    fn newNode(self: *Parser, start: usize, end: usize, data: NodeData) ParseError!*Node {
        const node = try self.arena.create(Node);
        node.* = .{ .start = start, .end = end, .data = data };
        return node;
    }

    // ===== Entry point =====

    /// Parses the full Expression production (comma operator included).
    /// Returns an arena-owned tree, leaving `current` at the next token.
    /// Does not require end-of-input. Returns syntax, lexer, allocation or
    /// nesting-depth errors from `ParseError`.
    pub fn parseExpression(self: *Parser) ParseError!*Node {
        const first = try self.parseAssignment();
        if (self.current.type != .punct_comma) return first;
        var items: std.ArrayList(*Node) = .empty;
        try items.append(self.arena, first);
        while (self.current.type == .punct_comma) {
            try self.advance();
            try items.append(self.arena, try self.parseAssignment());
        }
        const last = items.items[items.items.len - 1];
        return self.newNode(first.start, last.end, .{ .sequence = try items.toOwnedSlice(self.arena) });
    }

    // ===== Assignment / Conditional / Short-circuit (&&, ||, ??) =====

    /// Public entry point for the AssignmentExpression production (no comma
    /// operator) -- needed by grammar positions that are spec'd one level
    /// below full `Expression`, e.g. a variable declarator's initializer or
    /// a `for-of` loop's iterable clause.
    /// Returns an arena-owned tree or syntax, lexer, allocation or nesting errors.
    pub fn parseAssignmentExpression(self: *Parser) ParseError!*Node {
        return self.parseAssignment();
    }

    fn parseAssignment(self: *Parser) ParseError!*Node {
        try self.checkStackDepth();
        // YieldExpression sits at AssignmentExpression level in the real
        // grammar. Outside generator bodies `yield` is simply reserved
        // (consistent with the engine's always-strict stance).
        if (self.current.type == .keyword_yield) {
            if (!self.yield_allowed) return ParseError.UnexpectedToken;
            const start = self.current.start;
            var end = self.current.end;
            try self.advance();
            // `yield* expr` delegates -- the `*` binds to yield before the
            // restricted-production check, and the argument is mandatory.
            if (self.current.type == .punct_star) {
                try self.advance();
                const a = try self.parseAssignment();
                return self.newNode(start, a.end, .{ .yield_expr = .{ .argument = a, .delegate = true } });
            }
            var argument: ?*Node = null;
            // Argument-less yield: a terminator follows, or ASI's
            // restricted-production rule (newline right after `yield`).
            const can_start = switch (self.current.type) {
                .punct_semi, .punct_rparen, .punct_rbrace, .punct_rbracket, .punct_comma, .punct_colon, .eof => false,
                else => !self.current.had_line_terminator_before,
            };
            if (can_start) {
                const a = try self.parseAssignment();
                argument = a;
                end = a.end;
            }
            return self.newNode(start, end, .{ .yield_expr = .{ .argument = argument } });
        }
        if (self.function_hooks) |h| {
            if (self.current.type == .identifier and try self.peekNextType() == .punct_arrow) {
                const start = self.current.start;
                const result = try h.parseArrowFunction(h.ctx, self);
                return self.newNode(start, result.end, .{ .function_like = result.node });
            }
            if (self.current.type == .punct_lparen and try self.scanConfirmsArrow()) {
                const start = self.current.start;
                const result = try h.parseArrowFunction(h.ctx, self);
                return self.newNode(start, result.end, .{ .function_like = result.node });
            }
            // Async arrows: `async x => ...` / `async (...) => ...`. The
            // hook consumes the leading `async` itself. (`async` NOT
            // followed on the same line by an arrow-shaped head stays an
            // ordinary identifier.)
            if (self.current.type == .identifier and
                std.mem.eql(u8, self.current.owned_value orelse self.current.lexeme, "async") and
                try self.scanConfirmsAsyncArrow())
            {
                const start = self.current.start;
                const result = try h.parseArrowFunction(h.ctx, self);
                return self.newNode(start, result.end, .{ .function_like = result.node });
            }
        }
        const left = try self.parseConditional();
        if (assignOpFor(self.current.type)) |op| {
            const target_ok = if (op == .assign and (left.data == .array_literal or left.data == .object_literal))
                isValidAssignmentPattern(left)
            else blk_at: {
                if (containsCoverInitName(left)) break :blk_at false;
                break :blk_at isValidAssignmentTarget(left);
            };
            if (!target_ok) return ParseError.InvalidAssignmentTarget;
            try self.advance();
            const saved_cover = self.cover_depth;
            self.cover_depth = 0;
            defer self.cover_depth = saved_cover;
            const right = try self.parseAssignment(); // right-associative
            return self.newNode(left.start, right.end, .{ .assignment = .{ .op = op, .target = left, .value = right } });
        }
        if (self.cover_depth == 0 and containsCoverInitName(left)) {
            const is_for_of = self.current.type == .identifier and
                std.mem.eql(u8, self.current.owned_value orelse self.current.lexeme, "of");
            const is_for_in = self.current.type == .punct_rparen and
                left.data == .binary and left.data.binary.op == .in and
                (left.data.binary.left.data == .array_literal or left.data.binary.left.data == .object_literal) and
                !containsCoverInitName(left.data.binary.right);
            if (!is_for_of and !is_for_in) return ParseError.UnexpectedToken;
        }
        return left;
    }

    fn parseConditional(self: *Parser) ParseError!*Node {
        const test_expr = try self.parseShortCircuit();
        if (self.current.type != .punct_question) return test_expr;
        try self.advance();
        const consequent = try self.parseAssignment();
        _ = try self.expect(.punct_colon);
        const alternate = try self.parseAssignment(); // right-associative nesting for chained ternaries
        return self.newNode(test_expr.start, alternate.end, .{ .conditional = .{ .test_expr = test_expr, .consequent = consequent, .alternate = alternate } });
    }

    /// ECMA-262's ShortCircuitExpression: either a LogicalORExpression tree
    /// (&&/|| freely mixed, && binding tighter) or a CoalesceExpression tree
    /// (?? chained over BitwiseOR-level operands) -- never both without
    /// explicit parens breaking up the levels.
    fn parseShortCircuit(self: *Parser) ParseError!*Node {
        const first = try self.parseBitOr();

        if (self.current.type == .punct_question_question) {
            var left = first;
            while (self.current.type == .punct_question_question) {
                try self.advance();
                const right = try self.parseBitOr();
                left = try self.newNode(left.start, right.end, .{ .logical = .{ .op = .nullish, .left = left, .right = right } });
            }
            if (self.current.type == .punct_ampamp or self.current.type == .punct_pipepipe) {
                return ParseError.NullishMixedWithLogical;
            }
            return left;
        }

        var left = first;
        while (self.current.type == .punct_ampamp) {
            try self.advance();
            const right = try self.parseBitOr();
            left = try self.newNode(left.start, right.end, .{ .logical = .{ .op = .and_op, .left = left, .right = right } });
        }
        while (self.current.type == .punct_pipepipe) {
            try self.advance();
            var right = try self.parseBitOr();
            while (self.current.type == .punct_ampamp) {
                try self.advance();
                const rhs = try self.parseBitOr();
                right = try self.newNode(right.start, rhs.end, .{ .logical = .{ .op = .and_op, .left = right, .right = rhs } });
            }
            left = try self.newNode(left.start, right.end, .{ .logical = .{ .op = .or_op, .left = left, .right = right } });
        }
        if (self.current.type == .punct_question_question) return ParseError.NullishMixedWithLogical;
        return left;
    }

    // ===== Binary operator precedence chain =====

    fn parseBinaryLevel(self: *Parser, comptime opFor: fn (TokenType) ?ast.BinaryOp, comptime next: fn (*Parser) ParseError!*Node) ParseError!*Node {
        var left = try next(self);
        while (opFor(self.current.type)) |op| {
            try self.advance();
            const right = try next(self);
            left = try self.newNode(left.start, right.end, .{ .binary = .{ .op = op, .left = left, .right = right } });
        }
        return left;
    }

    fn parseBitOr(self: *Parser) ParseError!*Node {
        return self.parseBinaryLevel(bitorOp, parseBitXor);
    }
    fn parseBitXor(self: *Parser) ParseError!*Node {
        return self.parseBinaryLevel(bitxorOp, parseBitAnd);
    }
    fn parseBitAnd(self: *Parser) ParseError!*Node {
        return self.parseBinaryLevel(bitandOp, parseEquality);
    }
    fn parseEquality(self: *Parser) ParseError!*Node {
        return self.parseBinaryLevel(equalityOp, parseRelational);
    }
    fn parseRelational(self: *Parser) ParseError!*Node {
        return self.parseBinaryLevel(relationalOp, parseShift);
    }
    fn parseShift(self: *Parser) ParseError!*Node {
        return self.parseBinaryLevel(shiftOp, parseAdditive);
    }
    fn parseAdditive(self: *Parser) ParseError!*Node {
        return self.parseBinaryLevel(additiveOp, parseMultiplicative);
    }
    fn parseMultiplicative(self: *Parser) ParseError!*Node {
        return self.parseBinaryLevel(multiplicativeOp, parseExponentiation);
    }

    fn parseExponentiation(self: *Parser) ParseError!*Node {
        const left = try self.parseUnary();
        if (self.current.type != .punct_starstar) return left;
        // ECMA-262 13.6: ExponentiationExpression : UpdateExpression ** ExponentiationExpression.
        // UpdateExpression (++ / -- pre or post) is allowed as the base;
        // other UnaryExpressions and AwaitExpression are SyntaxErrors.
        if (left.data == .unary) {
            switch (left.data.unary.op) {
                .pre_inc, .pre_dec, .post_inc, .post_dec => {},
                else => return ParseError.InvalidExponentiationOperand,
            }
        } else if (left.data == .await_expr) {
            return ParseError.InvalidExponentiationOperand;
        }
        try self.advance();
        const right = try self.parseExponentiation(); // right-associative
        return self.newNode(left.start, right.end, .{ .binary = .{ .op = .pow, .left = left, .right = right } });
    }

    // ===== Unary / postfix =====

    fn parseUnary(self: *Parser) ParseError!*Node {
        try self.checkStackDepth();
        // `await` is a contextual identifier that becomes a unary-level
        // operator only inside async function bodies and ES Modules.
        // Escaped `\u0061wait` is NOT a valid await keyword (ECMA-262 12.6).
        if (self.await_allowed and self.current.type == .identifier and
            (self.current.end - self.current.start) == 5 and
            std.mem.eql(u8, self.current.lexeme, "await"))
        {
            const start = self.current.start;
            try self.advanceWithContext(.regex_allowed);
            const operand = try self.parseUnary();
            return self.newNode(start, operand.end, .{ .await_expr = operand });
        }
        if (unaryOpFor(self.current.type)) |op| {
            const start = self.current.start;
            try self.advance();
            const operand = try self.parseUnary();
            return self.newNode(start, operand.end, .{ .unary = .{ .op = op, .operand = operand } });
        }
        if (self.current.type == .punct_plusplus or self.current.type == .punct_minusminus) {
            const is_inc = self.current.type == .punct_plusplus;
            const start = self.current.start;
            try self.advance();
            const operand = try self.parseUnary();
            if (!isValidAssignmentTarget(operand)) return ParseError.InvalidAssignmentTarget;
            return self.newNode(start, operand.end, .{ .unary = .{ .op = if (is_inc) .pre_inc else .pre_dec, .operand = operand } });
        }
        return self.parsePostfix();
    }

    fn parsePostfix(self: *Parser) ParseError!*Node {
        const operand = try self.parseMemberExpression();
        if ((self.current.type == .punct_plusplus or self.current.type == .punct_minusminus) and !self.current.had_line_terminator_before) {
            if (!isValidAssignmentTarget(operand)) return ParseError.InvalidAssignmentTarget;
            const op: ast.UnaryOp = if (self.current.type == .punct_plusplus) .post_inc else .post_dec;
            const end = self.current.end;
            try self.advance();
            return self.newNode(operand.start, end, .{ .unary = .{ .op = op, .operand = operand } });
        }
        return operand;
    }

    // ===== Member / New / Call =====

    fn parseArguments(self: *Parser) ParseError!ArgList {
        _ = try self.expect(.punct_lparen);
        var args: std.ArrayList(*Node) = .empty;
        while (self.current.type != .punct_rparen) {
            if (self.current.type == .punct_ellipsis) {
                const spread_start = self.current.start;
                try self.advance();
                const arg = try self.parseAssignment();
                try args.append(self.arena, try self.newNode(spread_start, arg.end, .{ .spread = arg }));
            } else {
                try args.append(self.arena, try self.parseAssignment());
            }
            if (self.current.type != .punct_rparen) _ = try self.expect(.punct_comma);
        }
        const end = self.current.end;
        try self.advance();
        return .{ .args = try args.toOwnedSlice(self.arena), .end = end };
    }

    /// Parses a TC39 Stage 3 Decorator (`@ DecoratorMemberExpression`,
    /// `@ DecoratorCallExpression`, or `@ DecoratorParenthesizedExpression`).
    pub fn parseDecorator(self: *Parser) ParseError!*Node {
        try self.checkStackDepth();
        _ = try self.expect(.punct_at);
        if (self.current.type == .punct_lparen) {
            const start = self.current.start;
            try self.advance();
            const saved_cover = self.cover_depth;
            self.cover_depth = 0;
            defer self.cover_depth = saved_cover;
            const expr = try self.parseExpression();
            const end = self.current.end;
            _ = try self.expect(.punct_rparen);
            return self.newNode(start, end, .{ .paren = expr });
        }
        const tok = self.current;
        if (tok.type != .identifier) return ParseError.UnexpectedToken;
        const ident_name = tok.owned_value orelse tok.lexeme;
        if (self.await_allowed and std.mem.eql(u8, ident_name, "await")) {
            return ParseError.UnexpectedToken;
        }
        try self.advance();
        var base = try self.newNode(tok.start, tok.end, .{ .identifier = ident_name });
        while (self.current.type == .punct_dot) {
            try self.advance();
            const prop = try self.parsePropertyNameAfterDot();
            base = try self.newNode(base.start, prop.end, .{
                .member = .{ .object = base, .property = prop, .computed = false, .optional = false },
            });
        }
        if (self.current.type == .punct_lparen) {
            const parsed = try self.parseArguments();
            base = try self.newNode(base.start, parsed.end, .{
                .call = .{ .callee = base, .args = parsed.args, .optional = false },
            });
        }
        return base;
    }

    fn parsePropertyNameAfterDot(self: *Parser) ParseError!*Node {
        const tok = self.current;
        // A `#name` private member access (`this.#x`, `obj?.#y`). The
        // identifier node keeps the leading '#' -- ordinary identifiers can
        // never contain one, so a non-computed member whose name starts
        // with '#' unambiguously means private access downstream.
        if (tok.type == .private_identifier) {
            const name = tok.owned_value orelse tok.lexeme;
            try self.advance();
            return self.newNode(tok.start, tok.end, .{ .identifier = name });
        }
        // IdentifierName: any identifier OR reserved keyword is valid after
        // `.`/`?.` (e.g. `obj.if`, `obj.class`).
        if (tok.type != .identifier and zlexer.keywordFromLexeme(tok.lexeme) == null) {
            return ParseError.UnexpectedToken;
        }
        const name = tok.owned_value orelse tok.lexeme;
        try self.advance();
        return self.newNode(tok.start, tok.end, .{ .identifier = name });
    }

    /// Chains `.prop`, `[expr]`, and (when `allow_calls`) `(...)`/`?.`
    /// suffixes onto `base_in`. `allow_calls` is false while parsing a
    /// `new` expression's callee: the call parens right after it belong to
    /// `new` itself (or to nothing, for `new Foo` with no parens at all),
    /// never to a nested call baked into the callee.
    fn parseMemberSuffixes(self: *Parser, base_in: *Node, comptime allow_calls: bool) ParseError!*Node {
        var base = base_in;
        var in_optional_chain = false;
        while (true) {
            if (self.current.type == .punct_dot) {
                try self.advance();
                const prop = try self.parsePropertyNameAfterDot();
                base = try self.newNode(base.start, prop.end, .{ .member = .{ .object = base, .property = prop, .computed = false, .optional = false } });
            } else if (self.current.type == .punct_lbracket) {
                try self.advance();
                const prop = try self.parseExpression();
                const end = self.current.end;
                _ = try self.expect(.punct_rbracket);
                base = try self.newNode(base.start, end, .{ .member = .{ .object = base, .property = prop, .computed = true, .optional = false } });
            } else if (allow_calls and self.current.type == .punct_question_dot) {
                in_optional_chain = true;
                try self.advance();
                if (self.current.type == .punct_lbracket) {
                    try self.advance();
                    const prop = try self.parseExpression();
                    const end = self.current.end;
                    _ = try self.expect(.punct_rbracket);
                    base = try self.newNode(base.start, end, .{ .member = .{ .object = base, .property = prop, .computed = true, .optional = true } });
                } else if (self.current.type == .punct_lparen) {
                    const parsed = try self.parseArguments();
                    base = try self.newNode(base.start, parsed.end, .{ .call = .{ .callee = base, .args = parsed.args, .optional = true } });
                } else {
                    const prop = try self.parsePropertyNameAfterDot();
                    base = try self.newNode(base.start, prop.end, .{ .member = .{ .object = base, .property = prop, .computed = false, .optional = true } });
                }
            } else if (allow_calls and self.current.type == .punct_lparen) {
                const parsed = try self.parseArguments();
                base = try self.newNode(base.start, parsed.end, .{ .call = .{ .callee = base, .args = parsed.args, .optional = false } });
            } else if (self.current.type == .template_no_substitution or self.current.type == .template_head) {
                if (in_optional_chain) return ParseError.UnexpectedToken;
                if (base.data == .new_expr and base.data.new_expr.args == null) return ParseError.UnexpectedToken;
                base = try self.parseTaggedTemplate(base);
            } else {
                break;
            }
        }
        return base;
    }

    fn parseMemberExpressionImpl(self: *Parser, comptime allow_calls: bool) ParseError!*Node {
        try self.checkStackDepth();
        var base: *Node = undefined;
        if (self.current.type == .keyword_new) {
            const start = self.current.start;
            try self.advance();
            if (self.current.type == .punct_dot) {
                try self.advance();
                if (self.current.type != .identifier or (self.current.end - self.current.start) != 6 or !std.mem.eql(u8, self.current.lexeme, "target")) {
                    return ParseError.UnexpectedToken;
                }
                if (!self.new_target_allowed) return ParseError.UnexpectedToken;
                const end = self.current.end;
                try self.advance();
                base = try self.newNode(start, end, .{ .new_target = {} });
            } else {
                // `new`'s own callee never claims a trailing '(' as a nested
                // call -- that '(' belongs to this `new`, or to nothing.
                const callee = try self.parseMemberExpressionImpl(false);
                var end = callee.end;
                var args: ?[]const *Node = null;
                if (self.current.type == .punct_lparen) {
                    const parsed = try self.parseArguments();
                    args = parsed.args;
                    end = parsed.end;
                }
                base = try self.newNode(start, end, .{ .new_expr = .{ .callee = callee, .args = args } });
            }
        } else if (self.current.type == .keyword_import) {
            const start = self.current.start;
            try self.advance();
            if (self.current.type == .punct_dot) {
                try self.advance();
                if (self.current.type != .identifier) return ParseError.UnexpectedToken;
                const raw_len = self.current.end - self.current.start;
                if (raw_len == 4 and std.mem.eql(u8, self.current.lexeme, "meta")) {
                    if (!self.import_meta_allowed) return ParseError.UnexpectedToken;
                    const end = self.current.end;
                    try self.advance();
                    base = try self.newNode(start, end, .{ .import_meta = {} });
                } else if (raw_len == 5 and std.mem.eql(u8, self.current.lexeme, "defer")) {
                    try self.advance();
                    if (!allow_calls or self.current.type != .punct_lparen) return ParseError.UnexpectedToken;
                    base = try self.parseImportCallArgs(start, .defer_phase);
                } else if (raw_len == 6 and std.mem.eql(u8, self.current.lexeme, "source")) {
                    try self.advance();
                    if (!allow_calls or self.current.type != .punct_lparen) return ParseError.UnexpectedToken;
                    base = try self.parseImportCallArgs(start, .source);
                } else {
                    return ParseError.UnexpectedToken;
                }
            } else if (self.current.type == .punct_lparen) {
                // ECMA-262 13.3.10 ImportCall is a CallExpression, not a
                // MemberExpression (`new import(x)` is a SyntaxError).
                if (!allow_calls) return ParseError.UnexpectedToken;
                base = try self.parseImportCallArgs(start, .evaluation);
            } else {
                return ParseError.UnexpectedToken;
            }
        } else {
            base = try self.parsePrimary();
        }
        return self.parseMemberSuffixes(base, allow_calls);
    }

    fn parseImportCallArgs(self: *Parser, start: usize, phase: ast.ImportPhase) ParseError!*Node {
        try self.advance(); // consume '('
        if (self.current.type == .punct_rparen or self.current.type == .punct_ellipsis) {
            return ParseError.UnexpectedToken;
        }
        const specifier = try self.parseAssignment();
        var options: ?*Node = null;
        if (self.current.type == .punct_comma) {
            try self.advance(); // consume ','
            if (self.current.type != .punct_rparen) {
                if (self.current.type == .punct_ellipsis) {
                    return ParseError.UnexpectedToken;
                }
                options = try self.parseAssignment();
                if (self.current.type == .punct_comma) {
                    try self.advance(); // optional trailing comma
                }
            }
        }
        const rparen = try self.expect(.punct_rparen);
        return self.newNode(start, rparen.end, .{ .import_call = .{
            .specifier = specifier,
            .options = options,
            .phase = phase,
        } });
    }

    fn parseMemberExpression(self: *Parser) ParseError!*Node {
        return self.parseMemberExpressionImpl(true);
    }

    // ===== Primary expressions =====

    fn parsePrimary(self: *Parser) ParseError!*Node {
        const tok = self.current;
        switch (tok.type) {
            .numeric_literal => {
                try self.advance();
                return self.newNode(tok.start, tok.end, .{ .number_literal = tok.numeric_value.? });
            },
            .private_identifier => {
                // `#x in obj` (private brand check) -- the only place the
                // real grammar allows a bare private name in an expression.
                // Parsed permissively as a '#'-prefixed identifier node;
                // the evaluator restricts it to the `in` form (narrowed).
                try self.advance();
                return self.newNode(tok.start, tok.end, .{ .identifier = tok.owned_value orelse tok.lexeme });
            },
            .bigint_literal => {
                try self.advance();
                return self.newNode(tok.start, tok.end, .{ .bigint_literal = tok.owned_value orelse tok.lexeme });
            },
            .string_literal => {
                try self.advance();
                const value = tok.owned_value orelse tok.lexeme[1 .. tok.lexeme.len - 1];
                return self.newNode(tok.start, tok.end, .{ .string_literal = value });
            },
            .keyword_true => {
                try self.advance();
                return self.newNode(tok.start, tok.end, .{ .boolean_literal = true });
            },
            .keyword_false => {
                try self.advance();
                return self.newNode(tok.start, tok.end, .{ .boolean_literal = false });
            },
            .keyword_null => {
                try self.advance();
                return self.newNode(tok.start, tok.end, .{ .null_literal = {} });
            },
            .keyword_this => {
                try self.advance();
                return self.newNode(tok.start, tok.end, .{ .this_expr = {} });
            },
            .identifier => {
                // `async function ...` at expression position: hand the
                // whole thing (async included) to the function hook.
                if (self.function_hooks) |h| {
                    if ((tok.end - tok.start) == 5 and std.mem.eql(u8, tok.lexeme, "async")) {
                        const next_tok = try self.peekNextToken();
                        if (next_tok.type == .keyword_function and !next_tok.had_line_terminator_before) {
                            const result = try h.parseFunctionExpression(h.ctx, self);
                            return self.newNode(tok.start, result.end, .{ .function_like = result.node });
                        }
                    }
                }
                const ident_name = tok.owned_value orelse tok.lexeme;
                if (self.await_allowed and std.mem.eql(u8, ident_name, "await")) {
                    return ParseError.UnexpectedToken;
                }
                try self.advance();
                return self.newNode(tok.start, tok.end, .{ .identifier = ident_name });
            },
            .template_no_substitution, .template_head => return self.parseTemplateLiteral(),
            .regex_literal => {
                try self.advance();
                return self.newNode(tok.start, tok.end, .{ .regex_literal = .{ .pattern = tok.lexeme, .flags = tok.regex_flags.? } });
            },
            .punct_lparen => {
                const start = tok.start;
                try self.advance();
                const saved_cover = self.cover_depth;
                self.cover_depth = 0;
                defer self.cover_depth = saved_cover;
                const expr = try self.parseExpression();
                const end = self.current.end;
                _ = try self.expect(.punct_rparen);
                return self.newNode(start, end, .{ .paren = expr });
            },
            .punct_lbracket => return self.parseArrayLiteral(),
            .punct_lbrace => return self.parseObjectLiteral(),
            .keyword_function => if (self.function_hooks) |h| {
                const result = try h.parseFunctionExpression(h.ctx, self);
                return self.newNode(tok.start, result.end, .{ .function_like = result.node });
            } else return ParseError.UnexpectedToken,
            .keyword_class, .punct_at => if (self.function_hooks) |h| {
                const result = try h.parseClassExpression(h.ctx, self);
                return self.newNode(tok.start, result.end, .{ .class_like = result.node });
            } else return ParseError.UnexpectedToken,
            .keyword_super => {
                try self.advance();
                return self.newNode(tok.start, tok.end, .{ .super_expr = {} });
            },
            else => return ParseError.UnexpectedToken,
        }
    }

    fn parseArrayLiteral(self: *Parser) ParseError!*Node {
        const start = self.current.start;
        try self.advance(); // '['
        self.cover_depth += 1;
        defer self.cover_depth -= 1;
        var elements: std.ArrayList(?*Node) = .empty;
        while (self.current.type != .punct_rbracket) {
            if (self.current.type == .punct_comma) {
                try elements.append(self.arena, null); // elision hole
                try self.advance();
                continue;
            }
            if (self.current.type == .punct_ellipsis) {
                const spread_start = self.current.start;
                try self.advance();
                const arg = try self.parseAssignment();
                try elements.append(self.arena, try self.newNode(spread_start, arg.end, .{ .spread = arg }));
            } else {
                try elements.append(self.arena, try self.parseAssignment());
            }
            if (self.current.type != .punct_rbracket) _ = try self.expect(.punct_comma);
        }
        const end = self.current.end;
        try self.advance();
        return self.newNode(start, end, .{ .array_literal = try elements.toOwnedSlice(self.arena) });
    }

    fn parseObjectLiteral(self: *Parser) ParseError!*Node {
        const start = self.current.start;
        try self.advance(); // '{'
        self.cover_depth += 1;
        defer self.cover_depth -= 1;
        var elements: std.ArrayList(ast.ObjectLiteralElement) = .empty;
        while (self.current.type != .punct_rbrace) {
            if (self.current.type == .punct_ellipsis) {
                const spread_start = self.current.start;
                try self.advance();
                const arg = try self.parseAssignment();
                try elements.append(self.arena, .{ .spread = try self.newNode(spread_start, arg.end, .{ .spread = arg }) });
            } else {
                try elements.append(self.arena, .{ .property = try self.parseObjectProperty() });
            }
            if (self.current.type != .punct_rbrace) _ = try self.expect(.punct_comma);
        }
        const end = self.current.end;
        // This `}` closes an object literal, not a block -- division, not
        // regex, follows (e.g. `({}) / 2`). Explicit, not inferred: see
        // `regexAllowedAfter`'s doc comment.
        try self.advanceWithContext(.div_allowed);
        return self.newNode(start, end, .{ .object_literal = try elements.toOwnedSlice(self.arena) });
    }

    const ParsedKey = struct { key: *Node, computed: bool, name: []const u8 };

    fn parsePropertyKey(self: *Parser) ParseError!ParsedKey {
        if (self.current.type == .punct_lbracket) {
            try self.advance();
            const saved_cover = self.cover_depth;
            self.cover_depth = 0;
            defer self.cover_depth = saved_cover;
            const key = try self.parseAssignment();
            _ = try self.expect(.punct_rbracket);
            return .{ .key = key, .computed = true, .name = "" };
        }
        const tok = self.current;
        switch (tok.type) {
            .identifier => {
                const text = tok.owned_value orelse tok.lexeme;
                const key = try self.newNode(tok.start, tok.end, .{ .identifier = text });
                try self.advance();
                return .{ .key = key, .computed = false, .name = text };
            },
            .string_literal => {
                const v = tok.owned_value orelse tok.lexeme[1 .. tok.lexeme.len - 1];
                const key = try self.newNode(tok.start, tok.end, .{ .string_literal = v });
                try self.advance();
                return .{ .key = key, .computed = false, .name = v };
            },
            .numeric_literal => {
                const key = try self.newNode(tok.start, tok.end, .{ .number_literal = tok.numeric_value.? });
                try self.advance();
                return .{ .key = key, .computed = false, .name = "" };
            },
            .bigint_literal => {
                const raw = tok.owned_value orelse tok.lexeme;
                const dec = try formatBigIntKey(self.arena, raw);
                const key = try self.newNode(tok.start, tok.end, .{ .string_literal = dec });
                try self.advance();
                return .{ .key = key, .computed = false, .name = dec };
            },
            else => {
                // Reserved words are valid (unquoted) property keys too, e.g. `{ if: 1 }`.
                if (zlexer.keywordFromLexeme(tok.lexeme) != null) {
                    const key = try self.newNode(tok.start, tok.end, .{ .identifier = tok.lexeme });
                    try self.advance();
                    return .{ .key = key, .computed = false, .name = tok.lexeme };
                }
                return ParseError.UnexpectedToken;
            },
        }
    }

    /// Key (and `get`/`set`) already consumed; `self.current` is the `(`
    /// of the parameter list. Body parsing needs statement grammar this
    /// repo doesn't have -- without hooks installed, methods are a plain
    /// UnexpectedToken.
    fn finishMethodProperty(self: *Parser, kind: MethodKind, parsed: ParsedKey, is_generator: bool, is_async: bool) ParseError!ast.ObjectProperty {
        const h = self.function_hooks orelse return ParseError.UnexpectedToken;
        const start = self.current.start;
        const result = try h.parseMethod(h.ctx, self, kind, parsed.name, is_generator, is_async);
        const value = try self.newNode(start, result.end, .{ .function_like = result.node });
        const pkind: ast.PropertyKind = switch (kind) {
            .method => .method,
            .get => .get,
            .set => .set,
        };
        return .{ .key = parsed.key, .value = value, .computed = parsed.computed, .shorthand = false, .kind = pkind };
    }

    /// True when the contextual identifier `async`/`get`/`set` at the
    /// current position actually prefixes a method (a real key follows),
    /// vs. being an ordinary key itself (`{ async: 1 }`, `{ get }`).
    fn contextualPrefixIsMethod(self: *Parser) ParseError!bool {
        return switch (try self.peekNextType()) {
            .punct_colon, .punct_comma, .punct_rbrace, .punct_lparen, .punct_assign => false,
            else => true,
        };
    }

    fn parseObjectProperty(self: *Parser) ParseError!ast.ObjectProperty {
        var is_generator = false;
        var is_async = false;

        // `async` method prefix (contextual): `{ async m() {} }`,
        // `{ async *g() {} }`. Not a prefix in `{ async: 1 }` / `{ async }`.
        // (A line terminator BEFORE `async` is fine -- a property can
        // start on a new line; the restricted `async [no LT] name` rule
        // is a narrowing we don't enforce.)
        if (self.current.type == .identifier and
            std.mem.eql(u8, self.current.owned_value orelse self.current.lexeme, "async"))
        {
            if (try self.contextualPrefixIsMethod()) {
                is_async = true;
                try self.advance();
            }
        }
        // `*` generator prefix: `{ *g() {} }`, `{ async *g() {} }`.
        if (self.current.type == .punct_star) {
            is_generator = true;
            try self.advance();
        }
        if (is_generator or is_async) {
            const parsed = try self.parsePropertyKey();
            return self.finishMethodProperty(.method, parsed, is_generator, is_async);
        }

        // Accessor detection: identifier `get`/`set` followed by anything
        // that is NOT `:`/`,`/`}`/`(`/`=` means a real key comes next
        // (`get x() {}`). The excluded cases keep get/set as an ordinary
        // key: `{get: 1}`, `{get}`, `{get, ...}`, `{get() {}}`.
        if (self.current.type == .identifier) {
            const lex = self.current.owned_value orelse self.current.lexeme;
            const accessor: ?MethodKind = if (std.mem.eql(u8, lex, "get"))
                .get
            else if (std.mem.eql(u8, lex, "set"))
                .set
            else
                null;
            if (accessor) |kind| {
                if (try self.contextualPrefixIsMethod()) {
                    try self.advance(); // 'get' / 'set'
                    const parsed = try self.parsePropertyKey();
                    return self.finishMethodProperty(kind, parsed, false, false);
                }
            }
        }

        const parsed = try self.parsePropertyKey();
        if (self.current.type == .punct_lparen) {
            return self.finishMethodProperty(.method, parsed, false, false);
        }
        if (!parsed.computed and parsed.key.data == .identifier and (self.current.type == .punct_comma or self.current.type == .punct_rbrace)) {
            if (self.await_allowed and std.mem.eql(u8, parsed.key.data.identifier, "await")) {
                return ParseError.UnexpectedToken;
            }
            // Shorthand `{x}` -- value is the same identifier node as the key.
            return .{ .key = parsed.key, .value = parsed.key, .computed = false, .shorthand = true, .kind = .init };
        }
        if (!parsed.computed and parsed.key.data == .identifier and self.current.type == .punct_assign) {
            if (self.await_allowed and std.mem.eql(u8, parsed.key.data.identifier, "await")) {
                return ParseError.UnexpectedToken;
            }
            // CoverInitializedName `{ x = default }` -- valid only inside
            // destructuring assignment targets or for-of/for-in heads;
            // rejected by `parseAssignment` if used as a plain object literal.
            try self.advance(); // '='
            const saved_cover = self.cover_depth;
            self.cover_depth = 0;
            defer self.cover_depth = saved_cover;
            const init_val = try self.parseAssignment();
            const assign_node = try self.newNode(parsed.key.start, init_val.end, .{ .assignment = .{
                .op = .assign,
                .target = parsed.key,
                .value = init_val,
            } });
            return .{ .key = parsed.key, .value = assign_node, .computed = false, .shorthand = true, .kind = .init };
        }
        _ = try self.expect(.punct_colon);
        const value = try self.parseAssignment();
        return .{ .key = parsed.key, .value = value, .computed = parsed.computed, .shorthand = false, .kind = .init };
    }

    // ===== Template literals =====

    fn rawInner(tok: Token) []const u8 {
        var s = tok.lexeme[1..]; // strip leading '`' or '}'
        if (tok.type == .template_head or tok.type == .template_middle) {
            s = s[0 .. s.len - 2]; // strip trailing "${"
        } else {
            s = s[0 .. s.len - 1]; // strip trailing '`'
        }
        return s;
    }

    fn templateRawContent(arena: Allocator, tok: Token) ParseError![]const u8 {
        const inner = rawInner(tok);
        if (std.mem.indexOfScalar(u8, inner, '\r') == null) return inner;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < inner.len) {
            if (inner[i] == '\r') {
                try out.append(arena, '\n');
                i += 1;
                if (i < inner.len and inner[i] == '\n') i += 1;
            } else {
                try out.append(arena, inner[i]);
                i += 1;
            }
        }
        return try out.toOwnedSlice(arena);
    }

    /// Returns true if `inner` (the raw template segment between delimiters)
    /// contains a legacy octal or non-octal decimal escape (`\1`..`\9`, or
    /// `\0` followed by any ASCII digit), which ECMA-262 12.9.6 forbids in
    /// untagged templates and turns into `cooked = null` in tagged templates.
    fn hasInvalidTemplateEscape(inner: []const u8) bool {
        var i: usize = 0;
        while (i < inner.len) {
            if (inner[i] == '\\') {
                if (i + 1 >= inner.len) return true;
                const c = inner[i + 1];
                if (c >= '1' and c <= '9') return true;
                if (c == '0' and i + 2 < inner.len and inner[i + 2] >= '0' and inner[i + 2] <= '9') return true;
                if (c == '\r' and i + 2 < inner.len and inner[i + 2] == '\n') {
                    i += 3;
                } else {
                    i += 2;
                }
            } else {
                i += 1;
            }
        }
        return false;
    }

    fn tryScanRawTemplateHead(self: *Parser) ParseError!?Token {
        const src = self.lexer.source;
        var had_lt = false;
        while (self.lexer.pos < src.len) {
            const c = src[self.lexer.pos];
            if (c == ' ' or c == '\t' or c == 0x0B or c == 0x0C) {
                self.lexer.pos += 1;
                self.lexer.column += 1;
            } else if (c == '\n') {
                self.lexer.pos += 1;
                self.lexer.line += 1;
                self.lexer.column = 1;
                had_lt = true;
            } else if (c == '\r') {
                self.lexer.pos += 1;
                if (self.lexer.pos < src.len and src[self.lexer.pos] == '\n') self.lexer.pos += 1;
                self.lexer.line += 1;
                self.lexer.column = 1;
                had_lt = true;
            } else if (c == 0xE2 and self.lexer.pos + 2 < src.len and src[self.lexer.pos + 1] == 0x80 and (src[self.lexer.pos + 2] == 0xA8 or src[self.lexer.pos + 2] == 0xA9)) {
                self.lexer.pos += 3;
                self.lexer.line += 1;
                self.lexer.column = 1;
                had_lt = true;
            } else if (c == '/' and self.lexer.pos + 1 < src.len and src[self.lexer.pos + 1] == '/') {
                self.lexer.pos += 2;
                self.lexer.column += 2;
                while (self.lexer.pos < src.len and src[self.lexer.pos] != '\n' and src[self.lexer.pos] != '\r') {
                    self.lexer.pos += 1;
                    self.lexer.column += 1;
                }
            } else if (c == '/' and self.lexer.pos + 1 < src.len and src[self.lexer.pos + 1] == '*') {
                self.lexer.pos += 2;
                self.lexer.column += 2;
                while (self.lexer.pos + 1 < src.len and !(src[self.lexer.pos] == '*' and src[self.lexer.pos + 1] == '/')) {
                    if (src[self.lexer.pos] == '\n') {
                        self.lexer.pos += 1;
                        self.lexer.line += 1;
                        self.lexer.column = 1;
                        had_lt = true;
                    } else if (src[self.lexer.pos] == '\r') {
                        self.lexer.pos += 1;
                        if (self.lexer.pos < src.len and src[self.lexer.pos] == '\n') self.lexer.pos += 1;
                        self.lexer.line += 1;
                        self.lexer.column = 1;
                        had_lt = true;
                    } else {
                        self.lexer.pos += 1;
                        self.lexer.column += 1;
                    }
                }
                if (self.lexer.pos + 1 < src.len) {
                    self.lexer.pos += 2;
                    self.lexer.column += 2;
                }
            } else {
                break;
            }
        }
        if (self.lexer.pos >= src.len or src[self.lexer.pos] != '`') return null;
        return try self.scanRawTemplatePart(true, had_lt);
    }

    fn scanRawTemplatePart(self: *Parser, is_head: bool, had_lt: bool) ParseError!Token {
        const src = self.lexer.source;
        const start = self.lexer.pos;
        const line = self.lexer.line;
        const col = self.lexer.column;
        self.lexer.pos += 1; // leading '`' or '}'
        self.lexer.column += 1;
        while (self.lexer.pos < src.len) {
            const c = src[self.lexer.pos];
            if (c == '`') {
                self.lexer.pos += 1;
                self.lexer.column += 1;
                return .{
                    .type = if (is_head) .template_no_substitution else .template_tail,
                    .lexeme = src[start..self.lexer.pos],
                    .start = start,
                    .end = self.lexer.pos,
                    .line = line,
                    .column = col,
                    .had_line_terminator_before = had_lt,
                };
            }
            if (c == '$' and self.lexer.pos + 1 < src.len and src[self.lexer.pos + 1] == '{') {
                self.lexer.pos += 2;
                self.lexer.column += 2;
                return .{
                    .type = if (is_head) .template_head else .template_middle,
                    .lexeme = src[start..self.lexer.pos],
                    .start = start,
                    .end = self.lexer.pos,
                    .line = line,
                    .column = col,
                    .had_line_terminator_before = had_lt,
                };
            }
            if (c == '\\') {
                self.lexer.pos += 1;
                self.lexer.column += 1;
                if (self.lexer.pos >= src.len) return ParseError.UnterminatedTemplate;
                const esc = src[self.lexer.pos];
                if (esc == '\r') {
                    self.lexer.pos += 1;
                    if (self.lexer.pos < src.len and src[self.lexer.pos] == '\n') self.lexer.pos += 1;
                    self.lexer.line += 1;
                    self.lexer.column = 1;
                } else if (esc == '\n') {
                    self.lexer.pos += 1;
                    self.lexer.line += 1;
                    self.lexer.column = 1;
                } else {
                    self.lexer.pos += 1;
                    self.lexer.column += 1;
                }
                continue;
            }
            if (c == '\r') {
                self.lexer.pos += 1;
                if (self.lexer.pos < src.len and src[self.lexer.pos] == '\n') self.lexer.pos += 1;
                self.lexer.line += 1;
                self.lexer.column = 1;
            } else if (c == '\n') {
                self.lexer.pos += 1;
                self.lexer.line += 1;
                self.lexer.column = 1;
            } else {
                self.lexer.pos += 1;
                self.lexer.column += 1;
            }
        }
        return ParseError.UnterminatedTemplate;
    }

    fn templateContent(tok: Token) []const u8 {
        if (tok.owned_value) |v| return v;
        return rawInner(tok);
    }

    /// Implements the same lexer/parser cooperation pattern proven by
    /// z-lexer's own tests/template_test.zig TemplateDriver, now as
    /// production code: a real recursive-descent parser gets brace-depth
    /// tracking "for free" through its own call structure -- any '{' opened
    /// while parsing the substitution expression (e.g. an object literal)
    /// is already closed by its own parseObjectLiteral() call before control
    /// returns here, so whatever '}' `self.current` holds when
    /// parseExpression() returns must be this substitution's own closing
    /// delimiter.
    fn parseTemplateLiteral(self: *Parser) ParseError!*Node {
        const start = self.current.start;
        var quasis: std.ArrayList([]const u8) = .empty;
        var expressions: std.ArrayList(*Node) = .empty;

        var tok = self.current;
        if (self.current_template_invalid_escape or hasInvalidTemplateEscape(rawInner(tok))) {
            return ParseError.InvalidEscapeSequence;
        }
        try quasis.append(self.arena, templateContent(tok));

        if (tok.type == .template_no_substitution) {
            const end = tok.end;
            try self.advance();
            return self.newNode(start, end, .{ .template_literal = .{
                .quasis = try quasis.toOwnedSlice(self.arena),
                .expressions = try expressions.toOwnedSlice(self.arena),
            } });
        }

        try self.advanceWithContext(.regex_allowed); // enter the first substitution
        while (true) {
            try expressions.append(self.arena, try self.parseExpression());

            if (self.current.type != .punct_rbrace) return ParseError.UnexpectedToken;
            self.lexer.pos = self.current.start;
            self.lexer.line = self.current.line;
            self.lexer.column = self.current.column;
            tok = try self.lexer.continueTemplate();
            if (hasInvalidTemplateEscape(rawInner(tok))) return ParseError.InvalidEscapeSequence;
            try quasis.append(self.arena, templateContent(tok));

            if (tok.type == .template_tail) {
                const end = tok.end;
                const ctx: LexContext = if (regexAllowedAfter(tok.type)) .regex_allowed else .div_allowed;
                try self.advanceWithContext(ctx);
                return self.newNode(start, end, .{ .template_literal = .{
                    .quasis = try quasis.toOwnedSlice(self.arena),
                    .expressions = try expressions.toOwnedSlice(self.arena),
                } });
            }
            try self.advanceWithContext(.regex_allowed); // template_middle: another substitution follows
        }
    }

    fn parseTaggedTemplate(self: *Parser, tag: *Node) ParseError!*Node {
        var cooked: std.ArrayList(?[]const u8) = .empty;
        var raw: std.ArrayList([]const u8) = .empty;
        var expressions: std.ArrayList(*Node) = .empty;

        var tok = self.current;
        const first_invalid = self.current_template_invalid_escape or hasInvalidTemplateEscape(rawInner(tok));
        try raw.append(self.arena, try templateRawContent(self.arena, tok));
        try cooked.append(self.arena, if (first_invalid) null else templateContent(tok));

        if (tok.type == .template_no_substitution) {
            const end = tok.end;
            try self.advance();
            return self.newNode(tag.start, end, .{ .tagged_template = .{
                .tag = tag,
                .cooked = try cooked.toOwnedSlice(self.arena),
                .raw = try raw.toOwnedSlice(self.arena),
                .expressions = try expressions.toOwnedSlice(self.arena),
            } });
        }

        try self.advanceWithContext(.regex_allowed);
        while (true) {
            try expressions.append(self.arena, try self.parseExpression());

            if (self.current.type != .punct_rbrace) return ParseError.UnexpectedToken;
            self.lexer.pos = self.current.start;
            self.lexer.line = self.current.line;
            self.lexer.column = self.current.column;
            const saved_cont = self.lexer.checkpoint();
            var part_invalid = false;
            tok = self.lexer.continueTemplate() catch |err| switch (err) {
                error.InvalidEscapeSequence, error.InvalidUnicodeEscape => blk: {
                    self.lexer.restore(saved_cont);
                    part_invalid = true;
                    break :blk try self.scanRawTemplatePart(false, false);
                },
                else => return err,
            };
            if (!part_invalid and hasInvalidTemplateEscape(rawInner(tok))) part_invalid = true;
            try raw.append(self.arena, try templateRawContent(self.arena, tok));
            try cooked.append(self.arena, if (part_invalid) null else templateContent(tok));

            if (tok.type == .template_tail) {
                const end = tok.end;
                const ctx: LexContext = if (regexAllowedAfter(tok.type)) .regex_allowed else .div_allowed;
                try self.advanceWithContext(ctx);
                return self.newNode(tag.start, end, .{ .tagged_template = .{
                    .tag = tag,
                    .cooked = try cooked.toOwnedSlice(self.arena),
                    .raw = try raw.toOwnedSlice(self.arena),
                    .expressions = try expressions.toOwnedSlice(self.arena),
                } });
            }
            try self.advanceWithContext(.regex_allowed);
        }
    }
};
