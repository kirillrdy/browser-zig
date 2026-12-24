//! The WebAssembly object. What takes a Response is in web/prelude.js.
const std = @import("std");
const Vm = @import("../js/Vm.zig");
const Error = Vm.Error;
const Call = Vm.Call;
const Value = @import("../js/value.zig").Value;
const object = @import("../js/object.zig");
const Object = object.Object;
const Realm = @import("../js/Realm.zig");
const helpers = @import("../js/builtins/helpers.zig");
const promise = @import("../js/promise.zig");
const typed_array = @import("../js/typed_array.zig");
const code = @import("code.zig");
const ValType = code.ValType;
const Module = @import("Module.zig");
const Reader = @import("Reader.zig");
const store = @import("store.zig");
const convert = @import("convert.zig");
const interpreter = @import("interpreter.zig");

fn Cell(comptime class: object.Class) type {
    return switch (class) {
        .wasm_module => store.Compiled,
        .wasm_instance => store.Instance,
        .wasm_memory => store.Memory,
        .wasm_table => store.Table,
        .wasm_global => store.Global,
        else => unreachable,
    };
}

fn unwrap(comptime class: object.Class, v: Value) ?*Cell(class) {
    if (!v.isObject() or v.asObject().class != class) return null;
    return v.asObject().cell(Cell(class));
}

fn receiver(vm: *Vm, comptime class: object.Class, c: *const Call) Error!*Cell(class) {
    return unwrap(class, c.this) orelse vm.throwType("Receiver is not a WebAssembly.{s}", .{comptime title(class)});
}

fn title(comptime class: object.Class) []const u8 {
    return switch (class) {
        .wasm_module => "Module",
        .wasm_instance => "Instance",
        .wasm_memory => "Memory",
        .wasm_table => "Table",
        .wasm_global => "Global",
        else => unreachable,
    };
}

fn prototype(comptime class: object.Class) Realm.Intrinsic {
    return @field(Realm.Intrinsic, @tagName(class) ++ "_prototype");
}

/// The object for a memory, table or global, which is always the same one.
fn wrap(vm: *Vm, comptime class: object.Class, cell: *Cell(class)) Error!Value {
    if (cell.object) |o| return .object(o);
    const o = try vm.newCellObject(vm.realm.get(prototype(class)), class, cell);
    cell.object = o;
    return .object(o);
}

fn construction(vm: *Vm, comptime class: object.Class, c: *const Call) Error!*Object {
    if (!c.isConstruct()) return vm.throwType("WebAssembly.{s} must be invoked with 'new'", .{comptime title(class)});
    return vm.prototypeFor(c.new_target, prototype(class));
}

fn sourceOf(vm: *Vm, v: Value, what: []const u8) Error![]const u8 {
    return typed_array.bytesOf(v) orelse vm.throwType("{s}: Argument 0 must be a buffer source", .{what});
}

fn compile(vm: *Vm, source: []const u8, what: []const u8, p: *Object) Error!*Object {
    var failure: Reader.Failure = .{};
    var module = Module.parse(vm.gpa, &vm.wasm.types, source, &failure) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid => vm.throwError(.compile_error, "{s}: {s}", .{ what, failure.message }),
    };
    errdefer module.deinit();
    const cell = try vm.heap.create(store.Compiled);
    cell.* = .{ .module = module };
    // From here on the cell owns the module, also if there is no room for the object.
    module = .{ .arena = .init(vm.gpa) };
    return vm.newCellObject(p, .wasm_module, cell);
}

fn moduleConstructor(vm: *Vm, c: *const Call) Error!Value {
    const p = try construction(vm, .wasm_module, c);
    const what = "WebAssembly.Module()";
    return .object(try compile(vm, try sourceOf(vm, c.arg(0), what), what, p));
}

fn moduleArgument(vm: *Vm, c: *const Call) Error!*const Module {
    const m = unwrap(.wasm_module, c.arg(0)) orelse return vm.throwType("Argument 0 must be a WebAssembly.Module", .{});
    return &m.module;
}

fn describe(vm: *Vm, list: *Object, module: ?[]const u8, name: []const u8, kind: Module.Kind) Error!void {
    const o = try vm.newObject();
    if (module) |m| try vm.putNamed(o, "module", try vm.newString(m));
    try vm.putNamed(o, "name", try vm.newString(name));
    try vm.putNamed(o, "kind", try vm.newString(kind.title()));
    try list.push(&vm.heap, .object(o));
}

