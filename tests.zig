const std = @import("std");
const Ast = std.zig.Ast;
const z = @import("root.zig");
var tree: Ast = undefined;

fn atom(n: z.Id) ![]const u8 {
    if (tree.nodeTag(n) != .identifier) return error.UnknownAtom;
    return tree.getNodeSource(n);
}
fn guardAtom(n: z.Id) ![]const u8 {
    if (tree.nodeTag(n) != .identifier) return error.UnknownGuardAtom;
    return tree.getNodeSource(n);
}
const expect = std.testing.expectError;

test "Boolean precedence, negation and a rejected atomic call" {
    const a = std.testing.allocator;
    tree = try Ast.parse(a, "const x = a and (b or c); const y = call(); const z = a or b and c; const w = !(a or !b);", .{});
    defer tree.deinit(a);
    try std.testing.expectEqual(0, tree.errors.len);
    const decls = tree.rootDecls();
    const x = tree.fullVarDecl(decls[0]).?.ast.init_node.unwrap().?;
    const y = tree.fullVarDecl(decls[1]).?.ast.init_node.unwrap().?;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try std.testing.expectEqualStrings("(a && (b || c))", try z.predicate(arena.allocator(), &tree, x, atom));
    const third = tree.fullVarDecl(decls[2]).?.ast.init_node.unwrap().?;
    try std.testing.expectEqualStrings("(a || (b && c))", try z.predicate(arena.allocator(), &tree, third, atom));
    const fourth = tree.fullVarDecl(decls[3]).?.ast.init_node.unwrap().?;
    try std.testing.expectEqualStrings("(!(a || (!b)))", try z.predicate(arena.allocator(), &tree, fourth, atom));
    try expect(error.UnknownAtom, z.predicate(arena.allocator(), &tree, y, atom));
}

test "single return, ordered arithmetic and unsupported operators" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expect(error.InvalidZig, z.parse(a, "const = ;"));
    tree = try z.parse(a,
        \\pub fn calc() f32 { return (a + b) * (c - d) / e; }
        \\fn wrap() u8 { return x +% y; }
        \\fn sat() u8 { return x *| y; }
        \\fn extra() u8 { const v = a; return v; }
        \\fn empty() void { return; }
        \\fn dup() void {} fn dup() void {}
        \\fn local() void { const x = 1; const x = 2; }
        \\fn missing() void { const y = other; }
    );
    try std.testing.expectEqualStrings("(op.div (op.mul (op.add a b) (op.sub c d)) e)", try z.arithmetic(a, &tree, try z.singleReturn(&tree, "calc"), atom));
    const calc = try z.singleReturn(&tree, "calc");
    const pair = try z.binary(&tree, calc, "/");
    try std.testing.expectEqualStrings("e", try z.spelling(a, &tree, pair[1]));
    try expect(error.UnsupportedOperator, z.binary(&tree, pair[1], "+"));
    try expect(error.UnexpectedOperator, z.binary(&tree, calc, "*"));
    try expect(error.ExpectedInteger, z.number(&tree, calc));
    for ([_][]const u8{ "wrap", "sat" }) |name| try expect(error.UnsupportedOperator, z.arithmetic(a, &tree, try z.singleReturn(&tree, name), atom));
    try expect(error.ExpectedSingleReturn, z.singleReturn(&tree, "extra"));
    try expect(error.ExpectedSingleReturn, z.singleReturn(&tree, "empty"));
    try expect(error.MissingFunction, z.singleReturn(&tree, "absent"));
    try expect(error.AmbiguousFunction, z.singleReturn(&tree, "dup"));
    try expect(error.DuplicateBinding, z.findBinding(&tree, try z.function(&tree, "local"), "x"));
    try expect(error.MissingInitializer, z.findBinding(&tree, try z.function(&tree, "missing"), "z"));
    var bad = try Ast.parse(a, "const = ;", .{});
    defer bad.deinit(a);
    try expect(error.InvalidZig, z.function(&bad, "x"));
}

