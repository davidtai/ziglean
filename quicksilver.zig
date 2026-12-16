const std = @import("std");
const Ast = std.zig.Ast;
const ziglean = @import("root.zig");
const Id = Ast.Node.Index;
const S = []const u8;
const eq = struct {
    fn f(x: S, y: S) bool {
        return std.mem.eql(u8, x, y);
    }
}.f;
var mem: std.mem.Allocator = undefined;
var io: std.Io = undefined;
var sites: std.Io.Writer.Allocating = undefined;
var unit: S = undefined;
fn record(start: usize, stop: usize, name: S) void {
    sites.writer.print("{s}\t{d}\t{d}\t{s}\n", .{ std.fs.path.basename(unit), start, stop, name }) catch @panic("site output");
}
var spans: std.Io.Writer.Allocating = undefined;
fn fmt(comptime f: S, args: anytype) S {
    return std.fmt.allocPrint(mem, f, args) catch @panic("allocation");
}
fn fail(comptime f: S, args: anytype) noreturn {
    std.debug.print(f ++ "\n", args);
    std.process.exit(1);
}
fn read(path: S) !S {
    return std.Io.Dir.cwd().readFileAlloc(io, path, mem, .limited(128 * 1024 * 1024));
}
fn save(dir: S, name: S, bytes: S) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fmt("{s}/{s}", .{ dir, name }), .data = bytes });
}
var tree: Ast = undefined;
fn hostSite(n: Id, name: S) void {
    const start = tree.tokens.items(.start)[tree.firstToken(n)];
    record(start, start + tree.getNodeSource(n).len, name);
}
fn spelling(n: Id) S {
    return ziglean.spelling(mem, &tree, n) catch @panic("allocation");
}
fn function(name: S) Id {
    const n = ziglean.function(&tree, name) catch |err| fail("{s}: {s}", .{ name, @errorName(err) });
    spans.writer.writeAll(tree.getNodeSource(n)) catch @panic("allocation");
    return n;
}
fn initializer(parent: Id, name: S) Id {
    return ziglean.initializer(&tree, parent, name) catch |err| fail("{s}: {s}", .{ name, @errorName(err) });
}
fn guardAtom(n: Id) S {
    const atom = spelling(n);
    for ([_][2]S{ .{ "bi==bj", "same" }, .{ "wi", "writeI" }, .{ "self.input_is_write.items[j]", "writeJ" }, .{ "self.in_alias_id.items[i]!=self.in_alias_id.items[j]", "different" }, .{ "bi==eb", "external" }, .{ "cap_ext!=bi", "uncaptured" }, .{ "bi==rb_buf", "retained" } }) |p| if (eq(atom, p[0])) return p[1];
    fail("unknown guard atom {s}", .{atom});
}
fn alias(out: *std.Io.Writer) !void {
    const scope = function("hasUnmodeledReplayAlias");
    var conditions: [3]Id = undefined;
    const specs = [_]S{ "pair (same writeI writeJ different", "ext (external uncaptured", "kept (writeI retained uncaptured" };
    try out.writeAll("-- Generated from Zig AST\nnamespace QuicksilverProofs.Guards\n");
    try ziglean.emitGuards(mem, &tree, scope, out, &specs, &conditions, guardAtom);
    for (conditions, [_]S{ "pair", "ext", "kept" }) |condition, name| hostSite(condition, name);
    const skeleton = try ziglean.skeleton(mem, &tree, scope, &conditions);
    const reviewed = "fnhasUnmodeledReplayAlias(self:*constNativeGraph,pts:[]constext.Tensor)bool{" ++
        "constn_in=self.in_count;if(n_in==0)returnfalse;for(0..n_in)|i|{" ++
        "constbi=pts[i].mtl_buforelsecontinue;constwi=self.input_is_write.items[i];" ++
        "for(i+1..n_in)|j|{constbj=pts[j].mtl_buforelsecontinue;if(?){returntrue;}}" ++
        "constcap_ext=if(i<self.in_cap_ext_buf.items.len)self.in_cap_ext_buf.items[i]elsenull;" ++
        "for(self.ext_write_bufs.items)|eb|{if(?){returntrue;}}" ++
        "if(wi){for(self.retained_boxes.items)|rb|{constrb_buf=rb.tensor.mtl_buforelsecontinue;" ++
        "if(?){returntrue;}}}}returnfalse;}";
    if (!eq(skeleton, reviewed)) fail("unreviewed replay traversal: {s}", .{skeleton});
    try out.writeAll("end QuicksilverProofs.Guards\n");
}
fn binary(n: Id, op: S) [2]Id {
    return ziglean.binary(&tree, n, op) catch fail("expected Zig operator {s} in {s}", .{ op, spelling(n) });
}
fn number(n: Id) u32 {
    return ziglean.number(&tree, n) catch fail("expected integer: {s}", .{spelling(n)});
}
fn dispatch(out: *std.Io.Writer) !void {
    const decl = initializer(function("dispatchInference"), "size");
    const branch = tree.fullIf(decl) orelse fail("missing dispatch branch", .{});
    hostSite(decl, "threads");
    const cond = binary(branch.ast.cond_expr, "<=");
    const mul = binary(branch.ast.then_expr, "*");
    var buf: [1]Id = undefined;
    const call = tree.fullCall(&buf, mul[0]) orelse fail("expected ceilDiv", .{});
    if (!eq(spelling(cond[0]), "params[0]") or !eq(spelling(call.ast.fn_expr), "ceilDiv") or call.ast.params.len != 2 or !eq(spelling(call.ast.params[0]), "params[0]")) fail("unsupported dispatch", .{});
    const divisor = number(call.ast.params[1]);
    if (divisor == 0) fail("zero dispatch divisor", .{});
    try out.print("def threads (w : Nat) := if w ≤ {d} then (w + {d}) / {d} * {d} else {d}\n", .{ number(cond[1]), divisor - 1, divisor, number(mul[1]), number(branch.ast.else_expr.unwrap().?) });
    const rotations = initializer(function("splitRandomKey"), "rotations");
    hostSite(rotations, "hostRotations");
    try ziglean.emitNumbers(&tree, rotations, out, "hostRotations");
    for ([_]S{ "mlx_fast_layer_norm", "mlx_fast_gated_delta_update", "resolveRandomKey", "mlx_random_seed", "mlx_random_key", "mlx_random_split" }) |name| _ = function(name);
}