fn moduleExports(vm: *Vm, c: *const Call) Error!Value {
    const m = try moduleArgument(vm, c);
    const list = try vm.newArray(&.{});
    for (m.exports) |e| try describe(vm, list, null, e.name, e.kind);
    return .object(list);
}

fn moduleImports(vm: *Vm, c: *const Call) Error!Value {
    const m = try moduleArgument(vm, c);
    const list = try vm.newArray(&.{});
    for (m.imports) |i| try describe(vm, list, i.module, i.name, i.type);
    return .object(list);
}

fn moduleCustomSections(vm: *Vm, c: *const Call) Error!Value {
    const m = try moduleArgument(vm, c);
    if (c.arg(1) == .undefined) return vm.throwType("WebAssembly.Module.customSections(): Argument 1 is required", .{});
    const name = try vm.utf8(vm.gpa, c.arg(1));
    defer vm.gpa.free(name);
    const list = try vm.newArray(&.{});
    for (m.customs) |s| if (std.mem.eql(u8, s.name, name)) {
        const o = try typed_array.newBuffer(vm, s.bytes.len);
        @memcpy(o.cell(typed_array.Buffer).bytes(), s.bytes);
        try list.push(&vm.heap, .object(o));
    };
    return .object(list);
}

fn instanceConstructor(vm: *Vm, c: *const Call) Error!Value {
    const p = try construction(vm, .wasm_instance, c);
    const m = unwrap(.wasm_module, c.arg(0)) orelse return vm.throwType("WebAssembly.Instance(): Argument 0 must be a WebAssembly.Module", .{});
    return .object(try instantiate(vm, m, c.arg(1), "WebAssembly.Instance()", p));
}

fn limitsFit(size: usize, max: ?u32, wanted: Module.Limits) bool {
    if (size < wanted.min) return false;
    const most = wanted.max orelse return true;
    return (max orelse return false) <= most;
}

const Linker = struct {
    vm: *Vm,
    what: []const u8,
    index: usize = 0,
    import: Module.Import = undefined,

    fn fail(l: *const Linker, comptime format: []const u8, args: anytype) Error {
        return l.vm.throwError(.link_error, "{s}: Import #{d} \"{s}\" \"{s}\": " ++ format, .{ l.what, l.index, l.import.module, l.import.name } ++ args);
    }

    fn link(l: *Linker, n: *store.Instance, v: Value) Error!void {
        const vm = l.vm;
        switch (l.import.type) {
            .function => |t| {
                if (!Vm.isCallable(v)) return l.fail("function import requires a callable", .{});
                const f = if (convert.exportedFunction(v)) |f| blk: {
                    if (f.type != t) return l.fail("imported function does not match the expected type", .{});
                    break :blk f;
                } else blk: {
                    const f = try vm.heap.create(store.Function);
                    f.* = .{ .type = t, .index = @intCast(n.ready.functions), .kind = .{ .host = v } };
                    break :blk f;
                };
                n.functions[n.ready.functions] = f;
                n.ready.functions += 1;
            },
            .table => |t| {
                const table = unwrap(.wasm_table, v) orelse return l.fail("table import requires a WebAssembly.Table", .{});
                if (table.type != t.element) return l.fail("imported table does not match the expected type", .{});
                const size = table.elements.items.len;
                if (!limitsFit(size, table.max, t.limits)) return l.fail("table import has {d} elements and a maximum of {?d}, which does not fit the declared limits", .{ size, table.max });
                n.tables[n.ready.tables] = table;
                n.ready.tables += 1;
            },
            .memory => |limits| {
                const m = unwrap(.wasm_memory, v) orelse return l.fail("memory import must be a WebAssembly.Memory object", .{});
                if (!limitsFit(m.pages, m.max, limits)) return l.fail("memory import has {d} pages and a maximum of {?d}, which does not fit the declared limits", .{ m.pages, m.max });
                n.memory = m;
            },
            .global => |t| {
                const g = if (unwrap(.wasm_global, v)) |g| blk: {
                    if (g.mutable != t.mutable) return l.fail("imported global does not match the expected mutability", .{});
                    if (g.type != t.type) return l.fail("imported global does not match the expected type", .{});
                    break :blk g;
                } else blk: {
                    if (t.mutable) return l.fail("imported mutable global must be a WebAssembly.Global object", .{});
                    const fits = switch (t.type) {
                        .i32, .f32, .f64 => v.isNumber(),
                        .i64 => v.isBigInt(),
                        .funcref => v == .null or convert.exportedFunction(v) != null,
                        else => true,
                    };
                    if (!fits) return l.fail("global import must be a {s}, valid Wasm reference, or WebAssembly.Global object", .{if (t.type == .i64) "BigInt" else "number"});
                    const g = try vm.heap.create(store.Global);
                    g.* = .{ .value = 0, .type = t.type, .mutable = false };
                    g.value = try convert.fromValue(vm, t.type, v);
                    break :blk g;
                };
                n.globals[n.ready.globals] = g;
                n.ready.globals += 1;
            },
        }
    }
};