test "guard traversal covers unbraced, nested, negated and loop forms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    tree = try z.parse(a,
        \\fn f(a: bool, b: bool, c: bool) bool {
        \\    const ns = [_]u8{ 1, 2 };
        \\    if (a) { if (b) { return true; } }
        \\    else { if (!c) return true; }
        \\    for (0..4) |i| {
        \\        _ = i;
        \\        for (i + 1..4) |j| {
        \\            _ = j;
        \\            if (a and !b) { return true; }
        \\        }
        \\    }
        \\    if (c) return true;
        \\    return false;
        \\}
    );
    const f = try z.function(&tree, "f");
    var out = std.Io.Writer.Allocating.init(a);
    var conditions: [4]z.Id = undefined;
    var failure: z.Failure = .{};
    try z.emitGuards(a, &tree, f, &failure, &out.writer, &.{ "g1 (a b", "g2 (c", "g3 (a b", "g4 (c" }, &conditions, guardAtom);
    try std.testing.expectEqualStrings(
        "def g1 (a b : Bool) : Bool := (a && b)\n" ++
            "def g2 (c : Bool) : Bool := ((!a) && (!c))\n" ++
            "def g3 (a b : Bool) : Bool := (a && (!b))\n" ++
            "def g4 (c : Bool) : Bool := c\n",
        out.written(),
    );
    const b = try z.findBinding(&tree, f, "ns");
    var acc = try z.Accounting.init(a, &tree);
    var nums = std.Io.Writer.Allocating.init(a);
    try z.emitNumbers(&tree, &acc, &failure, b, &nums.writer, "ns");
    try z.verifyAccounted(&failure, &tree, &acc, b.node);
    try std.testing.expectEqualStrings("def ns : List Nat := [1, 2]\n", nums.written());
    try std.testing.expect(acc.has(b.node));
}

test "guards fail closed on unmodeled nodes and wrong counts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = struct {
        fn f(alloc: std.mem.Allocator, source: [:0]const u8, count: usize, tag: []const u8, err: anyerror) !void {
            tree = try z.parse(alloc, source);
            const fn_node = try z.function(&tree, "f");
            var out = std.Io.Writer.Allocating.init(alloc);
            var conditions: [3]z.Id = undefined;
            var failure: z.Failure = .{};
            const specs: []const []const u8 = &.{ "x", "y", "z" };
            const res = z.emitGuards(alloc, &tree, fn_node, &failure, &out.writer, specs[0..count], conditions[0..count], guardAtom);
            if (err == error.UnverifiedNode) {
                try std.testing.expectError(err, res);
                try std.testing.expectEqualStrings(tag, failure.tag);
            } else {
                try std.testing.expectError(err, res);
            }
        }
    }.f;
    // Wrong count: a guard present with no spec.
    tree = try z.parse(a, "fn f(a: bool) bool { if (a) return true; return false; }");
    var out = std.Io.Writer.Allocating.init(a);
    var failure: z.Failure = .{};
    try expect(error.GuardCount, z.emitGuards(a, &tree, try z.function(&tree, "f"), &failure, &out.writer, &.{}, &.{}, guardAtom));
    // Too many specs: GuardCount after the walk.
    try run(a, "fn f(a: bool) bool { if (a) return true; return false; }", 2, "", error.GuardCount);
    // Unbraced guard with a spec succeeds.
    var good = std.Io.Writer.Allocating.init(a);
    var gc: [1]z.Id = undefined;
    try z.emitGuards(a, &tree, try z.function(&tree, "f"), &failure, &good.writer, &.{"x"}, &gc, guardAtom);
    try std.testing.expectEqualStrings("def x : Bool) : Bool := a\n", good.written());
    // Unbraced else guard is unmodeled.
    try run(a, "fn f(a: bool) bool { if (a) return true else return false; }", 1, "if", error.UnverifiedNode);
    // Extra unmodeled statements and control flow.
    try run(a, "fn f(a: bool) bool { var x = 1; _ = x; if (a) return true; return false; }", 1, "mutable_binding", error.UnverifiedNode);
    try run(a, "fn f(a: bool) bool { if (a) { return true; } continue; return false; }", 1, "continue", error.UnverifiedNode);
    try run(a, "fn f(a: bool) bool { if (a) { return true; } return true; }", 1, "return", error.UnverifiedNode);
    try run(a, "fn f(a: bool) bool { if (a) { while (a) {} } return false; }", 1, "while_simple", error.UnverifiedNode);
    try run(a, "fn f(a: bool) bool { if (call()) return true; return false; }", 1, "call_one", error.UnverifiedNode);
    try run(a, "fn f(a: bool) bool { if (a + 1 == 2) { return true; } return false; }", 1, "equal_equal", error.UnverifiedNode);
    try run(a, "fn f(a: bool) bool { for (1..3) |i| { _ = i; if (a) return true; } return false; }", 1, "for_range", error.UnverifiedNode);
    try run(a, "fn f(a: bool) bool { for (0..3, 0..2) |i, j| { _ = i; _ = j; if (a) return true; } return false; }", 1, "for", error.UnverifiedNode);
    try run(a, "fn f(a: bool) bool { for (0..3) |*i| { _ = i; if (a) return true; } return false; }", 1, "for_simple", error.UnverifiedNode);
    try run(a, "fn f(a: bool) bool { for (0..3) |i| { _ = i; } else { while (a) {} } if (a) return true; return false; }", 1, "while_simple", error.UnverifiedNode);
    // An assignment to a named binding (not `_`) is unmodeled.
    try run(a, "fn f(a: bool) bool { var x = a; x = false; if (x) return true; return false; }", 1, "mutable_binding", error.UnverifiedNode);
    try run(a, "fn f(a: bool) bool { if (a) { return true; } x = false; return false; }", 1, "assign", error.UnverifiedNode);
    // Early `return false;` (top-level or nested) must not be accepted as a guard-free path.
    try run(a, "fn f(bypass: bool, guard: bool) bool { if (bypass) return false; if (guard) return true; return false; }", 1, "return", error.UnverifiedNode);
    try run(a, "fn f(bypass: bool, guard: bool) bool { if (bypass) { return false; } if (guard) return true; return false; }", 1, "return", error.UnverifiedNode);
    try run(a, "fn f(a: bool, b: bool) bool { if (a) { if (b) return true; return false; } return false; }", 1, "return", error.UnverifiedNode);
    try run(a, "fn f(a: bool) bool { if (a) return true; return false; return false; }", 1, "return", error.UnverifiedNode);
}

