# ziglean

A Zig 0.17.1 library for lowering Boolean expressions from the compiler's
`std.zig.Ast` into Lean 4 terms. The caller chooses the specification of
atomic predicates. The library preserves grouping and the order of `and`
and `or`. It does not model side effects or prove correspondence to a binary.

Import `root.zig` and call `try ziglean.predicate(arena, &tree, node, atom)`.
The atom callback takes an AST node index and returns a Lean term or an
error. Reject unsupported leaves and never splice untrusted text into Lean.
Use an arena for intermediate terms. See [tests.zig](tests.zig) for a
working adapter and a rejected function call.

```sh
zig test tests.zig
zig run inventory.zig -- root.zig
```

The optional inventory command emits a tab-separated path, start byte,
exclusive end byte and node tag for each parsed non-root node. Supply
paths without tabs or newlines. The inventory is independent of proof selection.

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
