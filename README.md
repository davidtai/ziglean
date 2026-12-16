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

Require `category.rb` to call `ZigLean.category(kind, op)` on inventory
rows. Calls return `call` for consumer refinement. Ignored nodes return
nil and unfamiliar tags return `unknown`. Run `ruby test-category.rb`.