// The reference uses an explicit BF16 round trip to specify the cast site.
// Only these scalar inputs and this exact call pair are part of the contract.
fn rmsAtom(n: Id) anyerror!S {
    if (tree.nodeTag(n) == .identifier) {
        const name = try ziglean.spelling(mem, &tree, n);
        if (eq(name, "w") or eq(name, "x") or eq(name, "inv")) return name;
        return error.UnknownRmsInput;
    }
    const cast = try ziglean.unaryArgument(mem, &tree, n, "types.bf16ToF32");
    const inner = try ziglean.unaryArgument(mem, &tree, cast, "types.f32ToBf16");
    return fmt("(op.T {s})", .{try ziglean.arithmetic(mem, &tree, inner, rmsAtom)});
}

fn rmsReference(path: S, out: *std.Io.Writer) !void {
    unit = path;
    tree = try ziglean.parse(mem, try mem.dupeSentinel(u8, try read(path), 0));
    const decl = try ziglean.function(&tree, "weighted");
    const value = try ziglean.singleReturn(&tree, "weighted");
    const shape = try ziglean.skeleton(mem, &tree, decl, &.{value});
    if (!eq(shape, "pubfnweighted(w:f32,x:f32,inv:f32)f32{return?;}")) return error.UnknownRmsSignature;
    try spans.writer.writeAll(tree.getNodeSource(decl));
    hostSite(value, "zigRmsScale");
    const term = try ziglean.arithmetic(mem, &tree, value, rmsAtom);
    try out.print("def zigRmsScale (op : Arithmetic α) (w x inv : α) := {s}\n", .{term});
}

pub fn main(init: std.process.Init) !void {
    mem = init.arena.allocator();
    io = init.io;
    const args = try init.minimal.args.toSlice(mem);
    spans = std.Io.Writer.Allocating.init(mem);
    sites = std.Io.Writer.Allocating.init(mem);
    if (args.len != 4) return error.ExpectedHostOutputAndReference;
    tree = try ziglean.parse(mem, try mem.dupeSentinel(u8, try read(args[1]), 0));
    if (args.len == 4 and eq(args[3], "--zean")) {
        const decl = function("supportsFullNax");
        const body = tree.getNodeSource(decl);
        const prefix = "pub fn ";
        if (!std.mem.startsWith(u8, body, prefix)) fail("expected public NAX helper", .{});
        try save(args[2], "pilot.zig", fmt("export fn {s}\n", .{body[prefix.len..]}));
        return;
    }
    unit = args[1];
    var a = std.Io.Writer.Allocating.init(mem);
    try alias(&a.writer);
    try save(args[2], "GeneratedAlias.lean", a.written());
    var m = std.Io.Writer.Allocating.init(mem);
    try dispatch(&m.writer);
    try rmsReference(args[3], &m.writer);
    try save(args[2], "Host.lean", m.written());
    try save(args[2], "Host.tsv", sites.written());
    try save(args[2], "Host.spans", spans.written());
}
