// Generic Zig AST inspector: ABI function signatures, string lists, and call-site attribution.
const std = @import("std");
const Ast = std.zig.Ast;
const ziglean = @import("root.zig");
const Id = Ast.Node.Index;
const S = []const u8;

fn eq(a: S, b: S) bool {
    return std.mem.eql(u8, a, b);
}

fn readZ(io: std.Io, a: std.mem.Allocator, path: S) ![:0]u8 {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(128 * 1024 * 1024));
    return a.dupeSentinel(u8, bytes, 0);
}

fn collapseWs(a: std.mem.Allocator, raw: S) !S {
    var out: std.ArrayList(u8) = .empty;
    var in_ws = true;
    for (raw) |ch| {
        if (std.ascii.isWhitespace(ch)) {
            if (!in_ws) {
                try out.append(a, ' ');
                in_ws = true;
            }
        } else {
            try out.append(a, ch);
            in_ws = false;
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') _ = out.pop();
    return out.items;
}

fn writeJsonStr(w: *std.Io.Writer, s: S) !void {
    try w.writeByte('"');
    for (s) |ch| switch (ch) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        else => try w.writeByte(ch),
    };
    try w.writeByte('"');
}

fn unquote(raw: S) S {
    if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"') return raw[1 .. raw.len - 1];
    return raw;
}

fn emitAbiFns(io: std.Io, a: std.mem.Allocator, out: *std.Io.Writer, prefix: S, paths: []const S) !void {
    for (paths) |path| {
        const tree = try ziglean.parse(a, try readZ(io, a, path));
        for (1..tree.nodes.len) |i| {
            const n = ziglean.index(i);
            if (tree.nodeTag(n) != .fn_decl) continue;
            var buf: [1]Id = undefined;
            const proto = tree.fullFnProto(&buf, n) orelse continue;
            const name_tok = proto.name_token orelse continue;
            const name = tree.tokenSlice(name_tok);
            if (prefix.len != 0 and !std.mem.startsWith(u8, name, prefix)) continue;
            const is_pub = if (proto.visib_token) |t| eq(tree.tokenSlice(t), "pub") else false;
            const is_export = if (proto.extern_export_inline_token) |t| eq(tree.tokenSlice(t), "export") else false;
            var cc: S = "";
            if (proto.ast.callconv_expr.unwrap()) |cc_node| {
                const raw_cc = try collapseWs(a, tree.getNodeSource(cc_node));
                cc = if (std.mem.startsWith(u8, raw_cc, ".")) raw_cc[1..] else raw_cc;
            }
            const ret_node = proto.ast.return_type.unwrap() orelse continue;
            const ret = try collapseWs(a, tree.getNodeSource(ret_node));
            var sig = std.Io.Writer.Allocating.init(a);
            try sig.writer.writeAll("fn(");
            var param_names: std.ArrayList(S) = .empty;
            var param_tys: std.ArrayList(S) = .empty;
            var it = proto.iterate(&tree);
            while (it.next()) |p| {
                const pty = if (p.type_expr) |te| try collapseWs(a, tree.getNodeSource(te)) else "anytype";
                const pname = if (p.name_token) |nt| tree.tokenSlice(nt) else "";
                if (param_tys.items.len > 0) try sig.writer.writeAll(", ");
                try sig.writer.writeAll(pty);
                try param_names.append(a, pname);
                try param_tys.append(a, pty);
            }
            try sig.writer.writeByte(')');
            if (cc.len != 0) try sig.writer.print(" callconv(.{s})", .{cc});
            try sig.writer.print(" {s}", .{ret});

            const start = tree.tokens.items(.start)[tree.firstToken(n)];
            const stop = start + tree.getNodeSource(n).len;
            try out.writeAll("{\"file\":");
            try writeJsonStr(out, path);
            try out.writeAll(",\"name\":");
            try writeJsonStr(out, name);
            try out.print(",\"pub\":{},\"export\":{},\"callconv\":", .{ is_pub, is_export });
            try writeJsonStr(out, cc);
            try out.writeAll(",\"params\":[");
            for (param_names.items, param_tys.items, 0..) |pn, pt, idx| {
                if (idx > 0) try out.writeByte(',');
                try out.writeAll("{\"name\":");
                try writeJsonStr(out, pn);
                try out.writeAll(",\"ty\":");
                try writeJsonStr(out, pt);
                try out.writeByte('}');
            }
            try out.writeAll("],\"ret\":");
            try writeJsonStr(out, ret);
            try out.writeAll(",\"sig\":");
            try writeJsonStr(out, sig.written());
            try out.print(",\"start\":{d},\"stop\":{d}}}\n", .{ start, stop });
        }
    }
}

fn emitStringList(io: std.Io, a: std.mem.Allocator, out: *std.Io.Writer, path: S, const_name: S) !void {
    const tree = try ziglean.parse(a, try readZ(io, a, path));
    for (1..tree.nodes.len) |i| {
        const n = ziglean.index(i);
        const decl = tree.fullVarDecl(n) orelse continue;
        if (!eq(tree.tokenSlice(decl.ast.mut_token + 1), const_name)) continue;
        const init_node = decl.ast.init_node.unwrap() orelse return error.MissingInitializer;
        var tmp: [2]Id = undefined;
        const list = tree.fullArrayInit(&tmp, init_node) orelse return error.ExpectedArray;
        for (list.ast.elements) |el| {
            if (tree.nodeTag(el) != .string_literal) return error.ExpectedStringLiteral;
            try out.print("{s}\n", .{unquote(tree.tokenSlice(tree.nodeMainToken(el)))});
        }
        return;
    }
    return error.MissingBinding;
}

const Unresolved = struct { kind: S, expr: S, line: u32 };

const Binding = union(enum) {
    symbol: S,
    indirect,
    ambiguous,
};

const BindingMap = std.StringHashMapUnmanaged(Binding);

const DeclCalls = struct {
    kind: S,
    name: S,
    direct: std.ArrayList(S) = .empty,
    direct_seen: std.StringHashMapUnmanaged(void) = .empty,
    unresolved: std.ArrayList(Unresolved) = .empty,
};

fn isVarDeclTag(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .simple_var_decl, .local_var_decl, .global_var_decl, .aligned_var_decl => true,
        else => false,
    };
}

