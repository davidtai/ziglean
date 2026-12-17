const std = @import("std");
const Ast = std.zig.Ast;
const ziglean = @import("root.zig");
const Id = Ast.Node.Index;
const S = []const u8;

const Pair = struct { from: S, to: S };
const UnaryChain = struct { callees: []const S, field: S = "" };
const Step = struct {
    kind: S,
    unit: S,
    function: S,
    output: S = "",
    header: S = "",
    footer: S = "",
    name: S = "",
    binding: S = "",
    param: S = "",
    callee: S = "",
    arg: S = "w",
    args: S = "",
    specs: []const S = &.{},
    site_names: []const S = &.{},
    atoms: []const Pair = &.{},
    leaves: []const Pair = &.{},
    unary_chains: []const UnaryChain = &.{},
};
const Spec = struct {
    lean_output: S = "Host.lean",
    sites_output: ?S = null,
    spans_output: ?S = null,
    steps: []const Step,
};
const Unit = struct { path: S, tree: Ast };

fn eq(x: S, y: S) bool {
    return std.mem.eql(u8, x, y);
}

var mem: std.mem.Allocator = undefined;
var io: std.Io = undefined;
var sites: std.Io.Writer.Allocating = undefined;
var spans: std.Io.Writer.Allocating = undefined;
var current_unit: *const Unit = undefined;
var current_atoms: []const Pair = &.{};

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
fn save(path: S, bytes: S) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}
fn recordSite(n: Id, name: S) void {
    const start = current_unit.tree.tokens.items(.start)[current_unit.tree.firstToken(n)];
    const len = current_unit.tree.getNodeSource(n).len;
    sites.writer.print("{s}\t{d}\t{d}\t{s}\n", .{ std.fs.path.basename(current_unit.path), start, start + len, name }) catch @panic("site output");
}
fn spelling(n: Id) S {
    return ziglean.spelling(mem, &current_unit.tree, n) catch @panic("allocation");
}
fn findFunction(name: S) !Id {
    const n = try ziglean.function(&current_unit.tree, name);
    try spans.writer.writeAll(current_unit.tree.getNodeSource(n));
    return n;
}
fn guardAtom(n: Id) error{UnknownGuardAtom}!S {
    const atom = spelling(n);
    for (current_atoms) |p| if (eq(atom, p.from)) return p.to;
    return error.UnknownGuardAtom;
}
fn toLeaves(items: []const Pair) ![]ziglean.Leaf {
    const out = try mem.alloc(ziglean.Leaf, items.len);
    for (items, 0..) |p, i| out[i] = .{ .from = p.from, .to = p.to };
    return out;
}
fn toChains(items: []const UnaryChain) ![]ziglean.Chain {
    const out = try mem.alloc(ziglean.Chain, items.len);
    for (items, 0..) |c, i| out[i] = .{ .callees = c.callees, .field = c.field };
    return out;
}
fn runGuards(out_dir: S, failure: *ziglean.Failure, step: Step) !void {
    const scope = try findFunction(step.function);
    const conditions = try mem.alloc(Id, step.specs.len);
    var out = std.Io.Writer.Allocating.init(mem);
    try out.writer.writeAll(step.header);
    current_atoms = step.atoms;
    try ziglean.emitGuards(mem, &current_unit.tree, scope, failure, &out.writer, step.specs, conditions, guardAtom);
    if (step.site_names.len != conditions.len) return error.SiteNameCount;
    for (conditions, step.site_names) |cond, name| recordSite(cond, name);
    try out.writer.writeAll(step.footer);
    try save(fmt("{s}/{s}", .{ out_dir, step.output }), out.written());
}
fn runDispatchCeilMul(out: *std.Io.Writer, failure: *ziglean.Failure, step: Step) !void {
    const scope = try findFunction(step.function);
    var acc = try ziglean.Accounting.init(mem, &current_unit.tree);
    const d = try ziglean.accountDispatchCeilMul(mem, &current_unit.tree, &acc, failure, scope, step.binding, step.param, step.callee);
    const site = (try ziglean.findBinding(&current_unit.tree, scope, step.binding)).init;
    recordSite(site, step.name);
    try out.print("def {s} ({s} : Nat) := if {s} ≤ {d} then ({s} + {d}) / {d} * {d} else {d}\n", .{
        step.name, step.arg, step.arg, d.limit, step.arg, d.divisor - 1, d.divisor, d.factor, d.fallback,
    });
}
fn runSingleReturnArith(out: *std.Io.Writer, failure: *ziglean.Failure, step: Step) !void {
    const decl = try findFunction(step.function);
    const value = try ziglean.singleReturn(&current_unit.tree, step.function);
    recordSite(value, step.name);
    var acc = try ziglean.Accounting.init(mem, &current_unit.tree);
    const leaves = try toLeaves(step.leaves);
    const chains = try toChains(step.unary_chains);
    const term = try ziglean.accountSingleReturnArith(mem, &current_unit.tree, &acc, failure, decl, leaves, chains);
    try out.print("def {s} (op : Arithmetic α) ({s} : α) := {s}\n", .{ step.name, step.args, term });
}
fn runNumbers(out: *std.Io.Writer, failure: *ziglean.Failure, step: Step) !void {
    const scope = try findFunction(step.function);
    var acc = try ziglean.Accounting.init(mem, &current_unit.tree);
    const b = try ziglean.checkedBinding(&current_unit.tree, scope, step.binding, failure);
    recordSite(b.init, step.name);
    try ziglean.emitNumbers(&current_unit.tree, &acc, failure, b, out, step.name);
    try ziglean.verifyAccounted(failure, &current_unit.tree, &acc, b.node);
}
fn exportFn(source_path: S, fn_name: S, out_path: S) !void {
    const tree = try ziglean.parse(mem, try mem.dupeSentinel(u8, try read(source_path), 0));
    const decl = try ziglean.function(&tree, fn_name);
    const body = tree.getNodeSource(decl);
    const prefix = "pub fn ";
    if (!std.mem.startsWith(u8, body, prefix)) fail("expected public function {s}", .{fn_name});
    try save(out_path, fmt("export fn {s}\n", .{body[prefix.len..]}));
}