test "numbers and bindings fail closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    tree = try z.parse(a,
        \\fn f() void {
        \\    const ok = [_]u8{ 3, 5, 7 };
        \\    const typed: [3]u8 = .{ 1, 2, 3 };
        \\    var mut = [_]u8{ 1, 2 };
        \\    const changed = [_]u8{ 1, 2 };
        \\    changed[0] = 7;
        \\    const z = 1;
        \\    z = 2;
        \\    const both = [_]u8{ 1, 2 };
        \\    both[0] += 1;
        \\    const destr = [_]u8{ 1, 2 };
        \\    (destr[0]) = 3;
        \\    const field = Foo{ .x = 1 };
        \\    field.x = 2;
        \\    const deref = &field;
        \\    deref.* = field;
        \\}
    );
    const f = try z.function(&tree, "f");
    var failure: z.Failure = .{};
    const ok = try z.checkedBinding(&tree, f, "ok", &failure);
    try std.testing.expectEqual(@as(u32, 2), z.line(&tree, ok.node));
    const typed = try z.findBinding(&tree, f, "typed");
    try expect(error.UnverifiedNode, z.checkedBinding(&tree, f, "mut", &failure));
    try std.testing.expectEqualStrings("mutable_binding", failure.tag);
    try expect(error.UnverifiedNode, z.checkedBinding(&tree, f, "changed", &failure));
    try std.testing.expectEqualStrings("mutable_binding", failure.tag);
    try std.testing.expectEqual(@as(u32, 6), failure.line);
    try expect(error.UnverifiedNode, z.checkedBinding(&tree, f, "z", &failure));
    try std.testing.expectEqual(@as(u32, 8), failure.line);
    try expect(error.UnverifiedNode, z.checkedBinding(&tree, f, "both", &failure));
    try expect(error.UnverifiedNode, z.checkedBinding(&tree, f, "destr", &failure));
    try expect(error.UnverifiedNode, z.checkedBinding(&tree, f, "field", &failure));
    try expect(error.UnverifiedNode, z.checkedBinding(&tree, f, "deref", &failure));
    var acc = try z.Accounting.init(a, &tree);
    var out = std.Io.Writer.Allocating.init(a);
    try z.emitNumbers(&tree, &acc, &failure, typed, &out.writer, "typed");
    try std.testing.expectEqualStrings("def typed : List Nat := [1, 2, 3]\n", out.written());
    try z.verifyAccounted(&failure, &tree, &acc, typed.node);
    tree = try z.parse(a, "fn g() void { const bad = [_]u8{ 1, x }; const al: [2]u8 align(4) = [_]u8{ 1, 2 }; const str = \"ab\"; }");
    const g = try z.function(&tree, "g");
    const bad = try z.findBinding(&tree, g, "bad");
    acc = try z.Accounting.init(a, &tree);
    try expect(error.UnverifiedNode, z.emitNumbers(&tree, &acc, &failure, bad, &out.writer, "bad"));
    try std.testing.expectEqualStrings("identifier", failure.tag);
    const al = try z.findBinding(&tree, g, "al");
    try expect(error.UnverifiedNode, z.emitNumbers(&tree, &acc, &failure, al, &out.writer, "al"));
    const str = try z.findBinding(&tree, g, "str");
    try expect(error.UnverifiedNode, z.emitNumbers(&tree, &acc, &failure, str, &out.writer, "str"));
    tree = try z.parse(a, "fn h() void { const n = 4; }");
    const h = try z.function(&tree, "h");
    const n = try z.findBinding(&tree, h, "n");
    try expect(error.UnverifiedNode, z.emitNumbers(&tree, &acc, &failure, n, &out.writer, "n"));
    try std.testing.expectEqualStrings("number_literal", failure.tag);
}

