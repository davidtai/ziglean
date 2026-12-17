// Translate Zig Boolean structure, leaving atomic predicates to the caller.
const std = @import("std");
const Ast = std.zig.Ast;
pub fn predicate(allocator: std.mem.Allocator, tree: *const Ast, n: Ast.Node.Index, comptime atom: anytype) ![]const u8 {
    return switch (tree.nodeTag(n)) {
        .grouped_expression => predicate(allocator, tree, tree.nodeData(n).node_and_token[0], atom),
        .bool_and, .bool_or => blk: {
            const pair = tree.nodeData(n).node_and_node;
            const op: []const u8 = if (tree.nodeTag(n) == .bool_and) "&&" else "||";
            break :blk std.fmt.allocPrint(allocator, "({s} {s} {s})", .{
                try predicate(allocator, tree, pair[0], atom), op, try predicate(allocator, tree, pair[1], atom),
            });
        },
        .bool_not => std.fmt.allocPrint(allocator, "(!{s})", .{
            try predicate(allocator, tree, tree.nodeData(n).node, atom),
        }),
        else => atom(n),
    };
}

pub const Id = Ast.Node.Index;
const S = []const u8;
const Allocator = std.mem.Allocator;
const eq = struct {
    fn f(a: S, b: S) bool {
        return std.mem.eql(u8, a, b);
    }
}.f;

pub const Accounting = struct {
    marked: []bool,

    pub fn init(a: Allocator, tree: *const Ast) !Accounting {
        const marked = try a.alloc(bool, tree.nodes.len);
        @memset(marked, false);
        return .{ .marked = marked };
    }

    pub fn mark(self: *Accounting, n: Id) void {
        self.marked[@backingInt(n)] = true;
    }

    pub fn has(self: *const Accounting, n: Id) bool {
        return self.marked[@backingInt(n)];
    }
};

pub const Failure = struct { tag: S = "", line: u32 = 0 };

pub fn line(tree: *const Ast, n: Id) u32 {
    return @intCast(tree.tokenLocation(0, tree.nodeMainToken(n)).line + 1);
}

pub fn unverified(failure: ?*Failure, tree: *const Ast, n: Id) error{UnverifiedNode} {
    if (failure) |f| {
        f.tag = @tagName(tree.nodeTag(n));
        f.line = line(tree, n);
    }
    return error.UnverifiedNode;
}

pub fn unverifiedTag(failure: ?*Failure, tag: S, at_line: u32) error{UnverifiedNode} {
    if (failure) |f| {
        f.tag = tag;
        f.line = at_line;
    }
    return error.UnverifiedNode;
}

pub fn parse(a: Allocator, source: [:0]const u8) !Ast {
    var tree = try Ast.parse(a, source, .{});
    errdefer tree.deinit(a);
    if (tree.errors.len != 0) return error.InvalidZig;
    return tree;
}

pub fn index(i: usize) Id {
    return @fromBackingInt(@intCast(i));
}

pub fn function(tree: *const Ast, name: S) !Id {
    if (tree.errors.len != 0) return error.InvalidZig;
    var found: ?Id = null;
    for (0..tree.nodes.len) |i| {
        const n = index(i);
        if (tree.nodeTag(n) != .fn_decl) continue;
        var b: [1]Id = undefined;
        const proto = tree.fullFnProto(&b, n).?;
        if (!eq(tree.tokenSlice(proto.name_token orelse continue), name)) continue;
        if (found != null) return error.AmbiguousFunction;
        found = n;
    }
    return found orelse error.MissingFunction;
}

pub fn singleReturn(tree: *const Ast, name: S) !Id {
    const decl = try function(tree, name);
    var buf: [2]Id = undefined;
    const body = tree.nodeData(decl).node_and_node[1];
    const stmts = tree.blockStatements(&buf, body) orelse return error.ExpectedSingleReturn;
    if (stmts.len != 1 or tree.nodeTag(stmts[0]) != .@"return") return error.ExpectedSingleReturn;
    return tree.nodeData(stmts[0]).opt_node.unwrap() orelse error.ExpectedSingleReturn;
}

pub fn inside(tree: *const Ast, n: Id, parent: Id) bool {
    const t = tree.nodeMainToken(n);
    return t >= tree.firstToken(parent) and t <= tree.lastToken(parent);
}

pub const Binding = struct {
    node: Id,
    init: Id,
    decl: Ast.full.VarDecl,
};

pub fn findBinding(tree: *const Ast, parent: Id, name: S) !Binding {
    var found: ?Binding = null;
    for (0..tree.nodes.len) |i| {
        const n = index(i);
        const decl = tree.fullVarDecl(n) orelse continue;
        if (!inside(tree, n, parent) or !eq(tree.tokenSlice(decl.ast.mut_token + 1), name)) continue;
        if (found != null) return error.DuplicateBinding;
        found = .{
            .node = n,
            .init = decl.ast.init_node.unwrap() orelse return error.MissingInitializer,
            .decl = decl,
        };
    }
    return found orelse error.MissingInitializer;
}