pub fn main(init: std.process.Init) !void {
    mem = init.arena.allocator();
    io = init.io;
    const args = try init.minimal.args.toSlice(mem);
    if (args.len == 5 and eq(args[1], "--export-fn")) return exportFn(args[2], args[3], args[4]);
    if (args.len < 4) return error.ExpectedSpecOutputAndUnits;
    const spec = try std.json.parseFromSliceLeaky(Spec, mem, try read(args[1]), .{});
    const out_dir = args[2];
    var units: std.StringHashMapUnmanaged(Unit) = .empty;
    for (args[3..]) |arg| {
        const sep = std.mem.indexOfScalar(u8, arg, '=') orelse return error.InvalidUnitMapping;
        const path = arg[sep + 1 ..];
        const tree = try ziglean.parse(mem, try mem.dupeSentinel(u8, try read(path), 0));
        try units.put(mem, arg[0..sep], .{ .path = path, .tree = tree });
    }
    spans = std.Io.Writer.Allocating.init(mem);
    sites = std.Io.Writer.Allocating.init(mem);
    var lean = std.Io.Writer.Allocating.init(mem);
    for (spec.steps) |step| {
        current_unit = units.getPtr(step.unit) orelse return error.UnknownUnit;
        var failure: ziglean.Failure = .{};
        const result = if (eq(step.kind, "guards"))
            runGuards(out_dir, &failure, step)
        else if (eq(step.kind, "dispatch_ceil_mul"))
            runDispatchCeilMul(&lean.writer, &failure, step)
        else if (eq(step.kind, "numbers"))
            runNumbers(&lean.writer, &failure, step)
        else if (eq(step.kind, "span")) blk: {
            _ = try findFunction(step.function);
            break :blk {};
        } else if (eq(step.kind, "single_return_arith"))
            runSingleReturnArith(&lean.writer, &failure, step)
        else
            error.UnknownStepKind;
        result catch |err| {
            if (failure.tag.len != 0) std.debug.print("unverified({s}, {d})\n", .{ failure.tag, failure.line });
            return err;
        };
    }
    if (spec.lean_output.len != 0) try save(fmt("{s}/{s}", .{ out_dir, spec.lean_output }), lean.written());
    if (spec.sites_output) |name| try save(fmt("{s}/{s}", .{ out_dir, name }), sites.written());
    if (spec.spans_output) |name| try save(fmt("{s}/{s}", .{ out_dir, name }), spans.written());
}