fn isBuiltinCallTag(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => true,
        else => false,
    };
}

fn isActualCallTag(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .call, .call_comma, .call_one, .call_one_comma => true,
        else => false,
    };
}

fn isAssignTag(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .assign, .assign_mul, .assign_div, .assign_mod, .assign_add, .assign_sub, .assign_shl, .assign_shr, .assign_bit_and, .assign_bit_xor, .assign_bit_or, .assign_mul_wrap, .assign_add_wrap, .assign_sub_wrap, .assign_mul_sat, .assign_add_sat, .assign_sub_sat => true,
        else => false,
    };
}

fn stripGrouped(tree: *const Ast, n: Id) Id {
    var cur = n;
    while (tree.nodeTag(cur) == .grouped_expression) cur = tree.nodeData(cur).node_and_token[0];
    return cur;
}

fn memberName(tree: *const Ast, n: Id) S {
    return tree.tokenSlice(tree.nodeData(n).node_and_token[1]);
}

fn fieldLiteralSymbol(tree: *const Ast, n: Id) ?S {
    var pbuf: [2]Id = undefined;
    const params = tree.builtinCallParams(&pbuf, n) orelse return null;
    if (params.len != 2) return null;
    const arg = stripGrouped(tree, params[1]);
    if (tree.nodeTag(arg) != .string_literal) return null;
    return unquote(tree.tokenSlice(tree.nodeMainToken(arg)));
}

fn matchesPrefix(prefix: S, name: S) bool {
    return prefix.len != 0 and std.mem.startsWith(u8, name, prefix);
}

