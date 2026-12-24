const std = @import("std");

pub const UnaryOp = enum { minus, plus, not, bit_not, typeof, void_, delete };
pub const BinaryOp = enum { add, sub, mul, div, mod, exp, bit_and, bit_or, bit_xor, shl, shr, ushr, eq, ne, seq, sne, lt, le, gt, ge, in, instanceof };
pub const LogicalOp = enum { and_, or_, nullish };
pub const VarKind = enum { var_, let, const_ };

pub const Node = struct {
    pos: u32,
    parens: bool = false,
    data: Data,

    pub const Data = union(enum) {
        number: f64,
        string: []const u8,
        bigint: []const u8,
        regexp: struct { pattern: []const u8, flags: []const u8 },
        template: Template,
        tagged: struct { tag: *Node, quasi: Template },
        identifier: []const u8,
        this,
        super,
        new_target,
        import_meta,
        null,
        true,
        false,
        array: []const ?*Node,
        object: []const Property,
        function: *Function,
        class: *Class,
        unary: struct { op: UnaryOp, argument: *Node },
        update: struct { prefix: bool, delta: i8, argument: *Node },
        binary: struct { op: BinaryOp, left: *Node, right: *Node },
        logical: struct { op: LogicalOp, left: *Node, right: *Node },
        assign: struct { op: AssignOp, target: *Node, value: *Node },
        conditional: struct { condition: *Node, then: *Node, otherwise: *Node },
        call: struct { callee: *Node, arguments: []const *Node, optional: bool },
        new: struct { callee: *Node, arguments: []const *Node },
        member: struct { object: *Node, name: []const u8, optional: bool },
        index: struct { object: *Node, key: *Node, optional: bool },
        private_member: struct { object: *Node, name: []const u8, optional: bool },
        private_in: struct { name: []const u8, right: *Node },
        optional_chain: *Node,
        sequence: []const *Node,
        spread: *Node,
        yield: struct { argument: ?*Node, delegate: bool },
        await: *Node,
        import_call: *Node,

        array_pattern: struct { items: []const ?*Node, rest: ?*Node },
        object_pattern: struct { properties: []const PatternProperty, rest: ?*Node },
        default: struct { target: *Node, value: *Node },

        empty,
        expression: *Node,
        variables: struct { kind: VarKind, declarators: []const Declarator },
        function_declaration: *FunctionDeclaration,
        class_declaration: *Class,
        block: Block,
        if_: struct { condition: *Node, then: *Node, otherwise: ?*Node },
        for_: struct { init: ?*Node, condition: ?*Node, update: ?*Node, body: *Node, lexicals: []const Lexical },
        for_in: struct { left: *Node, right: *Node, body: *Node, lexicals: []const Lexical, kind: enum { in, of, await_of } },
        while_: struct { condition: *Node, body: *Node },
        do_while: struct { condition: *Node, body: *Node },
        return_: ?*Node,
        break_: ?[]const u8,
        continue_: ?[]const u8,
        throw: *Node,
        try_: struct { block: Block, parameter: ?*Node, parameter_names: []const Lexical, handler: ?Block, finalizer: ?Block },
        switch_: struct { discriminant: *Node, cases: []const Case, scope: Block },
        labeled: struct { label: []const u8, body: *Node },
        with: struct { object: *Node, body: *Node },
        debugger,
        export_default: *Node,
    };
};

pub const AssignOp = union(enum) { plain, binary: BinaryOp, logical: LogicalOp };

pub const Template = struct {
    cooked: []const ?[]const u8,
    raw: []const []const u8,
    expressions: []const *Node,
};

pub const Key = union(enum) {
    name: []const u8,
    number: f64,
    private: []const u8,
    computed: *Node,
};

pub const Property = struct {
    kind: enum { value, method, get, set, spread, shorthand, shorthand_default },
    key: Key,
    value: *Node,
    default: ?*Node = null,
};

pub const PatternProperty = struct { key: Key, target: *Node };

pub const Declarator = struct { target: *Node, value: ?*Node };

pub const Lexical = struct { name: []const u8, kind: enum { let, const_, class, function, parameter }, plain: bool = true };

pub const Block = struct {
    body: []const *Node,
    lexicals: []const Lexical = &.{},
    functions: []const *FunctionDeclaration = &.{},
};

pub const FunctionDeclaration = struct { function: *Function, also_var: bool };

pub const Case = struct { condition: ?*Node, body: []const *Node };

pub const Function = struct {
    name: []const u8 = "",
    parameters: []const *Node = &.{},
    simple_parameters: bool = true,
    length: u16 = 0,
    body: Block = .{ .body = &.{} },
    variables: []const []const u8 = &.{},
    kind: enum { normal, arrow, method, getter, setter, constructor, derived_constructor } = .normal,
    is_async: bool = false,
    is_generator: bool = false,
    is_expression: bool = false,
    expression_body: bool = false,
    strict: bool = false,
    uses_arguments: bool = false,
    uses_this: bool = false,
    uses_super: bool = false,
    start: u32 = 0,
    end: u32 = 0,
};

pub const Class = struct {
    name: ?[]const u8,
    parent: ?*Node,
    constructor: ?*Function,
    members: []const Member,
    start: u32,
    end: u32,

    pub const Member = struct {
        kind: enum { method, get, set, field, static_block },
        static: bool,
        key: Key,
        value: ?*Node,
    };
};

pub const Import = struct { module: u32, name: Name, local: []const u8 };
pub const Name = union(enum) { named: []const u8, namespace };

pub const Export = union(enum) {
    local: struct { name: []const u8, local: []const u8 },
    from: struct { module: u32, name: Name, as: []const u8 },
    all: u32,
};

pub const Program = struct {
    source: []const u8,
    function: *Function,
    is_module: bool,
    requests: []const []const u8 = &.{},
    imports: []const Import = &.{},
    exports: []const Export = &.{},
};
