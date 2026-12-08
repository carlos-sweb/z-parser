const std = @import("std");
const testing = std.testing;
const zparser = @import("zparser");
const helpers = @import("helpers.zig");

test "member access: a.b.c" {
    try helpers.parseAndCheck("a.b.c", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .member);
            try testing.expectEqualStrings("c", node.data.member.property.data.identifier);
            try testing.expect(!node.data.member.computed);
            const inner = node.data.member.object;
            try testing.expect(inner.data == .member);
            try testing.expectEqualStrings("b", inner.data.member.property.data.identifier);
        }
    }.check);
}

test "computed member access: a[b]" {
    try helpers.parseAndCheck("a[b]", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .member);
            try testing.expect(node.data.member.computed);
        }
    }.check);
}

test "call expression: f(1, 2)" {
    try helpers.parseAndCheck("f(1, 2)", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .call);
            try testing.expectEqual(@as(usize, 2), node.data.call.args.len);
            try testing.expect(!node.data.call.optional);
        }
    }.check);
}

test "chained calls and member access: f().g.h()" {
    try helpers.parseAndCheck("f().g.h()", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .call); // outermost: h()
            const h_member = node.data.call.callee;
            try testing.expect(h_member.data == .member);
            try testing.expectEqualStrings("h", h_member.data.member.property.data.identifier);
            const g_member = h_member.data.member.object;
            try testing.expect(g_member.data == .member);
            try testing.expectEqualStrings("g", g_member.data.member.property.data.identifier);
            try testing.expect(g_member.data.member.object.data == .call); // f()
        }
    }.check);
}

test "optional chaining: a?.b, a?.[b], a?.()" {
    try helpers.parseAndCheck("a?.b", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .member);
            try testing.expect(node.data.member.optional);
        }
    }.check);
    try helpers.parseAndCheck("a?.[b]", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .member);
            try testing.expect(node.data.member.optional);
            try testing.expect(node.data.member.computed);
        }
    }.check);
    try helpers.parseAndCheck("a?.()", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .call);
            try testing.expect(node.data.call.optional);
        }
    }.check);
}

test "optional chaining short-circuits the rest of the chain: a?.b.c" {
    try helpers.parseAndCheck("a?.b.c", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .member);
            try testing.expectEqualStrings("c", node.data.member.property.data.identifier);
            try testing.expect(!node.data.member.optional);
            try testing.expect(node.data.member.object.data.member.optional);
        }
    }.check);
}

test "new Foo() vs new Foo (no parens) vs new Foo.Bar()" {
    try helpers.parseAndCheck("new Foo()", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .new_expr);
            try testing.expect(node.data.new_expr.args != null);
            try testing.expectEqual(@as(usize, 0), node.data.new_expr.args.?.len);
        }
    }.check);
    try helpers.parseAndCheck("new Foo", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .new_expr);
            try testing.expect(node.data.new_expr.args == null);
        }
    }.check);
    try helpers.parseAndCheck("new Foo.Bar()", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .new_expr);
            try testing.expect(node.data.new_expr.callee.data == .member);
        }
    }.check);
}

test "new new Foo()() parses as new (new Foo())()" {
    try helpers.parseAndCheck("new new Foo()()", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .new_expr);
            try testing.expect(node.data.new_expr.args != null);
            try testing.expectEqual(@as(usize, 0), node.data.new_expr.args.?.len);
            const inner = node.data.new_expr.callee;
            try testing.expect(inner.data == .new_expr);
            try testing.expectEqualStrings("Foo", inner.data.new_expr.callee.data.identifier);
        }
    }.check);
}

test "spread in call arguments: f(...a, b)" {
    try helpers.parseAndCheck("f(...a, b)", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .call);
            try testing.expectEqual(@as(usize, 2), node.data.call.args.len);
            try testing.expect(node.data.call.args[0].data == .spread);
        }
    }.check);
}

test "prefix and postfix increment, assignment target validation" {
    try helpers.parseAndCheck("++a", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .unary);
            try testing.expectEqual(zparser.UnaryOp.pre_inc, node.data.unary.op);
        }
    }.check);
    try helpers.parseAndCheck("a++", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .unary);
            try testing.expectEqual(zparser.UnaryOp.post_inc, node.data.unary.op);
        }
    }.check);
    try helpers.expectParseError("1++", zparser.ParseError.InvalidAssignmentTarget);
    try helpers.expectParseError("++1", zparser.ParseError.InvalidAssignmentTarget);
}

test "no LineTerminator allowed before postfix ++/-- (ASI restricted production)" {
    // `a\n++b` must parse as two separate expressions in a real program
    // (ASI inserts a semicolon); at the single-expression level tested
    // here, the postfix operator simply doesn't attach across the newline,
    // so `++b` is parsed instead as its own prefix-increment leftover token
    // stream -- confirm postfix is rejected by checking the top node is NOT
    // a postfix unary on `a`.
    try helpers.parseAndCheck("a\n++b", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .identifier);
            try testing.expectEqualStrings("a", node.data.identifier);
        }
    }.check);
}

