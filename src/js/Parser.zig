const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const Lexer = @import("Lexer.zig");
const Pattern = @import("Pattern.zig");
const Node = ast.Node;
const Tag = Lexer.Tag;

const Parser = @This();

arena: Allocator,
lexer: Lexer,
previous_end: u32 = 0,
context: *Context = undefined,
scope: *Scope = undefined,
no_in: bool = false,
depth: u32 = 0,
message: []const u8 = "",
position: u32 = 0,
unresolved_default: ?u32 = null,
last_suspend: ?u32 = null,
requests: std.ArrayList([]const u8) = .empty,
imports: std.ArrayList(ast.Import) = .empty,
exports: std.ArrayList(ast.Export) = .empty,
is_module: bool = false,

pub const Error = Lexer.Error;

const Context = struct {
    is_async: bool = false,
    is_generator: bool = false,
    is_arrow: bool = false,
    strict: bool = false,
    uses_arguments: bool = false,
    uses_this: bool = false,
    uses_super: bool = false,
    super_property: bool = false,
    super_call: bool = false,
    new_target: bool = false,
    can_return: bool = false,
    in_parameters: bool = false,
    is_static_block: bool = false,
    duplicate_parameter: ?u32 = null,
    directive: bool = false,
    variables: std.StringArrayHashMapUnmanaged(void) = .empty,
    labels: std.ArrayList([]const u8) = .empty,
};

const Scope = struct {
    lexicals: std.StringArrayHashMapUnmanaged(ast.Lexical) = .empty,
    functions: std.ArrayList(*ast.FunctionDeclaration) = .empty,
    variables: std.StringHashMapUnmanaged(void) = .empty,
    is_function: bool,
    parent: ?*Scope,
};

pub const Options = struct {
    module: bool = false,
    strict: bool = false,
};

pub fn init(arena: Allocator, source: []const u8) Parser {
    return .{ .arena = arena, .lexer = .{ .arena = arena, .source = source } };
}

pub fn parseProgram(p: *Parser, options: Options) Error!*ast.Program {
    errdefer if (p.message.len == 0) {
        p.message = p.lexer.message;
        p.position = @intCast(@min(p.lexer.pos, p.lexer.source.len));
    };
    p.is_module = options.module;
    var context: Context = .{ .strict = options.module or options.strict, .is_async = options.module };
    var scope: Scope = .{ .is_function = true, .parent = null };
    p.context = &context;
    p.scope = &scope;
    try p.advance();
    const body = try p.parseBody(.eof);
    if (p.unresolved_default) |at| return p.failAt(at, "Invalid shorthand property initializer");
    const function = try p.arena.create(ast.Function);
    function.* = .{
        .body = try p.finishBlock(body, &scope),
        .variables = context.variables.keys(),
        .strict = context.strict,
        .is_async = options.module,
        .uses_this = context.uses_this,
        .end = @intCast(p.lexer.source.len),
    };
    const program = try p.arena.create(ast.Program);
    program.* = .{
        .source = p.lexer.source,
        .function = function,
        .is_module = options.module,
        .requests = p.requests.items,
        .imports = p.imports.items,
        .exports = p.exports.items,
    };
    return program;
}

pub fn parseFunctionParts(p: *Parser, parameters: []const u8, body: []const u8, is_async: bool, is_generator: bool) Error!*ast.Program {
    const source = try std.fmt.allocPrint(p.arena, "({s}function{s} anonymous({s}\n) {{\n{s}\n}})", .{
        if (is_async) "async " else "", if (is_generator) "*" else "", parameters, body,
    });
    p.lexer.source = source;
    return p.parseProgram(.{});
}

fn tag(p: *const Parser) Tag {
    return p.lexer.token.tag;
}

fn advance(p: *Parser) Error!void {
    p.previous_end = p.lexer.token.end;
    try p.lexer.next();
}

fn fail(p: *Parser, message: []const u8) Error {
    return p.failAt(p.lexer.token.start, message);
}

fn failAt(p: *Parser, position: u32, message: []const u8) Error {
    p.message = message;
    p.position = position;
    return error.SyntaxError;
}

fn unexpected(p: *Parser) Error {
    const t = p.lexer.token;
    if (t.tag == .eof) return p.fail("Unexpected end of input");
    const text = p.lexer.source[t.start..@min(t.end, t.start + 40)];
    return p.fail(try std.fmt.allocPrint(p.arena, "Unexpected token '{s}'", .{text}));
}

fn eat(p: *Parser, t: Tag) Error!bool {
    if (p.tag() != t) return false;
    try p.advance();
    return true;
}

fn expect(p: *Parser, t: Tag) Error!void {
    if (!try p.eat(t)) return p.unexpected();
}

fn isWord(p: *const Parser, word: []const u8) bool {
    const t = &p.lexer.token;
    return t.tag == .identifier and !t.escaped and std.mem.eql(u8, t.text, word);
}

fn eatWord(p: *Parser, word: []const u8) Error!bool {
    if (!p.isWord(word)) return false;
    try p.advance();
    return true;
}

fn peekToken(p: *Parser) Error!Lexer.Token {
    const saved = p.lexer;
    defer p.lexer = saved;
    try p.lexer.next();
    return p.lexer.token;
}

fn semicolon(p: *Parser) Error!void {
    if (try p.eat(.semicolon)) return;
    if (p.tag() == .r_brace or p.tag() == .eof or p.lexer.token.newline_before) return;
    return p.unexpected();
}

fn node(p: *Parser, pos: u32, data: Node.Data) Error!*Node {
    const n = try p.arena.create(Node);
    n.* = .{ .pos = pos, .data = data };
    return n;
}

fn enter(p: *Parser) Error!void {
    p.depth += 1;
    if (p.depth > 1500) return p.fail("Program is nested too deeply");
}

fn leave(p: *Parser) void {
    p.depth -= 1;
}

fn finishBlock(p: *Parser, body: []const *Node, scope: *Scope) Error!ast.Block {
    _ = p;
    return .{ .body = body, .lexicals = scope.lexicals.values(), .functions = scope.functions.items };
}

fn declareLexical(p: *Parser, name: []const u8, kind: @FieldType(ast.Lexical, "kind"), pos: u32) Error!void {
    const entry = try p.scope.lexicals.getOrPut(p.arena, name);
    if (entry.found_existing) {
        const both_functions = entry.value_ptr.kind == .function and kind == .function and !p.context.strict;
        if (!both_functions) return p.failAt(pos, try std.fmt.allocPrint(p.arena, "Identifier '{s}' has already been declared", .{name}));
    } else if (kind != .parameter and p.scope.variables.contains(name)) {
        return p.failAt(pos, try std.fmt.allocPrint(p.arena, "Identifier '{s}' has already been declared", .{name}));
    }
    entry.value_ptr.* = .{ .name = name, .kind = kind };
}

fn isRestricted(p: *const Parser, name: []const u8) bool {
    return p.context.strict and (std.mem.eql(u8, name, "eval") or std.mem.eql(u8, name, "arguments"));
}

fn declareVariable(p: *Parser, name: []const u8, pos: u32) Error!void {
    var scope: ?*Scope = p.scope;
    while (scope) |s| : (scope = s.parent) {
        if (s.lexicals.get(name)) |l| if (l.kind != .parameter)
            return p.failAt(pos, try std.fmt.allocPrint(p.arena, "Identifier '{s}' has already been declared", .{name}));
        try s.variables.put(p.arena, name, {});
        if (s.is_function) break;
    }
    try p.context.variables.put(p.arena, name, {});
}

fn declarePattern(p: *Parser, target: *const Node, kind: ast.VarKind) Error!void {
    switch (target.data) {
        .identifier => |name| switch (kind) {
            .var_ => try p.declareVariable(name, target.pos),
            .let, .const_ => {
                if (std.mem.eql(u8, name, "let")) return p.failAt(target.pos, "let is disallowed as a lexically bound name");
                try p.declareLexical(name, if (kind == .let) .let else .const_, target.pos);
            },
        },
        .array_pattern => |a| {
            for (a.items) |item| if (item) |i| try p.declarePattern(i, kind);
            if (a.rest) |r| try p.declarePattern(r, kind);
        },
        .object_pattern => |o| {
            for (o.properties) |property| try p.declarePattern(property.target, kind);
            if (o.rest) |r| try p.declarePattern(r, kind);
        },
        .default => |d| try p.declarePattern(d.target, kind),
        else => return p.failAt(target.pos, "Invalid destructuring target"),
    }
}

fn parseBody(p: *Parser, end: Tag) Error![]const *Node {
    var list: std.ArrayList(*Node) = .empty;
    var directives = true;
    while (p.tag() != end) {
        if (directives) {
            const t = p.lexer.token;
            directives = t.tag == .string;
            if (directives and !t.escaped and std.mem.eql(u8, t.text, "use strict")) {
                const after = try p.peekToken();
                if (after.tag == .semicolon or after.tag == .r_brace or after.tag == .eof or after.newline_before) {
                    p.context.strict = true;
                    p.context.directive = true;
                }
            }
        }
        try list.append(p.arena, try p.parseStatementListItem());
    }
    return list.items;
}

fn parseStatementListItem(p: *Parser) Error!*Node {
    const pos = p.lexer.token.start;
    switch (p.tag()) {
        .kw_function => return p.parseFunctionDeclaration(false),
        .kw_class => {
            const class = try p.parseClass(true);
            if (class.name) |name| try p.declareLexical(name, .class, pos);
            return p.node(pos, .{ .class_declaration = class });
        },
        .kw_const => return p.parseLexicalDeclaration(.const_),
        .kw_import => {
            const after = try p.peekToken();
            if (after.tag != .l_paren and after.tag != .dot) return p.parseImport();
        },
        .kw_export => return p.parseExport(),
        .identifier => {
            if (p.isWord("let") and try p.startsLet()) return p.parseLexicalDeclaration(.let);
            if (p.isWord("async")) {
                const after = try p.peekToken();
                if (after.tag == .kw_function and !after.newline_before) return p.parseFunctionDeclaration(false);
            }
        },
        else => {},
    }
    return p.parseStatement();
}

