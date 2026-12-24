const std = @import("std");
const Allocator = std.mem.Allocator;
const code = @import("code.zig");
const ValType = code.ValType;
const FuncType = code.FuncType;
const Compiler = @import("Compiler.zig");
const Reader = @import("Reader.zig");
const Types = @import("Types.zig");

const Module = @This();

arena: std.heap.ArenaAllocator,
types: []const u32 = &.{},
imports: []const Import = &.{},
/// Indices into the shared types, imports first, as in all of these.
functions: []const u32 = &.{},
tables: []const TableType = &.{},
memories: []const Limits = &.{},
globals: []const GlobalType = &.{},
imported: struct { functions: u32 = 0, tables: u32 = 0, memories: u32 = 0, globals: u32 = 0 } = .{},
initializers: []const Constant = &.{},
exports: []const Export = &.{},
start: ?u32 = null,
elements: []const Element = &.{},
data: []const Data = &.{},
data_count: ?u32 = null,
bodies: []const code.Code = &.{},
customs: []const Custom = &.{},
/// Functions that ref.func may name.
declared: std.DynamicBitSetUnmanaged = .{},

pub const page_size = 1 << 16;
pub const max_pages = 1 << 16;
pub const max_table = 10_000_000;
pub const max_expression_height = 64;
const max_items = 1_000_000;

pub const Limits = struct { min: u32, max: ?u32 };
pub const TableType = struct { element: ValType, limits: Limits };
pub const GlobalType = struct { type: ValType, mutable: bool };
pub const Kind = enum(u8) {
    function,
    table,
    memory,
    global,

    pub fn title(k: Kind) []const u8 {
        return @tagName(k);
    }
};
pub const External = union(Kind) { function: u32, table: TableType, memory: Limits, global: GlobalType };
pub const Import = struct { module: []const u8, name: []const u8, type: External };
pub const Export = struct { name: []const u8, kind: Kind, index: u32 };
pub const Custom = struct { name: []const u8, bytes: []const u8 };

pub const Constant = union(enum) {
    value: u64,
    global: u32,
    function: u32,
    /// Operands before operators
    expression: []const Step,

    pub const Step = union(enum) { operand: Constant, operator: code.Numeric };
};

pub const Element = struct {
    type: ValType,
    mode: union(enum) { active: struct { table: u32, offset: Constant }, passive, declarative },
    items: []const Constant,
};

pub const Data = struct {
    offset: ?Constant,
    bytes: []const u8,
};

pub const Error = Reader.Error;

/// The bits of a null reference: function references are pointers, external ones JavaScript values.
pub fn nullOf(t: ValType) u64 {
    return if (t == .externref) @backingInt(@import("../js/value.zig").Value.null) else 0;
}

pub fn deinit(m: *Module) void {
    m.arena.deinit();
}

pub fn parse(gpa: Allocator, types: *Types, source: []const u8, failure: *Reader.Failure) Error!Module {
    var m: Module = .{ .arena = .init(gpa) };
    errdefer m.arena.deinit();
    var parser: Parser = .{ .m = undefined, .a = undefined, .gpa = gpa, .types = types, .r = undefined };
    parser.m = &m;
    parser.a = m.arena.allocator();
    parser.r = .{ .bytes = try parser.a.dupe(u8, source), .failure = failure };
    try parser.all();
    return m;
}

const Section = enum(u8) { custom, type, import, function, table, memory, global, @"export", start, element, code, data, data_count };