test "import.meta meta-property" {
    try helpers.expectParseError("import.meta", zparser.ParseError.UnexpectedToken);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var p1 = try zparser.Parser.init(alloc, "import.meta.url");
    p1.import_meta_allowed = true;
    const n1 = try p1.parseExpression();
    try testing.expect(n1.data == .member);
    try testing.expect(n1.data.member.object.data == .import_meta);

    var p2 = try zparser.Parser.init(alloc, "import.meta = 1");
    p2.import_meta_allowed = true;
    try testing.expectError(zparser.ParseError.InvalidAssignmentTarget, p2.parseExpression());

    var p3 = try zparser.Parser.init(alloc, "import.\\u006deta");
    p3.import_meta_allowed = true;
    try testing.expectError(zparser.ParseError.UnexpectedToken, p3.parseExpression());
}

test "dynamic import() call syntax and grammar constraints" {
    try helpers.parseAndCheck("import('./a.js')", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .import_call);
            try testing.expect(node.data.import_call.options == null);
        }
    }.check);
    try helpers.parseAndCheck("import('./a.js',)", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .import_call);
            try testing.expect(node.data.import_call.options == null);
        }
    }.check);
    try helpers.parseAndCheck("import('./a.js', { with: { type: 'json' } },)", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .import_call);
            try testing.expect(node.data.import_call.options != null);
        }
    }.check);
    try helpers.parseAndCheck("import('./a.js')()", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .call);
            try testing.expect(node.data.call.callee.data == .import_call);
        }
    }.check);
    try helpers.parseAndCheck("import('./a.js')`tpl`", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .tagged_template);
            try testing.expect(node.data.tagged_template.tag.data == .import_call);
        }
    }.check);

    try helpers.expectParseError("import()", zparser.ParseError.UnexpectedToken);
    try helpers.expectParseError("import(...x)", zparser.ParseError.UnexpectedToken);
    try helpers.expectParseError("import(a, ...b)", zparser.ParseError.UnexpectedToken);
    try helpers.expectParseError("import(a, b, c)", zparser.ParseError.UnexpectedToken);
    try helpers.expectParseError("new import('./a.js')", zparser.ParseError.UnexpectedToken);
    try helpers.expectParseError("new import('./a.js').then", zparser.ParseError.UnexpectedToken);
    try helpers.expectParseError("import('./a.js') = 1", zparser.ParseError.InvalidAssignmentTarget);
    try helpers.expectParseError("import('./a.js')++", zparser.ParseError.InvalidAssignmentTarget);
    try helpers.expectParseError("++import('./a.js')", zparser.ParseError.InvalidAssignmentTarget);
}

test "await keyword restrictions when await_allowed is true" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var p_ok = try zparser.Parser.init(alloc, "await 1");
    p_ok.await_allowed = true;
    const n_ok = try p_ok.parseExpression();
    try testing.expect(n_ok.data == .await_expr);

    var p_esc = try zparser.Parser.init(alloc, "\\u0061wait 1");
    p_esc.await_allowed = true;
    try testing.expectError(zparser.ParseError.UnexpectedToken, p_esc.parseExpression());

    var p_new = try zparser.Parser.init(alloc, "new await 1");
    p_new.await_allowed = true;
    try testing.expectError(zparser.ParseError.UnexpectedToken, p_new.parseExpression());

    var p_sh = try zparser.Parser.init(alloc, "({ await })");
    p_sh.await_allowed = true;
    try testing.expectError(zparser.ParseError.UnexpectedToken, p_sh.parseExpression());

    var p_prop = try zparser.Parser.init(alloc, "({ await: 1 }).await");
    p_prop.await_allowed = true;
    _ = try p_prop.parseExpression();

    var p_re = try zparser.Parser.init(alloc, "await /x.y/g");
    p_re.await_allowed = true;
    const n_re = try p_re.parseExpression();
    try testing.expect(n_re.data == .await_expr);
    try testing.expect(n_re.data.await_expr.data == .regex_literal);
}

test "import.defer() and import.source() phase call expressions" {
    try helpers.parseAndCheck("import.defer('./a.js')", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .import_call);
            try testing.expectEqual(zparser.ImportPhase.defer_phase, node.data.import_call.phase);
            try testing.expect(node.data.import_call.options == null);
        }
    }.check);
    try helpers.parseAndCheck("import.defer('./a.js', opts,)", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .import_call);
            try testing.expectEqual(zparser.ImportPhase.defer_phase, node.data.import_call.phase);
            try testing.expect(node.data.import_call.options != null);
        }
    }.check);
    try helpers.parseAndCheck("import.source('./a.js')", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .import_call);
            try testing.expectEqual(zparser.ImportPhase.source, node.data.import_call.phase);
        }
    }.check);

    try helpers.expectParseError("import.defer", zparser.ParseError.UnexpectedToken);
    try helpers.expectParseError("import.source", zparser.ParseError.UnexpectedToken);
    try helpers.expectParseError("import.defer()", zparser.ParseError.UnexpectedToken);
    try helpers.expectParseError("import.source()", zparser.ParseError.UnexpectedToken);
    try helpers.expectParseError("new import.defer('./a.js')", zparser.ParseError.UnexpectedToken);
    try helpers.expectParseError("new import.source('./a.js')", zparser.ParseError.UnexpectedToken);
    try helpers.expectParseError("import.defer(...x)", zparser.ParseError.UnexpectedToken);
    try helpers.expectParseError("import.source(...x)", zparser.ParseError.UnexpectedToken);
    try helpers.expectParseError("import.\\u0064efer('./a.js')", zparser.ParseError.UnexpectedToken);
    try helpers.expectParseError("import.\\u0073ource('./a.js')", zparser.ParseError.UnexpectedToken);
}