fn startsLet(p: *Parser) Error!bool {
    const after = try p.peekToken();
    return switch (after.tag) {
        .identifier, .l_bracket, .l_brace => true,
        else => false,
    };
}

fn parseFunctionDeclaration(p: *Parser, default_export: bool) Error!*Node {
    const pos = p.lexer.token.start;
    const function = try p.parseFunction(false, default_export);
    const declaration = try p.arena.create(ast.FunctionDeclaration);
    const plain = !function.is_async and !function.is_generator;
    const name = function.name;
    var also_var = false;
    if (p.scope.is_function and !(p.is_module and p.scope.parent == null)) {
        try p.declareVariable(name, pos);
        also_var = true;
    } else {
        const existing = p.scope.lexicals.get(name);
        if (existing) |e| if (!e.plain or !plain) return p.failAt(pos, try std.fmt.allocPrint(p.arena, "Identifier '{s}' has already been declared", .{name}));
        try p.declareLexical(name, .function, pos);
        p.scope.lexicals.getPtr(name).?.plain = plain;
        if (!p.scope.is_function and !p.context.strict and plain) also_var = blk: {
            var scope = p.scope.parent;
            while (scope) |s| : (scope = s.parent) {
                if (s.lexicals.get(name)) |l| if (l.kind != .parameter) break :blk false;
                if (s.is_function) break;
            }
            try p.context.variables.put(p.arena, name, {});
            break :blk true;
        };
    }
    declaration.* = .{ .function = function, .also_var = also_var };
    try p.scope.functions.append(p.arena, declaration);
    return p.node(pos, .{ .function_declaration = declaration });
}

fn parseLexicalDeclaration(p: *Parser, kind: ast.VarKind) Error!*Node {
    const n = try p.parseVariables(kind, false);
    try p.semicolon();
    return n;
}

fn parseVariables(p: *Parser, kind: ast.VarKind, in_for: bool) Error!*Node {
    const pos = p.lexer.token.start;
    try p.advance();
    var list: std.ArrayList(ast.Declarator) = .empty;
    while (true) {
        const target = try p.parseBindingTarget();
        try p.declarePattern(target, kind);
        var value: ?*Node = null;
        if (try p.eat(.assign)) value = try p.parseAssignment() else {
            const for_each = in_for and (p.tag() == .kw_in or p.isWord("of"));
            if (!for_each and (kind == .const_ or target.data != .identifier)) return p.fail("Missing initializer in declaration");
        }
        try list.append(p.arena, .{ .target = target, .value = value });
        if (!try p.eat(.comma)) break;
    }
    return p.node(pos, .{ .variables = .{ .kind = kind, .declarators = list.items } });
}

fn parseStatement(p: *Parser) Error!*Node {
    try p.enter();
    defer p.leave();
    const pos = p.lexer.token.start;
    switch (p.tag()) {
        .l_brace => return p.node(pos, .{ .block = try p.parseBlock() }),
        .semicolon => {
            try p.advance();
            return p.node(pos, .empty);
        },
        .kw_var => return p.parseLexicalDeclaration(.var_),
        .kw_if => {
            try p.advance();
            const condition = try p.parseParenthesized();
            const then = try p.parseSubStatement();
            const otherwise = if (try p.eat(.kw_else)) try p.parseSubStatement() else null;
            return p.node(pos, .{ .if_ = .{ .condition = condition, .then = then, .otherwise = otherwise } });
        },
        .kw_for => return p.parseFor(),
        .kw_while => {
            try p.advance();
            const condition = try p.parseParenthesized();
            return p.node(pos, .{ .while_ = .{ .condition = condition, .body = try p.parseLoopBody() } });
        },
        .kw_do => {
            try p.advance();
            const body = try p.parseLoopBody();
            try p.expect(.kw_while);
            const condition = try p.parseParenthesized();
            _ = try p.eat(.semicolon);
            return p.node(pos, .{ .do_while = .{ .condition = condition, .body = body } });
        },
        .kw_return => {
            if (!p.context.can_return) return p.fail("Illegal return statement");
            try p.advance();
            var value: ?*Node = null;
            switch (p.tag()) {
                .semicolon, .r_brace, .eof => {},
                else => if (!p.lexer.token.newline_before) {
                    value = try p.parseExpression();
                },
            }
            try p.semicolon();
            return p.node(pos, .{ .return_ = value });
        },
        .kw_break, .kw_continue => {
            const is_break = p.tag() == .kw_break;
            try p.advance();
            var label: ?[]const u8 = null;
            if (p.tag() == .identifier and !p.lexer.token.newline_before) {
                label = p.lexer.token.text;
                try p.advance();
            }
            try p.semicolon();
            return p.node(pos, if (is_break) .{ .break_ = label } else .{ .continue_ = label });
        },
        .kw_throw => {
            try p.advance();
            if (p.lexer.token.newline_before) return p.fail("Illegal newline after throw");
            const value = try p.parseExpression();
            try p.semicolon();
            return p.node(pos, .{ .throw = value });
        },
        .kw_try => return p.parseTry(),
        .kw_switch => return p.parseSwitch(),
        .kw_with => {
            if (p.context.strict) return p.fail("Strict mode code may not include a with statement");
            try p.advance();
            const object = try p.parseParenthesized();
            return p.node(pos, .{ .with = .{ .object = object, .body = try p.parseLoopBody() } });
        },
        .kw_debugger => {
            try p.advance();
            try p.semicolon();
            return p.node(pos, .debugger);
        },
        .kw_function => return p.fail("Function declarations are not allowed here"),
        .kw_class => return p.unexpected(),
        .identifier => {
            const after = try p.peekToken();
            if (after.tag == .colon and p.identifierAllowed()) {
                const label = p.lexer.token.text;
                try p.advance();
                try p.advance();
                const body = if (p.tag() == .kw_function and !p.context.strict) try p.parsePlainFunction() else try p.parseStatement();
                return p.node(pos, .{ .labeled = .{ .label = label, .body = body } });
            }
        },
        else => {},
    }
    const expression = try p.parseExpression();
    try p.semicolon();
    return p.node(pos, .{ .expression = expression });
}

fn parsePlainFunction(p: *Parser) Error!*Node {
    const n = try p.parseFunctionDeclaration(false);
    if (n.data.function_declaration.function.is_generator) return p.failAt(n.pos, "Generators can only be declared in a block");
    return n;
}

fn parseLoopBody(p: *Parser) Error!*Node {
    const body = try p.parseStatement();
    var inner = body;
    while (inner.data == .labeled) inner = inner.data.labeled.body;
    if (inner.data == .function_declaration) return p.failAt(body.pos, "Function declarations are not allowed here");
    return body;
}

fn parseSubStatement(p: *Parser) Error!*Node {
    if (p.tag() != .kw_function or p.context.strict) return p.parseLoopBody();
    const pos = p.lexer.token.start;
    var scope: Scope = .{ .is_function = false, .parent = p.scope };
    p.scope = &scope;
    defer p.scope = scope.parent.?;
    const body = try p.arena.alloc(*Node, 1);
    body[0] = try p.parsePlainFunction();
    return p.node(pos, .{ .block = try p.finishBlock(body, &scope) });
}

fn parseBlock(p: *Parser) Error!ast.Block {
    var scope: Scope = .{ .is_function = false, .parent = p.scope };
    p.scope = &scope;
    defer p.scope = scope.parent.?;
    return p.parseBlockIn(&scope);
}

fn parseBlockIn(p: *Parser, scope: *Scope) Error!ast.Block {
    try p.expect(.l_brace);
    var list: std.ArrayList(*Node) = .empty;
    while (p.tag() != .r_brace) try list.append(p.arena, try p.parseStatementListItem());
    try p.advance();
    return p.finishBlock(list.items, scope);
}

fn parseParenthesized(p: *Parser) Error!*Node {
    try p.expect(.l_paren);
    const e = try p.parseExpression();
    try p.expect(.r_paren);
    return e;
}

fn parseFor(p: *Parser) Error!*Node {
    const pos = p.lexer.token.start;
    try p.advance();
    const is_await = p.isWord("await");
    if (is_await) try p.advance();
    try p.expect(.l_paren);
    var scope: Scope = .{ .is_function = false, .parent = p.scope };
    p.scope = &scope;
    defer p.scope = scope.parent.?;

    var init_node: ?*Node = null;
    if (p.tag() != .semicolon) {
        const saved = p.no_in;
        p.no_in = true;
        defer p.no_in = saved;
        const starts_async = p.isWord("async");
        const kind: ?ast.VarKind = switch (p.tag()) {
            .kw_var => .var_,
            .kw_const => .const_,
            else => if (p.isWord("let") and try p.startsLet()) .let else null,
        };
        if (kind) |k| init_node = try p.parseVariables(k, true) else {
            const start = p.lexer.token.start;
            const starts_unary = switch (p.tag()) {
                .minus, .plus, .bang, .tilde, .kw_typeof, .kw_void, .kw_delete, .plus_plus, .minus_minus => true,
                else => p.isWord("await") or p.isWord("yield"),
            };
            const left = if (starts_unary) try p.parseAssignment() else try p.parseLeftHandSide();
            const of = p.isWord("of") and !(starts_async and left.data == .identifier and !is_await);
            if (starts_unary) init_node = try p.continueSequence(left, start) else if (of or p.tag() == .kw_in) init_node = try p.toPattern(left, false) else {
                const first = try p.continueAssignment(left, start);
                init_node = try p.continueSequence(first, start);
            }
        }
    }
    if (init_node) |left| if (p.tag() == .kw_in or p.isWord("of")) {
        if (left.data == .variables and left.data.variables.declarators.len != 1) return p.fail("Invalid left-hand side in for-loop");
        const is_of = p.tag() != .kw_in;
        try p.advance();
        const right = if (is_of) try p.parseAssignment() else try p.parseExpression();
        try p.expect(.r_paren);
        const body = try p.parseLoopBody();
        return p.node(pos, .{ .for_in = .{
            .left = left,
            .right = right,
            .body = body,
            .lexicals = scope.lexicals.values(),
            .kind = if (!is_of) .in else if (is_await) .await_of else .of,
        } });
    };
    try p.expect(.semicolon);
    const condition = if (p.tag() == .semicolon) null else try p.parseExpression();
    try p.expect(.semicolon);
    const update = if (p.tag() == .r_paren) null else try p.parseExpression();
    try p.expect(.r_paren);
    const body = try p.parseLoopBody();
    return p.node(pos, .{ .for_ = .{ .init = init_node, .condition = condition, .update = update, .body = body, .lexicals = scope.lexicals.values() } });
}