fn assignTag(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .assign,
        .assign_mul,
        .assign_div,
        .assign_mod,
        .assign_add,
        .assign_sub,
        .assign_shl,
        .assign_shl_sat,
        .assign_shr,
        .assign_bit_and,
        .assign_bit_xor,
        .assign_bit_or,
        .assign_mul_wrap,
        .assign_add_wrap,
        .assign_sub_wrap,
        .assign_mul_sat,
        .assign_add_sat,
        .assign_sub_sat,
        .assign_destructure,
        => true,
        else => false,
    };
}

fn baseName(tree: *const Ast, n: Id, name: S) bool {
    return switch (tree.nodeTag(n)) {
        .identifier => eq(tree.tokenSlice(tree.nodeMainToken(n)), name),
        .grouped_expression, .field_access => baseName(tree, tree.nodeData(n).node_and_token[0], name),
        .array_access => baseName(tree, tree.nodeData(n).node_and_node[0], name),
        .deref => baseName(tree, tree.nodeData(n).node, name),
        else => false,
    };
}

fn enclosingFunction(tree: *const Ast, node: Id) ?Id {
    var best: ?Id = null;
    var best_span: u32 = std.math.maxInt(u32);
    for (1..tree.nodes.len) |i| {
        const f = index(i);
        if (tree.nodeTag(f) != .fn_decl or f == node or !inside(tree, node, f)) continue;
        const span = tree.lastToken(f) - tree.firstToken(f);
        if (span < best_span) {
            best = f;
            best_span = span;
        }
    }
    return best;
}

fn findMutation(tree: *const Ast, scope: Id, name: S) ?Id {
    for (1..tree.nodes.len) |i| {
        const n = index(i);
        if (!inside(tree, n, scope)) continue;
        if (!assignTag(tree.nodeTag(n))) continue;
        if (tree.nodeTag(n) == .assign_destructure) {
            const d = tree.assignDestructure(n);
            for (d.ast.variables) |v| if (baseName(tree, v, name)) return n;
            continue;
        }
        if (baseName(tree, tree.nodeData(n).node_and_node[0], name)) return n;
    }
    return null;
}

pub fn checkedBinding(tree: *const Ast, parent: Id, name: S, failure: ?*Failure) !Binding {
    const b = try findBinding(tree, parent, name);
    if (!eq(tree.tokenSlice(b.decl.ast.mut_token), "const"))
        return unverifiedTag(failure, "mutable_binding", line(tree, b.node));
    const scope = enclosingFunction(tree, b.node) orelse parent;
    if (findMutation(tree, scope, name)) |m|
        return unverifiedTag(failure, "mutable_binding", line(tree, m));
    return b;
}

pub fn markTree(acc: *Accounting, tree: *const Ast, root: Id) void {
    for (1..tree.nodes.len) |i| {
        const n = index(i);
        if (inside(tree, n, root)) acc.mark(n);
    }
}

pub fn verifyAccounted(failure: ?*Failure, tree: *const Ast, acc: *const Accounting, scope: Id) !void {
    for (1..tree.nodes.len) |i| {
        const n = index(i);
        if (!inside(tree, n, scope) or acc.has(n)) continue;
        return unverified(failure, tree, n);
    }
}

pub fn spelling(a: Allocator, tree: *const Ast, n: Id) !S {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(a);
    var t = tree.firstToken(n);
    while (t <= tree.lastToken(n)) : (t += 1) {
        try buf.appendSlice(a, tree.tokenSlice(t));
    }
    return buf.toOwnedSlice(a);
}

pub fn number(tree: *const Ast, n: Id) !u32 {
    if (tree.nodeTag(n) != .number_literal) return error.ExpectedInteger;
    return std.fmt.parseInt(u32, tree.tokenSlice(tree.nodeMainToken(n)), 0);
}

pub fn binary(tree: *const Ast, n: Id, op: S) ![2]Id {
    switch (tree.nodeTag(n)) {
        .add, .sub, .mul, .div, .less_or_equal => {},
        else => return error.UnsupportedOperator,
    }
    if (!eq(tree.tokenSlice(tree.nodeMainToken(n)), op)) return error.UnexpectedOperator;
    const pair = tree.nodeData(n).node_and_node;
    return .{ pair[0], pair[1] };
}

