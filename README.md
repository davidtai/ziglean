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