fn parseTry(p: *Parser) Error!*Node {
    const pos = p.lexer.token.start;
    try p.advance();
    const block = try p.parseBlock();
    var parameter: ?*Node = null;
    var names: []const ast.Lexical = &.{};
    var handler: ?ast.Block = null;
    if (try p.eat(.kw_catch)) {
        var outer: Scope = .{ .is_function = false, .parent = p.scope };
        p.scope = &outer;
        defer p.scope = outer.parent.?;
        if (try p.eat(.l_paren)) {
            const target = try p.parseBindingTarget();
            try p.declarePattern(target, .let);
            for (outer.lexicals.values()) |*l| l.kind = .parameter;
            parameter = target;
            try p.expect(.r_paren);
        }
        handler = try p.parseBlock();
        for (handler.?.lexicals) |l| if (outer.lexicals.contains(l.name) and l.kind != .function)
            return p.failAt(pos, try std.fmt.allocPrint(p.arena, "Identifier '{s}' has already been declared", .{l.name}));
        names = outer.lexicals.values();
    }
    const finalizer = if (try p.eat(.kw_finally)) try p.parseBlock() else null;
    if (handler == null and finalizer == null) return p.fail("Missing catch or finally after try");
    return p.node(pos, .{ .try_ = .{ .block = block, .parameter = parameter, .parameter_names = names, .handler = handler, .finalizer = finalizer } });
}

fn parseSwitch(p: *Parser) Error!*Node {
    const pos = p.lexer.token.start;
    try p.advance();
    const discriminant = try p.parseParenthesized();
    try p.expect(.l_brace);
    var scope: Scope = .{ .is_function = false, .parent = p.scope };
    p.scope = &scope;
    defer p.scope = scope.parent.?;
    var cases: std.ArrayList(ast.Case) = .empty;
    var has_default = false;
    while (!try p.eat(.r_brace)) {
        var condition: ?*Node = null;
        if (try p.eat(.kw_case)) condition = try p.parseExpression() else {
            try p.expect(.kw_default);
            if (has_default) return p.fail("More than one default clause in switch statement");
            has_default = true;
        }
        try p.expect(.colon);
        var body: std.ArrayList(*Node) = .empty;
        while (p.tag() != .kw_case and p.tag() != .kw_default and p.tag() != .r_brace) {
            try body.append(p.arena, try p.parseStatementListItem());
        }
        try cases.append(p.arena, .{ .condition = condition, .body = body.items });
    }
    return p.node(pos, .{ .switch_ = .{ .discriminant = discriminant, .cases = cases.items, .scope = try p.finishBlock(&.{}, &scope) } });
}

fn identifierAllowed(p: *Parser) bool {
    const t = p.lexer.token;
    if (t.tag != .identifier) return false;
    const reserved = [_][]const u8{ "let", "static", "implements", "interface", "package", "private", "protected", "public", "yield" };
    if (p.context.strict) for (reserved) |r| if (std.mem.eql(u8, r, t.text)) return false;
    if ((p.context.is_generator) and std.mem.eql(u8, t.text, "yield")) return false;
    if ((p.context.is_async or p.is_module or p.context.is_static_block) and std.mem.eql(u8, t.text, "await")) return false;
    return true;
}

fn parseIdentifier(p: *Parser) Error![]const u8 {
    if (!p.identifierAllowed()) return p.unexpected();
    const name = p.lexer.token.text;
    try p.advance();
    return name;
}

fn parseBindingTarget(p: *Parser) Error!*Node {
    const pos = p.lexer.token.start;
    switch (p.tag()) {
        .l_bracket => {
            try p.advance();
            var items: std.ArrayList(?*Node) = .empty;
            var rest: ?*Node = null;
            while (!try p.eat(.r_bracket)) {
                if (try p.eat(.comma)) {
                    try items.append(p.arena, null);
                    continue;
                }
                if (try p.eat(.ellipsis)) {
                    rest = try p.parseBindingTarget();
                    try p.expect(.r_bracket);
                    break;
                }
                try items.append(p.arena, try p.parseBindingElement());
                if (p.tag() != .r_bracket) try p.expect(.comma);
            }
            return p.node(pos, .{ .array_pattern = .{ .items = items.items, .rest = rest } });
        },
        .l_brace => {
            try p.advance();
            var properties: std.ArrayList(ast.PatternProperty) = .empty;
            var rest: ?*Node = null;
            while (!try p.eat(.r_brace)) {
                if (try p.eat(.ellipsis)) {
                    const at = p.lexer.token.start;
                    rest = try p.node(at, .{ .identifier = try p.parseIdentifier() });
                    try p.expect(.r_brace);
                    break;
                }
                const at = p.lexer.token.start;
                const allowed = p.identifierAllowed();
                const key = try p.parsePropertyKey();
                var target: *Node = undefined;
                if (try p.eat(.colon)) target = try p.parseBindingElement() else {
                    if (!allowed or key != .name) return p.unexpected();
                    target = try p.withDefault(try p.node(at, .{ .identifier = key.name }));
                }
                try properties.append(p.arena, .{ .key = key, .target = target });
                if (p.tag() != .r_brace) try p.expect(.comma);
            }
            return p.node(pos, .{ .object_pattern = .{ .properties = properties.items, .rest = rest } });
        },
        else => {
            const name = try p.parseIdentifier();
            if (p.context.strict and (std.mem.eql(u8, name, "eval") or std.mem.eql(u8, name, "arguments")))
                return p.failAt(pos, "Unexpected eval or arguments in strict mode");
            return p.node(pos, .{ .identifier = name });
        },
    }
}

fn parseBindingElement(p: *Parser) Error!*Node {
    return p.withDefault(try p.parseBindingTarget());
}

fn withDefault(p: *Parser, target: *Node) Error!*Node {
    if (!try p.eat(.assign)) return target;
    const saved = p.no_in;
    p.no_in = false;
    defer p.no_in = saved;
    return p.node(target.pos, .{ .default = .{ .target = target, .value = try p.parseAssignment() } });
}

fn resolveDefaults(p: *Parser, from: u32) void {
    if (p.unresolved_default) |at| if (at >= from) {
        p.unresolved_default = null;
    };
}

fn toPattern(p: *Parser, n: *Node, binding: bool) Error!*Node {
    p.resolveDefaults(n.pos);
    switch (n.data) {
        .identifier => |name| {
            if (binding and n.parens) return p.failAt(n.pos, "Invalid destructuring assignment target");
            if (p.context.strict and (std.mem.eql(u8, name, "eval") or std.mem.eql(u8, name, "arguments")))
                return p.failAt(n.pos, "Unexpected eval or arguments in strict mode");
            return n;
        },
        .member, .index, .private_member => {
            if (binding) return p.failAt(n.pos, "Invalid destructuring assignment target");
            return n;
        },
        .array => |items| {
            if (n.parens) return p.failAt(n.pos, "Invalid destructuring assignment target");
            var out: std.ArrayList(?*Node) = .empty;
            var rest: ?*Node = null;
            for (items, 0..) |item, i| {
                const e = item orelse {
                    try out.append(p.arena, null);
                    continue;
                };
                if (e.data == .spread) {
                    if (i + 1 != items.len or e.parens) return p.failAt(e.pos, "Rest element must be last element");
                    rest = try p.toPattern(e.data.spread, binding);
                } else try out.append(p.arena, try p.toPattern(e, binding));
            }
            return p.node(n.pos, .{ .array_pattern = .{ .items = out.items, .rest = rest } });
        },
        .object => |properties| {
            if (n.parens) return p.failAt(n.pos, "Invalid destructuring assignment target");
            var out: std.ArrayList(ast.PatternProperty) = .empty;
            var rest: ?*Node = null;
            for (properties, 0..) |property, i| switch (property.kind) {
                .value, .shorthand => try out.append(p.arena, .{ .key = property.key, .target = try p.toPattern(property.value, binding) }),
                .shorthand_default => try out.append(p.arena, .{ .key = property.key, .target = try p.node(property.value.pos, .{
                    .default = .{ .target = try p.toPattern(property.value, binding), .value = property.default.? },
                }) }),
                .spread => {
                    if (i + 1 != properties.len) return p.failAt(property.value.pos, "Rest element must be last element");
                    rest = try p.toPattern(property.value, binding);
                },
                else => return p.failAt(n.pos, "Invalid destructuring assignment target"),
            };
            return p.node(n.pos, .{ .object_pattern = .{ .properties = out.items, .rest = rest } });
        },
        .assign => |a| {
            if (a.op != .plain or n.parens) return p.failAt(n.pos, "Invalid destructuring assignment target");
            return p.node(n.pos, .{ .default = .{ .target = try p.toPattern(a.target, binding), .value = a.value } });
        },
        .array_pattern, .object_pattern, .default => return n,
        else => return p.failAt(n.pos, "Invalid left-hand side in assignment"),
    }
}

pub fn parseExpression(p: *Parser) Error!*Node {
    const saved = p.no_in;
    p.no_in = false;
    defer p.no_in = saved;
    const pos = p.lexer.token.start;
    return p.continueSequence(try p.parseAssignment(), pos);
}

