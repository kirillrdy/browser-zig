const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Vm = @import("Vm.zig");
const Value = @import("value.zig").Value;
const bytecode = @import("bytecode.zig");
const Code = bytecode.Code;
const Object = @import("object.zig").Object;
const Shape = @import("object.zig").Shape;
const Memory = @import("jit/Memory.zig");
const stubs = @import("jit/stubs.zig");
const translate = @import("jit/translate.zig");

pub const enabled = @import("jit/enabled.zig").enabled and builtin.cpu.arch == .x86_64 and builtin.os.tag == .linux;

pub const Native = struct {
    owner: *Memory,
    memory: []const u8,
    base: usize,
    entries: []const u32,
    call_entry: usize,
    construct_entry: usize,
    sites: []Site,
    construct_sites: []ConstructSite,

    pub fn destroy(n: *Native, gpa: Allocator) void {
        n.owner.release(gpa, n.memory);
        gpa.free(n.entries);
        gpa.free(n.sites);
        gpa.free(n.construct_sites);
        gpa.destroy(n);
    }
};

/// What a call needs of the function that was last called at one place, so that it need not be looked up in the objects.
pub const Site = struct {
    callee: ?*Object = null,
    native_callee: ?*Object = null,
    closure: *bytecode.Closure = undefined,
    code: *Code = undefined,
    realm: *Vm.Realm = undefined,
    upvalue_table: [*]*bytecode.Upvalue = undefined,
    entry: usize = 0,
    register_count: usize = 0,
};

pub const ConstructSite = struct {
    callee: ?*Object = null,
    callee_shape: ?*Shape = null,
    expected_proto: Value = .undefined,
    instance_shape: ?*Shape = null,
    closure: *bytecode.Closure = undefined,
    code: *Code = undefined,
    realm: *Vm.Realm = undefined,
    upvalue_table: [*]*bytecode.Upvalue = undefined,
    entry: usize = 0,
    register_count: usize = 0,
    proto_offset: usize = 0,
};

pub const Outcome = enum(u32) { interpret, returned, failed };

pub const State = struct {
    memory: ?*Memory = null,
    shared: stubs.Shared = undefined,
    result: Value = .undefined,
    target: usize = 0,
    failure: Vm.Error = error.JsException,
    stack_limit: usize = 0,
    threshold: u32 = 64,
    unavailable: bool = false,
    compiled: u32 = 0,
    refused: u32 = 0,

    pub fn deinit(s: *State, gpa: Allocator) void {
        const m = s.memory orelse return;
        m.deinit(gpa);
        gpa.destroy(m);
    }
};

const refused_heat = std.math.maxInt(u32);

pub inline fn warm(vm: *Vm, code: *Code, amount: u32) bool {
    if (code.native != null) return true;
    if (code.heat == refused_heat) return false;
    code.heat += amount;
    if (code.heat < vm.jit.threshold) return false;
    return compile(vm, code);
}

pub inline fn entry(code: *const Code, pc: usize) usize {
    const n = code.native orelse return 0;
    const offset = n.entries[pc];
    return if (offset == 0) 0 else n.base + offset;
}

pub fn enter(vm: *Vm, frame: *Vm.Frame, target: usize) Outcome {
    const f: *const fn (*Vm, *Vm.Frame, usize) callconv(.c) Outcome = @ptrFromInt(vm.jit.shared.enter);
    return f(vm, frame, target);
}

noinline fn compile(vm: *Vm, code: *Code) bool {
    code.heat = refused_heat;
    vm.jit.refused += 1;
    if (vm.jit.unavailable) return false;
    if (vm.jit.memory == null and !start(vm)) {
        vm.jit.unavailable = true;
        return false;
    }
    code.native = translate.compile(vm, code) catch return false;
    code.call_entry = code.native.?.call_entry;
    code.construct_entry = code.native.?.construct_entry;
    vm.jit.refused -= 1;
    vm.jit.compiled += 1;
    vm.heap.external(code.native.?.memory.len + code.native.?.entries.len * 4 + code.native.?.sites.len * @sizeOf(Site) + code.native.?.construct_sites.len * @sizeOf(ConstructSite));
    return true;
}

fn randomSeed() u64 {
    var seed: u64 = @intFromPtr(&enabled);
    _ = std.os.linux.getrandom(std.mem.asBytes(&seed), @sizeOf(u64), 0);
    return seed;
}

fn start(vm: *Vm) bool {
    const m = vm.gpa.create(Memory) catch return false;
    m.* = Memory.init(randomSeed()) catch {
        vm.gpa.destroy(m);
        return false;
    };
    vm.jit.memory = m;
    @atomicStore(usize, &vm.jit.stack_limit, vm.stack.len - 64, .seq_cst);
    if (@atomicLoad(bool, &vm.interrupt, .seq_cst)) @atomicStore(usize, &vm.jit.stack_limit, 0, .seq_cst);
    vm.jit.shared = stubs.generate(vm, m) catch return false;
    return true;
}