const Parser = struct {
    m: *Module,
    a: Allocator,
    gpa: Allocator,
    types: *Types,
    r: Reader,

    fn order(s: Section) u8 {
        return switch (s) {
            .data_count => 2 * @as(u8, @backingInt(Section.element)) + 1,
            else => 2 * @as(u8, @backingInt(s)),
        };
    }

    fn all(p: *Parser) Error!void {
        const r = &p.r;
        const m = p.m;
        if (!std.mem.startsWith(u8, r.bytes, "\x00asm")) return r.fail("expected magic word 00 61 73 6d", .{});
        r.at = 4;
        if (r.bytes.len < 8 or !std.mem.eql(u8, r.bytes[4..8], "\x01\x00\x00\x00")) return r.fail("expected version 01 00 00 00", .{});
        r.at = 8;
        var customs: std.ArrayList(Custom) = .empty;
        var previous: u8 = 0;
        const whole = r.bytes;
        while (r.at < whole.len) {
            const id = try r.byte();
            if (id > @backingInt(Section.data_count)) return r.fail("unknown section code #0x{x:0>2}", .{id});
            const section: Section = @fromBackingInt(@intCast(id));
            const size = try r.u32leb();
            if (size > whole.len - r.at) return r.fail("section (code {d}) extends past end of the module (length {d}, remaining bytes {d})", .{ id, size, whole.len - r.at });
            const end = r.at + size;
            r.bytes = whole[0..end];
            defer r.bytes = whole;
            if (section != .custom) {
                if (order(section) <= previous) return r.fail("unexpected section <{t}>", .{section});
                previous = order(section);
            }
            switch (section) {
                .custom => {
                    const name = try r.name();
                    try customs.append(p.a, .{ .name = name, .bytes = r.bytes[r.at..] });
                    r.at = end;
                },
                .type => try p.typeSection(),
                .import => try p.importSection(),
                .function => {
                    const n = try p.count("functions");
                    const list = try p.grow(u32, &m.functions, n);
                    for (list) |*f| f.* = try p.typeIndex();
                },
                .table => for (try p.grow(TableType, &m.tables, try p.count("tables"))) |*t| {
                    t.* = try p.tableType();
                },
                .memory => for (try p.grow(Limits, &m.memories, try p.count("memories"))) |*l| {
                    l.* = try p.memoryType();
                },
                .global => {
                    const n = try p.count("globals");
                    try p.declareAll();
                    const list = try p.a.alloc(GlobalType, m.globals.len + n);
                    @memcpy(list[0..m.globals.len], m.globals);
                    const values = try p.a.alloc(Constant, n);
                    for (values) |*v| {
                        const t = try p.globalType();
                        v.* = try p.constant(t.type);
                        list[m.globals.len] = t;
                        m.globals = list[0 .. m.globals.len + 1];
                    }
                    m.initializers = values;
                },
                .@"export" => try p.exportSection(),
                .start => {
                    const i = try r.u32leb();
                    if (i >= m.functions.len) return r.fail("function index #{d} is out of bounds", .{i});
                    const t = p.types.get(m.functions[i]);
                    if (t.params.len != 0 or t.results.len != 0) return r.fail("invalid start function: non-zero parameter or return count", .{});
                    m.start = i;
                },
                .element => try p.elementSection(),
                .data_count => m.data_count = try r.u32leb(),
                .code => try p.codeSection(),
                .data => try p.dataSection(),
            }
            if (r.at != end) return r.fail("section was shorter than expected size ({d} bytes expected, {d} decoded)", .{ size, size - (end - r.at) });
        }
        if (m.bodies.len != m.functions.len - m.imported.functions) return r.fail("function count is {d}, but code section is absent", .{m.functions.len - m.imported.functions});
        if (m.data_count) |n| if (n != m.data.len) return r.fail("data segments count {d} mismatch ({d} expected)", .{ m.data.len, n });
        if (m.memories.len > 1) return r.fail("multiple memories are not supported", .{});
        m.customs = customs.items;
    }

    fn count(p: *Parser, what: []const u8) Error!u32 {
        const n = try p.r.u32leb();
        if (n > max_items) return p.r.fail("{s} count of {d} exceeds internal limit of {d}", .{ what, n, max_items });
        if (n > p.r.bytes.len - p.r.at) return p.r.fail("expected {d} {s}, reached the end", .{ n, what });
        return n;
    }

    /// Makes room for more items after the imported ones.
    fn grow(p: *Parser, T: type, list: *[]const T, more: usize) Allocator.Error![]T {
        const new = try p.a.alloc(T, list.len + more);
        @memcpy(new[0..list.len], list.*);
        defer list.* = new;
        return new[list.len..];
    }

    fn typeSection(p: *Parser) Error!void {
        const r = &p.r;
        const list = try p.a.alloc(u32, try p.count("types"));
        for (list) |*t| {
            const form = try r.byte();
            if (form != 0x60) return r.fail("unknown type form: {d}, expected 0x60", .{form});
            const params = try p.valueTypes();
            const results = try p.valueTypes();
            t.* = try p.types.intern(.{ .params = params, .results = results });
        }
        p.m.types = list;
    }

    fn valueTypes(p: *Parser) Error![]const ValType {
        const n = try p.r.u32leb();
        if (n > 1000) return p.r.fail("parameter or return count of {d} exceeds internal limit of 1000", .{n});
        const list = try p.a.alloc(ValType, n);
        for (list) |*t| t.* = try p.r.valueType();
        return list;
    }

    fn typeIndex(p: *Parser) Error!u32 {
        const i = try p.r.u32leb();
        if (i >= p.m.types.len) return p.r.fail("no signature at index {d} ({d} types)", .{ i, p.m.types.len });
        return p.m.types[i];
    }

    fn limits(p: *Parser, max: u32, what: []const u8) Error!Limits {
        const r = &p.r;
        const flags = try r.byte();
        if (flags > 1) return r.fail("invalid {s} limits flags 0x{x}", .{ what, flags });
        const min = try r.u32leb();
        const top: ?u32 = if (flags == 1) try r.u32leb() else null;
        if (min > max) return r.fail("initial {s} size ({d}) is larger than implementation limit ({d})", .{ what, min, max });
        if (top) |t| if (t < min) return r.fail("maximum {s} size ({d}) is lower than the initial ({d})", .{ what, t, min });
        return .{ .min = min, .max = top };
    }

    fn tableType(p: *Parser) Error!TableType {
        const t = try p.r.valueType();
        if (!t.isReference()) return p.r.fail("table elements must be references", .{});
        return .{ .element = t, .limits = try p.limits(std.math.maxInt(u32), "table") };
    }

    fn memoryType(p: *Parser) Error!Limits {
        const l = try p.limits(max_pages, "memory");
        if (l.max) |max| if (max > max_pages) return p.r.fail("maximum memory size ({d} pages) is larger than implementation limit ({d} pages)", .{ max, max_pages });
        return l;
    }

    fn globalType(p: *Parser) Error!GlobalType {
        const t = try p.r.valueType();
        const mutable = try p.r.byte();
        if (mutable > 1) return p.r.fail("invalid mutability bit bitmap: {d}", .{mutable});
        return .{ .type = t, .mutable = mutable == 1 };
    }

    fn importSection(p: *Parser) Error!void {
        const r = &p.r;
        const m = p.m;
        const list = try p.a.alloc(Import, try p.count("imports"));
        var functions: std.ArrayList(u32) = .empty;
        var tables: std.ArrayList(TableType) = .empty;
        var memories: std.ArrayList(Limits) = .empty;
        var globals: std.ArrayList(GlobalType) = .empty;
        for (list) |*i| {
            const module = try r.name();
            const name = try r.name();
            i.* = .{ .module = module, .name = name, .type = switch (try p.kind()) {
                .function => .{ .function = try p.typeIndex() },
                .table => .{ .table = try p.tableType() },
                .memory => .{ .memory = try p.memoryType() },
                .global => .{ .global = try p.globalType() },
            } };
            switch (i.type) {
                .function => |t| try functions.append(p.a, t),
                .table => |t| try tables.append(p.a, t),
                .memory => |t| try memories.append(p.a, t),
                .global => |t| try globals.append(p.a, t),
            }
        }
        m.imports = list;
        m.functions = functions.items;
        m.tables = tables.items;
        m.memories = memories.items;
        m.globals = globals.items;
        m.imported = .{
            .functions = @intCast(functions.items.len),
            .tables = @intCast(tables.items.len),
            .memories = @intCast(memories.items.len),
            .globals = @intCast(globals.items.len),
        };
    }

    fn kind(p: *Parser) Error!Kind {
        const k = try p.r.byte();
        if (k > 3) return p.r.fail("unknown import or export kind {d}", .{k});
        return @fromBackingInt(@intCast(k));
    }

    fn exportSection(p: *Parser) Error!void {
        const r = &p.r;
        const m = p.m;
        const list = try p.a.alloc(Export, try p.count("exports"));
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(p.gpa);
        try p.declareAll();
        for (list) |*e| {
            const name = try r.name();
            e.* = .{ .name = name, .kind = try p.kind(), .index = try r.u32leb() };
            const n = switch (e.kind) {
                .function => m.functions.len,
                .table => m.tables.len,
                .memory => m.memories.len,
                .global => m.globals.len,
            };
            if (e.index >= n) return r.fail("exported {t} index {d} out of bounds ({d} entries)", .{ e.kind, e.index, n });
            if (e.kind == .function) m.declared.set(e.index);
            if ((try seen.getOrPut(p.gpa, name)).found_existing) return r.fail("Duplicate export name '{s}'", .{name});
        }
        m.exports = list;
    }

    fn declareAll(p: *Parser) Error!void {
        if (p.m.declared.bit_length < p.m.functions.len) try p.m.declared.resize(p.a, p.m.functions.len, false);
    }

    fn constant(p: *Parser, wanted: ValType) Error!Constant {
        const r = &p.r;
        const m = p.m;
        var steps: std.ArrayList(Constant.Step) = .empty;
        var stack: std.ArrayList(ValType) = .empty;
        while (true) {
            const op = try r.byte();
            const operand: Constant, const t: ValType = switch (op) {
                0x0B => break,
                0x41 => .{ .{ .value = @as(u32, @bitCast(try r.i32leb())) }, .i32 },
                0x42 => .{ .{ .value = @bitCast(try r.i64leb()) }, .i64 },
                0x43 => .{ .{ .value = try r.fixed(u32) }, .f32 },
                0x44 => .{ .{ .value = try r.fixed(u64) }, .f64 },
                0x23 => blk: {
                    const i = try r.u32leb();
                    if (i >= m.globals.len) return r.fail("Invalid global index: {d}", .{i});
                    if (m.globals[i].mutable) return r.fail("mutable globals cannot be used in constant expressions", .{});
                    break :blk .{ .{ .global = i }, m.globals[i].type };
                },
                0xD0 => blk: {
                    const t = try r.valueType();
                    if (!t.isReference()) return r.fail("invalid reference type", .{});
                    break :blk .{ .{ .value = nullOf(t) }, t };
                },
                0xD2 => blk: {
                    const i = try r.u32leb();
                    if (i >= m.functions.len) return r.fail("function index #{d} is out of bounds", .{i});
                    try p.declareAll();
                    m.declared.set(i);
                    break :blk .{ .{ .function = i }, .funcref };
                },
                0x6A, 0x6B, 0x6C, 0x7C, 0x7D, 0x7E => {
                    const n: code.Numeric = @fromBackingInt(@intCast(op));
                    const s = n.signature();
                    if (stack.items.len < 2 or stack.pop().? != s.operand or stack.pop().? != s.operand) return r.fail("type error in constant expression", .{});
                    try stack.append(p.a, s.result);
                    try steps.append(p.a, .{ .operator = n });
                    continue;
                },
                else => return r.fail("opcode 0x{x:0>2} is not allowed in constant expressions", .{op}),
            };
            if (stack.items.len == max_expression_height) return r.fail("constant expression is too deep", .{});
            try stack.append(p.a, t);
            try steps.append(p.a, .{ .operand = operand });
        }
        if (stack.items.len != 1 or stack.items[0] != wanted) return r.fail("type error in constant expression, expected {t}", .{wanted});
        return if (steps.items.len == 1) steps.items[0].operand else .{ .expression = steps.items };
    }

    fn elementSection(p: *Parser) Error!void {
        const r = &p.r;
        const m = p.m;
        const list = try p.a.alloc(Element, try p.count("segments"));
        try p.declareAll();
        for (list) |*e| {
            const flags = try r.u32leb();
            if (flags > 7) return r.fail("illegal flag value {d} for element segment", .{flags});
            const uses_expressions = flags & 4 != 0;
            e.type = .funcref;
            if (flags & 1 == 0) {
                const table = if (flags & 2 != 0) try r.u32leb() else 0;
                if (table >= m.tables.len) return r.fail("out of bounds table index {d}", .{table});
                e.mode = .{ .active = .{ .table = table, .offset = try p.constant(.i32) } };
            } else e.mode = if (flags & 2 != 0) .declarative else .passive;
            if (flags & 3 != 0) {
                if (uses_expressions) {
                    e.type = try r.valueType();
                    if (!e.type.isReference()) return r.fail("invalid element segment type", .{});
                } else if (try r.byte() != 0) return r.fail("illegal element kind, must be 0x00", .{});
            }
            if (e.mode == .active and m.tables[e.mode.active.table].element != e.type) return r.fail("Element segment of type {t} is not a subtype of referenced table", .{e.type});
            const items = try p.a.alloc(Constant, try p.count("elements"));
            for (items) |*item| item.* = if (uses_expressions) try p.constant(e.type) else blk: {
                const i = try r.u32leb();
                if (i >= m.functions.len) return r.fail("function index #{d} is out of bounds", .{i});
                m.declared.set(i);
                break :blk .{ .function = i };
            };
            e.items = items;
        }
        m.elements = list;
    }

    fn codeSection(p: *Parser) Error!void {
        const r = &p.r;
        const m = p.m;
        const n = try p.count("functions");
        const own = m.functions[m.imported.functions..];
        if (n != own.len) return r.fail("function body count {d} mismatch ({d} expected)", .{ n, own.len });
        if (m.memories.len > 1) return r.fail("multiple memories are not supported", .{});
        try p.declareAll();
        const list = try p.a.alloc(code.Code, n);
        var compiler: Compiler = .{ .gpa = p.gpa, .module = m, .types = p.types, .r = r };
        defer compiler.deinit();
        const section = r.bytes;
        defer r.bytes = section;
        for (list, own, 0..) |*c, t, i| {
            const size = try r.u32leb();
            if (size > section.len - r.at) return r.fail("function body size {d} extends past end of the section", .{size});
            const end = r.at + size;
            r.bytes = section[0..end];
            compiler.index = m.imported.functions + i;
            c.* = try compiler.compile(p.a, p.types.get(t));
            if (r.at != end) return r.fail("operators remaining after end of function", .{});
            r.bytes = section;
        }
        m.bodies = list;
    }

    fn dataSection(p: *Parser) Error!void {
        const r = &p.r;
        const list = try p.a.alloc(Data, try p.count("data segments"));
        for (list) |*d| {
            const flags = try r.u32leb();
            if (flags > 2) return r.fail("illegal flag value {d} for data segment", .{flags});
            const memory = if (flags == 2) try r.u32leb() else 0;
            if (flags != 1 and memory >= p.m.memories.len) return r.fail("invalid memory index: {d}", .{memory});
            d.offset = if (flags == 1) null else try p.constant(.i32);
            d.bytes = try r.take(try r.u32leb());
        }
        p.m.data = list;
    }
};
