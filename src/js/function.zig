const std = @import("std");
const Heap = @import("Heap.zig");
const Value = @import("value.zig").Value;
const Vm = @import("Vm.zig");
const Realm = @import("Realm.zig");
const Object = @import("object.zig").Object;

pub const Call = struct {
    this: Value,
    args: []const Value,
    new_target: Value = .undefined,
    callee: *Object,

    pub fn arg(c: *const Call, i: usize) Value {
        return if (i < c.args.len) c.args[i] else .undefined;
    }

    pub fn native(c: *const Call) *Native {
        return c.callee.cell(Native);
    }

    pub fn isConstruct(c: *const Call) bool {
        return c.new_target != .undefined;
    }
};

pub const NativeFn = *const fn (*Vm, *const Call) Vm.Error!Value;

pub const Native = struct {
    pub const Dispatch = enum(u8) { slow = 0, direct = 1, call_fn = 2, apply_fn = 3 };

    function: NativeFn,
    realm: *Realm,
    constructor: bool = false,
    dispatch: Dispatch = .direct,
    magic: u32 = 0,
    captures: [3]Value = @splat(.undefined),
    host: ?*const anyopaque = null,

    pub fn trace(n: *Native, h: *Heap) void {
        h.markCell(n.realm);
        h.markAll(&n.captures);
    }
};

pub const Bound = struct {
    target: *Object,
    this: Value,
    args: []const Value,

    pub fn trace(b: *Bound, h: *Heap) void {
        h.markCell(b.target);
        h.mark(b.this);
        h.markAll(b.args);
    }

    pub fn finalize(b: *Bound, gpa: std.mem.Allocator) void {
        gpa.free(b.args);
    }
};
