const std = @import("std");
const Heap = @import("Heap.zig");
const Value = @import("value.zig").Value;
const Object = @import("object.zig").Object;

const Realm = @This();

global: *Object,
lexicals: *Object,
this: Value,
intrinsics: [count]?*Object = @splat(null),
iteration_epoch: u32 = 0,
id: u32 = 0,
global_epoch: u32 = 0,
host: ?*anyopaque = null,
stack_trace_limit: u32 = 10,
regexp_epoch: u32 = 0,
regexp_shape: ?*@import("object.zig").Shape = null,
regexp_exec: Value = .undefined,

pub const Intrinsic = enum {
    object_prototype,
    function_prototype,
    array_prototype,
    string_prototype,
    number_prototype,
    boolean_prototype,
    symbol_prototype,
    bigint_prototype,
    error_prototype,
    type_error_prototype,
    range_error_prototype,
    syntax_error_prototype,
    reference_error_prototype,
    eval_error_prototype,
    uri_error_prototype,
    aggregate_error_prototype,
    compile_error_prototype,
    link_error_prototype,
    runtime_error_prototype,
    iterator_prototype,
    async_iterator_prototype,
    array_iterator_prototype,
    string_iterator_prototype,
    regexp_iterator_prototype,
    map_iterator_prototype,
    set_iterator_prototype,
    generator_function_prototype,
    generator_prototype,
    async_function_prototype,
    async_generator_function_prototype,
    async_generator_prototype,
    promise_prototype,
    promise,
    map_prototype,
    set_prototype,
    weak_map_prototype,
    weak_set_prototype,
    weak_ref_prototype,
    finalization_registry_prototype,
    date_prototype,
    regexp_prototype,
    regexp,
    array,
    array_values,
    array_iterator_next,
    array_buffer_prototype,
    shared_array_buffer_prototype,
    typed_array_prototype,
    typed_array,
    data_view_prototype,
    int8_array_prototype,
    uint8_array_prototype,
    uint8_clamped_array_prototype,
    int16_array_prototype,
    uint16_array_prototype,
    int32_array_prototype,
    uint32_array_prototype,
    float32_array_prototype,
    float64_array_prototype,
    bigint64_array_prototype,
    biguint64_array_prototype,
    wasm_module_prototype,
    wasm_instance_prototype,
    wasm_memory_prototype,
    wasm_table_prototype,
    wasm_global_prototype,
    throw_type_error,
    eval,
};

const count = @typeInfo(Intrinsic).@"enum".field_names.len;

pub fn get(r: *const Realm, which: Intrinsic) *Object {
    return r.intrinsics[@backingInt(which)].?;
}

pub fn set(r: *Realm, which: Intrinsic, o: *Object) void {
    r.intrinsics[@backingInt(which)] = o;
}

pub fn trace(r: *Realm, h: *Heap) void {
    h.markCell(r.global);
    h.markCell(r.lexicals);
    h.mark(r.this);
    h.mark(r.regexp_exec);
    h.markOptional(r.regexp_shape);
    for (r.intrinsics) |i| h.markOptional(i);
}