fn addOnce(a: std.mem.Allocator, list: *std.ArrayList(S), seen: *std.StringHashMapUnmanaged(void), name: S) !void {
    if (!(try seen.getOrPut(a, name)).found_existing) try list.append(a, name);
}

fn addUnresolved(a: std.mem.Allocator, dc: *DeclCalls, u: Unresolved) !void {
    for (dc.unresolved.items) |e| {
        if (e.line == u.line and eq(e.kind, u.kind) and eq(e.expr, u.expr)) return;
    }
    try dc.unresolved.append(a, u);
}

fn addBinding(a: std.mem.Allocator, bindings: *BindingMap, name: S, b: Binding) !void {
    const gop = try bindings.getOrPut(a, name);
    if (!gop.found_existing) {
        gop.value_ptr.* = b;
        return;
    }
    if (b != .symbol) {
        if (gop.value_ptr.* == .symbol) gop.value_ptr.* = .ambiguous;
        return;
    }
    switch (gop.value_ptr.*) {
        .symbol => |s| {
            if (!eq(s, b.symbol)) gop.value_ptr.* = .ambiguous;
        },
        .ambiguous => {},
        .indirect => gop.value_ptr.* = .ambiguous,
    }
}

fn classifyInit(a: std.mem.Allocator, tree: *const Ast, init_in: Id, bindings: *const BindingMap) !Binding {
    _ = a;
    var cur = stripGrouped(tree, init_in);
    while (tree.nodeTag(cur) == .address_of) cur = stripGrouped(tree, tree.nodeData(cur).node);
    switch (tree.nodeTag(cur)) {
        .identifier => {
            const name = tree.tokenSlice(tree.nodeMainToken(cur));
            if (bindings.get(name)) |b| return b;
            return .{ .symbol = name };
        },
        .field_access => return .{ .symbol = memberName(tree, cur) },
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
            if (!eq(tree.tokenSlice(tree.nodeMainToken(cur)), "@field")) return .indirect;
            const lit = fieldLiteralSymbol(tree, cur) orelse return .indirect;
            return .{ .symbol = lit };
        },
        else => return .indirect,
    }
}

fn varDeclName(tree: *const Ast, n: Id) ?S {
    const decl = tree.fullVarDecl(n) orelse return null;
    return tree.tokenSlice(decl.ast.mut_token + 1);
}

fn lhsBase(tree: *const Ast, lhs_in: Id) ?S {
    const lhs = stripGrouped(tree, lhs_in);
    return switch (tree.nodeTag(lhs)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(lhs)),
        .field_access => lhsBase(tree, tree.nodeData(lhs).node_and_token[0]),
        .array_access => lhsBase(tree, tree.nodeData(lhs).node_and_node[0]),
        .deref => lhsBase(tree, tree.nodeData(lhs).node),
        else => null,
    };
}