test "unaccounted nodes and invalid scopes fail closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    tree = try z.parse(a, "fn f() u8 { return 1 + 2; } const c = 1;");
    const f = try z.function(&tree, "f");
    var acc = try z.Accounting.init(a, &tree);
    var failure: z.Failure = .{};
    acc.mark(f);
    try expect(error.UnverifiedNode, z.verifyAccounted(&failure, &tree, &acc, f));
    try std.testing.expectEqualStrings("fn_proto_simple", failure.tag);
    var o0 = std.Io.Writer.Allocating.init(a);
    try expect(error.UnverifiedNode, z.emitGuards(a, &tree, z.index(0), &failure, &o0.writer, &.{}, &.{}, guardAtom));
    try expect(error.UnverifiedNode, z.modelFunctionHeader(&acc, &tree, &failure, z.index(0)));
    try expect(error.UnverifiedNode, z.accountSingleReturnArith(a, &tree, &acc, &failure, z.index(0), &.{}, &.{}));
    var nonfn = try z.parse(a, "const x = 1;");
    defer nonfn.deinit(a);
    try expect(error.UnverifiedNode, z.modelFunctionHeader(&acc, &nonfn, &failure, z.index(0)));
    try expect(error.UnverifiedNode, z.accountDispatchCeilMul(a, &nonfn, &acc, &failure, z.index(0), "x", "p", "c"));
}

test "single argument calls validate the complete callee" {
    const a = std.testing.allocator;
    tree = try z.parse(a, "fn f() f32 { return types.cast(x); } fn g() f32 { return types.cast(x,y); }");
    defer tree.deinit(a);
    const call = try z.singleReturn(&tree, "f");
    const value = try z.unaryArgument(a, &tree, call, "types.cast");
    try std.testing.expectEqualStrings("x", tree.getNodeSource(value));
    try expect(error.WrongCallee, z.unaryArgument(a, &tree, call, "cast"));
    try expect(error.ExpectedCall, z.unaryArgument(a, &tree, value, "types.cast"));
    try expect(error.Arity, z.unaryArgument(a, &tree, try z.singleReturn(&tree, "g"), "types.cast"));
}

test "arithmetic accounting matches leaves, chains and fails closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    tree = try z.parse(a,
        \\fn calc() f32 { return (w + x) * conv.toF32(conv.toF16(x * inv)) / w; }
        \\fn wrap() u8 { return x +% y; }
        \\fn unknown() f32 { return w * y; }
        \\fn extra() f32 { const z = w; return z; }
        \\fn empty() void {}
        \\fn call() f32 { return conv.toF32(x); }
    );
    const leaves = [_]z.Leaf{ .{ .from = "w", .to = "w" }, .{ .from = "x", .to = "x" }, .{ .from = "inv", .to = "inv" } };
    const chains = [_]z.Chain{ .{ .callees = &.{ "conv.toF32", "conv.toF16" }, .field = "T" }, .{ .callees = &.{"types.cast"}, .field = "C" }, .{ .callees = &.{}, .field = "Z" } };
    var acc = try z.Accounting.init(a, &tree);
    var failure: z.Failure = .{};
    const term = try z.accountSingleReturnArith(a, &tree, &acc, &failure, try z.function(&tree, "calc"), &leaves, &chains);
    try std.testing.expectEqualStrings("(op.div (op.mul (op.add w x) (op.T (op.mul x inv))) w)", term);
    // A chain with an empty field is rejected fail-closed instead of erasing the unary call.
    const empty_chain = [_]z.Chain{.{ .callees = &.{"conv.toF32"}, .field = "" }};
    acc = try z.Accounting.init(a, &tree);
    try expect(error.UnverifiedNode, z.accountSingleReturnArith(a, &tree, &acc, &failure, try z.function(&tree, "calc"), &leaves, &empty_chain));
    try std.testing.expectEqualStrings("empty_chain_field", failure.tag);
    try expect(error.UnverifiedNode, z.accountSingleReturnArith(a, &tree, &acc, &failure, try z.function(&tree, "wrap"), &leaves, &chains));
    acc = try z.Accounting.init(a, &tree);
    try expect(error.UnverifiedNode, z.accountSingleReturnArith(a, &tree, &acc, &failure, try z.function(&tree, "unknown"), &leaves, &chains));
    try std.testing.expectEqualStrings("identifier", failure.tag);
    acc = try z.Accounting.init(a, &tree);
    try expect(error.UnverifiedNode, z.accountSingleReturnArith(a, &tree, &acc, &failure, try z.function(&tree, "extra"), &leaves, &chains));
    try std.testing.expectEqualStrings("block_two_semicolon", failure.tag);
    acc = try z.Accounting.init(a, &tree);
    try expect(error.UnverifiedNode, z.accountSingleReturnArith(a, &tree, &acc, &failure, try z.function(&tree, "empty"), &leaves, &chains));
    acc = try z.Accounting.init(a, &tree);
    try expect(error.UnverifiedNode, z.accountSingleReturnArith(a, &tree, &acc, &failure, try z.function(&tree, "call"), &leaves, &.{chains[0]}));
    try std.testing.expectEqualStrings("call_one", failure.tag);
}

