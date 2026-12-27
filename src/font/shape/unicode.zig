//! Properties of characters, from the Unicode Character Database 17
//! (Copyright 1991-2025 Unicode, Inc., Unicode License v3). The combining classes, the
//! Indic and the universal shaping categories are arranged as HarfBuzz does; see the notice in Buffer.zig.
const std = @import("std");

const data = @embedFile("unicode.bin");

pub const Script = enum(u8) {
    adlm,
    aghb,
    ahom,
    arab,
    armi,
    armn,
    avst,
    bali,
    bamu,
    bass,
    batk,
    beng,
    berf,
    bhks,
    bopo,
    brah,
    brai,
    bugi,
    buhd,
    cakm,
    cans,
    cari,
    cham,
    cher,
    chrs,
    copt,
    cpmn,
    cprt,
    cyrl,
    deva,
    diak,
    dogr,
    dsrt,
    dupl,
    egyp,
    elba,
    elym,
    ethi,
    gara,
    geor,
    glag,
    gong,
    gonm,
    goth,
    gran,
    grek,
    gujr,
    gukh,
    guru,
    hang,
    hani,
    hano,
    hatr,
    hebr,
    hira,
    hluw,
    hmng,
    hmnp,
    hung,
    ital,
    java,
    kali,
    kana,
    kawi,
    khar,
    khmr,
    khoj,
    kits,
    knda,
    krai,
    kthi,
    lana,
    laoo,
    latn,
    lepc,
    limb,
    lina,
    linb,
    lisu,
    lyci,
    lydi,
    mahj,
    maka,
    mand,
    mani,
    marc,
    medf,
    mend,
    merc,
    mero,
    mlym,
    modi,
    mong,
    mroo,
    mtei,
    mult,
    mymr,
    nagm,
    nand,
    narb,
    nbat,
    newa,
    nkoo,
    nshu,
    ogam,
    olck,
    onao,
    orkh,
    orya,
    osge,
    osma,
    ougr,
    palm,
    pauc,
    perm,
    phag,
    phli,
    phlp,
    phnx,
    plrd,
    prti,
    rjng,
    rohg,
    runr,
    samr,
    sarb,
    saur,
    sgnw,
    shaw,
    shrd,
    sidd,
    sidt,
    sind,
    sinh,
    sogd,
    sogo,
    sora,
    soyo,
    sund,
    sunu,
    sylo,
    syrc,
    tagb,
    takr,
    tale,
    talu,
    taml,
    tang,
    tavt,
    tayo,
    telu,
    tfng,
    tglg,
    thaa,
    thai,
    tibt,
    tirh,
    tnsa,
    todr,
    tols,
    toto,
    tutg,
    ugar,
    vaii,
    vith,
    wara,
    wcho,
    xpeo,
    xsux,
    yezi,
    yiii,
    zanb,
    zinh,
    zyyy,
    zzzz,

    pub fn tag(s: Script) u32 {
        return switch (s) {
            .hira => comptime tagOf("kana"),
            .laoo => comptime tagOf("lao "),
            .yiii => comptime tagOf("yi  "),
            .nkoo => comptime tagOf("nko "),
            .vaii => comptime tagOf("vai "),
            else => std.mem.readInt(u32, @tagName(s)[0..4], .big),
        };
    }

    pub fn newTag(s: Script) ?u32 {
        return switch (s) {
            .beng => comptime tagOf("bng2"),
            .deva => comptime tagOf("dev2"),
            .gujr => comptime tagOf("gjr2"),
            .guru => comptime tagOf("gur2"),
            .knda => comptime tagOf("knd2"),
            .mlym => comptime tagOf("mlm2"),
            .orya => comptime tagOf("ory2"),
            .taml => comptime tagOf("tml2"),
            .telu => comptime tagOf("tel2"),
            .mymr => comptime tagOf("mym2"),
            else => null,
        };
    }

    pub fn isWeak(s: Script) bool {
        return s == .zyyy or s == .zinh or s == .zzzz;
    }

    pub fn isRightToLeft(s: Script) ?bool {
        return switch (s) {
            .adlm, .arab, .armi, .avst, .chrs, .cprt, .elym, .gara, .hatr, .hebr, .khar, .lydi, .mand, .mani, .mend, .merc, .mero, .narb, .nbat, .nkoo, .orkh, .ougr, .palm, .phli, .phlp, .phnx, .prti, .rohg, .samr, .sarb, .sidt, .sogd, .sogo, .syrc, .thaa, .yezi => true,
            .hung, .ital, .runr, .tfng => null,
            else => false,
        };
    }

    pub fn isUniversal(s: Script) bool {
        return switch (s) {
            .adlm, .ahom, .bali, .batk, .berf, .bhks, .brah, .bugi, .buhd, .cakm, .cham, .chrs, .cpmn, .diak, .dogr, .dupl, .egyp, .elym, .gara, .gong, .gonm, .gran, .gukh, .hano, .hmng, .hmnp, .java, .kali, .kawi, .khar, .khoj, .kits, .krai, .kthi, .lana, .lepc, .limb, .mahj, .maka, .mand, .mani, .marc, .medf, .modi, .mong, .mtei, .mult, .nagm, .nand, .newa, .nkoo, .onao, .ougr, .phag, .phlp, .plrd, .rjng, .rohg, .saur, .shrd, .sidd, .sidt, .sind, .sinh, .sogd, .sogo, .soyo, .sund, .sunu, .sylo, .tagb, .takr, .tale, .tavt, .tayo, .tfng, .tglg, .tibt, .tirh, .tnsa, .todr, .tols, .toto, .tutg, .vith, .wcho, .yezi, .zanb => true,
            else => false,
        };
    }
};

