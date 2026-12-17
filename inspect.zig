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

const DeclCalls = struct {
    kind: S,
    name: S,
    direct: std.ArrayList(S) = .empty,
};

fn calleeName(tree: *const Ast, fn_expr: Id) ?S {
    return switch (tree.nodeTag(fn_expr)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(fn_expr)),
        .field_access => tree.tokenSlice(tree.nodeData(fn_expr).node_and_token[1]),
        else => null,
    };
}

fn emitCalls(io: std.Io, a: std.mem.Allocator, out: *std.Io.Writer, prefix: S, paths: []const S) !void {
    for (paths) |path| {
        const tree = try ziglean.parse(a, try readZ(io, a, path));
        var decls: std.ArrayList(DeclCalls) = .empty;
        var fn_index: std.StringHashMapUnmanaged(usize) = .empty;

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

            var dc: DeclCalls = .{ .kind = kind, .name = name };
            const first = tree.firstToken(body);
            const last = tree.lastToken(body);
            for (1..tree.nodes.len) |j| {
                const c = ziglean.index(j);
                const t = tree.nodeMainToken(c);
                if (t < first or t > last) continue;
                var cbuf: [1]Id = undefined;
                const call = tree.fullCall(&cbuf, c) orelse continue;
                if (calleeName(&tree, call.ast.fn_expr)) |cname| try dc.direct.append(a, cname);
            }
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
                if (prefix.len == 0 or std.mem.startsWith(u8, callee, prefix)) {
                    if (!(try seen_match.getOrPut(a, callee)).found_existing) try matched.append(a, callee);
                }
                if (fn_index.get(callee)) |fi| {
                    if (!(try visited.getOrPut(a, callee)).found_existing) {
                        for (decls.items[fi].direct.items) |sub| try queue.append(a, sub);
                    }
                }
            }
            if (matched.items.len == 0) continue;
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
