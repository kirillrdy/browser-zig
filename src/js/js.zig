pub const Parser = @import("Parser.zig");
pub const Vm = @import("Vm.zig");
pub const Value = @import("value.zig").Value;
pub const Object = @import("object.zig").Object;
pub const object = @import("object.zig");
pub const Realm = @import("Realm.zig");
pub const Module = @import("Module.zig");
pub const jit = @import("jit.zig");
pub const Budget = @import("Budget.zig");
pub const Heap = @import("Heap.zig");
pub const bytecode = @import("bytecode.zig");
pub const promise = @import("promise.zig");
pub const typed_array = @import("typed_array.zig");
pub const helpers = @import("builtins/helpers.zig");
pub const json = @import("builtins/json.zig");
pub const String = @import("string.zig").String;
pub const Symbol = @import("string.zig").Symbol;
pub const newRealm = @import("setup.zig").newRealm;

test {
    _ = @import("Pool.zig");
    _ = Parser;
    _ = Vm;
    _ = @import("value.zig");
    _ = @import("number.zig");
    _ = @import("unicode.zig");
    _ = @import("Pattern.zig");
    _ = @import("jit/Assembler.zig");
    _ = @import("jit/tests.zig");
    _ = Budget;
    _ = @import("stop_test.zig");
    _ = @import("../wasm/code.zig");
    _ = @import("../wasm/Reader.zig");
    _ = @import("../wasm/numeric.zig");
}