fn continueSequence(p: *Parser, first: *Node, pos: u32) Error!*Node {
    if (p.tag() != .comma) return first;
    var list: std.ArrayList(*Node) = .empty;
    try list.append(p.arena, first);
    while (try p.eat(.comma)) try list.append(p.arena, try p.parseAssignment());
    return p.node(pos, .{ .sequence = list.items });
}

fn parseAssignment(p: *Parser) Error!*Node {
    try p.enter();
    defer p.leave();
    const pos = p.lexer.token.start;
    if (p.context.is_generator and p.isWord("yield")) return p.parseYield();
    return p.continueAssignment(null, pos);
}

fn isArrow(n: *const Node) bool {
    return !n.parens and n.data == .function and n.data.function.kind == .arrow;
}

fn continueAssignment(p: *Parser, start: ?*Node, pos: u32) Error!*Node {
    const left = try p.parseConditional(start, pos);
    if (isArrow(left)) return left;
    const op: ast.AssignOp = switch (p.tag()) {
        .assign => .plain,
        .plus_assign => .{ .binary = .add },
        .minus_assign => .{ .binary = .sub },
        .star_assign => .{ .binary = .mul },
        .slash_assign => .{ .binary = .div },
        .percent_assign => .{ .binary = .mod },
        .star_star_assign => .{ .binary = .exp },
        .shl_assign => .{ .binary = .shl },
        .shr_assign => .{ .binary = .shr },
        .ushr_assign => .{ .binary = .ushr },
        .amp_assign => .{ .binary = .bit_and },
        .pipe_assign => .{ .binary = .bit_or },
        .caret_assign => .{ .binary = .bit_xor },
        .amp_amp_assign => .{ .logical = .and_ },
        .pipe_pipe_assign => .{ .logical = .or_ },
        .question_question_assign => .{ .logical = .nullish },
        else => return left,
    };
    const target = if (op == .plain) try p.toPattern(left, false) else switch (left.data) {
        .identifier => |name| if (p.isRestricted(name)) return p.failAt(left.pos, "Unexpected eval or arguments in strict mode") else left,
        .member, .index, .private_member => left,
        else => return p.failAt(left.pos, "Invalid left-hand side in assignment"),
    };
    if (target.data == .default) return p.failAt(left.pos, "Invalid left-hand side in assignment");
    try p.advance();
    const value = try p.parseAssignment();
    return p.node(pos, .{ .assign = .{ .op = op, .target = target, .value = value } });
}

fn parseYield(p: *Parser) Error!*Node {
    const pos = p.lexer.token.start;
    if (p.context.in_parameters) return p.fail("Yield expression not allowed in formal parameter");
    p.last_suspend = pos;
    try p.advance();
    if (p.lexer.token.newline_before) return p.node(pos, .{ .yield = .{ .argument = null, .delegate = false } });
    if (try p.eat(.star)) return p.node(pos, .{ .yield = .{ .argument = try p.parseAssignment(), .delegate = true } });
    switch (p.tag()) {
        .r_paren, .r_bracket, .r_brace, .comma, .semicolon, .colon, .eof, .kw_in => return p.node(pos, .{ .yield = .{ .argument = null, .delegate = false } }),
        .template => if (p.lexer.source[p.lexer.token.start] == '}') return p.node(pos, .{ .yield = .{ .argument = null, .delegate = false } }),
        else => {},
    }
    return p.node(pos, .{ .yield = .{ .argument = try p.parseAssignment(), .delegate = false } });
}

fn parseConditional(p: *Parser, start: ?*Node, pos: u32) Error!*Node {
    const condition = try p.parseBinary(start, pos, 0);
    if (p.tag() != .question or isArrow(condition)) return condition;
    try p.advance();
    const saved = p.no_in;
    p.no_in = false;
    const then = try p.parseAssignment();
    p.no_in = saved;
    try p.expect(.colon);
    const otherwise = try p.parseAssignment();
    return p.node(pos, .{ .conditional = .{ .condition = condition, .then = then, .otherwise = otherwise } });
}

const Operator = struct { precedence: u8, op: union(enum) { binary: ast.BinaryOp, logical: ast.LogicalOp } };

fn operator(p: *const Parser) ?Operator {
    const entry: struct { u8, ast.BinaryOp } = switch (p.tag()) {
        .question_question => return .{ .precedence = 1, .op = .{ .logical = .nullish } },
        .pipe_pipe => return .{ .precedence = 2, .op = .{ .logical = .or_ } },
        .amp_amp => return .{ .precedence = 3, .op = .{ .logical = .and_ } },
        .pipe => .{ 4, .bit_or },
        .caret => .{ 5, .bit_xor },
        .amp => .{ 6, .bit_and },
        .eq => .{ 7, .eq },
        .ne => .{ 7, .ne },
        .seq => .{ 7, .seq },
        .sne => .{ 7, .sne },
        .lt => .{ 8, .lt },
        .gt => .{ 8, .gt },
        .le => .{ 8, .le },
        .ge => .{ 8, .ge },
        .kw_instanceof => .{ 8, .instanceof },
        .kw_in => if (p.no_in) return null else .{ 8, .in },
        .shl => .{ 9, .shl },
        .shr => .{ 9, .shr },
        .ushr => .{ 9, .ushr },
        .plus => .{ 10, .add },
        .minus => .{ 10, .sub },
        .star => .{ 11, .mul },
        .slash => .{ 11, .div },
        .percent => .{ 11, .mod },
        .star_star => .{ 12, .exp },
        else => return null,
    };
    return .{ .precedence = entry[0], .op = .{ .binary = entry[1] } };
}

fn parseBinary(p: *Parser, start: ?*Node, pos: u32, minimum: u8) Error!*Node {
    var left = if (start) |s| try p.continueUnary(s) else if (p.tag() == .private_name) blk: {
        const name = p.lexer.token.text;
        try p.advance();
        if (p.tag() != .kw_in or p.no_in or minimum >= 8) return p.unexpected();
        try p.advance();
        break :blk try p.node(pos, .{ .private_in = .{ .name = name, .right = try p.parseBinary(null, p.lexer.token.start, 8) } });
    } else try p.parseUnary();
    if (isArrow(left)) return left;
    while (p.operator()) |o| {
        if (o.precedence <= minimum) break;
        const is_exponent = o.op == .binary and o.op.binary == .exp;
        if (is_exponent and !left.parens and (left.data == .unary or left.data == .await)) return p.fail("Unary operator used immediately before exponentiation expression");
        try p.advance();
        const right_pos = p.lexer.token.start;
        const right = try p.parseBinary(null, right_pos, if (is_exponent) o.precedence - 1 else o.precedence);
        if (o.op == .logical) {
            const nullish = o.op.logical == .nullish;
            for ([_]*Node{ left, right }) |side| if (side.data == .logical and !side.parens and (side.data.logical.op == .nullish) != nullish)
                return p.failAt(pos, "Cannot mix ?? with || or && without parentheses");
        }
        left = try p.node(pos, switch (o.op) {
            .binary => |op| .{ .binary = .{ .op = op, .left = left, .right = right } },
            .logical => |op| .{ .logical = .{ .op = op, .left = left, .right = right } },
        });
    }
    return left;
}

fn parseUnary(p: *Parser) Error!*Node {
    const pos = p.lexer.token.start;
    const op: ast.UnaryOp = switch (p.tag()) {
        .minus => .minus,
        .plus => .plus,
        .bang => .not,
        .tilde => .bit_not,
        .kw_typeof => .typeof,
        .kw_void => .void_,
        .kw_delete => .delete,
        .plus_plus, .minus_minus => {
            const delta: i8 = if (p.tag() == .plus_plus) 1 else -1;
            try p.advance();
            const argument = try p.parseUnary();
            try p.checkSimpleTarget(argument);
            return p.node(pos, .{ .update = .{ .prefix = true, .delta = delta, .argument = argument } });
        },
        .identifier => {
            if (p.context.is_async and p.isWord("await")) {
                try p.enter();
                defer p.leave();
                if (p.context.in_parameters) return p.fail("Illegal await-expression in formal parameters of async function");
                p.last_suspend = pos;
                try p.advance();
                return p.node(pos, .{ .await = try p.parseUnary() });
            }
            return p.continueUnary(try p.parseLeftHandSide());
        },
        else => return p.continueUnary(try p.parseLeftHandSide()),
    };
    try p.enter();
    defer p.leave();
    try p.advance();
    const argument = try p.parseUnary();
    if (op == .delete) {
        const inner = if (argument.data == .optional_chain) argument.data.optional_chain else argument;
        if (inner.data == .private_member) return p.failAt(pos, "Private fields can not be deleted");
    }
    if (op == .delete and p.context.strict and argument.data == .identifier) return p.failAt(pos, "Delete of an unqualified identifier in strict mode");
    return p.node(pos, .{ .unary = .{ .op = op, .argument = argument } });
}

fn checkSimpleTarget(p: *Parser, n: *Node) Error!void {
    switch (n.data) {
        .identifier => |name| if (p.context.strict and (std.mem.eql(u8, name, "eval") or std.mem.eql(u8, name, "arguments")))
            return p.failAt(n.pos, "Unexpected eval or arguments in strict mode"),
        .member, .index, .private_member => {},
        else => return p.failAt(n.pos, "Invalid left-hand side expression in postfix operation"),
    }
}

fn continueUnary(p: *Parser, argument: *Node) Error!*Node {
    if (p.lexer.token.newline_before or isArrow(argument)) return argument;
    const delta: i8 = switch (p.tag()) {
        .plus_plus => 1,
        .minus_minus => -1,
        else => return argument,
    };
    try p.checkSimpleTarget(argument);
    try p.advance();
    return p.node(argument.pos, .{ .update = .{ .prefix = false, .delta = delta, .argument = argument } });
}