pub fn arithmetic(allocator: std.mem.Allocator, tree: *const std.zig.Ast, n: std.zig.Ast.Node.Index, comptime atom: anytype) ![]const u8 {
    const op: S = switch (tree.nodeTag(n)) {
        .grouped_expression => return arithmetic(allocator, tree, tree.nodeData(n).node_and_token[0], atom),
        .add => "add",
        .sub => "sub",
        .mul => "mul",
        .div => "div",
        .add_wrap, .sub_wrap, .mul_wrap, .add_sat, .sub_sat, .mul_sat => return error.UnsupportedOperator,
        else => return atom(n),
    };
    const pair = tree.nodeData(n).node_and_node;
    return std.fmt.allocPrint(allocator, "(op.{s} {s} {s})", .{
        op, try arithmetic(allocator, tree, pair[0], atom), try arithmetic(allocator, tree, pair[1], atom),
    });
}

pub const Leaf = struct { from: S, to: S };
pub const Chain = struct { callees: []const S, field: S };

fn markChain(acc: *Accounting, tree: *const Ast, start: Id, callees: []const S) Id {
    var cur = start;
    for (callees) |_| {
        var buf: [1]Id = undefined;
        const call = tree.fullCall(&buf, cur) orelse unreachable;
        acc.mark(cur);
        markTree(acc, tree, call.ast.fn_expr);
        cur = call.ast.params[0];
    }
    return cur;
}

pub fn arithmeticAccounted(
    a: Allocator,
    tree: *const Ast,
    acc: *Accounting,
    failure: ?*Failure,
    n: Id,
    leaves: []const Leaf,
    chains: []const Chain,
) !S {
    const tag = tree.nodeTag(n);
    switch (tag) {
        .grouped_expression => {
            acc.mark(n);
            return arithmeticAccounted(a, tree, acc, failure, tree.nodeData(n).node_and_token[0], leaves, chains);
        },
        .add, .sub, .mul, .div => {
            const op: S = switch (tag) {
                .add => "add",
                .sub => "sub",
                .mul => "mul",
                .div => "div",
                else => unreachable,
            };
            acc.mark(n);
            const pair = tree.nodeData(n).node_and_node;
            return std.fmt.allocPrint(a, "(op.{s} {s} {s})", .{
                op,
                try arithmeticAccounted(a, tree, acc, failure, pair[0], leaves, chains),
                try arithmeticAccounted(a, tree, acc, failure, pair[1], leaves, chains),
            });
        },
        .add_wrap, .sub_wrap, .mul_wrap, .add_sat, .sub_sat, .mul_sat => return unverified(failure, tree, n),
        else => {},
    }
    if (tag == .identifier) {
        const name = tree.tokenSlice(tree.nodeMainToken(n));
        for (leaves) |p| if (eq(name, p.from)) {
            acc.mark(n);
            return p.to;
        };
        return unverified(failure, tree, n);
    }
    for (chains) |chain| {
        if (chain.callees.len == 0) continue;
        var cur = n;
        var matched = true;
        for (chain.callees) |callee| {
            cur = unaryArgument(a, tree, cur, callee) catch {
                matched = false;
                break;
            };
        }
        if (!matched) continue;
        const inner = markChain(acc, tree, n, chain.callees);
        const term = try arithmeticAccounted(a, tree, acc, failure, inner, leaves, chains);
        return std.fmt.allocPrint(a, "(op.{s} {s})", .{ chain.field, term });
    }
    return unverified(failure, tree, n);
}

fn isNamed(tree: *const Ast, n: Id, name: S) bool {
    return tree.nodeTag(n) == .identifier and eq(tree.tokenSlice(tree.nodeMainToken(n)), name);
}

fn isLiteral(tree: *const Ast, n: Id, text: S) bool {
    return tree.nodeTag(n) == .number_literal and eq(tree.tokenSlice(tree.nodeMainToken(n)), text);
}

fn stripGrouped(tree: *const Ast, n: Id) Id {
    var cur = n;
    while (tree.nodeTag(cur) == .grouped_expression) cur = tree.nodeData(cur).node_and_token[0];
    return cur;
}

fn isCeilDivExpr(tree: *const Ast, value: Id, p0: S, p1: S) bool {
    const v = stripGrouped(tree, value);
    if (tree.nodeTag(v) == .builtin_call_two) {
        var bbuf: [2]Id = undefined;
        const params = tree.builtinCallParams(&bbuf, v) orelse return false;
        if (!eq(tree.tokenSlice(tree.nodeMainToken(v)), "@divCeil") or params.len != 2) return false;
        return isNamed(tree, stripGrouped(tree, params[0]), p0) and isNamed(tree, stripGrouped(tree, params[1]), p1);
    }
    if (tree.nodeTag(v) != .div) return false;
    const div = tree.nodeData(v).node_and_node;
    const num = stripGrouped(tree, div[0]);
    if (tree.nodeTag(num) != .sub) return false;
    const sub = tree.nodeData(num).node_and_node;
    const sum = stripGrouped(tree, sub[0]);
    if (tree.nodeTag(sum) != .add) return false;
    const add = tree.nodeData(sum).node_and_node;
    if (!isNamed(tree, add[0], p0) or !isNamed(tree, add[1], p1)) return false;
    return isLiteral(tree, sub[1], "1") and isNamed(tree, div[1], p1);
}

