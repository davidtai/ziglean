pub fn weighted(w: f32, x: f32, inv: f32) f32 {
    return w * types.bf16ToF32(types.f32ToBf16(x * inv));
}
