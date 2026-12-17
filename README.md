# ZigLean

ZigLean is a generic Zig 0.17.1 AST frontend that parses Zig source with
`std.zig.Ast`, classifies AST nodes, mutates source fixtures, and lowers
grouped arithmetic and Boolean expressions into Lean 4 terms driven by a
consumer-supplied JSON specification.

## Components

- `root.zig`: library API (`parse`, `function`, `singleReturn`, `findBinding`,
  `checkedBinding`, `spelling`, `number`, `binary`, `predicate`, `arithmetic`,
  `Accounting`, `verifyAccounted`, `accountSingleReturnArith`,
  `accountDispatchCeilMul`, `checkCeilDiv`, `emitGuards`, `emitNumbers`,
  `unaryArgument`).
- `extract.zig`: generic JSON-spec-driven CLI extractor
  (`extract <spec.json> <out_dir> <unit=path>...` and
  `extract --export-fn <source.zig> <fn_name> <out_file>`).
- Extracted declarations use whole-unit node accounting: every AST node in the
  targeted declaration is consumed by a model rule, otherwise extraction fails
  closed with `error.UnverifiedNode` and prints `unverified(<node-tag>, <line>)`
  on stderr. Guard extraction models braced and unbraced `if` returns and both
  branches, including `!` predicates; `dispatch_ceil_mul` verifies the callee
  body implements ceiling division; `numbers` and `dispatch` bindings must be
  immutable `const` values with no assignment in scope.
- `inspect.zig`: generic AST inspector for C-ABI function signatures
  (`--abi-fns`), string-array constants (`--string-list`), and transitive
  intra-file call-site attribution across `test`, `fn`, top-level initializers
  and `comptime` blocks (`--calls`). `--calls` resolves function aliases,
  value references, `@field` string literals and `@call` targets, and reports
  statically unresolved callees (indirect calls, dynamic `@field`, ambiguous
  aliases) in an `unresolved` array on each JSONL row.
- `inventory.zig`: emits tab-separated `path`, `start`, `end`, `tag` rows for
  each parsed non-root AST node.
- `category.rb`: defines `ZigLean::EXTENSION` (`'.zig'`),
  `ZigLean.category(kind, op)`, and `ZigLean.classify(kind, op, text)`.
- `mutate.sh`: literal substring source mutator that fails if the target site
  is missing.

## Extract a return expression

Save this as `example.zig` beside [root.zig](root.zig) and run
`zig test example.zig` with Zig 0.17.1.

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

## Generic CLI extraction

Compile `extract.zig` once (`zig build-exe extract.zig -O Debug -femit-bin=ziglean-extract`)
or invoke `zig run extract.zig -- <spec.json> <out_dir> <unit=path>...`.
Consumers keep their own target specs, contracts, mutation lists, and fixtures
outside ZigLean.

## Inventory & classification

Run `zig run inventory.zig -- <files...>` to emit AST node spans.
Require `category.rb` to classify rows with `ZigLean.category(kind, op)` or
`ZigLean.classify(kind, op, text)` (which refines Zig builtin casts such as
`@as`, `@truncate`, and `*Cast` calls to `'cast'`).

## Tests & coverage

Run `zig test tests.zig`, `ruby test-category.rb`, and `ruby coverage.rb`
with Zig 0.17.1 and Ruby. `coverage.rb` requires at least 95% emitted Debug
line coverage on each non-test `.zig` file.

## Quickpack integration

Install with `qpk add github:davidtai/ziglean@<commit>` and run declared
scripts (`test`, `coverage`, `extract`, `inventory`, `mutate`).