pub const CalleeCheck = struct { valid: bool, site: ?Id };

pub fn checkCeilDiv(tree: *const Ast, name: S) !CalleeCheck {
    const decl = function(tree, name) catch |err| switch (err) {
        error.MissingFunction, error.AmbiguousFunction => return .{ .valid = false, .site = null },
        else => return err,
    };
    var buf: [1]Id = undefined;
    const proto = tree.fullFnProto(&buf, decl) orelse return .{ .valid = false, .site = decl };
    var names: [2]S = .{ "", "" };
    var count: usize = 0;
    var it = proto.iterate(tree);
    while (it.next()) |p| {
        if (count >= 2) return .{ .valid = false, .site = decl };
        names[count] = if (p.name_token) |nt| tree.tokenSlice(nt) else return .{ .valid = false, .site = decl };
        count += 1;
    }
    if (count != 2) return .{ .valid = false, .site = decl };
    const body = tree.nodeData(decl).node_and_node[1];
    var sbuf: [2]Id = undefined;
    const stmts = tree.blockStatements(&sbuf, body) orelse return .{ .valid = false, .site = decl };
    if (stmts.len != 1 or tree.nodeTag(stmts[0]) != .@"return") return .{ .valid = false, .site = decl };
    const value = tree.nodeData(stmts[0]).opt_node.unwrap() orelse return .{ .valid = false, .site = decl };
    return .{ .valid = isCeilDivExpr(tree, value, names[0], names[1]), .site = decl };
}

pub fn modelExpr(acc: *Accounting, tree: *const Ast, failure: ?*Failure, n: Id) anyerror!void {
    switch (tree.nodeTag(n)) {
        .identifier, .number_literal, .string_literal, .char_literal, .enum_literal, .unreachable_literal => acc.mark(n),
        .grouped_expression, .field_access => {
            acc.mark(n);
            try modelExpr(acc, tree, failure, tree.nodeData(n).node_and_token[0]);
        },
        .array_access, .bool_and, .bool_or, .equal_equal, .bang_equal, .less_than, .less_or_equal, .greater_than, .greater_or_equal, .add, .sub, .mul, .div, .mod, .shl, .shr, .bit_and, .bit_or, .bit_xor, .@"orelse", .array_cat, .merge_error_sets => {
            acc.mark(n);
            const pair = tree.nodeData(n).node_and_node;
            try modelExpr(acc, tree, failure, pair[0]);
            try modelExpr(acc, tree, failure, pair[1]);
        },
        .deref, .address_of, .unwrap_optional, .bool_not, .negation, .bit_not, .optional_type => {
            acc.mark(n);
            try modelExpr(acc, tree, failure, tree.nodeData(n).node);
        },
        .builtin_call_two => {
            var bbuf: [2]Id = undefined;
            const params = tree.builtinCallParams(&bbuf, n) orelse return unverified(failure, tree, n);
            if (!eq(tree.tokenSlice(tree.nodeMainToken(n)), "@divCeil") or params.len != 2) return unverified(failure, tree, n);
            acc.mark(n);
            for (params) |p| try modelExpr(acc, tree, failure, p);
        },
        .@"continue" => {
            const opt_label, const opt_expr = tree.nodeData(n).opt_token_and_opt_node;
            if (opt_label.unwrap() != null or opt_expr.unwrap() != null) return unverified(failure, tree, n);
            acc.mark(n);
        },
        .if_simple, .@"if" => {
            const branch = tree.fullIf(n) orelse return unverified(failure, tree, n);
            acc.mark(n);
            try modelExpr(acc, tree, failure, branch.ast.cond_expr);
            try modelExpr(acc, tree, failure, branch.ast.then_expr);
            if (branch.ast.else_expr.unwrap()) |e| try modelExpr(acc, tree, failure, e);
        },
        .array_init, .array_init_comma, .array_init_one, .array_init_one_comma, .array_init_dot, .array_init_dot_two, .array_init_dot_two_comma, .array_init_dot_comma => {
            var buf: [2]Id = undefined;
            const list = tree.fullArrayInit(&buf, n) orelse return unverified(failure, tree, n);
            acc.mark(n);
            if (list.ast.type_expr.unwrap()) |t| try modelType(acc, tree, failure, t);
            for (list.ast.elements) |el| try modelExpr(acc, tree, failure, el);
        },
        else => return unverified(failure, tree, n),
    }
}