fn parseLeftHandSide(p: *Parser) Error!*Node {
    const pos = p.lexer.token.start;
    var n = if (p.tag() == .kw_new) try p.parseNew() else try p.parsePrimary();
    if (isArrow(n)) return n;
    var in_chain = false;
    while (true) switch (p.tag()) {
        .dot => {
            try p.advance();
            n = try p.parseMemberName(n, pos, false);
        },
        .l_bracket => n = try p.parseIndex(n, pos, false),
        .l_paren => {
            const could_be_arrow = n.data == .identifier and !n.parens and std.mem.eql(u8, n.data.identifier, "async") and !p.lexer.token.newline_before and p.previous_end - n.pos == 5;
            const arguments = try p.parseArguments();
            if (could_be_arrow and p.tag() == .arrow and !p.lexer.token.newline_before) return p.parseArrow(pos, arguments, true);
            n = try p.node(pos, .{ .call = .{ .callee = n, .arguments = arguments, .optional = false } });
        },
        .question_dot => {
            in_chain = true;
            try p.advance();
            n = switch (p.tag()) {
                .l_paren => try p.node(pos, .{ .call = .{ .callee = n, .arguments = try p.parseArguments(), .optional = true } }),
                .l_bracket => try p.parseIndex(n, pos, true),
                .template => return p.fail("Invalid tagged template on optional chain"),
                else => try p.parseMemberName(n, pos, true),
            };
        },
        .template => {
            if (in_chain) return p.fail("Invalid tagged template on optional chain");
            n = try p.node(pos, .{ .tagged = .{ .tag = n, .quasi = try p.parseTemplate(true) } });
        },
        else => break,
    };
    return if (in_chain) p.node(pos, .{ .optional_chain = n }) else n;
}

fn parseMemberName(p: *Parser, object: *Node, pos: u32, optional: bool) Error!*Node {
    const t = p.lexer.token;
    if (t.tag == .private_name) {
        if (object.data == .super) return p.fail("Unexpected private field");
        try p.advance();
        return p.node(pos, .{ .private_member = .{ .object = object, .name = t.text, .optional = optional } });
    }
    if (t.tag != .identifier and !t.tag.isKeyword()) return p.unexpected();
    try p.advance();
    return p.node(pos, .{ .member = .{ .object = object, .name = t.text, .optional = optional } });
}

fn parseIndex(p: *Parser, object: *Node, pos: u32, optional: bool) Error!*Node {
    try p.expect(.l_bracket);
    const key = try p.parseExpression();
    try p.expect(.r_bracket);
    if (key.data == .string and !isArrayIndex(key.data.string))
        return p.node(pos, .{ .member = .{ .object = object, .name = key.data.string, .optional = optional } });
    return p.node(pos, .{ .index = .{ .object = object, .key = key, .optional = optional } });
}

fn isArrayIndex(name: []const u8) bool {
    return name.len > 0 and std.ascii.isDigit(name[0]);
}

fn parseArguments(p: *Parser) Error![]const *Node {
    try p.expect(.l_paren);
    const saved = p.no_in;
    p.no_in = false;
    defer p.no_in = saved;
    var list: std.ArrayList(*Node) = .empty;
    while (p.tag() != .r_paren) {
        const pos = p.lexer.token.start;
        const spread = try p.eat(.ellipsis);
        const value = try p.parseAssignment();
        try list.append(p.arena, if (spread) try p.node(pos, .{ .spread = value }) else value);
        if (p.tag() != .r_paren) try p.expect(.comma);
    }
    try p.advance();
    return list.items;
}

fn parseNew(p: *Parser) Error!*Node {
    const pos = p.lexer.token.start;
    try p.enter();
    defer p.leave();
    try p.advance();
    if (try p.eat(.dot)) {
        if (!try p.eatWord("target")) return p.unexpected();
        if (!p.context.new_target) return p.failAt(pos, "new.target expression is not allowed here");
        p.context.uses_this = true;
        p.context.uses_super = true;
        return p.node(pos, .new_target);
    }
    if (p.tag() == .kw_import) return p.unexpected();
    const start = p.lexer.token.start;
    var callee = if (p.tag() == .kw_new) try p.parseNew() else try p.parsePrimary();
    while (true) switch (p.tag()) {
        .dot => {
            try p.advance();
            callee = try p.parseMemberName(callee, start, false);
        },
        .l_bracket => callee = try p.parseIndex(callee, start, false),
        .template => callee = try p.node(start, .{ .tagged = .{ .tag = callee, .quasi = try p.parseTemplate(true) } }),
        .question_dot => return p.fail("Invalid optional chain from new expression"),
        else => break,
    };
    const arguments: []const *Node = if (p.tag() == .l_paren) try p.parseArguments() else &.{};
    return p.node(pos, .{ .new = .{ .callee = callee, .arguments = arguments } });
}

fn literal(p: *Parser, data: Node.Data) Error!*Node {
    const pos = p.lexer.token.start;
    try p.advance();
    return p.node(pos, data);
}

fn parsePrimary(p: *Parser) Error!*Node {
    const t = p.lexer.token;
    switch (t.tag) {
        .number => {
            if (t.legacy_octal and p.context.strict) return p.fail("Octal literals are not allowed in strict mode");
            return p.literal(.{ .number = t.number });
        },
        .string => {
            if (t.legacy_octal and p.context.strict) return p.fail("Octal escape sequences are not allowed in strict mode");
            return p.literal(.{ .string = t.text });
        },
        .bigint => return p.literal(.{ .bigint = t.text }),
        .kw_null => return p.literal(.null),
        .kw_true => return p.literal(.true),
        .kw_false => return p.literal(.false),
        .kw_this => {
            p.context.uses_this = true;
            return p.literal(.this);
        },
        .kw_super => {
            p.context.uses_this = true;
            p.context.uses_super = true;
            const n = try p.literal(.super);
            const allowed = switch (p.tag()) {
                .dot, .l_bracket => p.context.super_property,
                .l_paren => p.context.super_call,
                else => false,
            };
            if (!allowed) return p.failAt(t.start, "'super' keyword unexpected here");
            return n;
        },
        .template => return p.node(t.start, .{ .template = try p.parseTemplate(false) }),
        .slash, .slash_assign => {
            const r = try p.lexer.rescanRegExp();
            const flags = Pattern.Flags.parse(.{ .narrow = r.flags }) orelse return p.failAt(t.start, "Invalid regular expression flags");
            var diagnostics: Pattern.Diagnostics = .{};
            const wide = !isAscii(r.pattern);
            const units: @import("string.zig").String.Slice = if (wide) .{ .wide = std.unicode.wtf8ToWtf16LeAlloc(p.arena, r.pattern) catch return error.OutOfMemory } else .{ .narrow = r.pattern };
            _ = Pattern.compile(p.arena, p.arena, units, flags, &diagnostics) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidPattern => return p.failAt(t.start, try std.fmt.allocPrint(p.arena, "Invalid regular expression: /{s}/: {s}", .{ r.pattern, diagnostics.message })),
            };
            const n = try p.node(t.start, .{ .regexp = .{ .pattern = r.pattern, .flags = r.flags } });
            try p.advance();
            return n;
        },
        .l_bracket => return p.parseArray(),
        .l_brace => return p.parseObject(),
        .l_paren => return p.parseCover(),
        .kw_function => {
            const f = try p.parseFunction(true, false);
            return p.node(t.start, .{ .function = f });
        },
        .kw_class => return p.node(t.start, .{ .class = try p.parseClass(false) }),
        .kw_import => {
            try p.advance();
            if (try p.eat(.dot)) {
                if (!p.is_module or !try p.eatWord("meta")) return p.unexpected();
                return p.node(t.start, .import_meta);
            }
            const arguments = try p.parseArguments();
            if (arguments.len == 0 or arguments.len > 2) return p.unexpected();
            for (arguments) |a| if (a.data == .spread) return p.failAt(a.pos, "Unexpected token '...'");
            return p.node(t.start, .{ .import_call = arguments[0] });
        },
        .identifier => {
            if (p.isWord("async")) {
                const after = try p.peekToken();
                if (!after.newline_before) switch (after.tag) {
                    .kw_function => return p.node(t.start, .{ .function = try p.parseFunction(true, false) }),
                    .identifier => {
                        const saved = p.lexer;
                        const saved_end = p.previous_end;
                        try p.advance();
                        if ((try p.peekToken()).tag == .arrow) {
                            const parameter = try p.literal(.{ .identifier = p.lexer.token.text });
                            const list = try p.arena.dupe(*Node, &.{parameter});
                            return p.parseArrow(t.start, list, true);
                        }
                        p.lexer = saved;
                        p.previous_end = saved_end;
                    },
                    else => {},
                };
            }
            const name = try p.parseIdentifier();
            if (std.mem.eql(u8, name, "arguments")) p.context.uses_arguments = true;
            const n = try p.node(t.start, .{ .identifier = name });
            if (p.tag() == .arrow and !p.lexer.token.newline_before) return p.parseArrow(t.start, try p.arena.dupe(*Node, &.{n}), false);
            return n;
        },
        else => return p.unexpected(),
    }
}

fn parseTemplate(p: *Parser, tagged: bool) Error!ast.Template {
    var cooked: std.ArrayList(?[]const u8) = .empty;
    var raw: std.ArrayList([]const u8) = .empty;
    var expressions: std.ArrayList(*Node) = .empty;
    while (true) {
        const t = p.lexer.token;
        if (t.cooked == null and !tagged) return p.fail("Invalid escape sequence in template");
        try cooked.append(p.arena, t.cooked);
        try raw.append(p.arena, t.text);
        if (t.template_tail) break;
        try p.advance();
        try expressions.append(p.arena, try p.parseExpression());
        if (p.tag() != .r_brace) return p.unexpected();
        p.lexer.pos = p.lexer.token.start + 1;
        try p.lexer.scanTemplate();
    }
    try p.advance();
    return .{ .cooked = cooked.items, .raw = raw.items, .expressions = expressions.items };
}