test "dispatch ceil mul checks binding, callee body and mutation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const callee_ok = "inline fn ceilDiv(a: u32, b: u32) u32 { return (a + b - 1) / b; }";
    const callee_bad = "inline fn ceilDiv(a: u32, b: u32) u32 { return a / b; }";
    const callee_div = "inline fn ceilDiv(a: u32, b: u32) u32 { return @divCeil(a, b); }";
    const pick = "fn pick(params: []const u32) u32 { const size: u32 = if (params[0] <= 256) ceilDiv(params[0], 32) * 8 else 128; return size; }";
    tree = try z.parse(a, try std.fmt.allocPrintSentinel(a, "{s}\n{s}", .{ callee_ok, pick }, 0));
    const f = try z.function(&tree, "pick");
    var acc = try z.Accounting.init(a, &tree);
    var failure: z.Failure = .{};
    const d = try z.accountDispatchCeilMul(a, &tree, &acc, &failure, f, "size", "params[0]", "ceilDiv");
    try std.testing.expectEqual(@as(u32, 256), d.limit);
    try std.testing.expectEqual(@as(u32, 32), d.divisor);
    try std.testing.expectEqual(@as(u32, 8), d.factor);
    try std.testing.expectEqual(@as(u32, 128), d.fallback);
    try std.testing.expectEqual(@as(u32, 2), z.line(&tree, (try z.findBinding(&tree, f, "size")).node));

    tree = try z.parse(a, try std.fmt.allocPrintSentinel(a, "{s}\n{s}", .{ callee_bad, pick }, 0));
    acc = try z.Accounting.init(a, &tree);
    try expect(error.UnverifiedNode, z.accountDispatchCeilMul(a, &tree, &acc, &failure, try z.function(&tree, "pick"), "size", "params[0]", "ceilDiv"));
    try std.testing.expectEqualStrings("callee_body_mismatch", failure.tag);
    try std.testing.expectEqual(@as(u32, 2), failure.line);

    tree = try z.parse(a, try std.fmt.allocPrintSentinel(a, "{s}\n{s}", .{ callee_div, pick }, 0));
    acc = try z.Accounting.init(a, &tree);
    try std.testing.expectEqual(d.divisor, (try z.accountDispatchCeilMul(a, &tree, &acc, &failure, try z.function(&tree, "pick"), "size", "params[0]", "ceilDiv")).divisor);

    tree = try z.parse(a, pick);
    acc = try z.Accounting.init(a, &tree);
    try expect(error.UnverifiedNode, z.accountDispatchCeilMul(a, &tree, &acc, &failure, try z.function(&tree, "pick"), "size", "params[0]", "ceilDiv"));
    try std.testing.expectEqualStrings("callee_body_mismatch", failure.tag);

    const mutated = try std.fmt.allocPrintSentinel(a,
        \\{s}
        \\fn pick(params: []const u32) u32 {{
        \\    const size: u32 = if (params[0] <= 256) ceilDiv(params[0], 32) * 8 else 128;
        \\    size = 5;
        \\    return size;
        \\}}
    , .{callee_ok}, 0);
    tree = try z.parse(a, mutated);
    acc = try z.Accounting.init(a, &tree);
    try expect(error.UnverifiedNode, z.accountDispatchCeilMul(a, &tree, &acc, &failure, try z.function(&tree, "pick"), "size", "params[0]", "ceilDiv"));
    try std.testing.expectEqualStrings("mutable_binding", failure.tag);
    try std.testing.expectEqual(@as(u32, 4), failure.line);

    const var_src = try std.fmt.allocPrintSentinel(a, "{s}\nfn pick(params: []const u32) u32 {{ var size: u32 = if (params[0] <= 256) ceilDiv(params[0], 32) * 8 else 128; return size; }}", .{callee_ok}, 0);
    tree = try z.parse(a, var_src);
    acc = try z.Accounting.init(a, &tree);
    try expect(error.UnverifiedNode, z.accountDispatchCeilMul(a, &tree, &acc, &failure, try z.function(&tree, "pick"), "size", "params[0]", "ceilDiv"));
    try std.testing.expectEqualStrings("mutable_binding", failure.tag);

    const shapes = [_]struct { src: []const u8, err: anyerror, tag: []const u8 }{
        .{ .src = "fn pick(params: []const u32) u32 { const size: u32 = if (params[0] <= 256) ceilDiv(params[0], 0) * 8 else 128; return size; }", .err = error.ZeroDivisor, .tag = "" },
        .{ .src = "fn pick(params: []const u32) u32 { const size: u32 = if (params[1] <= 256) ceilDiv(params[0], 32) * 8 else 128; return size; }", .err = error.UnsupportedDispatch, .tag = "" },
        .{ .src = "fn pick(params: []const u32) u32 { const size: u32 = if (params[0] <= 256) other(params[0], 32) * 8 else 128; return size; }", .err = error.UnsupportedDispatch, .tag = "" },
        .{ .src = "fn pick(params: []const u32) u32 { const size: u32 = if (params[0] <= 256) ceilDiv(params[1], 32) * 8 else 128; return size; }", .err = error.UnsupportedDispatch, .tag = "" },
        .{ .src = "fn pick(params: []const u32) u32 { const size: u32 = if (params[0] <= 256) ceilDiv(params[0]) * 8 else 128; return size; }", .err = error.UnsupportedDispatch, .tag = "" },
        .{ .src = "fn pick(params: []const u32) u32 { const size: u32 = if (params[0] <= limit) ceilDiv(params[0], 32) * 8 else 128; return size; }", .err = error.UnverifiedNode, .tag = "identifier" },
        .{ .src = "fn pick(params: []const u32) u32 { const size: u32 = if (params[0] <= 256) ceilDiv(params[0], 32) + 8 else 128; return size; }", .err = error.UnverifiedNode, .tag = "add" },
        .{ .src = "fn pick(params: []const u32) u32 { const size: u32 = if (params[0] <= 256) ceilDiv(params[0], 32) * 8 else fallback; return size; }", .err = error.UnverifiedNode, .tag = "identifier" },
        .{ .src = "fn pick(params: []const u32) u32 { const size: u32 = if (params[0] <= 256) ceilDiv(params[0], 32) * 8; return size; }", .err = error.UnverifiedNode, .tag = "if_simple" },
        .{ .src = "fn pick(params: []const u32) u32 { const size = if (params[0] <= 256) ceilDiv(params[0], 32) * 8 else 128; return size; }", .err = error.None, .tag = "" },
        .{ .src = "fn pick(params: []const u32) u32 { const size: u32 align(4) = if (params[0] <= 256) ceilDiv(params[0], 32) * 8 else 128; return size; }", .err = error.UnverifiedNode, .tag = "local_var_decl" },
        .{ .src = "fn pick(params: []const u32) u32 { const size: u32 = if (params[0] <= 256) ceilDiv(params[0], 32) * 8 else 128; const extra = 1; return size; }", .err = error.None, .tag = "" },
    };
    for (shapes) |s| {
        tree = try z.parse(a, try std.fmt.allocPrintSentinel(a, "{s}\n{s}", .{ callee_ok, s.src }, 0));
        acc = try z.Accounting.init(a, &tree);
        failure = .{};
        const res = z.accountDispatchCeilMul(a, &tree, &acc, &failure, try z.function(&tree, "pick"), "size", "params[0]", "ceilDiv");
        if (s.err == error.None) {
            _ = try res;
        } else if (s.err == error.UnverifiedNode) {
            try expect(error.UnverifiedNode, res);
            try std.testing.expectEqualStrings(s.tag, failure.tag);
        } else {
            try expect(s.err, res);
        }
    }
}

