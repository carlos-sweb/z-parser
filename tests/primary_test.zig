const std = @import("std");
const testing = std.testing;
const zparser = @import("zparser");
const helpers = @import("helpers.zig");

test "literals: number, string, bool, null, this" {
    try helpers.parseAndCheck("42", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .number_literal);
            try testing.expectEqual(@as(f64, 42), node.data.number_literal);
        }
    }.check);

    try helpers.parseAndCheck("\"hi\"", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .string_literal);
            try testing.expectEqualStrings("hi", node.data.string_literal);
        }
    }.check);

    try helpers.parseAndCheck("true", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .boolean_literal);
            try testing.expect(node.data.boolean_literal);
        }
    }.check);

    try helpers.parseAndCheck("null", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .null_literal);
        }
    }.check);

    try helpers.parseAndCheck("this", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .this_expr);
        }
    }.check);
}

test "identifier" {
    try helpers.parseAndCheck("myVar", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .identifier);
            try testing.expectEqualStrings("myVar", node.data.identifier);
        }
    }.check);
}

test "array literal with elision holes and spread" {
    try helpers.parseAndCheck("[1, , ...a]", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .array_literal);
            const els = node.data.array_literal;
            try testing.expectEqual(@as(usize, 3), els.len);
            try testing.expect(els[0] != null);
            try testing.expect(els[1] == null);
            try testing.expect(els[2] != null);
            try testing.expect(els[2].?.data == .spread);
        }
    }.check);
}

test "object literal: key:value, shorthand, computed, spread" {
    try helpers.parseAndCheck("({a: 1, b, [c]: 2, ...d})", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .paren);
            const obj = node.data.paren;
            try testing.expect(obj.data == .object_literal);
            const els = obj.data.object_literal;
            try testing.expectEqual(@as(usize, 4), els.len);
            try testing.expect(els[0] == .property);
            try testing.expect(!els[0].property.shorthand);
            try testing.expect(els[1] == .property);
            try testing.expect(els[1].property.shorthand);
            try testing.expect(els[2] == .property);
            try testing.expect(els[2].property.computed);
            try testing.expect(els[3] == .spread);
        }
    }.check);
}

test "get/set stay ordinary keys in their non-accessor forms" {
    try helpers.parseAndCheck("({get: 1, set: 2})", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            const els = node.data.paren.data.object_literal;
            try testing.expect(els[0].property.kind == .init);
            try testing.expect(els[1].property.kind == .init);
        }
    }.check);
    try helpers.parseAndCheck("({get, set})", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            const els = node.data.paren.data.object_literal;
            try testing.expect(els[0].property.shorthand);
            try testing.expect(els[1].property.shorthand);
        }
    }.check);
}

test "methods/accessors without hooks installed are UnexpectedToken (bodies need z-functions)" {
    try helpers.expectParseError("({m() {}})", zparser.ParseError.UnexpectedToken);
    try helpers.expectParseError("({get x() {}})", zparser.ParseError.UnexpectedToken);
}

test "object literal allows reserved words as keys" {
    try helpers.parseAndCheck("({if: 1, class: 2})", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            const obj = node.data.paren;
            const els = obj.data.object_literal;
            try testing.expectEqualStrings("if", els[0].property.key.data.identifier);
        }
    }.check);
}

test "grouping expression wraps in .paren, not collapsed away" {
    try helpers.parseAndCheck("(1 + 2)", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .paren);
            try testing.expect(node.data.paren.data == .binary);
        }
    }.check);
}

test "sequence inside parens: (1, 2)" {
    try helpers.parseAndCheck("(1, 2)", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            try testing.expect(node.data == .paren);
            try testing.expect(node.data.paren.data == .sequence);
        }
    }.check);
}

test "BigInt literal property keys in object literals" {
    try helpers.parseAndCheck("({ 1n: 'x', 0x10n: 'y', 0b10n: 'z', 0o10n: 'w', 999999999999999999n: true })", {}, struct {
        fn check(_: void, node: *zparser.Node) !void {
            const props = node.data.paren.data.object_literal;
            try testing.expectEqual(@as(usize, 5), props.len);
            try testing.expectEqualStrings("1", props[0].property.key.data.string_literal);
            try testing.expectEqualStrings("16", props[1].property.key.data.string_literal);
            try testing.expectEqualStrings("2", props[2].property.key.data.string_literal);
            try testing.expectEqualStrings("8", props[3].property.key.data.string_literal);
            try testing.expectEqualStrings("999999999999999999", props[4].property.key.data.string_literal);
        }
    }.check);
    try helpers.expectParseError("({ 1n })", zparser.ParseError.UnexpectedToken);
}

test "new.target meta-property: gated on new_target_allowed, rejects escapes and assignment" {
    try helpers.expectParseError("new.target", zparser.ParseError.UnexpectedToken);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = try zparser.Parser.init(arena.allocator(), "new . target");
    p.new_target_allowed = true;
    const node = try p.parseExpression();
    try testing.expect(node.data == .new_target);

    var p2 = try zparser.Parser.init(arena.allocator(), "new.\\u0074arget");
    p2.new_target_allowed = true;
    try testing.expectError(zparser.ParseError.UnexpectedToken, p2.parseExpression());

    var p3 = try zparser.Parser.init(arena.allocator(), "new.target = 1");
    p3.new_target_allowed = true;
    try testing.expectError(zparser.ParseError.InvalidAssignmentTarget, p3.parseExpression());
}

test "Stage 3 parseDecorator: member, private member, call, and parenthesized forms" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var p1 = try zparser.Parser.init(alloc, "@dec");
    const n1 = try p1.parseDecorator();
    try testing.expect(n1.data == .identifier);
    try testing.expectEqualStrings("dec", n1.data.identifier);

    var p2 = try zparser.Parser.init(alloc, "@ns.yield");
    const n2 = try p2.parseDecorator();
    try testing.expect(n2.data == .member);
    try testing.expectEqualStrings("yield", n2.data.member.property.data.identifier);

    var p3 = try zparser.Parser.init(alloc, "@C.#priv");
    const n3 = try p3.parseDecorator();
    try testing.expect(n3.data == .member);
    try testing.expectEqualStrings("#priv", n3.data.member.property.data.identifier);

    var p4 = try zparser.Parser.init(alloc, "@ns.make(1, 2)");
    const n4 = try p4.parseDecorator();
    try testing.expect(n4.data == .call);
    try testing.expectEqual(@as(usize, 2), n4.data.call.args.len);

    var p5 = try zparser.Parser.init(alloc, "@(a + b)");
    const n5 = try p5.parseDecorator();
    try testing.expect(n5.data == .paren);
    try testing.expect(n5.data.paren.data == .binary);

    var p6 = try zparser.Parser.init(alloc, "@123");
    try testing.expectError(zparser.ParseError.UnexpectedToken, p6.parseDecorator());
}