fn evaluate(n: *const store.Instance, c: Module.Constant) u64 {
    switch (c) {
        .value => |v| return v,
        .global => |i| return n.globals[i].value,
        .function => |i| return @intFromPtr(n.functions[i]),
        .expression => |steps| {
            var stack: [Module.max_expression_height]u64 = undefined;
            var height: usize = 0;
            for (steps) |s| switch (s) {
                .operand => |o| {
                    stack[height] = evaluate(n, o);
                    height += 1;
                },
                .operator => |op| {
                    height -= 1;
                    const x = stack[height - 1];
                    const y = stack[height];
                    stack[height - 1] = switch (op) {
                        inline .i32_add, .i32_sub, .i32_mul, .i64_add, .i64_sub, .i64_mul => |o| @import("numeric.zig").binary(o, x, y) catch unreachable,
                        else => unreachable,
                    };
                },
            };
            return stack[0];
        },
    }
}

fn instantiate(vm: *Vm, compiled: *store.Compiled, imports: Value, what: []const u8, p: *Object) Error!*Object {
    const m = &compiled.module;
    if (imports != .undefined and !imports.isObject()) return vm.throwType("{s}: Argument 1 must be an object", .{what});
    if (m.imports.len > 0 and imports == .undefined) return vm.throwType("{s}: Imports argument must be present and must be an object", .{what});

    const values = try vm.newArray(&.{});
    for (m.imports, 0..) |i, index| {
        const from = try vm.get(imports, try vm.keyFrom(i.module));
        if (!from.isObject()) return vm.throwType("{s}: Import #{d} \"{s}\": module is not an object or function", .{ what, index, i.module });
        try values.push(&vm.heap, try vm.get(from, try vm.keyFrom(i.name)));
    }

    const n = try vm.heap.create(store.Instance);
    n.* = .{ .compiled = compiled };
    n.functions = try vm.gpa.alloc(*store.Function, m.functions.len);
    n.tables = try vm.gpa.alloc(*store.Table, m.tables.len);
    n.globals = try vm.gpa.alloc(*store.Global, m.globals.len);
    n.elements = try vm.gpa.alloc([]u64, m.elements.len);
    n.data = try vm.gpa.alloc([]const u8, m.data.len);
    for (n.data, m.data) |*to, d| to.* = d.bytes;

    var linker: Linker = .{ .vm = vm, .what = what };
    for (m.imports, values.items(), 0..) |i, v, index| {
        linker.index = index;
        linker.import = i;
        try linker.link(n, v);
    }

    for (m.bodies, m.functions[m.imported.functions..]) |*body, t| {
        const f = try vm.heap.create(store.Function);
        f.* = .{ .type = t, .index = @intCast(n.ready.functions), .kind = .{ .wasm = .{ .instance = n, .body = body } } };
        n.functions[n.ready.functions] = f;
        n.ready.functions += 1;
    }
    for (m.tables[m.imported.tables..]) |t| {
        n.tables[n.ready.tables] = store.Table.create(&vm.heap, t, Module.nullOf(t.element)) catch return vm.throwRange("{s}: Out of memory: Cannot allocate table", .{what});
        n.ready.tables += 1;
    }
    for (m.memories[m.imported.memories..]) |limits| {
        n.memory = store.Memory.create(&vm.heap, limits) catch return vm.throwRange("{s}: Out of memory: Cannot allocate Wasm memory for new instance", .{what});
    }
    for (m.globals[m.imported.globals..], m.initializers) |t, init| {
        const g = try vm.heap.create(store.Global);
        g.* = .{ .value = evaluate(n, init), .type = t.type, .mutable = t.mutable };
        n.globals[n.ready.globals] = g;
        n.ready.globals += 1;
    }
    for (m.elements) |e| {
        const list = try vm.gpa.alloc(u64, e.items.len);
        for (list, e.items) |*to, item| to.* = evaluate(n, item);
        n.elements[n.ready.elements] = list;
        n.ready.elements += 1;
    }

    const o = try vm.newCellObject(p, .wasm_instance, n);
    const exports = try vm.newObjectWith(null, .object);
    n.exports = exports;
    for (m.exports) |e| {
        const v: Value = switch (e.kind) {
            .function => .object(try convert.functionObject(vm, n.functions[e.index])),
            .table => try wrap(vm, .wasm_table, n.tables[e.index]),
            .memory => try wrap(vm, .wasm_memory, n.memory.?),
            .global => try wrap(vm, .wasm_global, n.globals[e.index]),
        };
        try vm.define(exports, try vm.keyFrom(e.name), v, .{ .enumerable = true });
    }
    exports.extensible = false;

    for (m.elements, 0..) |e, i| {
        if (e.mode == .active) {
            const list = n.elements[i];
            const at: u32 = @truncate(evaluate(n, e.mode.active.offset));
            interpreter.initTable(n.tables[e.mode.active.table], list, at, 0, @intCast(list.len)) catch |err| return convert.raise(vm, err);
        }
        if (e.mode != .passive) n.dropElements(vm.gpa, i);
    }
    for (m.data, 0..) |d, i| if (d.offset) |offset| {
        interpreter.initMemory(n.memory.?, d.bytes, @truncate(evaluate(n, offset)), 0, @intCast(d.bytes.len)) catch return convert.raise(vm, error.DataOutOfBounds);
        n.data[i] = &.{};
    };
    if (m.start) |i| interpreter.call(vm, n.functions[i], &.{}, &.{}) catch |err| return convert.raise(vm, err);
    return o;
}

