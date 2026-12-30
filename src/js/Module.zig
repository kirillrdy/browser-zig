const std = @import("std");
const Allocator = std.mem.Allocator;
const Arena = @import("../Arena.zig");
const Heap = @import("Heap.zig");
const Vm = @import("Vm.zig");
const Error = Vm.Error;
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const Object = object.Object;
const bytecode = @import("bytecode.zig");
const Upvalue = bytecode.Upvalue;
const Realm = @import("Realm.zig");
const ast = @import("ast.zig");
const generators = @import("generator.zig");
const promises = @import("promise.zig");

const Module = @This();

arena: Arena,
url: []const u8,
realm: *Realm,
compiled: *Compiled,
dependencies: []?*Module = &.{},
cells: []*Upvalue = &.{},
callee: ?*Object = null,
generator: ?*generators.Generator = null,
namespace: ?*Object = null,
namespace_names: ?[]const []const u8 = null,
status: enum { unlinked, linking, linked, evaluating, evaluated } = .unlinked,
failure: ?Value = null,
completion: ?*Object = null,
pending: u32 = 0,
parents: std.ArrayList(*Module) = .empty,
settled: bool = false,
host: ?*anyopaque = null,

/// What the text of a module turns into, which every page that loads the same text can share.
pub const Compiled = struct {
    arena: Arena,
    source: *bytecode.Source,
    code: ?*bytecode.Code = null,
    requests: []const []const u8 = &.{},
    imports: []const ast.Import = &.{},
    exports: []const ast.Export = &.{},
    names: []const []const u8 = &.{},
    checked: []const bool = &.{},

    pub fn trace(c: *Compiled, h: *Heap) void {
        h.markCell(c.source);
        h.markOptional(c.code);
        h.countExternal(c.arena.queryCapacity());
    }

    pub fn finalize(c: *Compiled, _: Allocator) void {
        c.arena.deinit();
    }
};

pub fn trace(m: *Module, h: *Heap) void {
    h.markCell(m.realm);
    h.markCell(m.compiled);
    for (m.dependencies) |d| h.markOptional(d);
    for (m.cells) |c| h.markCell(c);
    h.markOptional(m.callee);
    h.markOptional(m.generator);
    h.markOptional(m.namespace);
    h.markOptional(m.completion);
    if (m.failure) |f| h.mark(f);
    for (m.parents.items) |p| h.markCell(p);
}

pub fn finalize(m: *Module, gpa: Allocator) void {
    m.parents.deinit(gpa);
    m.arena.deinit();
}

pub fn compile(vm: *Vm, text: []const u8, url: []const u8) Error!*Compiled {
    const source = try vm.newSource(text, url);
    var arena: Arena = .init(vm.gpa);
    defer arena.deinit();
    var parser: @import("Parser.zig") = .init(arena.allocator(), source.text);
    const program = parser.parseProgram(.{ .module = true }) catch |err| return vm.syntaxError(err, parser.message, source, parser.position);
    var compiler: @import("Compiler.zig") = .{ .arena = arena.allocator(), .heap = &vm.heap, .atoms = &vm.atoms, .source = source };
    const result = compiler.compileModule(program) catch |err| return vm.syntaxError(err, compiler.message, source, compiler.position);
    const compiled = try vm.heap.create(Compiled);
    compiled.* = .{ .arena = .init(vm.gpa), .source = source, .code = result.code };
    // The syntax tree is far larger than what linking needs of it.
    const a = compiled.arena.allocator();
    compiled.requests = try copyStrings(a, program.requests);
    const imports = try a.alloc(ast.Import, program.imports.len);
    for (imports, program.imports) |*to, i| to.* = .{ .module = i.module, .name = try copyName(a, i.name), .local = try a.dupe(u8, i.local) };
    compiled.imports = imports;
    const exports = try a.alloc(ast.Export, program.exports.len);
    for (exports, program.exports) |*to, e| to.* = switch (e) {
        .local => |l| .{ .local = .{ .name = try a.dupe(u8, l.name), .local = try a.dupe(u8, l.local) } },
        .from => |f| .{ .from = .{ .module = f.module, .name = try copyName(a, f.name), .as = try a.dupe(u8, f.as) } },
        .all => |module| .{ .all = module },
    };
    compiled.exports = exports;
    compiled.names = try copyStrings(a, result.names);
    compiled.checked = try a.dupe(bool, result.checked);
    return compiled;
}

