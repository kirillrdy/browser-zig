pub fn mul(a: i64, b: i64) i64 {
    const ab = a * b;
    return (ab + 0x8000 - @intFromBool(ab < 0)) >> 16;
}

pub fn mulDiv(a: i64, b: i64, c: i64) i64 {
    if (c == 0) return 0x7FFFFFFF;
    const n = @abs(a * b);
    const d = @abs(c);
    const q: i64 = @intCast((n + d / 2) / d);
    const negative = @intFromBool(a < 0) ^ @intFromBool(b < 0) ^ @intFromBool(c < 0);
    return if (negative == 1) -q else q;
}

pub fn div(a: i64, b: i64) i64 {
    return mulDiv(a, 0x10000, b);
}