fn instanceExports(vm: *Vm, c: *const Call) Error!Value {
    return .object((try receiver(vm, .wasm_instance, c)).exports.?);
}

fn validate(vm: *Vm, c: *const Call) Error!Value {
    const source = try sourceOf(vm, c.arg(0), "WebAssembly.validate()");
    var failure: Reader.Failure = .{};
    var m = Module.parse(vm.gpa, &vm.wasm.types, source, &failure) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid => .false,
    };
    m.deinit();
    return .true;
}

/// A promise for what the function returns or throws.
fn promised(vm: *Vm, c: *const Call, f: *const fn (*Vm, *const Call) Error!Value) Error!Value {
    const o = try promise.new(vm);
    if (f(vm, c)) |v| try promise.resolve(vm, o, v) else |err| {
        if (err != error.JsException) return err;
        try promise.reject(vm, o, vm.exception);
    }
    return .object(o);
}

fn compileNow(vm: *Vm, c: *const Call) Error!Value {
    const what = "WebAssembly.compile()";
    return .object(try compile(vm, try sourceOf(vm, c.arg(0), what), what, vm.realm.get(.wasm_module_prototype)));
}

fn compileAsync(vm: *Vm, c: *const Call) Error!Value {
    return promised(vm, c, compileNow);
}

fn instantiateNow(vm: *Vm, c: *const Call) Error!Value {
    const what = "WebAssembly.instantiate()";
    const p = vm.realm.get(.wasm_instance_prototype);
    if (unwrap(.wasm_module, c.arg(0))) |m| return .object(try instantiate(vm, m, c.arg(1), what, p));
    const source = typed_array.bytesOf(c.arg(0)) orelse return vm.throwType("{s}: Argument 0 must be a buffer source or a WebAssembly object", .{what});
    const module = try compile(vm, source, what, vm.realm.get(.wasm_module_prototype));
    const instance = try instantiate(vm, module.cell(store.Compiled), c.arg(1), what, p);
    const both = try vm.newObject();
    try vm.putNamed(both, "module", .object(module));
    try vm.putNamed(both, "instance", .object(instance));
    return .object(both);
}

fn instantiateAsync(vm: *Vm, c: *const Call) Error!Value {
    return promised(vm, c, instantiateNow);
}

fn toSize(vm: *Vm, v: Value, name: []const u8, max: u32) Error!u32 {
    const d = try vm.toNumber(v);
    if (!std.math.isFinite(d)) return vm.throwType("Property '{s}': value is not a valid size", .{name});
    const whole = @trunc(d);
    if (whole < 0 or whole > @as(f64, @floatFromInt(max))) return vm.throwType("Property '{s}': value {d} is outside of the valid range", .{ name, d });
    return @intFromFloat(whole);
}