pub fn tagOf(name: *const [4]u8) u32 {
    return std.mem.readInt(u32, name, .big);
}

pub const Category = enum(u5) {
    Cc,
    Cf,
    Cn,
    Co,
    Cs,
    Ll,
    Lm,
    Lo,
    Lt,
    Lu,
    Mc,
    Me,
    Mn,
    Nd,
    Nl,
    No,
    Pc,
    Pd,
    Pe,
    Pf,
    Pi,
    Po,
    Ps,
    Sc,
    Sk,
    Sm,
    So,
    Zl,
    Zp,
    Zs,

    pub fn isMark(c: Category) bool {
        return c == .Mc or c == .Me or c == .Mn;
    }

    pub fn isLetter(c: Category) bool {
        return switch (c) {
            .Ll, .Lm, .Lo, .Lt, .Lu => true,
            else => false,
        };
    }
};

pub const Joining = enum(u3) { none, left, right, dual, alaph, dalath_rish, transparent };

pub const Bidi = enum(u8) { L, R, AL, EN, ES, ET, AN, CS, NSM, BN, B, S, WS, ON, LRE, LRO, RLE, RLO, PDF, LRI, RLI, FSI, PDI };

pub const Break = enum(u8) { other, cr, lf, control, extend, zwj, regional, prepend, spacing, l, v, t, lv, lvt };

const Record = *const [8]u8;

fn wordAt(at: usize) u32 {
    return std.mem.readInt(u32, data[at..][0..4], .little);
}

fn part(comptime n: usize) []const u8 {
    const start = if (n == 0) 28 else comptime wordAt((n - 1) * 4);
    return data[start..comptime wordAt(n * 4)];
}

fn halfAt(bytes: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, bytes[at * 2 ..][0..2], .little);
}

fn recordOf(cp: u32) Record {
    const block: usize = if (cp > 0x10FFFF) 0 else halfAt(part(0), cp >> 7);
    const index: usize = halfAt(part(1), block << 7 | (cp & 127));
    return part(2)[index * 8 ..][0..8];
}

pub fn category(cp: u32) Category {
    return @fromBackingInt(@as(u5, @truncate(recordOf(cp)[0])));
}

pub fn joining(cp: u32) Joining {
    return @fromBackingInt(@as(u3, @intCast(recordOf(cp)[0] >> 5)));
}

pub fn combining(cp: u32) u8 {
    return recordOf(cp)[1];
}

pub fn script(cp: u32) Script {
    return @fromBackingInt(recordOf(cp)[2]);
}

pub fn bidi(cp: u32) Bidi {
    return @fromBackingInt(recordOf(cp)[3]);
}

pub fn indic(cp: u32) [2]u8 {
    return recordOf(cp)[4..6].*;
}

pub fn universal(cp: u32) u8 {
    return recordOf(cp)[6];
}

pub fn breaking(cp: u32) Break {
    return @fromBackingInt(recordOf(cp)[7]);
}

fn entry(comptime n: usize, comptime width: usize, index: usize) [width]u32 {
    var out: [width]u32 = undefined;
    for (&out, 0..) |*v, i| v.* = std.mem.readInt(u32, part(n)[(index * width + i) * 4 ..][0..4], .little);
    return out;
}

fn search(comptime n: usize, comptime width: usize, comptime keys: usize, key: [keys]u32) ?[width]u32 {
    var low: usize = 0;
    var high: usize = part(n).len / (width * 4);
    while (low < high) {
        const middle = (low + high) / 2;
        const e = entry(n, width, middle);
        switch (std.mem.order(u32, e[0..keys], &key)) {
            .eq => return e,
            .lt => low = middle + 1,
            .gt => high = middle,
        }
    }
    return null;
}