pub fn modelType(acc: *Accounting, tree: *const Ast, failure: ?*Failure, n: Id) anyerror!void {
    switch (tree.nodeTag(n)) {
        .identifier, .string_literal => acc.mark(n),
        .grouped_expression, .field_access => {
            acc.mark(n);
            try modelType(acc, tree, failure, tree.nodeData(n).node_and_token[0]);
        },
        .ptr_type_aligned => {
            acc.mark(n);
            const align_opt, const child = tree.nodeData(n).opt_node_and_node;
            if (align_opt.unwrap()) |x| try modelExpr(acc, tree, failure, x);
            try modelType(acc, tree, failure, child);
        },
        .array_type => {
            acc.mark(n);
            const pair = tree.nodeData(n).node_and_node;
            try modelExpr(acc, tree, failure, pair[0]);
            try modelType(acc, tree, failure, pair[1]);
        },
        .optional_type => {
            acc.mark(n);
            try modelType(acc, tree, failure, tree.nodeData(n).node);
        },
        .error_union => {
            acc.mark(n);
            const pair = tree.nodeData(n).node_and_node;
            try modelType(acc, tree, failure, pair[0]);
            try modelType(acc, tree, failure, pair[1]);
        },
        else => return unverified(failure, tree, n),
    }
}

pub fn accountSingleReturnArith(
    a: Allocator,
    tree: *const Ast,
    acc: *Accounting,
    failure: ?*Failure,
    scope: Id,
    leaves: []const Leaf,
    chains: []const Chain,
) !S {
    if (tree.nodeTag(scope) != .fn_decl) return unverified(failure, tree, scope);
    for (chains) |chain| {
        if (chain.field.len == 0) return unverifiedTag(failure, "empty_chain_field", line(tree, scope));
    }
    const body = try modelFunctionHeader(acc, tree, failure, scope);
    acc.mark(body);
    var buf: [2]Id = undefined;
    const stmts = tree.blockStatements(&buf, body) orelse return unverified(failure, tree, body);
    if (stmts.len != 1 or tree.nodeTag(stmts[0]) != .@"return") return unverified(failure, tree, body);
    acc.mark(stmts[0]);
    const value = tree.nodeData(stmts[0]).opt_node.unwrap() orelse return unverified(failure, tree, stmts[0]);
    const term = try arithmeticAccounted(a, tree, acc, failure, value, leaves, chains);
    try verifyAccounted(failure, tree, acc, scope);
    return term;
}

pub const DispatchResult = struct {
    limit: u32,
    divisor: u32,
    factor: u32,
    fallback: u32,
};

pub fn accountDispatchCeilMul(
    a: Allocator,
    tree: *const Ast,
    acc: *Accounting,
    failure: ?*Failure,
    parent: Id,
    binding: S,
    param: S,
    callee: S,
) !DispatchResult {
    const b = try checkedBinding(tree, parent, binding, failure);
    acc.mark(b.node);
    if (b.decl.ast.type_node.unwrap()) |t| try modelType(acc, tree, failure, t);
    if (b.decl.ast.align_node.unwrap() != null) return unverified(failure, tree, b.node);
    const branch = tree.fullIf(b.init) orelse return unverified(failure, tree, b.init);
    if (branch.ast.else_expr.unwrap() == null) return unverified(failure, tree, b.init);
    acc.mark(b.init);
    const cond = binary(tree, branch.ast.cond_expr, "<=") catch return unverified(failure, tree, branch.ast.cond_expr);
    if (!eq(try spelling(a, tree, cond[0]), param)) return error.UnsupportedDispatch;
    acc.mark(branch.ast.cond_expr);
    markTree(acc, tree, cond[0]);
    markTree(acc, tree, cond[1]);
    const limit = number(tree, cond[1]) catch return unverified(failure, tree, cond[1]);
    const mul = binary(tree, branch.ast.then_expr, "*") catch return unverified(failure, tree, branch.ast.then_expr);
    acc.mark(branch.ast.then_expr);
    acc.mark(mul[0]);
    acc.mark(mul[1]);
    var buf: [1]Id = undefined;
    const call = tree.fullCall(&buf, mul[0]) orelse return unverified(failure, tree, mul[0]);
    if (!eq(try spelling(a, tree, call.ast.fn_expr), callee)) return error.UnsupportedDispatch;
    if (call.ast.params.len != 2 or !eq(try spelling(a, tree, call.ast.params[0]), param)) return error.UnsupportedDispatch;
    markTree(acc, tree, call.ast.fn_expr);
    for (call.ast.params) |p| try modelExpr(acc, tree, failure, p);
    const divisor = number(tree, call.ast.params[1]) catch return unverified(failure, tree, call.ast.params[1]);
    if (divisor == 0) return error.ZeroDivisor;
    const factor = number(tree, mul[1]) catch return unverified(failure, tree, mul[1]);
    const else_expr = branch.ast.else_expr.unwrap().?;
    const fallback = number(tree, else_expr) catch return unverified(failure, tree, else_expr);
    acc.mark(else_expr);
    const checked = try checkCeilDiv(tree, callee);
    if (!checked.valid) return unverifiedTag(failure, "callee_body_mismatch", line(tree, mul[0]));
    if (checked.site) |s| try accountCallee(a, tree, failure, s);
    try verifyAccounted(failure, tree, acc, b.node);
    return .{ .limit = limit, .divisor = divisor, .factor = factor, .fallback = fallback };
}

