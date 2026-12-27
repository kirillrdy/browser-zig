const std = @import("std");

pub const Coefficients = extern struct {
    end_16: [2][2][8]u16,
    end_32: [2][2][8]u16,
    end_64: [2][2][8]u16,
    end_128: [2][2][8]u16,
    end_256: [2][2][16]u16,
    end_512: [2][16]u16,
    end_1024: [2][16]u16,
    last_token: [5][2][4][4]u16,
    token: [5][2][41][4]u16,
    high_token: [4][2][21][4]u16,
    end_high_bit: [5][2][9][2]u16,
    skip: [5][13][2]u16,
    dc_sign: [2][3][2]u16,
};

pub const Vector = extern struct {
    classes: [16]u16,
    sign: [2]u16,
    class0: [2]u16,
    bits: [10][2]u16,
};

pub const Modes = extern struct {
    uv_mode: [2][13][16]u16,
    partition: [5][4][16]u16,
    cfl_alpha: [6][16]u16,
    tx_type_inter_1: [2][16]u16,
    tx_type_inter_2: [16]u16,
    tx_type_intra_1: [2][13][8]u16,
    tx_type_intra_2: [3][13][8]u16,
    cfl_sign: [8]u16,
    angle_delta: [8][8]u16,
    filter_mode: [8]u16,
    segment: [3][8]u16,
    palette_size: [2][7][8]u16,
    color: [2][7][5][8]u16,
    tx_depth: [4][3][4]u16,
    delta_q: [4]u16,
    delta_lf: [5][4]u16,
    restore_switchable: [4]u16,
    restore_wiener: [2]u16,
    restore_self_guided: [2]u16,
    tx_type_inter_3: [4][2]u16,
    use_filter: [22][2]u16,
    tx_split: [7][3][2]u16,
    skip: [3][2]u16,
    palette_y: [7][3][2]u16,
    palette_uv: [2][2]u16,
    block_copy: [2]u16,
    vector: [2]Vector,
    vector_joint: [4]u16,
    y_mode: [5][5][16]u16,
};

pub const Probabilities = struct {
    coefficients: Coefficients,
    modes: Modes,

    pub fn init(quantizer: u8) Probabilities {
        const level = @as(usize, @intFromBool(quantizer > 20)) + @intFromBool(quantizer > 60) + @intFromBool(quantizer > 120);
        const size = @sizeOf(Coefficients);
        return .{
            .coefficients = std.mem.bytesToValue(Coefficients, defaults[level * size ..][0..size]),
            .modes = std.mem.bytesToValue(Modes, defaults[4 * size ..][0..@sizeOf(Modes)]),
        };
    }
};

const defaults = @embedFile("cdfs.bin");

comptime {
    std.debug.assert(defaults.len == 4 * @sizeOf(Coefficients) + @sizeOf(Modes));
    std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
}