test "ceilDiv body verification accepts only exact division" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    tree = try z.parse(a,
        \\inline fn ok(a: u32, b: u32) u32 { return (a + b - 1) / b; }
        \\inline fn grp(a: u32, b: u32) u32 { return (@divCeil(a, b)); }
        \\inline fn bad(a: u32, b: u32) u32 { return a / b; }
        \\inline fn swap(a: u32, b: u32) u32 { return (b + a - 1) / b; }
        \\inline fn one(a: u32) u32 { return a; }
        \\inline fn three(a: u32, b: u32, c: u32) u32 { return a; }
        \\inline fn anon(a: u32, _: u32) u32 { return a; }
        \\inline fn body(a: u32, b: u32) u32 { const x = a; return (a + b - 1) / b; }
        \\inline fn noret(a: u32, b: u32) u32 { _ = a; }
        \\inline fn empty(a: u32, b: u32) u32 {}
        \\inline fn missing(a: u32, b: u32) u32 { return (a + b - 1); }
        \\inline fn divrd(a: u32, b: u32) u32 { return (a + b - 1) / a; }
        \\inline fn dup(a: u32, b: u32) u32 { return (a + b - 1) / b; }
        \\inline fn dup(a: u32, b: u32) u32 { return (a + b - 1) / b; }
    );
    try std.testing.expect((try z.checkCeilDiv(&tree, "ok")).valid);
    try std.testing.expect((try z.checkCeilDiv(&tree, "grp")).valid);
    for ([_][]const u8{ "bad", "swap", "one", "three", "anon", "body", "noret", "empty", "missing", "divrd", "dup" }) |name| {
        const c = try z.checkCeilDiv(&tree, name);
        try std.testing.expect(!c.valid);
        try std.testing.expect((c.site != null) == !std.mem.eql(u8, name, "dup"));
    }
    const none = try z.checkCeilDiv(&tree, "absent");
    try std.testing.expect(!none.valid and none.site == null);
}