fn descriptorLimits(vm: *Vm, v: Value, max: u32) Error!Module.Limits {
    const initial = try vm.getNamed(v, "initial");
    const maximum = try vm.getNamed(v, "maximum");
    if (initial == .undefined) return vm.throwType("Property 'initial' is required", .{});
    const min = try toSize(vm, initial, "initial", max);
    const most: ?u32 = if (maximum == .undefined) null else try toSize(vm, maximum, "maximum", max);
    if (most) |x| if (x < min) return vm.throwRange("Property 'maximum': value {d} is below the lower bound {d}", .{ x, min });
    return .{ .min = min, .max = most };
}

fn memoryConstructor(vm: *Vm, c: *const Call) Error!Value {
    const p = try construction(vm, .wasm_memory, c);
    if (!c.arg(0).isObject()) return vm.throwType("WebAssembly.Memory(): Argument 0 must be a memory descriptor", .{});
    const limits = try descriptorLimits(vm, c.arg(0), Module.max_pages);
    if ((try vm.getNamed(c.arg(0), "shared")).truthy()) return vm.throwType("WebAssembly.Memory(): shared memories are not supported", .{});
    const m = store.Memory.create(&vm.heap, limits) catch return vm.throwRange("WebAssembly.Memory(): could not allocate memory", .{});
    m.object = try vm.newCellObject(p, .wasm_memory, m);
    return .object(m.object.?);
}

fn memoryGrow(vm: *Vm, c: *const Call) Error!Value {
    const m = try receiver(vm, .wasm_memory, c);
    const more = try toSize(vm, c.arg(0), "delta", std.math.maxInt(u32));
    return .from(m.grow(&vm.heap, more) orelse return vm.throwRange("WebAssembly.Memory.grow(): Maximum memory size exceeded", .{}));
}

fn memoryBuffer(vm: *Vm, c: *const Call) Error!Value {
    const m = try receiver(vm, .wasm_memory, c);
    if (m.buffer == null) m.buffer = try typed_array.borrowedBuffer(vm, m.bytes(), m);
    return .object(m.buffer.?);
}

fn typeNamed(vm: *Vm, v: Value) Error!?ValType {
    const text = try vm.utf8(vm.gpa, v);
    defer vm.gpa.free(text);
    if (std.mem.eql(u8, text, "anyfunc")) return .funcref;
    const t = std.meta.stringToEnum(ValType, text) orelse return null;
    return if (t == .bottom or t == .funcref) null else t;
}

/// What a reference is when it is left out: null for functions, undefined for the rest.
fn defaultReference(vm: *Vm, t: ValType, c: *const Call, i: usize) Error!u64 {
    if (t == .funcref and (i >= c.args.len or c.arg(i) == .undefined)) return 0;
    return convert.fromValue(vm, t, c.arg(i));
}

fn tableConstructor(vm: *Vm, c: *const Call) Error!Value {
    const p = try construction(vm, .wasm_table, c);
    if (!c.arg(0).isObject()) return vm.throwType("WebAssembly.Table(): Argument 0 must be a table descriptor", .{});
    const t = try typeNamed(vm, try vm.getNamed(c.arg(0), "element"));
    if (t == null or !t.?.isReference()) return vm.throwType("WebAssembly.Table(): Descriptor property 'element' must be a WebAssembly reference type", .{});
    const limits = try descriptorLimits(vm, c.arg(0), std.math.maxInt(u32));
    const fill = try defaultReference(vm, t.?, c, 1);
    const table = store.Table.create(&vm.heap, .{ .element = t.?, .limits = limits }, fill) catch return vm.throwRange("WebAssembly.Table(): could not allocate table", .{});
    table.object = try vm.newCellObject(p, .wasm_table, table);
    return .object(table.object.?);
}

fn tableIndex(vm: *Vm, t: *const store.Table, v: Value) Error!usize {
    const i = try toSize(vm, v, "index", std.math.maxInt(u32));
    if (i >= t.elements.items.len) return vm.throwRange("WebAssembly.Table: invalid address {d} in {s} table of size {d}", .{ i, t.type.title(), t.elements.items.len });
    return i;
}

fn tableGet(vm: *Vm, c: *const Call) Error!Value {
    const t = try receiver(vm, .wasm_table, c);
    return convert.toValue(vm, t.type, t.elements.items[try tableIndex(vm, t, c.arg(0))]);
}

fn tableSet(vm: *Vm, c: *const Call) Error!Value {
    const t = try receiver(vm, .wasm_table, c);
    const i = try tableIndex(vm, t, c.arg(0));
    t.elements.items[i] = if (c.args.len < 2) try defaultReference(vm, t.type, c, 1) else try convert.fromValue(vm, t.type, c.arg(1));
    return .undefined;
}

