const std = @import("std");
const Vm = @import("Vm.zig");
const Error = Vm.Error;
const Call = Vm.Call;
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const Object = object.Object;
const Realm = @import("Realm.zig");
const function = @import("function.zig");
const helpers = @import("builtins/helpers.zig");

fn throwTypeError(vm: *Vm, _: *const Call) Error!Value {
    return vm.throwType("'caller', 'callee', and 'arguments' properties may not be accessed on strict mode functions or the arguments objects for calls to them", .{});
}

fn parentOf(which: Realm.Intrinsic) Realm.Intrinsic {
    return switch (which) {
        .type_error_prototype, .range_error_prototype, .syntax_error_prototype, .reference_error_prototype, .eval_error_prototype, .uri_error_prototype, .aggregate_error_prototype, .compile_error_prototype, .link_error_prototype, .runtime_error_prototype => .error_prototype,
        .array_iterator_prototype, .string_iterator_prototype, .regexp_iterator_prototype, .map_iterator_prototype, .set_iterator_prototype, .generator_prototype => .iterator_prototype,
        .async_generator_prototype => .async_iterator_prototype,
        .generator_function_prototype, .async_function_prototype, .async_generator_function_prototype => .function_prototype,
        .int8_array_prototype, .uint8_array_prototype, .uint8_clamped_array_prototype, .int16_array_prototype, .uint16_array_prototype, .int32_array_prototype, .uint32_array_prototype, .float32_array_prototype, .float64_array_prototype, .bigint64_array_prototype, .biguint64_array_prototype => .typed_array_prototype,
        else => .object_prototype,
    };
}

fn evalFunction(vm: *Vm, c: *const Call) Error!Value {
    if (!c.arg(0).isString()) return c.arg(0);
    const text = try vm.utf8(vm.gpa, c.arg(0));
    defer vm.gpa.free(text);
    return vm.evaluate(text, "eval");
}

pub fn newRealm(vm: *Vm) Error!*Realm {
    const saved: ?*Realm = if (vm.has_realm) vm.realm else null;
    errdefer if (saved) |s| {
        vm.realm = s;
    };
    const object_prototype: *Object = try .init(&vm.heap, try object.Shape.init(&vm.heap, null), .object);
    const global = try vm.newObjectWith(object_prototype, .object);
    const lexicals = try vm.newObjectWith(null, .object);
    vm.realm_count += 1;
    const r = try vm.heap.create(Realm);
    r.* = .{ .global = global, .lexicals = lexicals, .this = .object(global), .id = vm.realm_count, .global_epoch = vm.nextGlobalEpoch() };
    vm.realm = r;
    vm.has_realm = true;
    r.set(.object_prototype, object_prototype);
    const n = try vm.heap.create(function.Native);
    n.* = .{ .function = helpers.returnUndefined, .realm = r };
    const function_prototype = try vm.newCellObject(object_prototype, .native_function, n);
    function_prototype.callable = true;
    r.set(.function_prototype, function_prototype);
    try function_prototype.addProperty(&vm.heap, vm.name(.length), .int(0), .read_only);
    try function_prototype.addProperty(&vm.heap, vm.name(.name), vm.name(.empty), .read_only);
    for (0..2) |pass| for (std.enums.values(Realm.Intrinsic)) |which| {
        if (which == .object_prototype or which == .function_prototype) continue;
        const text = @tagName(which);
        if (!std.mem.endsWith(u8, text, "_prototype")) continue;
        const parent = parentOf(which);
        if ((parent == .object_prototype) != (pass == 0)) continue;
        const class: object.Class = switch (which) {
            .array_prototype => .array,
            .string_prototype => .string,
            .number_prototype => .number,
            .boolean_prototype => .boolean,
            else => .object,
        };
        const o = try vm.newObjectWith(r.get(parent), class);
        switch (which) {
            .string_prototype => {
                o.data = .{ .value = vm.name(.empty) };
                // Strings look here without having a shape that says so, and what is remembered of it must not outlive a change.
                o.is_prototype = true;
            },
            .number_prototype => o.data = .{ .value = .int(0) },
            .boolean_prototype => o.data = .{ .value = .false },
            else => {},
        }
        r.set(which, o);
    };
    const thrower = try vm.newNative(vm.name(.empty), throwTypeError, .{});
    r.set(.throw_type_error, thrower);
    try vm.define(thrower, vm.name(.length), .int(0), .constant);
    try vm.define(thrower, vm.name(.name), vm.name(.empty), .constant);
    thrower.extensible = false;

    try @import("builtins/object.zig").install(vm);
    try @import("builtins/array.zig").install(vm);
    try @import("builtins/string.zig").install(vm);
    try @import("builtins/number.zig").install(vm);
    try @import("builtins/json.zig").install(vm);
    try @import("builtins/date.zig").install(vm);
    try @import("builtins/iterator.zig").install(vm);
    try @import("builtins/intl.zig").install(vm);
    try @import("regexp.zig").install(vm);
    try @import("collections.zig").install(vm);
    try @import("typed_array.zig").install(vm);
    try @import("promise.zig").install(vm);
    try @import("generator.zig").install(vm);
    try @import("proxy.zig").install(vm);
    try @import("../wasm/api.zig").install(vm);

    try helpers.constant(vm, global, "undefined", .undefined);
    try helpers.constant(vm, global, "NaN", .number(std.math.nan(f64)));
    try helpers.constant(vm, global, "Infinity", .number(std.math.inf(f64)));
    try vm.define(global, try vm.keyFrom("globalThis"), .object(global), .method);
    const eval = try vm.newNative(try vm.keyFrom("eval"), evalFunction, .{ .length = 1 });
    r.set(.eval, eval);
    try vm.define(global, try vm.keyFrom("eval"), .object(eval), .method);
    if (saved) |s| vm.realm = s;
    return r;
}