fn collectBindings(
    a: std.mem.Allocator,
    tree: *const Ast,
    scope: ?Id,
    excluded: []const Id,
    base: *const BindingMap,
) !BindingMap {
    var map = try base.clone(a);
    var decls: std.ArrayList(Id) = .empty;
    for (1..tree.nodes.len) |i| {
        const n = ziglean.index(i);
        if (scope) |s| if (!ziglean.inside(tree, n, s)) continue;
        var skip = false;
        for (excluded) |d| if (ziglean.inside(tree, n, d)) {
            skip = true;
            break;
        };
        if (skip) continue;
        if (isVarDeclTag(tree.nodeTag(n))) try decls.append(a, n);
    }
    const Op = struct {
        tree: *const Ast,
        fn less(ctx: @This(), x: Id, y: Id) bool {
            return ctx.tree.firstToken(x) < ctx.tree.firstToken(y);
        }
    };
    std.mem.sort(Id, decls.items, Op{ .tree = tree }, Op.less);
    for (decls.items) |n| {
        const decl = tree.fullVarDecl(n) orelse continue;
        const name = tree.tokenSlice(decl.ast.mut_token + 1);
        const init = decl.ast.init_node.unwrap() orelse {
            try addBinding(a, &map, name, .indirect);
            continue;
        };
        try addBinding(a, &map, name, try classifyInit(a, tree, init, &map));
    }
    if (scope) |s| {
        if (tree.nodeTag(s) == .fn_decl) {
            var pbuf: [1]Id = undefined;
            if (tree.fullFnProto(&pbuf, s)) |proto| {
                var it = proto.iterate(tree);
                while (it.next()) |p| {
                    if (p.name_token) |nt| try addBinding(a, &map, tree.tokenSlice(nt), .indirect);
                }
            }
        }
        for (1..tree.nodes.len) |i| {
            const n = ziglean.index(i);
            if (!ziglean.inside(tree, n, s)) continue;
            if (tree.nodeTag(n) == .for_simple or tree.nodeTag(n) == .@"for") {
                const f = tree.fullFor(n) orelse continue;
                if (tree.tokenTag(f.payload_token) == .identifier)
                    try addBinding(a, &map, tree.tokenSlice(f.payload_token), .indirect);
            }
            if (isAssignTag(tree.nodeTag(n))) {
                if (lhsBase(tree, tree.nodeData(n).node_and_node[0])) |base_name| {
                    if (map.getPtr(base_name)) |b| {
                        if (b.* == .symbol) b.* = .ambiguous;
                    }
                }
            }
        }
    }
    return map;
}

fn nestedFnDecls(a: std.mem.Allocator, tree: *const Ast, scope: Id) ![]Id {
    var list: std.ArrayList(Id) = .empty;
    for (1..tree.nodes.len) |i| {
        const n = ziglean.index(i);
        if (tree.nodeTag(n) != .fn_decl or n == scope) continue;
        if (ziglean.inside(tree, n, scope)) try list.append(a, n);
    }
    return list.items;
}

const ResolveCtx = struct {
    a: std.mem.Allocator,
    tree: *const Ast,
    bindings: *const BindingMap,
    fn_names: *const std.StringHashMapUnmanaged(void),
    prefix: S,
    dc: *DeclCalls,
};

fn resolveTarget(ctx: ResolveCtx, target_in: Id, line: u32, fallback_kind: S) !void {
    const tree = ctx.tree;
    const target = stripGrouped(tree, target_in);
    switch (tree.nodeTag(target)) {
        .identifier => {
            const name = tree.tokenSlice(tree.nodeMainToken(target));
            if (ctx.bindings.get(name)) |b| switch (b) {
                .symbol => |s| return addOnce(ctx.a, &ctx.dc.direct, &ctx.dc.direct_seen, s),
                .indirect => return addUnresolved(ctx.a, ctx.dc, .{ .kind = fallback_kind, .expr = name, .line = line }),
                .ambiguous => return addUnresolved(ctx.a, ctx.dc, .{ .kind = "unresolved_alias", .expr = name, .line = line }),
            };
            if (ctx.fn_names.contains(name) or matchesPrefix(ctx.prefix, name))
                return addOnce(ctx.a, &ctx.dc.direct, &ctx.dc.direct_seen, name);
            return addUnresolved(ctx.a, ctx.dc, .{ .kind = fallback_kind, .expr = name, .line = line });
        },
        .field_access => return addOnce(ctx.a, &ctx.dc.direct, &ctx.dc.direct_seen, memberName(tree, target)),
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
            if (eq(tree.tokenSlice(tree.nodeMainToken(target)), "@field")) {
                if (fieldLiteralSymbol(tree, target)) |lit| return addOnce(ctx.a, &ctx.dc.direct, &ctx.dc.direct_seen, lit);
                return addUnresolved(ctx.a, ctx.dc, .{ .kind = "dynamic_field", .expr = try collapseWs(ctx.a, tree.getNodeSource(target)), .line = line });
            }
            return addUnresolved(ctx.a, ctx.dc, .{ .kind = "builtin_call", .expr = try collapseWs(ctx.a, tree.getNodeSource(target)), .line = line });
        },
        else => return addUnresolved(ctx.a, ctx.dc, .{ .kind = fallback_kind, .expr = try collapseWs(ctx.a, tree.getNodeSource(target)), .line = line }),
    }
}