const hangul = struct {
    const s = 0xAC00;
    const l = 0x1100;
    const v = 0x1161;
    const t = 0x11A7;
    const n = 588;
};

pub fn decompose(cp: u32) ?[2]u32 {
    if (cp >= hangul.s and cp < hangul.s + 19 * hangul.n) {
        const at = cp - hangul.s;
        if (at % 28 != 0) return .{ cp - at % 28, hangul.t + at % 28 };
        return .{ hangul.l + at / hangul.n, hangul.v + at % hangul.n / 28 };
    }
    if (cp < 0xC0) return null;
    const e = search(3, 3, 1, .{cp}) orelse return null;
    return e[1..3].*;
}

pub fn compose(a: u32, b: u32) ?u32 {
    if (a >= hangul.l and a < hangul.l + 19 and b >= hangul.v and b < hangul.v + 21) return hangul.s + ((a - hangul.l) * 21 + b - hangul.v) * 28;
    if (a >= hangul.s and a < hangul.s + 19 * hangul.n and (a - hangul.s) % 28 == 0 and b > hangul.t and b < hangul.t + 28) return a + b - hangul.t;
    if (b < 0x300) return null;
    const e = search(4, 3, 2, .{ a, b }) orelse return null;
    return e[2];
}

pub fn mirror(cp: u32) u32 {
    if (cp >= 0x80 and cp < 0xAB) return cp;
    const e = search(5, 2, 1, .{cp}) orelse return cp;
    return e[1];
}

pub const Bracket = struct { pair: u32, opens: bool };

pub fn bracket(cp: u32) ?Bracket {
    const e = search(6, 3, 1, .{cp}) orelse return null;
    return .{ .pair = e[1], .opens = e[2] == 0 };
}

pub fn isIgnorable(cp: u32) bool {
    return switch (cp) {
        0xAD, 0x34F, 0x61C, 0x17B4...0x17B5, 0x180B...0x180F, 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x206F, 0xFE00...0xFE0F, 0xFEFF, 0xFFF0...0xFFF8, 0x1D173...0x1D17A, 0xE0000...0xE0FFF => true,
        else => false,
    };
}

pub fn isVariationSelector(cp: u32) bool {
    return (cp >= 0xFE00 and cp <= 0xFE0F) or (cp >= 0xE0100 and cp <= 0xE01EF);
}

pub fn isPictographic(cp: u32) bool {
    return switch (cp) {
        0xA9, 0xAE, 0x203C, 0x2049, 0x2122, 0x2139, 0x2194...0x2199, 0x21A9...0x21AA, 0x231A...0x231B, 0x2328, 0x23CF, 0x23E9...0x23F3, 0x23F8...0x23FA, 0x24C2, 0x25AA...0x25AB, 0x25B6, 0x25C0, 0x25FB...0x25FE, 0x2600...0x27BF, 0x2934...0x2935, 0x2B05...0x2B07, 0x2B1B...0x2B1C, 0x2B50, 0x2B55, 0x3030, 0x303D, 0x3297, 0x3299, 0x1F000...0x1F1E5, 0x1F200...0x1F3FA, 0x1F400...0x1FAFF, 0x1FC00...0x1FFFD => true,
        else => false,
    };
}

pub fn continuesCluster(cp: u32) bool {
    return switch (breaking(cp)) {
        .extend, .zwj, .spacing => true,
        else => false,
    };
}

test "properties" {
    const expect = std.testing.expectEqual;
    try expect(.Lu, category('A'));
    try expect(.Mn, category(0x301));
    try expect(230, combining(0x301));
    try expect(27, combining(0x651));
    try expect(.arab, script(0x628));
    try expect(.dual, joining(0x628));
    try expect(.right, joining(0x627));
    try expect(.transparent, joining(0x64E));
    try expect(.AL, bidi(0x628));
    try expect(.R, bidi(0x5D0));
    try expect(.EN, bidi('7'));
    try expect('(', mirror(')'));
    try expect(0xBB, mirror(0xAB));
    try expect(']', bracket('[').?.pair);
    try expect(null, bracket('a'));
    try expect(0xE9, compose('e', 0x301).?);
    try expect([2]u32{ 'e', 0x301 }, decompose(0xE9).?);
    try expect(0xAC01, compose(compose(0x1100, 0x1161).?, 0x11A8).?);
    try expect(null, compose(0x915, 0x93C));
    try expect([2]u8{ 15, 4 }, indic(0x930));
    try expect(1, universal(0x1B13));
}
