# ZigLean

ZigLean is a Zig 0.17.1 library that selects declarations and lowers grouped
arithmetic and Boolean expressions from Zig syntax trees into Lean 4 terms.
Use it to extract a function's computation or review a guard against a contract.

## Choose a frontend

[ZigLean](https://github.com/davidtai/ziglean) parses Zig source with
`std.zig.Ast`, selects functions and bindings, validates calls and
extracts return expressions and guards. [MetaLean](https://github.com/davidtai/metalean)
runs the Metal compiler, normalizes Clang JSON, and matches declarations,
assignments, casts and reductions. Both lower Boolean composition and
ordered arithmetic. A consumer supplies the leaf and conversion policy.

For example, both frontends lower the grouped source expression

```text
(a + b) * (c - d) / e
```

to the same Lean term when each variable maps to its own name.

```lean
(op.div (op.mul (op.add a b) (op.sub c d)) e)
```

The grouping describes the source tree. Rounding, contraction, side effects
and equivalence to machine code require separate justification.

## Extract a return expression

Save this as `example.zig` beside [root.zig](root.zig) and run
`zig test example.zig` with Zig 0.17.1. This example needs no Lean
installation or consumer checkout.

```zig
const std = @import("std");
const z = @import("root.zig");

var tree: std.zig.Ast = undefined;
fn atom(n: z.Id) ![]const u8 {
    if (tree.nodeTag(n) != .identifier) return error.UnknownAtom;
    const id = tree.getNodeSource(n);
    if (std.mem.eql(u8, id, "x")) return "x";
    if (std.mem.eql(u8, id, "y")) return "y";
    return error.UnknownAtom;
}

test "preserve operand order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    tree = try z.parse(a, "fn diff(x: f32, y: f32) f32 { return x - y; }");
    const n = try z.singleReturn(&tree, "diff");
    try std.testing.expectEqualStrings("(op.sub x y)", try z.arithmetic(a, &tree, n, atom));
}
```

The callback uses a single tree for this test. Keep the callback and
tree paired for the duration of extraction. Parsing checks syntax only.
It does not resolve identifiers, infer types or establish purity.

## Declaration and expression API

Use an arena for a complete extraction. `parse(a, sentinelSource)` rejects
syntax errors. Keep the source alive while using the tree. Use
`function(&tree, name)` for a unique declaration or
`singleReturn(&tree, name)` for its sole returned expression. Extra
statements, missing return values and duplicate declarations are errors.
`initializer(&tree, scope, binding)` requires a unique local declaration.

`arithmetic(a, &tree, n, atom)` recurses on grouped ordinary +, -, * and /
and emits applications of op.add, op.sub, op.mul and op.div. Wrapping
and saturating binary variants fail. The callback must validate all other
nodes, including calls. For explicit conversions use
`unaryArgument(a, &tree, n, "module.convert")` and recurse on the result.
The helper validates the call, arity and token spelling, without inferring
the meaning of the conversion. Give recursive callbacks an explicit error set.

`emitGuards` emits Boolean definitions for braced true returns in a
reviewed traversal. Pass its condition nodes to `skeleton` and compare
the token string against a reviewed template to reject control flow
outside those holes. `emitNumbers` emits a named list of u32 literals.

Use `predicate(a, &tree, n, atom)` for groups, `and` and `or`. Comparisons,
negation and other nodes reach the callback. Reject unsupported nodes
there rather than copying source text into Lean. See [tests.zig](tests.zig)
for nested guards, ambiguous declarations and rejected calls.

## A cross-language proof within Quicksilver

In [Quicksilver’s pinned RMSNorm example](https://github.com/quicksilver-ai/quicksilver/blob/b7abd96319aa35040b9acaef693778816994d37e/packages/quicklean/QuicksilverProofs/MathOrder.lean#L98-L105),
the consumer maps a Zig BF16 round trip and a Metal conversion to the same
abstract operator `op.T`. The [generated definitions](https://github.com/quicksilver-ai/quicksilver/blob/b7abd96319aa35040b9acaef693778816994d37e/packages/quicklean/QuicksilverProofs/GeneratedMathOrder.lean)
all reduce to `op.mul w (op.T (op.mul x inv))` after argument binding.
The theorem `rms_order` compares scalar and vector Metal scaling to the
Zig reference and checks an independent scalar formula. Moving the
conversion outside the final multiply changes the term. Lean checks this
ordering with abstract operations. GPU arithmetic and the choice of
bindings need separate validation.

Both sources belong to Quicksilver. The Zig function is its executable
reference, and the Metal assignments are from its own kernel. Separately,
the project pins upstream MLX source files by digest and compares Lean
models. The longer-term goal is to extract corresponding branches and
arithmetic from both MLX and Quicksilver and prove that the same inputs
select equivalent computations. The RMSNorm theorem covers only the
Quicksilver expressions above.

## Inventory

Run `zig run inventory.zig -- root.zig` to inspect the library itself.
The optional inventory command emits a tab-separated path, start byte,
exclusive end byte and node tag for each parsed non-root node. Supply
paths without tabs or newlines. The inventory is independent of proof selection.

Require `category.rb` to call `ZigLean.category(kind, op)` on inventory
rows. Calls return `call` for consumer refinement. Ignored nodes return
nil and unfamiliar tags return `unknown`. Run `ruby test-category.rb`.

## Test coverage

Run `zig test tests.zig` and `ruby coverage.rb` with Zig 0.17.1 and Ruby.
The second command fails below 95% for each measured Zig source. It
instruments emitted Debug LLVM instructions using their source locations,
links a temporary line recorder and runs the resulting program. It needs
no debugger permissions. This is a line metric for the instantiated code
in the fixture. It excludes test drivers, non-Zig files and code the compiler
does not emit. It cannot establish branch, input-space or proof coverage.
The instrumenter is specific to the pinned compiler's textual IR.
The inventory CLI is exercised with valid and invalid source fixtures.

## Quickpack integration

Install with `qpk add github:davidtai/ziglean@<commit>`. The generic API remains
in `root.zig`. The optional [Quicksilver profile](quicksilver.zig) owns the
source selectors and expression bindings for this language. Compile it from
the resolved package directory with `zig build-exe quicksilver.zig`.
It emits a Lean fragment, source links and the ordered source spans used
by the consumer for drift detection. No QuickLean checkout is required.