fn accountCallee(a: Allocator, tree: *const Ast, failure: ?*Failure, decl: Id) !void {
    var acc = try Accounting.init(a, tree);
    const body = try modelFunctionHeader(&acc, tree, failure, decl);
    acc.mark(body);
    var buf: [2]Id = undefined;
    const stmts = tree.blockStatements(&buf, body) orelse return unverified(failure, tree, body);
    if (stmts.len != 1 or tree.nodeTag(stmts[0]) != .@"return") return unverified(failure, tree, body);
    acc.mark(stmts[0]);
    const value = tree.nodeData(stmts[0]).opt_node.unwrap() orelse return unverified(failure, tree, stmts[0]);
    try modelExpr(&acc, tree, failure, value);
    try verifyAccounted(failure, tree, &acc, decl);
}

pub fn modelFunctionHeader(acc: *Accounting, tree: *const Ast, failure: ?*Failure, decl: Id) anyerror!Id {
    if (tree.nodeTag(decl) != .fn_decl) return unverified(failure, tree, decl);
    const body = tree.nodeData(decl).node_and_node[1];
    const btag = tree.nodeTag(body);
    if (btag == .block or btag == .block_two or btag == .block_two_semicolon or btag == .block_semicolon) {
        var abuf: [2]Id = undefined;
        if (tree.blockStatements(&abuf, body) == null) return unverified(failure, tree, body);
    }
    acc.mark(decl);
    var buf: [1]Id = undefined;
    const proto = tree.fullFnProto(&buf, decl) orelse return unverified(failure, tree, decl);
    acc.mark(proto.ast.proto_node);
    var it = proto.iterate(tree);
    while (it.next()) |p| {
        const te = p.type_expr orelse return unverified(failure, tree, decl);
        try modelType(acc, tree, failure, te);
    }
    const ret = proto.ast.return_type.unwrap() orelse return unverified(failure, tree, decl);
    try modelType(acc, tree, failure, ret);
    if (proto.ast.align_expr.unwrap()) |x| try modelExpr(acc, tree, failure, x);
    if (proto.ast.addrspace_expr.unwrap()) |x| try modelExpr(acc, tree, failure, x);
    if (proto.ast.section_expr.unwrap()) |x| try modelExpr(acc, tree, failure, x);
    if (proto.ast.callconv_expr.unwrap()) |x| try modelExpr(acc, tree, failure, x);
    return tree.nodeData(decl).node_and_node[1];
}

const PathCond = struct { cond: Id, negated: bool };

const GuardCtx = struct {
    a: Allocator,
    tree: *const Ast,
    acc: *Accounting,
    failure: ?*Failure,
    out: *std.Io.Writer,
    specs: []const S,
    conditions: []Id,
    count: *usize,
};

fn pushPath(a: Allocator, path: []const PathCond, entry: PathCond) ![]const PathCond {
    const next = try a.alloc(PathCond, path.len + 1);
    @memcpy(next[0..path.len], path);
    next[path.len] = entry;
    return next;
}

fn isReturnTrue(tree: *const Ast, n: Id) bool {
    switch (tree.nodeTag(n)) {
        .@"return" => {
            const v = tree.nodeData(n).opt_node.unwrap() orelse return false;
            return isNamed(tree, v, "true");
        },
        .block, .block_two, .block_semicolon, .block_two_semicolon => {
            var buf: [2]Id = undefined;
            const stmts = tree.blockStatements(&buf, n) orelse return false;
            return stmts.len == 1 and isReturnTrue(tree, stmts[0]);
        },
        else => return false,
    }
}