fn scanRange(
    a: std.mem.Allocator,
    tree: *const Ast,
    range: Id,
    excluded: []const Id,
    bindings: *const BindingMap,
    fn_names: *const std.StringHashMapUnmanaged(void),
    prefix: S,
    dc: *DeclCalls,
) !void {
    var consumed: std.AutoHashMapUnmanaged(Id, void) = .empty;
    var callees: std.AutoHashMapUnmanaged(Id, void) = .empty;
    for (1..tree.nodes.len) |i| {
        const n = ziglean.index(i);
        if (!ziglean.inside(tree, n, range)) continue;
        if (!isActualCallTag(tree.nodeTag(n))) continue;
        var cbuf: [1]Id = undefined;
        const call = tree.fullCall(&cbuf, n) orelse continue;
        try callees.put(a, stripGrouped(tree, call.ast.fn_expr), {});
        if (isBuiltinCallTag(tree.nodeTag(stripGrouped(tree, call.ast.fn_expr)))) {
            try consumed.put(a, stripGrouped(tree, call.ast.fn_expr), {});
        }
    }
    const ctx = ResolveCtx{ .a = a, .tree = tree, .bindings = bindings, .fn_names = fn_names, .prefix = prefix, .dc = dc };
    for (1..tree.nodes.len) |i| {
        const n = ziglean.index(i);
        if (!ziglean.inside(tree, n, range)) continue;
        var skip = false;
        for (excluded) |d| if (ziglean.inside(tree, n, d)) {
            skip = true;
            break;
        };
        if (skip) continue;
        const tag = tree.nodeTag(n);
        if (isActualCallTag(tag)) {
            var cbuf: [1]Id = undefined;
            const call = tree.fullCall(&cbuf, n) orelse continue;
            const fe = stripGrouped(tree, call.ast.fn_expr);
            if (isBuiltinCallTag(tree.nodeTag(fe))) try consumed.put(a, fe, {});
            try resolveTarget(ctx, call.ast.fn_expr, ziglean.line(tree, n), "indirect_call");
            continue;
        }
        if (isBuiltinCallTag(tag)) {
            const name = tree.tokenSlice(tree.nodeMainToken(n));
            if (eq(name, "@call")) {
                var pbuf: [2]Id = undefined;
                const params = tree.builtinCallParams(&pbuf, n) orelse continue;
                if (params.len >= 2) {
                    const target = stripGrouped(tree, params[1]);
                    if (isBuiltinCallTag(tree.nodeTag(target))) try consumed.put(a, target, {});
                    try resolveTarget(ctx, target, ziglean.line(tree, n), "builtin_call");
                }
            } else if (eq(name, "@field")) {
                if (consumed.contains(n)) continue;
                if (fieldLiteralSymbol(tree, n)) |lit| {
                    try addOnce(a, &dc.direct, &dc.direct_seen, lit);
                } else {
                    try addUnresolved(a, dc, .{ .kind = "dynamic_field", .expr = try collapseWs(a, tree.getNodeSource(n)), .line = ziglean.line(tree, n) });
                }
            }
            continue;
        }
        if (tag == .field_access) {
            const name = memberName(tree, n);
            if (matchesPrefix(prefix, name)) try addOnce(a, &dc.direct, &dc.direct_seen, name);
        } else if (tag == .identifier) {
            if (callees.contains(n)) continue;
            const name = tree.tokenSlice(tree.nodeMainToken(n));
            if (matchesPrefix(prefix, name)) try addOnce(a, &dc.direct, &dc.direct_seen, name);
        }
    }
}