fn tableGrow(vm: *Vm, c: *const Call) Error!Value {
    const t = try receiver(vm, .wasm_table, c);
    const more = try toSize(vm, c.arg(0), "delta", std.math.maxInt(u32));
    const fill = try defaultReference(vm, t.type, c, 1);
    return .from(t.grow(&vm.heap, more, fill) orelse return vm.throwRange("WebAssembly.Table.grow(): failed to grow table by {d}", .{more}));
}

fn tableLength(vm: *Vm, c: *const Call) Error!Value {
    return .from((try receiver(vm, .wasm_table, c)).elements.items.len);
}

fn globalConstructor(vm: *Vm, c: *const Call) Error!Value {
    const p = try construction(vm, .wasm_global, c);
    if (!c.arg(0).isObject()) return vm.throwType("WebAssembly.Global(): Argument 0 must be a global descriptor", .{});
    const mutable = (try vm.getNamed(c.arg(0), "mutable")).truthy();
    const t = try typeNamed(vm, try vm.getNamed(c.arg(0), "value")) orelse return vm.throwType("WebAssembly.Global(): Descriptor property 'value' must be a WebAssembly type", .{});
    const v = if (!t.isReference() and c.arg(1) == .undefined) 0 else try defaultReference(vm, t, c, 1);
    const g = try vm.heap.create(store.Global);
    g.* = .{ .value = v, .type = t, .mutable = mutable };
    g.object = try vm.newCellObject(p, .wasm_global, g);
    return .object(g.object.?);
}

fn globalGet(vm: *Vm, c: *const Call) Error!Value {
    const g = try receiver(vm, .wasm_global, c);
    return convert.toValue(vm, g.type, g.value);
}

fn globalSet(vm: *Vm, c: *const Call) Error!Value {
    const g = try receiver(vm, .wasm_global, c);
    if (!g.mutable) return vm.throwType("set WebAssembly.Global.value: Can't set the value of an immutable global.", .{});
    if (c.args.len == 0) return vm.throwType("set WebAssembly.Global.value: Argument 0 is required", .{});
    g.value = try convert.fromValue(vm, g.type, c.arg(0));
    return .undefined;
}

pub fn install(vm: *Vm) Error!void {
    const namespace = try vm.newObject();
    try vm.define(vm.realm.global, try vm.keyFrom("WebAssembly"), .object(namespace), .method);
    try helpers.tag(vm, namespace, "WebAssembly");
    try helpers.methods(vm, namespace, &.{ .{ "validate", validate, 1 }, .{ "compile", compileAsync, 1 }, .{ "instantiate", instantiateAsync, 1 } });
    try @import("../js/builtins/object.zig").installWasmErrors(vm, namespace);

    var constructors: [5]*Object = undefined;
    inline for (.{ .wasm_module, .wasm_instance, .wasm_memory, .wasm_table, .wasm_global }, .{ moduleConstructor, instanceConstructor, memoryConstructor, tableConstructor, globalConstructor }, 0..) |class, f, i| {
        const p = vm.realm.get(prototype(class));
        constructors[i] = try helpers.constructorOn(vm, namespace, title(class), f, 1, p, 0);
        try helpers.tag(vm, p, "WebAssembly." ++ comptime title(class));
    }
    try helpers.methods(vm, constructors[0], &.{ .{ "exports", moduleExports, 1 }, .{ "imports", moduleImports, 1 }, .{ "customSections", moduleCustomSections, 2 } });
    try helpers.getter(vm, vm.realm.get(.wasm_instance_prototype), "exports", instanceExports);
    const memory = vm.realm.get(.wasm_memory_prototype);
    try helpers.methods(vm, memory, &.{.{ "grow", memoryGrow, 1 }});
    try helpers.getter(vm, memory, "buffer", memoryBuffer);
    const table = vm.realm.get(.wasm_table_prototype);
    try helpers.methods(vm, table, &.{ .{ "get", tableGet, 1 }, .{ "set", tableSet, 1 }, .{ "grow", tableGrow, 1 } });
    try helpers.getter(vm, table, "length", tableLength);
    const global = vm.realm.get(.wasm_global_prototype);
    try helpers.methods(vm, global, &.{.{ "valueOf", globalGet, 0 }});
    try helpers.accessor(vm, global, "value", globalGet, globalSet, 0);
}