fn emitGuard(ctx: *GuardCtx, n: Id, cond_node: Id, then_node: Id, path: []const PathCond, comptime atom: anytype) anyerror!void {
    if (ctx.count.* >= ctx.specs.len) return error.GuardCount;
    const own = predicate(ctx.a, ctx.tree, cond_node, atom) catch return unverified(ctx.failure, ctx.tree, cond_node);
    var term = own;
    var i = path.len;
    while (i > 0) {
        i -= 1;
        const outer = predicate(ctx.a, ctx.tree, path[i].cond, atom) catch return unverified(ctx.failure, ctx.tree, path[i].cond);
        const lhs = if (path[i].negated) try std.fmt.allocPrint(ctx.a, "(!{s})", .{outer}) else outer;
        term = try std.fmt.allocPrint(ctx.a, "({s} && {s})", .{ lhs, term });
    }
    markTree(ctx.acc, ctx.tree, cond_node);
    markTree(ctx.acc, ctx.tree, then_node);
    ctx.acc.mark(n);
    ctx.conditions[ctx.count.*] = cond_node;
    try ctx.out.print("def {s} : Bool) : Bool := {s}\n", .{ ctx.specs[ctx.count.*], term });
    ctx.count.* += 1;
}

fn modelLoopInput(ctx: *GuardCtx, input: Id, outer_payload: ?S) anyerror!void {
    if (ctx.tree.nodeTag(input) != .for_range) return modelExpr(ctx.acc, ctx.tree, ctx.failure, input);
    const start, const end_opt = ctx.tree.nodeData(input).node_and_opt_node;
    const end_node = end_opt.unwrap() orelse return unverified(ctx.failure, ctx.tree, input);
    if (isLiteral(ctx.tree, start, "0")) {
        ctx.acc.mark(input);
        ctx.acc.mark(start);
        return modelExpr(ctx.acc, ctx.tree, ctx.failure, end_node);
    }
    if (ctx.tree.nodeTag(start) == .add and isLiteral(ctx.tree, ctx.tree.nodeData(start).node_and_node[1], "1")) {
        const first = ctx.tree.nodeData(start).node_and_node[0];
        if (outer_payload) |p| {
            if (isNamed(ctx.tree, first, p)) {
                ctx.acc.mark(input);
                ctx.acc.mark(start);
                ctx.acc.mark(first);
                ctx.acc.mark(ctx.tree.nodeData(start).node_and_node[1]);
                return modelExpr(ctx.acc, ctx.tree, ctx.failure, end_node);
            }
        }
    }
    return unverified(ctx.failure, ctx.tree, input);
}

fn walkDiscard(ctx: *GuardCtx, n: Id) anyerror!void {
    const pair = ctx.tree.nodeData(n).node_and_node;
    if (!isNamed(ctx.tree, pair[0], "_")) return unverified(ctx.failure, ctx.tree, n);
    ctx.acc.mark(n);
    ctx.acc.mark(pair[0]);
    try modelExpr(ctx.acc, ctx.tree, ctx.failure, pair[1]);
}

fn walkLocalDecl(ctx: *GuardCtx, n: Id) anyerror!void {
    const decl = ctx.tree.fullVarDecl(n) orelse return unverified(ctx.failure, ctx.tree, n);
    if (!eq(ctx.tree.tokenSlice(decl.ast.mut_token), "const"))
        return unverifiedTag(ctx.failure, "mutable_binding", line(ctx.tree, n));
    ctx.acc.mark(n);
    if (decl.ast.type_node.unwrap()) |t| try modelType(ctx.acc, ctx.tree, ctx.failure, t);
    if (decl.ast.align_node.unwrap()) |al| try modelExpr(ctx.acc, ctx.tree, ctx.failure, al);
    const init = decl.ast.init_node.unwrap() orelse return unverified(ctx.failure, ctx.tree, n);
    try modelExpr(ctx.acc, ctx.tree, ctx.failure, init);
}

fn walkIf(ctx: *GuardCtx, n: Id, path: []const PathCond, payload: ?S, comptime atom: anytype) anyerror!void {
    const branch = ctx.tree.fullIf(n) orelse return unverified(ctx.failure, ctx.tree, n);
    const else_expr = branch.ast.else_expr.unwrap();
    if (isReturnTrue(ctx.tree, branch.ast.then_expr)) {
        if (else_expr != null) return unverified(ctx.failure, ctx.tree, n);
        return emitGuard(ctx, n, branch.ast.cond_expr, branch.ast.then_expr, path, atom);
    }
    ctx.acc.mark(n);
    try modelExpr(ctx.acc, ctx.tree, ctx.failure, branch.ast.cond_expr);
    const then_path = try pushPath(ctx.a, path, .{ .cond = branch.ast.cond_expr, .negated = false });
    try walkStmt(ctx, branch.ast.then_expr, then_path, payload, false, atom);
    if (else_expr) |e| {
        const else_path = try pushPath(ctx.a, path, .{ .cond = branch.ast.cond_expr, .negated = true });
        try walkStmt(ctx, e, else_path, payload, false, atom);
    }
}