fn nestedFnAndTestDecls(a: std.mem.Allocator, tree: *const Ast, scope: Id) ![]Id {
    var list: std.ArrayList(Id) = .empty;
    for (1..tree.nodes.len) |i| {
        const n = ziglean.index(i);
        if (n == scope) continue;
        const tag = tree.nodeTag(n);
        if ((tag == .fn_decl or tag == .test_decl) and ziglean.inside(tree, n, scope)) try list.append(a, n);
    }
    return list.items;
}

fn scanContainerMembers(
    a: std.mem.Allocator,
    tree: *const Ast,
    members: []const Id,
    bindings: *const BindingMap,
    fn_names: *const std.StringHashMapUnmanaged(void),
    prefix: S,
    decls: *std.ArrayList(DeclCalls),
) !void {
    for (members) |rd| {
        const tag = tree.nodeTag(rd);
        if (tag == .fn_decl or tag == .test_decl) continue;
        var cbuf: [2]Id = undefined;
        const container_node: ?Id = if (tree.fullContainerDecl(&cbuf, rd) != null)
            rd
        else if (tree.fullVarDecl(rd)) |v| blk: {
            const init = v.ast.init_node.unwrap() orelse break :blk null;
            const stripped = stripGrouped(tree, init);
            break :blk if (tree.fullContainerDecl(&cbuf, stripped) != null) stripped else null;
        } else null;
        if (isVarDeclTag(tag)) {
            if (varDeclName(tree, rd)) |name| {
                var dc: DeclCalls = .{ .kind = "init", .name = name };
                var excluded: std.ArrayList(Id) = .empty;
                try excluded.appendSlice(a, try nestedFnAndTestDecls(a, tree, rd));
                if (container_node) |cn| try excluded.append(a, cn);
                try scanRange(a, tree, rd, excluded.items, bindings, fn_names, prefix, &dc);
                if (dc.direct.items.len > 0 or dc.unresolved.items.len > 0) try decls.append(a, dc);
            }
        } else if (tag == .@"comptime") {
            var dc: DeclCalls = .{ .kind = "init", .name = "<comptime>" };
            const excluded = try nestedFnAndTestDecls(a, tree, rd);
            try scanRange(a, tree, rd, excluded, bindings, fn_names, prefix, &dc);
            if (dc.direct.items.len > 0 or dc.unresolved.items.len > 0) try decls.append(a, dc);
        }
        if (container_node) |cn| {
            var cbuf2: [2]Id = undefined;
            const container = tree.fullContainerDecl(&cbuf2, cn) orelse continue;
            try scanContainerMembers(a, tree, container.ast.members, bindings, fn_names, prefix, decls);
        }
    }
}

