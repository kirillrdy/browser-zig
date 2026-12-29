pub inline fn transpose(T: type, comptime n: usize, in: [n]@Vector(n, T)) [n]@Vector(n, T) {
    var a = in;
    comptime var step = n / 2;
    inline while (step > 0) : (step /= 2) {
        var b: [n]@Vector(n, T) = undefined;
        inline for (0..n / 2) |i| {
            b[2 * i] = @shuffle(T, a[i], a[i + n / 2], interleave(n, 0));
            b[2 * i + 1] = @shuffle(T, a[i], a[i + n / 2], interleave(n, n / 2));
        }
        a = b;
    }
    return a;
}

fn interleave(comptime n: usize, from: i32) @Vector(n, i32) {
    var m: [n]i32 = undefined;
    for (0..n / 2) |i| {
        m[2 * i] = from + @as(i32, i);
        m[2 * i + 1] = ~(from + @as(i32, i));
    }
    return m;
}