fn walkFor(ctx: *GuardCtx, n: Id, path: []const PathCond, payload: ?S, comptime atom: anytype) anyerror!void {
    const f = ctx.tree.fullFor(n) orelse return unverified(ctx.failure, ctx.tree, n);
    if (f.ast.inputs.len != 1) return unverified(ctx.failure, ctx.tree, n);
    if (ctx.tree.tokenTag(f.payload_token) != .identifier) return unverified(ctx.failure, ctx.tree, n);
    ctx.acc.mark(n);
    try modelLoopInput(ctx, f.ast.inputs[0], payload);
    const inner_payload = ctx.tree.tokenSlice(f.payload_token);
    try walkStmt(ctx, f.ast.then_expr, path, inner_payload, false, atom);
    if (f.ast.else_expr.unwrap()) |e| try walkStmt(ctx, e, path, payload, false, atom);
}

fn walkStmt(ctx: *GuardCtx, n: Id, path: []const PathCond, payload: ?S, final_stmt: bool, comptime atom: anytype) anyerror!void {
    switch (ctx.tree.nodeTag(n)) {
        .block, .block_two, .block_semicolon, .block_two_semicolon => {
            ctx.acc.mark(n);
            var buf: [2]Id = undefined;
            const stmts = ctx.tree.blockStatements(&buf, n) orelse return unverified(ctx.failure, ctx.tree, n);
            for (stmts, 0..) |st, idx| {
                const last = final_stmt and idx == stmts.len - 1;
                if (!last and ctx.tree.nodeTag(st) == .@"return") return unverified(ctx.failure, ctx.tree, st);
                try walkStmt(ctx, st, path, payload, last, atom);
            }
        },
        .simple_var_decl, .local_var_decl, .global_var_decl, .aligned_var_decl => try walkLocalDecl(ctx, n),
        .if_simple, .@"if" => try walkIf(ctx, n, path, payload, atom),
        .for_simple, .@"for" => try walkFor(ctx, n, path, payload, atom),
        .@"return" => {
            if (!final_stmt or path.len != 0) return unverified(ctx.failure, ctx.tree, n);
            const v = ctx.tree.nodeData(n).opt_node.unwrap() orelse return unverified(ctx.failure, ctx.tree, n);
            if (!isNamed(ctx.tree, v, "false")) return unverified(ctx.failure, ctx.tree, n);
            ctx.acc.mark(n);
            try modelExpr(ctx.acc, ctx.tree, ctx.failure, v);
        },
        .assign => try walkDiscard(ctx, n),
        else => return unverified(ctx.failure, ctx.tree, n),
    }
}

pub fn emitGuards(a: Allocator, tree: *const Ast, scope: Id, failure: ?*Failure, out: *std.Io.Writer, specs: []const S, conditions: []Id, comptime atom: anytype) !void {
    if (specs.len != conditions.len) return error.GuardCount;
    var acc = try Accounting.init(a, tree);
    var count: usize = 0;
    var ctx = GuardCtx{ .a = a, .tree = tree, .acc = &acc, .failure = failure, .out = out, .specs = specs, .conditions = conditions, .count = &count };
    if (tree.nodeTag(scope) != .fn_decl) return unverified(failure, tree, scope);
    const body = try modelFunctionHeader(&acc, tree, failure, scope);
    try walkStmt(&ctx, body, &.{}, null, true, atom);
    if (count != specs.len) return error.GuardCount;
    try verifyAccounted(failure, tree, &acc, scope);
}

pub fn emitNumbers(tree: *const Ast, acc: *Accounting, failure: ?*Failure, b: Binding, out: *std.Io.Writer, name: S) !void {
    acc.mark(b.node);
    if (b.decl.ast.type_node.unwrap()) |t| try modelType(acc, tree, failure, t);
    if (b.decl.ast.align_node.unwrap() != null) return unverified(failure, tree, b.node);
    var tmp: [2]Id = undefined;
    const list = tree.fullArrayInit(&tmp, b.init) orelse return unverified(failure, tree, b.init);
    acc.mark(b.init);
    if (list.ast.type_expr.unwrap()) |t| try modelType(acc, tree, failure, t);
    try out.print("def {s} : List Nat := [", .{name});
    for (list.ast.elements, 0..) |v, i| {
        if (tree.nodeTag(v) != .number_literal) return unverified(failure, tree, v);
        acc.mark(v);
        const value = number(tree, v) catch return unverified(failure, tree, v);
        try out.print("{s}{d}", .{ if (i == 0) @as(S, "") else ", ", value });
    }
    try out.writeAll("]\n");
}

pub fn unaryArgument(a: Allocator, tree: *const Ast, n: Id, callee: S) !Id {
    var buf: [1]Id = undefined;
    const call = tree.fullCall(&buf, n) orelse return error.ExpectedCall;
    if (call.ast.params.len != 1) return error.Arity;
    const name = try spelling(a, tree, call.ast.fn_expr);
    defer a.free(name);
    if (!eq(name, callee)) return error.WrongCallee;
    return call.ast.params[0];
}
