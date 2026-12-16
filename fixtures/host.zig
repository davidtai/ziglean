fn hasUnmodeledReplayAlias(self: *const NativeGraph, pts: []const ext.Tensor) bool {
    const n_in = self.in_count;
    if (n_in == 0) return false;
    for (0..n_in) |i| {
        const bi = pts[i].mtl_buf orelse continue;
        const wi = self.input_is_write.items[i];
        for (i + 1..n_in) |j| {
            const bj = pts[j].mtl_buf orelse continue;
            if (bi == bj and (wi or self.input_is_write.items[j]) and
                self.in_alias_id.items[i] != self.in_alias_id.items[j])
            {
                return true;
            }
        }
        const cap_ext = if (i < self.in_cap_ext_buf.items.len) self.in_cap_ext_buf.items[i] else null;
        for (self.ext_write_bufs.items) |eb| {
            if (bi == eb and cap_ext != bi) {
                return true;
            }
        }
        if (wi) {
            for (self.retained_boxes.items) |rb| {
                const rb_buf = rb.tensor.mtl_buf orelse continue;
                if (bi == rb_buf and cap_ext != bi) {
                    return true;
                }
            }
        }
    }
    return false;
}

fn dispatchInference() void {
    const size = if (params[0] <= 4096) ceilDiv(params[0], 4) * 1 else 1024;
}
fn splitRandomKey() void {
    const rotations = [_]u5{ 13, 15, 26, 6, 17, 29, 16, 24 };
}
fn mlx_fast_layer_norm() void {}
fn mlx_fast_gated_delta_update() void {}
fn resolveRandomKey() void {}
fn mlx_random_seed() void {}
fn mlx_random_key() void {}
fn mlx_random_split() void {}
pub fn supportsFullNax() bool {
    return true;
}