fn copyStrings(a: Allocator, strings: []const []const u8) Allocator.Error![]const []const u8 {
    const copies = try a.alloc([]const u8, strings.len);
    for (copies, strings) |*to, s| to.* = try a.dupe(u8, s);
    return copies;
}

fn copyName(a: Allocator, name: ast.Name) Allocator.Error!ast.Name {
    return switch (name) {
        .named => |n| .{ .named = try a.dupe(u8, n) },
        .namespace => .namespace,
    };
}

pub fn create(vm: *Vm, compiled: *Compiled) Error!*Module {
    const m = try vm.heap.create(Module);
    m.* = .{ .arena = .init(vm.gpa), .url = compiled.source.url, .realm = vm.realm, .compiled = compiled };
    const dependencies = try m.arena.allocator().alloc(?*Module, compiled.requests.len);
    @memset(dependencies, null);
    m.dependencies = dependencies;
    return m;
}

const Resolution = union(enum) { cell: *Upvalue, namespace: *Module, ambiguous, missing };

fn indexOf(m: *const Module, name: []const u8) ?usize {
    for (m.compiled.names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
    return null;
}

fn importOf(m: *Module, local: []const u8) ?ast.Import {
    for (m.compiled.imports) |i| if (std.mem.eql(u8, i.local, local)) return i;
    return null;
}

const Link = struct { module: *const Module, name: []const u8, previous: ?*const Link };

/// What `name` of the module at `index` of the dependencies stands for.
fn resolveFrom(m: *Module, index: u32, name: ast.Name, chain: ?*const Link) Resolution {
    const from = m.dependencies[index].?;
    return switch (name) {
        .namespace => .{ .namespace = from },
        .named => |n| from.resolveExport(n, chain),
    };
}

fn resolveExport(m: *Module, name: []const u8, chain: ?*const Link) Resolution {
    var at = chain;
    while (at) |l| : (at = l.previous) if (l.module == m and std.mem.eql(u8, l.name, name)) return .missing;
    const link_here: Link = .{ .module = m, .name = name, .previous = chain };
    for (m.compiled.exports) |e| switch (e) {
        .local => |l| if (std.mem.eql(u8, l.name, name)) {
            if (m.importOf(l.local)) |i| return m.resolveFrom(i.module, i.name, &link_here);
            return if (m.indexOf(l.local)) |i| .{ .cell = m.cells[i] } else .missing;
        },
        .from => |f| if (std.mem.eql(u8, f.as, name)) return m.resolveFrom(f.module, f.name, &link_here),
        .all => {},
    };
    if (std.mem.eql(u8, name, "default")) return .missing;
    var found: Resolution = .missing;
    for (m.compiled.exports) |e| if (e == .all) {
        const r = m.dependencies[e.all].?.resolveExport(name, &link_here);
        if (r == .missing) continue;
        if (r == .ambiguous) return r;
        if (found == .cell and r == .cell and found.cell != r.cell) return .ambiguous;
        found = r;
    };
    return found;
}

fn collectNames(m: *Module, out: *std.StringArrayHashMapUnmanaged(void), a: Allocator, visited: *std.AutoArrayHashMapUnmanaged(*Module, void), is_root: bool) Error!void {
    if ((try visited.getOrPut(a, m)).found_existing) return;
    for (m.compiled.exports) |e| switch (e) {
        .local => |l| if (is_root or !std.mem.eql(u8, l.name, "default")) try out.put(a, l.name, {}),
        .from => |f| if (is_root or !std.mem.eql(u8, f.as, "default")) try out.put(a, f.as, {}),
        .all => |d| try m.dependencies[d].?.collectNames(out, a, visited, false),
    };
}

pub fn getNamespace(m: *Module, vm: *Vm) Error!*Object {
    if (m.namespace) |n| return n;
    const o = try vm.newObjectWith(null, .module_namespace);
    o.data = .{ .cell = m };
    o.extensible = false;
    m.namespace = o;
    const a = m.arena.allocator();
    var names: std.StringArrayHashMapUnmanaged(void) = .empty;
    var visited: std.AutoArrayHashMapUnmanaged(*Module, void) = .empty;
    try m.collectNames(&names, a, &visited, true);
    var kept: std.ArrayList([]const u8) = .empty;
    for (names.keys()) |n| switch (m.resolveExport(n, null)) {
        .cell, .namespace => try kept.append(a, n),
        else => {},
    };
    std.mem.sort([]const u8, kept.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    m.namespace_names = kept.items;
    try o.addProperty(&vm.heap, vm.wellKnown(.toStringTag), try vm.newString("Module"), .constant);
    return o;
}

pub fn namespaceGet(m: *Module, vm: *Vm, key: Value) Error!?Vm.Property {
    if (key.isSymbol()) {
        const o = m.namespace.?;
        const e = o.shape.find(key) orelse return null;
        return .{ .value = o.slot(e.slot).*, .flags = e.flags };
    }
    const text = try vm.utf8(vm.gpa, key);
    defer vm.gpa.free(text);
    for (m.namespace_names.?) |n| if (std.mem.eql(u8, n, text)) {
        const v: Value = switch (m.resolveExport(n, null)) {
            .cell => |c| c.location.*,
            .namespace => |x| .object(try x.getNamespace(vm)),
            else => return null,
        };
        if (v == .empty) return vm.throwError(.reference_error, "Cannot access '{s}' before initialization", .{n});
        return .{ .value = v, .flags = .{ .writable = true, .enumerable = true } };
    };
    return null;
}

pub fn namespaceKeys(m: *Module, vm: *Vm, list: *std.ArrayList(Value)) Error!void {
    for (m.namespace_names.?) |n| try list.append(vm.gpa, try vm.keyFrom(n));
    try list.append(vm.gpa, vm.wellKnown(.toStringTag));
}

pub fn link(m: *Module, vm: *Vm) Error!void {
    try m.createCells(vm);
    try m.bindImports(vm);
}

fn createCells(m: *Module, vm: *Vm) Error!void {
    if (m.status != .unlinked) return;
    m.status = .linking;
    const a = m.arena.allocator();
    const cells = try a.alloc(*Upvalue, m.compiled.names.len);
    for (cells, 0..) |*c, i| {
        const u = try vm.heap.create(Upvalue);
        u.* = .{ .location = undefined, .closed = if (m.compiled.checked[i]) .empty else .undefined };
        u.location = &u.closed;
        c.* = u;
        m.cells = cells[0 .. i + 1];
    }
    for (m.dependencies) |d| try d.?.createCells(vm);
}

fn bindImports(m: *Module, vm: *Vm) Error!void {
    if (m.status != .linking) return;
    m.status = .linked;
    for (m.dependencies) |d| try d.?.bindImports(vm);
    for (m.compiled.imports) |i| {
        const index = m.indexOf(i.local).?;
        switch (m.resolveFrom(i.module, i.name, null)) {
            .cell => |c| m.cells[index] = c,
            .namespace => |x| m.cells[index].closed = .object(try x.getNamespace(vm)),
            else => return vm.throwError(.syntax_error, "The requested module '{s}' does not provide an export named '{s}'", .{ m.compiled.requests[i.module], i.name.named }),
        }
    }
    const saved = vm.realm;
    vm.realm = m.realm;
    defer vm.realm = saved;
    const size = m.cells.len * @sizeOf(*Upvalue);
    const large = size > Heap.max_cell - @sizeOf(bytecode.Closure);
    const c = try vm.heap.createWithTail(bytecode.Closure, if (large) 0 else size);
    c.* = .{ .code = m.compiled.code.?, .realm = m.realm, .module = m, .external = if (large) m.cells.ptr else null, .upvalue_count = @intCast(m.cells.len) };
    if (!large) @memcpy(c.upvalues(), m.cells);
    m.callee = try vm.functionObject(c);
    m.generator = try generators.create(vm, m.callee.?, .undefined, &.{});
    m.generator.?.promise = try promises.new(vm);
    _ = try generators.continueFrame(vm, m.generator.?, .next, .undefined);
}

pub fn evaluate(m: *Module, vm: *Vm) Error!*Object {
    if (m.completion) |p| return p;
    m.completion = try promises.new(vm);
    promises.of(m.completion.?).handled = false;
    m.status = .evaluating;
    for (m.dependencies) |dependency| {
        const d = dependency.?;
        if (d.status == .linked) _ = try d.evaluate(vm);
        if (d.failure) |f| {
            try m.fail(vm, f);
            return m.completion.?;
        }
        if (!d.settled and d.status == .evaluated) {
            m.pending += 1;
            try d.parents.append(vm.gpa, m);
        }
    }
    m.status = .evaluated;
    if (m.pending == 0) try m.execute(vm);
    return m.completion.?;
}

fn execute(m: *Module, vm: *Vm) Error!void {
    const g = m.generator.?;
    const saved = vm.realm;
    vm.realm = m.realm;
    defer vm.realm = saved;
    try generators.stepAsync(vm, g, .next, .undefined);
    const p = promises.of(g.promise.?);
    p.handled = true;
    switch (p.state) {
        .fulfilled => try m.finish(vm),
        .rejected => try m.fail(vm, p.result),
        .pending => try promises.react(vm, g.promise.?, .{ .module = m }),
    }
}

pub fn evaluationSettled(m: *Module, vm: *Vm, ok: bool, v: Value) Error!void {
    if (ok) try m.finish(vm) else try m.fail(vm, v);
}

fn finish(m: *Module, vm: *Vm) Error!void {
    if (m.settled) return;
    m.settled = true;
    try promises.resolve(vm, m.completion.?, .undefined);
    for (m.parents.items) |p| {
        p.pending -= 1;
        if (p.pending == 0 and p.failure == null) try p.execute(vm);
    }
}

fn fail(m: *Module, vm: *Vm, reason: Value) Error!void {
    if (m.settled) return;
    m.settled = true;
    m.status = .evaluated;
    m.failure = reason;
    if (m.parents.items.len > 0) promises.of(m.completion.?).handled = true;
    try promises.reject(vm, m.completion.?, reason);
    for (m.parents.items) |p| try p.fail(vm, reason);
}

test "pages that share a compiled module do not share its state" {
    const js = @import("js.zig");
    const vm = try Vm.create(std.testing.allocator);
    defer vm.destroy();
    vm.enterNative();
    vm.jit.threshold = 10;
    var compiled: ?*Compiled = null;
    for ([_][]const u8{ "'a'", "'b'", "'c'" }, [_][]const u8{ "a100true", "b100true", "c100true" }) |name, wanted| {
        vm.realm = try js.newRealm(vm);
        const setup = try std.fmt.allocPrint(std.testing.allocator, "var who = {s}, seen = new Set", .{name});
        defer std.testing.allocator.free(setup);
        _ = try vm.evaluate(setup, "");
        if (compiled == null) compiled = try compile(vm,
            \\let count = 0; const tag = (t) => t;
            \\function step() { count++; seen.add(tag`x`); return who }
            \\for (let i = 0; i < 100; i++) step();
            \\globalThis.result = step() + (count - 1) + (seen.size === 1 && tag`y` instanceof Array);
        , "m.js");
        const m = try create(vm, compiled.?);
        try m.link(vm);
        _ = try m.evaluate(vm);
        vm.collect();
        const actual = try vm.utf8(std.testing.allocator, try vm.evaluate("result", ""));
        defer std.testing.allocator.free(actual);
        try std.testing.expectEqualStrings(wanted, actual);
    }
}
