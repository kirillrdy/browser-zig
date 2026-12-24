const string = @import("string.zig");
const object = @import("object.zig");
const bytecode = @import("bytecode.zig");

pub const types = .{
    string.String,
    string.Symbol,
    @import("bigint.zig").BigInt,
    object.Object,
    object.Shape,
    object.PropertyTable,
    object.Accessor,
    bytecode.Code,
    bytecode.Source,
    bytecode.Upvalue,
    bytecode.Closure,
    @import("Realm.zig"),
    @import("Module.zig"),
    @import("function.zig").Native,
    @import("function.zig").Bound,
    @import("generator.zig").Generator,
    @import("generator.zig").ForIn,
    @import("promise.zig").Promise,
    @import("collections.zig").MapData,
    @import("collections.zig").Iterator,
    @import("collections.zig").WeakRef,
    @import("proxy.zig").Proxy,
    @import("typed_array.zig").Buffer,
    @import("typed_array.zig").View,
    @import("regexp.zig").RegExp,
    @import("regexp.zig").Program,
    @import("regexp.zig").StringIterator,
};