test "expression and type modelling accounts every consumed node" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    tree = try z.parse(a,
        \\fn f(
        \\    a: *const [4]u8,
        \\    b: ?*anyopaque,
        \\    c: []const u8,
        \\    e: bool,
        \\    g: anyerror!u32,
        \\) u32 {
        \\    const p = a.*;
        \\    const q = &e;
        \\    const r = b orelse undefined;
        \\    const s = c[0..2];
        \\    const t = if (e) 1 else 2;
        \\    const u = if (e) 1;
        \\    const v = !e;
        \\    const w = -1;
        \\    const x = ~1;
        \\    const z = 2 % 3;
        \\    const aa = 1 << 2;
        \\    const ab = 1 >> 2;
        \\    const ac = 1 & 2;
        \\    const ad = 1 | 2;
        \\    const ae = 1 ^ 2;
        \\    const af = 1 == 2;
        \\    const ag = 1 != 2;
        \\    const ah = 1 < 2;
        \\    const ai = 1 > 2;
        \\    const aj = 1 >= 2;
        \\    const ak = e and e;
        \\    const al = e or e;
        \\    const am = .case;
        \\    const an = "str";
        \\    const ao = 'c';
        \\    const ap = undefined;
        \\    const aq = [_]u32{ 1, 2 };
        \\    const ar = .{ 1, 2 };
        \\    const as: [2]u32 = .{ 1, 2 };
        \\    const at = @divCeil(1, 2);
        \\    for (0..2) |idx| {
        \\        if (idx == 0) continue;
        \\    }
        \\    return 0;
        \\}
    );
    const f = try z.function(&tree, "f");
    var acc = try z.Accounting.init(a, &tree);
    var failure: z.Failure = .{};
    const body = try z.modelFunctionHeader(&acc, &tree, &failure, f);
    try std.testing.expect(!acc.has(body));
    // Call is unsupported in values.
    var badfn = try z.parse(a, "fn h() u32 { return foo(1); }");
    defer badfn.deinit(a);
    const hd = try z.function(&badfn, "h");
    const ret = badfn.nodeData(hd).node_and_node[1];
    var v: [2]z.Id = undefined;
    const stmts = badfn.blockStatements(&v, ret).?;
    const val = badfn.nodeData(stmts[0]).opt_node.unwrap().?;
    acc = try z.Accounting.init(a, &badfn);
    try expect(error.UnverifiedNode, z.modelExpr(&acc, &badfn, &failure, val));
    try std.testing.expectEqualStrings("call_one", failure.tag);
    var badtype = try z.parse(a, "fn h(x: struct { a: u32 }) void {}");
    defer badtype.deinit(a);
    const ht = try z.function(&badtype, "h");
    acc = try z.Accounting.init(a, &badtype);
    try expect(error.UnverifiedNode, z.modelFunctionHeader(&acc, &badtype, &failure, ht));
}