fn parseArray(p: *Parser) Error!*Node {
    const pos = p.lexer.token.start;
    try p.advance();
    const saved = p.no_in;
    p.no_in = false;
    defer p.no_in = saved;
    var items: std.ArrayList(?*Node) = .empty;
    while (!try p.eat(.r_bracket)) {
        if (try p.eat(.comma)) {
            try items.append(p.arena, null);
            continue;
        }
        const at = p.lexer.token.start;
        const spread = try p.eat(.ellipsis);
        const value = try p.parseAssignment();
        try items.append(p.arena, if (spread) try p.node(at, .{ .spread = value }) else value);
        if (p.tag() != .r_bracket) {
            try p.expect(.comma);
            if (spread) items.items[items.items.len - 1].?.parens = true;
        }
    }
    return p.node(pos, .{ .array = items.items });
}

fn parsePropertyKey(p: *Parser) Error!ast.Key {
    const t = p.lexer.token;
    switch (t.tag) {
        .string => {
            try p.advance();
            return .{ .name = t.text };
        },
        .number => {
            try p.advance();
            return .{ .number = t.number };
        },
        .bigint => {
            try p.advance();
            return .{ .name = t.text };
        },
        .private_name => {
            try p.advance();
            return .{ .private = t.text };
        },
        .l_bracket => {
            try p.advance();
            const saved = p.no_in;
            p.no_in = false;
            defer p.no_in = saved;
            const key = try p.parseAssignment();
            try p.expect(.r_bracket);
            return .{ .computed = key };
        },
        else => {
            if (t.tag != .identifier and !t.tag.isKeyword()) return p.unexpected();
            try p.advance();
            return .{ .name = t.text };
        },
    }
}

const Modifiers = struct { is_async: bool = false, is_generator: bool = false, accessor: enum { none, get, set } = .none };

fn endsModifier(t: Tag) bool {
    return switch (t) {
        .comma, .colon, .l_paren, .r_brace, .assign, .semicolon, .eof => true,
        else => false,
    };
}

fn parseModifiers(p: *Parser) Error!Modifiers {
    var m: Modifiers = .{};
    if (p.isWord("async")) {
        const after = try p.peekToken();
        if (!after.newline_before and !endsModifier(after.tag)) {
            try p.advance();
            m.is_async = true;
        }
    } else if (p.isWord("get") or p.isWord("set")) {
        const after = try p.peekToken();
        if (!endsModifier(after.tag) and after.tag != .star) {
            m.accessor = if (p.isWord("get")) .get else .set;
            try p.advance();
        }
    }
    if (m.accessor == .none and try p.eat(.star)) m.is_generator = true;
    return m;
}

fn parseObject(p: *Parser) Error!*Node {
    const pos = p.lexer.token.start;
    try p.advance();
    const saved = p.no_in;
    p.no_in = false;
    defer p.no_in = saved;
    var list: std.ArrayList(ast.Property) = .empty;
    while (!try p.eat(.r_brace)) {
        const at = p.lexer.token.start;
        if (try p.eat(.ellipsis)) {
            try list.append(p.arena, .{ .kind = .spread, .key = .{ .name = "" }, .value = try p.parseAssignment() });
        } else {
            const modifiers = try p.parseModifiers();
            const allowed = p.identifierAllowed();
            const key = try p.parsePropertyKey();
            if (key == .private) return p.unexpected();
            if (modifiers.accessor != .none) {
                const f = try p.parseMethod(at, key, if (modifiers.accessor == .get) .getter else .setter, .{});
                try list.append(p.arena, .{ .kind = if (modifiers.accessor == .get) .get else .set, .key = key, .value = f });
            } else if (p.tag() == .l_paren or modifiers.is_async or modifiers.is_generator) {
                try list.append(p.arena, .{ .kind = .method, .key = key, .value = try p.parseMethod(at, key, .method, modifiers) });
            } else if (try p.eat(.colon)) {
                try list.append(p.arena, .{ .kind = .value, .key = key, .value = try p.parseAssignment() });
            } else {
                if (!allowed or key != .name) return p.unexpected();
                if (std.mem.eql(u8, key.name, "arguments")) p.context.uses_arguments = true;
                const value = try p.node(at, .{ .identifier = key.name });
                if (try p.eat(.assign)) {
                    if (p.unresolved_default == null) p.unresolved_default = at;
                    try list.append(p.arena, .{ .kind = .shorthand_default, .key = key, .value = value, .default = try p.parseAssignment() });
                } else try list.append(p.arena, .{ .kind = .shorthand, .key = key, .value = value });
            }
        }
        if (p.tag() != .r_brace) try p.expect(.comma);
    }
    return p.node(pos, .{ .object = list.items });
}

fn parseCover(p: *Parser) Error!*Node {
    const pos = p.lexer.token.start;
    try p.advance();
    const saved = p.no_in;
    p.no_in = false;
    var list: std.ArrayList(*Node) = .empty;
    var only_arrow = p.tag() == .r_paren;
    while (p.tag() != .r_paren) {
        const at = p.lexer.token.start;
        if (try p.eat(.ellipsis)) {
            only_arrow = true;
            try list.append(p.arena, try p.node(at, .{ .spread = try p.parseBindingTarget() }));
            if (p.tag() != .r_paren) return p.unexpected();
            break;
        }
        try list.append(p.arena, try p.parseAssignment());
        if (p.tag() == .r_paren) break;
        try p.expect(.comma);
        if (p.tag() == .r_paren) only_arrow = true;
    }
    p.no_in = saved;
    try p.expect(.r_paren);
    if (p.tag() == .arrow and !p.lexer.token.newline_before) return p.parseArrow(pos, list.items, false);
    if (only_arrow) return p.unexpected();
    if (list.items.len > 1) {
        const n = try p.node(pos, .{ .sequence = list.items });
        n.parens = true;
        return n;
    }
    list.items[0].parens = true;
    return list.items[0];
}

const FunctionState = struct { context: *Context, scope: *Scope, no_in: bool };

fn pushFunction(p: *Parser, context: *Context, scope: *Scope) FunctionState {
    const saved: FunctionState = .{ .context = p.context, .scope = p.scope, .no_in = p.no_in };
    context.strict = context.strict or p.context.strict;
    if (context.is_arrow) {
        context.super_property = p.context.super_property;
        context.super_call = p.context.super_call;
        context.new_target = p.context.new_target;
        context.is_static_block = p.context.is_static_block;
    } else context.new_target = true;
    p.context = context;
    p.scope = scope;
    p.no_in = false;
    return saved;
}

fn popFunction(p: *Parser, saved: FunctionState) void {
    const inner = p.context;
    p.context = saved.context;
    p.scope = saved.scope;
    p.no_in = saved.no_in;
    if (inner.is_arrow) {
        p.context.uses_arguments = p.context.uses_arguments or inner.uses_arguments;
        p.context.uses_this = p.context.uses_this or inner.uses_this;
        p.context.uses_super = p.context.uses_super or inner.uses_super;
    }
}

fn setParameters(p: *Parser, f: *ast.Function, parameters: []const *Node) Error!void {
    f.parameters = parameters;
    var counting = true;
    for (parameters) |parameter| {
        if (parameter.data != .identifier) f.simple_parameters = false;
        if (parameter.data == .default or parameter.data == .spread) counting = false;
        if (counting) f.length += 1;
    }
    const strict_names = !f.simple_parameters or f.kind != .normal or p.context.strict;
    for (parameters) |parameter| try p.declareParameter(if (parameter.data == .spread) parameter.data.spread else parameter, strict_names);
}

fn declareParameter(p: *Parser, target: *const Node, unique: bool) Error!void {
    switch (target.data) {
        .identifier => |name| {
            if ((p.context.is_async and std.mem.eql(u8, name, "await")) or (p.context.is_generator and std.mem.eql(u8, name, "yield")) or p.isRestricted(name)) return p.failAt(target.pos, "Unexpected parameter name");
            const entry = try p.scope.lexicals.getOrPut(p.arena, name);
            if (entry.found_existing) p.context.duplicate_parameter = target.pos;
            if (entry.found_existing and unique) return p.failAt(target.pos, "Duplicate parameter name not allowed in this context");
            entry.value_ptr.* = .{ .name = name, .kind = .parameter };
        },
        .array_pattern => |a| {
            for (a.items) |item| if (item) |i| try p.declareParameter(i, unique);
            if (a.rest) |r| try p.declareParameter(r, unique);
        },
        .object_pattern => |o| {
            for (o.properties) |property| try p.declareParameter(property.target, unique);
            if (o.rest) |r| try p.declareParameter(r, unique);
        },
        .default => |d| try p.declareParameter(d.target, unique),
        else => return p.failAt(target.pos, "Invalid parameter"),
    }
}

fn parseArrow(p: *Parser, pos: u32, cover: []const *Node, is_async: bool) Error!*Node {
    p.resolveDefaults(pos);
    if (p.last_suspend) |at| if (at >= pos) return p.failAt(at, "Yield or await expression not allowed in formal parameters");
    const f = try p.arena.create(ast.Function);
    f.* = .{ .kind = .arrow, .is_async = is_async, .is_expression = true, .start = pos };
    const parameters = try p.arena.alloc(*Node, cover.len);
    for (cover, parameters, 0..) |from, *to, i| {
        if (from.data == .spread) {
            if (i + 1 != cover.len) return p.failAt(from.pos, "Rest parameter must be last formal parameter");
            to.* = try p.node(from.pos, .{ .spread = try p.toPattern(from.data.spread, true) });
        } else to.* = try p.toPattern(from, true);
    }
    const saved_no_in = p.no_in;
    var context: Context = .{ .is_arrow = true, .is_async = is_async, .can_return = true };
    var scope: Scope = .{ .is_function = true, .parent = p.scope };
    const saved = p.pushFunction(&context, &scope);
    try p.setParameters(f, parameters);
    if (p.tag() != .arrow) return p.unexpected();
    try p.advance();
    if (p.tag() == .l_brace) {
        try p.parseFunctionBody(f);
        p.popFunction(saved);
        f.end = p.lexer.token.end;
        try p.advance();
    } else {
        p.no_in = saved_no_in;
        const body = try p.arena.alloc(*Node, 1);
        body[0] = try p.parseAssignment();
        f.expression_body = true;
        f.body = .{ .body = body };
        f.end = p.previous_end;
        f.strict = context.strict;
        f.uses_arguments = context.uses_arguments;
        f.uses_this = context.uses_this;
        f.uses_super = context.uses_super;
        p.popFunction(saved);
    }
    return p.node(pos, .{ .function = f });
}