fn emitCalls(io: std.Io, a: std.mem.Allocator, out: *std.Io.Writer, prefix: S, paths: []const S) !void {
    for (paths) |path| {
        const tree = try ziglean.parse(a, try readZ(io, a, path));
        var decls: std.ArrayList(DeclCalls) = .empty;
        const top_bindings = try collectBindings(a, &tree, null, &.{}, &.empty);
        var fn_names: std.StringHashMapUnmanaged(void) = .empty;
        var fn_index: std.StringHashMapUnmanaged(usize) = .empty;
        for (1..tree.nodes.len) |i| {
            const n = ziglean.index(i);
            if (tree.nodeTag(n) != .fn_decl) continue;
            var b: [1]Id = undefined;
            const proto = tree.fullFnProto(&b, n) orelse continue;
            try fn_names.put(a, tree.tokenSlice(proto.name_token orelse continue), {});
        }

        // Top-level initializers, comptime blocks, and container-level initializers.
        try scanContainerMembers(a, &tree, tree.rootDecls(), &top_bindings, &fn_names, prefix, &decls);

        for (1..tree.nodes.len) |i| {
            const n = ziglean.index(i);
            const tag = tree.nodeTag(n);
            var kind: S = "";
            var name: S = "";
            var body: Id = undefined;
            if (tag == .fn_decl) {
                var buf: [1]Id = undefined;
                const proto = tree.fullFnProto(&buf, n) orelse continue;
                name = tree.tokenSlice(proto.name_token orelse continue);
                kind = "fn";
                body = tree.nodeData(n).node_and_node[1];
            } else if (tag == .test_decl) {
                const pair = tree.nodeData(n).opt_token_and_node;
                const tok = pair[0].unwrap() orelse continue;
                name = unquote(tree.tokenSlice(tok));
                kind = "test";
                body = pair[1];
            } else continue;

            const nested = try nestedFnDecls(a, &tree, n);
            const bindings = try collectBindings(a, &tree, n, nested, &top_bindings);
            var dc: DeclCalls = .{ .kind = kind, .name = name };
            try scanRange(a, &tree, body, nested, &bindings, &fn_names, prefix, &dc);
            const idx = decls.items.len;
            try decls.append(a, dc);
            if (eq(kind, "fn")) try fn_index.put(a, name, idx);
        }

        // Resolve transitive intra-file helper calls into prefix-matching targets.
        for (decls.items) |dc| {
            var visited: std.StringHashMapUnmanaged(void) = .empty;
            var queue: std.ArrayList(S) = .empty;
            var matched: std.ArrayList(S) = .empty;
            var seen_match: std.StringHashMapUnmanaged(void) = .empty;
            for (dc.direct.items) |c| try queue.append(a, c);
            var qi: usize = 0;
            while (qi < queue.items.len) : (qi += 1) {
                const callee = queue.items[qi];
                if (prefix.len == 0 or std.mem.startsWith(u8, callee, prefix)) try addOnce(a, &matched, &seen_match, callee);
                if (fn_index.get(callee)) |fi| {
                    if (!(try visited.getOrPut(a, callee)).found_existing) {
                        for (decls.items[fi].direct.items) |sub| try queue.append(a, sub);
                    }
                }
            }
            if (matched.items.len == 0 and dc.unresolved.items.len == 0) continue;
            std.mem.sort(S, matched.items, {}, struct {
                fn less(_: void, x: S, y: S) bool {
                    return std.mem.lessThan(u8, x, y);
                }
            }.less);
            try out.writeAll("{\"file\":");
            try writeJsonStr(out, path);
            try out.writeAll(",\"kind\":");
            try writeJsonStr(out, dc.kind);
            try out.writeAll(",\"name\":");
            try writeJsonStr(out, dc.name);
            try out.writeAll(",\"calls\":[");
            for (matched.items, 0..) |m, idx| {
                if (idx > 0) try out.writeByte(',');
                try writeJsonStr(out, m);
            }
            try out.writeAll("],\"unresolved\":[");
            for (dc.unresolved.items, 0..) |u, idx| {
                if (idx > 0) try out.writeByte(',');
                try out.writeAll("{\"kind\":");
                try writeJsonStr(out, u.kind);
                try out.writeAll(",\"expr\":");
                try writeJsonStr(out, u.expr);
                try out.print(",\"line\":{d}}}", .{u.line});
            }
            try out.writeAll("]}\n");
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 3) return error.ExpectedModeAndPaths;
    var buffer: [65536]u8 = undefined;
    var stream = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stream.interface;
    const mode = args[1];
    if (eq(mode, "--string-list")) {
        if (args.len != 4) return error.ExpectedFileAndBinding;
        try emitStringList(init.io, a, out, args[2], args[3]);
    } else {
        var prefix: S = "";
        var start: usize = 2;
        if (args.len >= 4 and eq(args[2], "--prefix")) {
            prefix = args[3];
            start = 4;
        }
        if (start >= args.len) return error.ExpectedPaths;
        if (eq(mode, "--abi-fns")) {
            try emitAbiFns(init.io, a, out, prefix, args[start..]);
        } else if (eq(mode, "--calls")) {
            try emitCalls(init.io, a, out, prefix, args[start..]);
        } else return error.UnknownMode;
    }
    try out.flush();
}