test "loop and branch forms model nested control flow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    tree = try z.parse(a,
        \\fn f(a: bool, b: bool) bool {
        \\    for (0..4) |i| {
        \\        if (b) {
        \\            _ = i;
        \\        } else {
        \\            _ = b;
        \\        }
        \\        if (a) { if (b) return true; }
        \\    }
        \\    return false;
        \\}
    );
    const fn_node = try z.function(&tree, "f");
    var out = std.Io.Writer.Allocating.init(a);
    var conds: [1]z.Id = undefined;
    var failure: z.Failure = .{};
    try z.emitGuards(a, &tree, fn_node, &failure, &out.writer, &.{"x (a b"}, &conds, guardAtom);
    try std.testing.expectEqualStrings("def x (a b : Bool) : Bool := (a && b)\n", out.written());
    // for-expression and labelled continue fail closed.
    const loop = struct {
        fn f(alloc: std.mem.Allocator, source: [:0]const u8, tag: []const u8) !void {
            tree = try z.parse(alloc, source);
            var o = std.Io.Writer.Allocating.init(alloc);
            var c: [1]z.Id = undefined;
            var fl: z.Failure = .{};
            try std.testing.expectError(error.UnverifiedNode, z.emitGuards(alloc, &tree, try z.function(&tree, "f"), &fl, &o.writer, &.{"x"}, &c, guardAtom));
            try std.testing.expectEqualStrings(tag, fl.tag);
        }
    }.f;
    try loop(a, "fn f(a: bool) bool { for (call()) |v| { if (v) return true; } return false; }", "call_one");
    try loop(a, "fn f(a: bool) bool { for (0..3) |i| { _ = i; if (a) return true; } else { while (a) {} } return false; }", "while_simple");
    // false return after a guard is unmodeled extra return; for-expression fails.
    const tail = struct {
        fn f(alloc: std.mem.Allocator, source: [:0]const u8, tag: []const u8) !void {
            tree = try z.parse(alloc, source);
            var o = std.Io.Writer.Allocating.init(alloc);
            var c: [1]z.Id = undefined;
            var fl: z.Failure = .{};
            try std.testing.expectError(error.UnverifiedNode, z.emitGuards(alloc, &tree, try z.function(&tree, "f"), &fl, &o.writer, &.{"x"}, &c, guardAtom));
            try std.testing.expectEqualStrings(tag, fl.tag);
        }
    }.f;
    try tail(a, "fn f(a: bool) bool { if (a) return true; return true; }", "return");
}

test "non-modelled selectors and bad paths fail closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // for-range with non-payload start.
    const run = struct {
        fn f(alloc: std.mem.Allocator, source: [:0]const u8, tag: []const u8) !void {
            tree = try z.parse(alloc, source);
            var o = std.Io.Writer.Allocating.init(alloc);
            var c: [1]z.Id = undefined;
            var fl: z.Failure = .{};
            try std.testing.expectError(error.UnverifiedNode, z.emitGuards(alloc, &tree, try z.function(&tree, "f"), &fl, &o.writer, &.{"x"}, &c, guardAtom));
            try std.testing.expectEqualStrings(tag, fl.tag);
        }
    }.f;
    try run(a, "fn f(a: bool) bool { for (a..3) |i| { _ = i; if (a) return true; } return false; }", "for_range");
    try run(a, "fn f(a: bool) bool { for (0..) |i| { _ = i; if (a) return true; } return false; }", "for_range");
    try run(a, "fn f(a: bool) bool { _ = foo(); if (a) return true; return false; }", "call_one");
    // Unknown atom in guard predicate.
    tree = try z.parse(a, "fn f(a: bool) bool { if (a) return true; return false; }");
    var o = std.Io.Writer.Allocating.init(a);
    var c: [1]z.Id = undefined;
    var fl: z.Failure = .{};
    const atomFn = struct {
        fn call(_: z.Id) error{UnknownGuardAtom}![]const u8 {
            return error.UnknownGuardAtom;
        }
    }.call;
    try expect(error.UnverifiedNode, z.emitGuards(a, &tree, try z.function(&tree, "f"), &fl, &o.writer, &.{"x"}, &c, atomFn));
    try std.testing.expectEqualStrings("identifier", fl.tag);
    // Model expressions with unmodeled child nodes.
    var m = try z.parse(a, "fn f(x: u32) u32 { const y = x[0]; return y; }");
    defer m.deinit(a);
    const mf = try z.function(&m, "f");
    var acc = try z.Accounting.init(a, &m);
    try std.testing.expect(!acc.has(mf));
    var opt = try z.parse(a, "fn f(x: ?u32) u32 { const y = x.?; const z: ?*u32 = null; return y +% 1; }");
    defer opt.deinit(a);
    const of = try z.function(&opt, "f");
    acc = try z.Accounting.init(a, &opt);
    _ = try z.modelFunctionHeader(&acc, &opt, &fl, of);
}