fn parseFunctionBody(p: *Parser, f: *ast.Function) Error!void {
    if (p.tag() != .l_brace) return p.unexpected();
    const was_strict = p.context.strict;
    try p.advance();
    const body = try p.parseBody(.r_brace);
    if (p.context.strict and !was_strict) {
        if (p.context.duplicate_parameter) |at| return p.failAt(at, "Duplicate parameter name not allowed in this context");
        if (f.kind == .normal and p.isRestricted(f.name)) return p.failAt(f.start, "Unexpected eval or arguments in strict mode");
        for (p.scope.lexicals.values()) |l| if (l.kind == .parameter and (p.isRestricted(l.name) or isStrictReserved(l.name)))
            return p.failAt(f.start, "Unexpected strict mode reserved word");
        if (f.kind == .normal and isStrictReserved(f.name)) return p.failAt(f.start, "Unexpected strict mode reserved word");
    }
    if (p.context.directive and !f.simple_parameters) return p.failAt(f.start, "Illegal 'use strict' directive in function with non-simple parameter list");
    var lexicals: std.ArrayList(ast.Lexical) = .empty;
    for (p.scope.lexicals.values()) |l| if (l.kind != .parameter) try lexicals.append(p.arena, l);
    f.body = .{ .body = body, .lexicals = lexicals.items, .functions = p.scope.functions.items };
    f.variables = p.context.variables.keys();
    f.strict = p.context.strict;
    f.uses_arguments = p.context.uses_arguments;
    f.uses_this = p.context.uses_this;
    f.uses_super = p.context.uses_super;
}

fn parseFunctionRest(p: *Parser, f: *ast.Function) Error!void {
    try p.enter();
    defer p.leave();
    var context: Context = .{
        .is_async = f.is_async,
        .is_generator = f.is_generator,
        .super_property = f.kind != .normal,
        .super_call = f.kind == .derived_constructor,
        .can_return = true,
        .in_parameters = true,
    };
    var scope: Scope = .{ .is_function = true, .parent = p.scope };
    const saved = p.pushFunction(&context, &scope);
    try p.expect(.l_paren);
    var parameters: std.ArrayList(*Node) = .empty;
    while (p.tag() != .r_paren) {
        const at = p.lexer.token.start;
        if (try p.eat(.ellipsis)) {
            try parameters.append(p.arena, try p.node(at, .{ .spread = try p.parseBindingTarget() }));
            break;
        }
        try parameters.append(p.arena, try p.parseBindingElement());
        if (p.tag() != .r_paren) try p.expect(.comma);
    }
    try p.expect(.r_paren);
    context.in_parameters = false;
    try p.setParameters(f, parameters.items);
    try p.parseFunctionBody(f);
    p.popFunction(saved);
    f.end = p.lexer.token.end;
    try p.advance();
}

fn parseFunction(p: *Parser, is_expression: bool, default_export: bool) Error!*ast.Function {
    const f = try p.arena.create(ast.Function);
    f.* = .{ .start = p.lexer.token.start, .is_expression = is_expression };
    f.is_async = try p.eatWord("async");
    try p.expect(.kw_function);
    f.is_generator = try p.eat(.star);
    if (p.tag() == .identifier) {
        if (is_expression and ((f.is_generator and p.isWord("yield")) or (f.is_async and p.isWord("await")))) return p.unexpected();
        const at = p.lexer.token.start;
        f.name = try p.parseIdentifier();
        if (p.isRestricted(f.name)) return p.failAt(at, "Unexpected eval or arguments in strict mode");
    } else if (default_export) {
        f.name = "default";
    } else if (!is_expression) return p.unexpected();
    try p.parseFunctionRest(f);
    return f;
}

fn parseMethod(p: *Parser, start: u32, key: ast.Key, kind: @FieldType(ast.Function, "kind"), modifiers: Modifiers) Error!*Node {
    const f = try p.arena.create(ast.Function);
    f.* = .{
        .start = start,
        .kind = kind,
        .is_expression = true,
        .is_async = modifiers.is_async,
        .is_generator = modifiers.is_generator,
        .name = switch (key) {
            .name => |name| name,
            .private => |name| try std.fmt.allocPrint(p.arena, "#{s}", .{name}),
            else => "",
        },
    };
    try p.parseFunctionRest(f);
    if (kind == .getter and f.parameters.len != 0) return p.failAt(start, "Getter must not have any formal parameters");
    if (kind == .setter and f.parameters.len != 1) return p.failAt(start, "Setter must have exactly one formal parameter");
    return p.node(start, .{ .function = f });
}

const PrivateKind = struct { accessor: @FieldType(Modifiers, "accessor"), static: bool, complete: bool = false };

fn isAscii(text: []const u8) bool {
    for (text) |c| if (c >= 0x80) return false;
    return true;
}

fn isStrictReserved(name: []const u8) bool {
    for ([_][]const u8{ "let", "static", "implements", "interface", "package", "private", "protected", "public", "yield" }) |r| if (std.mem.eql(u8, r, name)) return true;
    return false;
}

fn parseClass(p: *Parser, is_declaration: bool) Error!*ast.Class {
    const start = p.lexer.token.start;
    try p.advance();
    const was_strict = p.context.strict;
    p.context.strict = true;
    defer p.context.strict = was_strict;
    const class = try p.arena.create(ast.Class);
    var name: ?[]const u8 = null;
    if (p.tag() == .identifier) name = try p.parseIdentifier() else if (is_declaration) return p.unexpected();
    const parent = if (try p.eat(.kw_extends)) try p.parseLeftHandSide() else null;
    try p.expect(.l_brace);
    var constructor: ?*ast.Function = null;
    var members: std.ArrayList(ast.Class.Member) = .empty;
    var privates: std.StringHashMapUnmanaged(PrivateKind) = .empty;
    while (!try p.eat(.r_brace)) {
        if (try p.eat(.semicolon)) continue;
        var at = p.lexer.token.start;
        var static = false;
        if (p.isWord("static")) {
            const after = try p.peekToken();
            if (after.tag == .l_brace) {
                try p.advance();
                const f = try p.arena.create(ast.Function);
                f.* = .{ .start = at, .kind = .method, .is_expression = true };
                var context: Context = .{ .super_property = true, .is_static_block = true };
                var scope: Scope = .{ .is_function = true, .parent = p.scope };
                const saved = p.pushFunction(&context, &scope);
                try p.parseFunctionBody(f);
                p.popFunction(saved);
                f.end = p.lexer.token.end;
                try p.advance();
                try members.append(p.arena, .{ .kind = .static_block, .static = true, .key = .{ .name = "" }, .value = try p.node(at, .{ .function = f }) });
                continue;
            }
            if (!endsModifier(after.tag)) {
                static = true;
                try p.advance();
                at = p.lexer.token.start;
            }
        }
        const modifiers = try p.parseModifiers();
        const key = try p.parsePropertyKey();
        const is_field = modifiers.accessor == .none and p.tag() != .l_paren and !modifiers.is_async and !modifiers.is_generator;
        switch (key) {
            .private => |private| {
                if (std.mem.eql(u8, private, "constructor")) return p.failAt(at, "Classes may not have a private field named '#constructor'");
                const entry = try privates.getOrPut(p.arena, private);
                const kind: PrivateKind = .{ .accessor = modifiers.accessor, .static = static };
                if (entry.found_existing) {
                    const old = entry.value_ptr.*;
                    if (kind.accessor == .none or old.accessor == .none or old.static != static or old.accessor == kind.accessor or old.complete)
                        return p.failAt(at, try std.fmt.allocPrint(p.arena, "Identifier '#{s}' has already been declared", .{private}));
                    entry.value_ptr.complete = true;
                } else entry.value_ptr.* = kind;
            },
            .name => |text| {
                if (static and std.mem.eql(u8, text, "prototype")) return p.failAt(at, "Classes may not have a static property named 'prototype'");
                if (std.mem.eql(u8, text, "constructor")) {
                    if (is_field) return p.failAt(at, "Classes may not have a field named 'constructor'");
                    if (!static and modifiers.accessor != .none) return p.failAt(at, "Class constructor may not be an accessor");
                }
            },
            else => {},
        }
        if (modifiers.accessor != .none) {
            const getter = modifiers.accessor == .get;
            const f = try p.parseMethod(at, key, if (getter) .getter else .setter, .{});
            try members.append(p.arena, .{ .kind = if (getter) .get else .set, .static = static, .key = key, .value = f });
        } else if (p.tag() == .l_paren or modifiers.is_async or modifiers.is_generator) {
            if (!static and key == .name and std.mem.eql(u8, key.name, "constructor")) {
                if (constructor != null) return p.failAt(at, "A class may only have one constructor");
                if (modifiers.is_async or modifiers.is_generator) return p.failAt(at, "Class constructor may not be async or a generator");
                const f = try p.parseMethod(at, key, if (parent != null) .derived_constructor else .constructor, .{});
                constructor = f.data.function;
            } else try members.append(p.arena, .{ .kind = .method, .static = static, .key = key, .value = try p.parseMethod(at, key, .method, modifiers) });
        } else {
            var value: ?*Node = null;
            if (try p.eat(.assign)) {
                var context: Context = .{ .super_property = true };
                var scope: Scope = .{ .is_function = true, .parent = p.scope };
                const saved = p.pushFunction(&context, &scope);
                value = try p.parseAssignment();
                p.popFunction(saved);
                if (context.uses_arguments) return p.failAt(at, "'arguments' is not allowed in class field initializer");
            }
            try p.semicolon();
            try members.append(p.arena, .{ .kind = .field, .static = static, .key = key, .value = value });
        }
    }
    class.* = .{ .name = name, .parent = parent, .constructor = constructor, .members = members.items, .start = start, .end = p.previous_end };
    return class;
}

fn parseModuleRequest(p: *Parser) Error!u32 {
    if (p.tag() != .string) return p.unexpected();
    const specifier = p.lexer.token.text;
    try p.advance();
    if (p.tag() == .kw_with or (p.isWord("assert") and !p.lexer.token.newline_before)) {
        try p.advance();
        _ = try p.parseObject();
    }
    for (p.requests.items, 0..) |r, i| if (std.mem.eql(u8, r, specifier)) return @intCast(i);
    try p.requests.append(p.arena, specifier);
    return @intCast(p.requests.items.len - 1);
}

fn parseModuleName(p: *Parser) Error![]const u8 {
    const t = p.lexer.token;
    if (t.tag != .identifier and t.tag != .string and !t.tag.isKeyword()) return p.unexpected();
    try p.advance();
    return t.text;
}

fn parseImport(p: *Parser) Error!*Node {
    const pos = p.lexer.token.start;
    if (!p.is_module) return p.fail("Cannot use import statement outside a module");
    try p.advance();
    if (p.tag() == .string) {
        _ = try p.parseModuleRequest();
        try p.semicolon();
        return p.node(pos, .empty);
    }
    const Item = struct { name: ast.Name, local: []const u8 };
    var items: std.ArrayList(Item) = .empty;
    var more = true;
    if (p.tag() == .identifier) {
        try items.append(p.arena, .{ .name = .{ .named = "default" }, .local = try p.parseIdentifier() });
        more = try p.eat(.comma);
    }
    if (more) if (try p.eat(.star)) {
        if (!try p.eatWord("as")) return p.unexpected();
        try items.append(p.arena, .{ .name = .namespace, .local = try p.parseIdentifier() });
    } else {
        try p.expect(.l_brace);
        while (!try p.eat(.r_brace)) {
            const allowed = p.identifierAllowed();
            const name = try p.parseModuleName();
            var local = name;
            if (try p.eatWord("as")) local = try p.parseIdentifier() else if (!allowed) return p.unexpected();
            try items.append(p.arena, .{ .name = .{ .named = name }, .local = local });
            if (p.tag() != .r_brace) try p.expect(.comma);
        }
    };
    if (!try p.eatWord("from")) return p.unexpected();
    const module = try p.parseModuleRequest();
    try p.semicolon();
    for (items.items) |item| {
        try p.declareLexical(item.local, .const_, pos);
        try p.imports.append(p.arena, .{ .module = module, .name = item.name, .local = item.local });
    }
    return p.node(pos, .empty);
}

fn exportPattern(p: *Parser, target: *const Node) Error!void {
    switch (target.data) {
        .identifier => |name| try p.exports.append(p.arena, .{ .local = .{ .name = name, .local = name } }),
        .array_pattern => |a| {
            for (a.items) |item| if (item) |i| try p.exportPattern(i);
            if (a.rest) |r| try p.exportPattern(r);
        },
        .object_pattern => |o| {
            for (o.properties) |property| try p.exportPattern(property.target);
            if (o.rest) |r| try p.exportPattern(r);
        },
        .default => |d| try p.exportPattern(d.target),
        else => {},
    }
}

fn parseExport(p: *Parser) Error!*Node {
    const pos = p.lexer.token.start;
    if (!p.is_module or p.scope.parent != null) return p.unexpected();
    try p.advance();
    if (try p.eat(.star)) {
        const as = if (try p.eatWord("as")) try p.parseModuleName() else null;
        if (!try p.eatWord("from")) return p.unexpected();
        const module = try p.parseModuleRequest();
        try p.semicolon();
        try p.exports.append(p.arena, if (as) |name| .{ .from = .{ .module = module, .name = .namespace, .as = name } } else .{ .all = module });
        return p.node(pos, .empty);
    }
    if (try p.eat(.l_brace)) {
        const Item = struct { name: []const u8, as: []const u8 };
        var items: std.ArrayList(Item) = .empty;
        while (!try p.eat(.r_brace)) {
            const name = try p.parseModuleName();
            const as = if (try p.eatWord("as")) try p.parseModuleName() else name;
            try items.append(p.arena, .{ .name = name, .as = as });
            if (p.tag() != .r_brace) try p.expect(.comma);
        }
        const module: ?u32 = if (try p.eatWord("from")) try p.parseModuleRequest() else null;
        try p.semicolon();
        for (items.items) |item| try p.exports.append(p.arena, if (module) |m|
            .{ .from = .{ .module = m, .name = .{ .named = item.name }, .as = item.as } }
        else
            .{ .local = .{ .name = item.as, .local = item.name } });
        return p.node(pos, .empty);
    }
    if (try p.eat(.kw_default)) {
        var local: []const u8 = "*default*";
        var result: *Node = undefined;
        const is_async_function = p.isWord("async") and blk: {
            const after = try p.peekToken();
            break :blk after.tag == .kw_function and !after.newline_before;
        };
        if (p.tag() == .kw_function or is_async_function) {
            result = try p.parseFunctionDeclaration(true);
            local = result.data.function_declaration.function.name;
        } else if (p.tag() == .kw_class) {
            const at = p.lexer.token.start;
            const class = try p.parseClass(false);
            if (class.name) |name| {
                local = name;
                try p.declareLexical(name, .class, at);
                result = try p.node(at, .{ .class_declaration = class });
            } else {
                try p.declareLexical(local, .let, at);
                result = try p.node(at, .{ .export_default = try p.node(at, .{ .class = class }) });
            }
        } else {
            try p.declareLexical(local, .let, pos);
            result = try p.node(pos, .{ .export_default = try p.parseAssignment() });
            try p.semicolon();
        }
        try p.exports.append(p.arena, .{ .local = .{ .name = "default", .local = local } });
        return result;
    }
    const declaration = try p.parseStatementListItem();
    switch (declaration.data) {
        .variables => |v| for (v.declarators) |d| try p.exportPattern(d.target),
        .function_declaration => |d| try p.exports.append(p.arena, .{ .local = .{ .name = d.function.name, .local = d.function.name } }),
        .class_declaration => |c| try p.exports.append(p.arena, .{ .local = .{ .name = c.name.?, .local = c.name.? } }),
        else => return p.failAt(pos, "Unexpected token 'export'"),
    }
    return declaration;
}

fn expectParses(source: []const u8, options: Options) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var p: Parser = .init(arena.allocator(), source);
    _ = p.parseProgram(options) catch |err| {
        std.debug.print("{s}\n{s} at {d}\n", .{ source, p.message, p.position });
        return err;
    };
}

fn expectRejects(source: []const u8, options: Options) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var p: Parser = .init(arena.allocator(), source);
    try std.testing.expectError(error.SyntaxError, p.parseProgram(options));
}

test "valid programs" {
    const sources = [_][]const u8{
        "a = b\n++c",
        "x = () => {}\n(foo)",
        "x = () => {}\n/re/.test(y)",
        "var f = async (a, {b = 1, c: [d]}, ...e) => { await a }, g = async x => x, async = 1; async(2)",
        "for (var i = 0, n = ('a' in b) ? 1 : 2; i < n; i++);",
        "for (const [k, v] of m) k; for (x.y in o); for (let in o); for (let of = 0; of < 1; of++);",
        "`a${`b${c}`}d` + tag`\\u` + `}`",
        "a?.b?.[c]?.(d); a?1:.5; a?.5:1",
        "class A extends (B, C) { #x = 1; static #y; get; set; static; async; static async *m() { yield* this.#x } static { var q } has(o) { return #x in o } get z() { return 1 } 'constructor'() {} }",
        "({a, b: {c}, ...d} = e); [a, , b = 1, ...c.d] = e; ({ get: 1, set, async, get a() {}, async *b() {}, [c]: 1, 1: 2, if: 3 })",
        "l: for (;;) { break l } if (a) function f() {} else ; do x(); while (0) y()",
        "a ? (b, c) : d => e; a ? (b) : c; 0x10 + 1_000 + .5e3 + 0b11 + 017 + 10n",
        "function* g() { yield; const x = yield a, y = yield* b; yield\nz } var yield = 1; function f() { new.target }",
        "a\n/b/g; +{}/1; x = a / b / c; [/[/]/]; <!-- html comment\n--> another\n",
        "if (a) { let x } else { let x } switch (a) { case 1: let y; default: } try { } catch { } finally { }",
        "new a.b(c).d; new new X(); new (f())(); new a; (-x) ** 2; for (!a; b;); for (-1 === a ? b : c++; ;);",
        "with (a) b; var let_ = 1; \\u0061bc = 'a\\\nb\\x41\\u{1F600}'",
    };
    for (sources) |s| try expectParses(s, .{});
    try expectParses("import a, {b as c, default as d} from 'x'; import * as n from 'y'; export {a as default, c}; export * from 'z'; export const [e, {f}] = await g; export function h() {} import.meta.url; import('q')", .{ .module = true });
    try expectParses("export default function () {}", .{ .module = true });
}

test "invalid programs" {
    const sources = [_][]const u8{
        "let a; let a",             "a b",        "({a = 1})", "(a, b) = c", "1 = 2", "for (const x;;);", "-x ** 2",                                       "a ?? b || c",
        "'use strict'; with (a) b", "return_: {", "`${a",      "/a",         "(a, )", "() + 1",           "class A { constructor() {} constructor() {} }", "let x; var x",
        "import a from 'b'",
    };
    for (sources) |s| try expectRejects(s, .{});
}
