//! Sockets, names of hosts and locks of files on Windows. The standard library talks to the drivers behind
//! these directly, in ways that Wine does not understand. It also panics when asked to change permissions.

const std = @import("std");
const windows = std.os.windows;
const ws2_32 = windows.ws2_32;
const Io = std.Io;
const net = Io.net;
const Handle = windows.HANDLE;
const Wake = @import("win32.zig").Wake;

pub fn wrap(io: Io) Io {
    std.debug.assert(io.vtable == base);
    return .{ .userdata = io.userdata, .vtable = &vtable };
}

/// Only for its table of functions
var unused: Io.Threaded = undefined;
const base: *const Io.VTable = unused.io().vtable;
const vtable: Io.VTable = blk: {
    var v = base.*;
    v.operate = operate;
    v.dirCreateFile = createFile;
    v.dirSetPermissions = setPermissions;
    v.netListenIp = listen;
    v.netAccept = accept;
    v.netConnectIp = connect;
    v.netClose = close;
    v.netShutdown = shutdown;
    v.netLookup = lookup;
    // These would get sockets that they cannot use.
    v.netWriteFile = Io.failing.vtable.netWriteFile;
    v.netBindIp = Io.failing.vtable.netBindIp;
    v.netSocketCreatePair = Io.failing.vtable.netSocketCreatePair;
    break :blk v;
};

fn baseOf(userdata: ?*anyopaque) Io {
    return .{ .userdata = userdata, .vtable = base };
}

/// Canceling cannot interrupt Winsock, so that waiting has to look for it this often.
const patience_ms = 50;

const Condition = enum { readable, writable, connected };

fn wait(io: Io, socket: Handle, condition: Condition) (Io.Cancelable || error{Failed})!void {
    while (true) {
        try io.checkCancel();
        var reading: SocketSet = .{ .count = @intFromBool(condition == .readable), .sockets = @splat(socket) };
        var writing: SocketSet = .{ .count = @intFromBool(condition != .readable), .sockets = @splat(socket) };
        // Failing to connect only shows here.
        var failing: SocketSet = .{ .count = @intFromBool(condition == .connected), .sockets = @splat(socket) };
        const n = select(0, &reading, &writing, &failing, &.{ .sec = 0, .usec = patience_ms * 1000 });
        if (n < 0) return error.Failed;
        if (n == 0) continue;
        if (failing.count > 0) return error.Failed;
        return;
    }
}

/// What the last call says went wrong. The operations report different subsets of these.
const Failure = enum { again, reset, timeout, refused, host_unreachable, network_unreachable, network_down, resources, too_many, unconnected, in_use, unavailable, denied, family, other };

fn failureOf(code: c_int) Failure {
    return switch (code) {
        10035 => .again,
        10052, 10053, 10054 => .reset,
        10060 => .timeout,
        10061 => .refused,
        10064, 10065 => .host_unreachable,
        10051 => .network_unreachable,
        10050 => .network_down,
        10055 => .resources,
        10024 => .too_many,
        10057, 10058 => .unconnected,
        10048 => .in_use,
        10049 => .unavailable,
        10013 => .denied,
        10047 => .family,
        else => .other,
    };
}

fn start() error{NetworkDown}!void {
    // It counts how often it is called, and does nothing after the first time.
    var details: [512]u8 align(8) = undefined;
    if (WSAStartup(0x0202, &details) != 0) return error.NetworkDown;
}

fn open(family: c_int) error{ NetworkDown, SystemResources, ProcessFdQuotaExceeded, AddressFamilyUnsupported, Unexpected }!Handle {
    try start();
    const overlapped_not_inherited = 0x81;
    const socket = WSASocketW(family, ws2_32.SOCK.STREAM, ws2_32.IPPROTO.TCP, null, 0, overlapped_not_inherited);
    if (socket == windows.INVALID_HANDLE_VALUE) return switch (failureOf(WSAGetLastError())) {
        .network_down => error.NetworkDown,
        .resources => error.SystemResources,
        .too_many => error.ProcessFdQuotaExceeded,
        .family => error.AddressFamilyUnsupported,
        else => error.Unexpected,
    };
    prepare(socket);
    return socket;
}

fn prepare(socket: Handle) void {
    const nonblocking: c_int = @bitCast(@as(u32, 0x8004667E));
    _ = ioctlsocket(socket, nonblocking, &@as(u32, 1));
}

pub fn sendAtOnce(socket: Handle) void {
    _ = setsockopt(socket, ws2_32.IPPROTO.TCP, ws2_32.TCP.NODELAY, &@as(c_int, 1), @sizeOf(c_int));
}

const Address = Io.Threaded.PosixAddress;
const toNative = Io.Threaded.addressToPosix;
const fromNative = Io.Threaded.addressFromPosix;

fn localAddress(socket: Handle) error{Unexpected}!net.IpAddress {
    var address: Address = undefined;
    var size: ws2_32.socklen_t = @sizeOf(Address);
    if (getsockname(socket, &address.any, &size) != 0) return error.Unexpected;
    return fromNative(&address);
}

fn listen(_: ?*anyopaque, address: *const net.IpAddress, options: net.IpAddress.ListenOptions) net.IpAddress.ListenError!net.Socket {
    if (options.mode != .stream) return error.SocketModeUnsupported;
    var native: Address = undefined;
    const native_size = toNative(address, &native);
    const socket = try open(native.any.family);
    errdefer _ = closesocket(socket);
    if (options.reuse_address) _ = setsockopt(socket, ws2_32.SOL.SOCKET, ws2_32.SO.REUSEADDR, &@as(c_int, 1), @sizeOf(c_int));
    if (bind(socket, &native.any, native_size) != 0 or listenOn(socket, options.kernel_backlog) != 0) return switch (failureOf(WSAGetLastError())) {
        .in_use => error.AddressInUse,
        .unavailable => error.AddressUnavailable,
        .denied => error.AccessDenied,
        .network_down => error.NetworkDown,
        .resources => error.SystemResources,
        else => error.Unexpected,
    };
    return .{ .handle = socket, .address = try localAddress(socket) };
}

fn accept(userdata: ?*anyopaque, server: Handle, _: net.Server.AcceptOptions) net.Server.AcceptError!net.Socket {
    const io = baseOf(userdata);
    while (true) {
        wait(io, server, .readable) catch |err| switch (err) {
            error.Canceled => |e| return e,
            error.Failed => return error.SocketNotListening,
        };
        var address: Address = undefined;
        var size: ws2_32.socklen_t = @sizeOf(Address);
        const socket = acceptFrom(server, &address.any, &size);
        if (socket == windows.INVALID_HANDLE_VALUE) switch (failureOf(WSAGetLastError())) {
            .again => continue,
            .reset => return error.ConnectionAborted,
            .network_down => return error.NetworkDown,
            .resources => return error.SystemResources,
            .too_many => return error.ProcessFdQuotaExceeded,
            else => return error.SocketNotListening,
        };
        prepare(socket);
        return .{ .handle = socket, .address = fromNative(&address) };
    }
}

fn connect(userdata: ?*anyopaque, address: *const net.IpAddress, options: net.IpAddress.ConnectOptions) net.IpAddress.ConnectError!net.Socket {
    if (options.mode != .stream) return error.SocketModeUnsupported;
    if (options.timeout != .none) return error.OptionUnsupported;
    var native: Address = undefined;
    const native_size = toNative(address, &native);
    const socket = try open(native.any.family);
    errdefer _ = closesocket(socket);
    var code: c_int = 0;
    if (connectTo(socket, &native.any, native_size) != 0) code = WSAGetLastError();
    if (failureOf(code) == .again) {
        code = 0;
        wait(baseOf(userdata), socket, .connected) catch |err| switch (err) {
            error.Canceled => |e| return e,
            error.Failed => {
                var size: c_int = @sizeOf(c_int);
                if (getsockopt(socket, ws2_32.SOL.SOCKET, ws2_32.SO.ERROR, &code, &size) != 0 or code == 0) return error.Unexpected;
            },
        };
    }
    if (code != 0) return switch (failureOf(code)) {
        .refused => error.ConnectionRefused,
        .reset => error.ConnectionResetByPeer,
        .timeout => error.Timeout,
        .host_unreachable => error.HostUnreachable,
        .network_unreachable => error.NetworkUnreachable,
        .unavailable => error.AddressUnavailable,
        .denied => error.AccessDenied,
        .network_down => error.NetworkDown,
        .resources => error.SystemResources,
        else => error.Unexpected,
    };
    return .{ .handle = socket, .address = try localAddress(socket) };
}

fn close(_: ?*anyopaque, sockets: []const net.Socket) void {
    for (sockets) |s| _ = closesocket(s.handle);
}

fn shutdown(_: ?*anyopaque, socket: Handle, how: net.ShutdownHow) net.ShutdownError!void {
    if (shutdownPart(socket, switch (how) {
        .recv => 0,
        .send => 1,
        .both => 2,
    }) == 0) return;
    return switch (failureOf(WSAGetLastError())) {
        .reset => error.ConnectionResetByPeer,
        .unconnected => error.SocketUnconnected,
        .network_down => error.NetworkDown,
        else => error.Unexpected,
    };
}

fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
    const io = baseOf(userdata);
    return switch (operation) {
        .net_read => |o| .{ .net_read = if (read(io, o.socket_handle, o.data)) |n| .{ .data_len = n } else |err| switch (err) {
            error.Canceled => |e| return e,
            else => |e| e,
        } },
        .net_write => |o| .{ .net_write = write(io, o) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => |e| e,
        } },
        else => base.operate(userdata, operation),
    };
}

const Bytes = extern struct { len: u32, start: [*]const u8 };

const Parts = struct {
    all: [8]Bytes = undefined,
    count: u32 = 0,

    fn add(p: *Parts, bytes: []const u8) void {
        if (bytes.len == 0 or p.isFull()) return;
        p.all[p.count] = .{ .len = @intCast(@min(bytes.len, std.math.maxInt(i32))), .start = bytes.ptr };
        p.count += 1;
    }

    /// Whether there is no room to add what comes after bytes that were cut off.
    fn isFull(p: *const Parts) bool {
        return p.count == p.all.len or (p.count > 0 and p.all[p.count - 1].len == std.math.maxInt(i32));
    }
};

fn read(io: Io, socket: Handle, data: [][]u8) (Io.Operation.NetRead.Error || Io.Cancelable)!usize {
    var parts: Parts = .{};
    for (data) |d| parts.add(d);
    if (parts.count == 0) return 0;
    while (true) {
        try io.checkCancel();
        var n: u32 = 0;
        var flags: u32 = 0;
        if (WSARecv(socket, &parts.all, parts.count, &n, &flags, null, null) == 0) return n;
        switch (failureOf(WSAGetLastError())) {
            .again => {},
            .reset => return error.ConnectionResetByPeer,
            .timeout => return error.ConnectionTimedOut,
            // Like other systems do after a shutdown
            .unconnected => return 0,
            .network_down => return error.NetworkDown,
            .resources => return error.SystemResources,
            else => return error.Unexpected,
        }
        wait(io, socket, .readable) catch |err| switch (err) {
            error.Canceled => |e| return e,
            error.Failed => return error.Unexpected,
        };
    }
}

fn write(io: Io, o: Io.Operation.NetWrite) (Io.Operation.NetWrite.Error || Io.Cancelable)!usize {
    var parts: Parts = .{};
    parts.add(o.header);
    for (o.data[0 .. o.data.len - 1]) |d| parts.add(d);
    for (0..@min(o.splat, parts.all.len)) |_| parts.add(o.data[o.data.len - 1]);
    if (parts.count == 0) return 0;
    while (true) {
        try io.checkCancel();
        var n: u32 = 0;
        if (WSASend(o.socket_handle, &parts.all, parts.count, &n, 0, null, null) == 0) return n;
        switch (failureOf(WSAGetLastError())) {
            .again => {},
            .reset => return error.ConnectionResetByPeer,
            .unconnected => return error.SocketUnconnected,
            .host_unreachable => return error.HostUnreachable,
            .network_unreachable => return error.NetworkUnreachable,
            .network_down => return error.NetworkDown,
            .resources => return error.SystemResources,
            else => return error.Unexpected,
        }
        wait(io, o.socket_handle, .writable) catch |err| switch (err) {
            error.Canceled => |e| return e,
            error.Failed => return error.Unexpected,
        };
    }
}

fn lookup(userdata: ?*anyopaque, host: net.HostName, resolved: *Io.Queue(net.HostName.LookupResult), options: net.HostName.LookupOptions) net.HostName.LookupError!void {
    const io = baseOf(userdata);
    defer resolved.close(io);
    try start();

    const bare = std.mem.trimEnd(u8, host.bytes, ".");
    // These always mean this computer, but servers for names may not know it.
    const name = if (std.ascii.endsWithIgnoreCase(bare, ".localhost")) "localhost" else host.bytes;
    var wide: [net.HostName.max_len + 1]u16 = undefined;
    const len = std.unicode.wtf8ToWtf16Le(&wide, name) catch return error.UnknownHostName;
    wide[len] = 0;
    const hints: AddressInfo = .{
        .family = if (options.family) |f| switch (f) {
            .ip4 => ws2_32.AF.INET,
            .ip6 => ws2_32.AF.INET6,
        } else 0,
        .kind = ws2_32.SOCK.STREAM,
    };
    const done: Wake = try .init();
    defer done.deinit();
    var overlapped: Overlapped = .{ .event = done.event };
    var request: ?Handle = null;
    var list: ?*AddressInfo = null;
    defer if (list) |l| FreeAddrInfoExW(l);
    const in_dns = 12;
    var code = GetAddrInfoExW(wide[0..len :0], null, in_dns, null, &hints, &list, null, &overlapped, null, &request);
    const pending = 997;
    if (code == pending) {
        while (!done.wait(patience_ms)) io.checkCancel() catch |err| {
            _ = GetAddrInfoExCancel(&request);
            // Until then it writes to our variables.
            _ = done.wait(null);
            return err;
        };
        code = GetAddrInfoExOverlappedResult(&overlapped);
    }
    switch (code) {
        0 => {},
        11001, 11004 => return error.UnknownHostName,
        11002, 11003 => return error.NameServerFailure,
        10050 => return error.NetworkDown,
        8, 10055 => return error.SystemResources,
        else => return error.Unexpected,
    }

    var count: usize = 0;
    var next = list;
    while (next) |info| : (next = info.next) {
        const native: *align(4) const Address = @ptrCast(@alignCast(info.address orelse continue));
        if (native.any.family != ws2_32.AF.INET and native.any.family != ws2_32.AF.INET6) continue;
        var address = fromNative(native);
        address.setPort(options.port);
        resolved.putOne(io, .{ .address = address }) catch |err| switch (err) {
            error.Canceled => |e| return e,
            error.Closed => unreachable,
        };
        count += 1;
    }
    if (count == 0) return error.NoAddressReturned;
    if (options.canonical_name_buffer) |buffer| {
        @memcpy(buffer[0..host.bytes.len], host.bytes);
        resolved.putOne(io, .{ .canonical_name = .{ .bytes = buffer[0..host.bytes.len] } }) catch |err| switch (err) {
            error.Canceled => |e| return e,
            error.Closed => unreachable,
        };
    }
}

/// Closing the file unlocks it.
fn createFile(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: Io.Dir.CreateFileOptions) Io.File.OpenError!Io.File {
    var unlocked = options;
    unlocked.lock = .none;
    const file = try base.dirCreateFile(userdata, dir, path, unlocked);
    if (options.lock == .none) return file;
    const io = baseOf(userdata);
    errdefer file.close(io);
    const at_once = 1;
    const exclusive = 2;
    const flags: u32 = at_once | @as(u32, if (options.lock == .exclusive) exclusive else 0);
    while (true) {
        var overlapped: Overlapped = .{};
        if (LockFileEx(file.handle, flags, 0, std.math.maxInt(u32), std.math.maxInt(u32), &overlapped) != 0) return file;
        switch (windows.GetLastError()) {
            .LOCK_VIOLATION, .IO_PENDING => if (options.lock_nonblocking) return error.WouldBlock,
            else => return error.Unexpected,
        }
        try io.sleep(.fromMilliseconds(10), .awake);
    }
}

fn setPermissions(_: ?*anyopaque, _: Io.Dir, _: Io.Dir.Permissions) Io.Dir.SetPermissionsError!void {
    return error.PermissionDenied;
}

const SocketSet = extern struct { count: u32, sockets: [1]Handle };
const Overlapped = extern struct { internal: usize = 0, internal_high: usize = 0, offset: u32 = 0, offset_high: u32 = 0, event: ?Handle = null };
const AddressInfo = extern struct {
    flags: c_int = 0,
    family: c_int = 0,
    kind: c_int = 0,
    protocol: c_int = 0,
    size: usize = 0,
    canonical_name: ?[*:0]u16 = null,
    address: ?*ws2_32.sockaddr = null,
    blob: ?*anyopaque = null,
    blob_size: usize = 0,
    provider: ?*anyopaque = null,
    next: ?*AddressInfo = null,
};

const listenOn = @extern(*const fn (Handle, c_int) callconv(.winapi) c_int, .{ .name = "listen", .library_name = "ws2_32" });
const acceptFrom = @extern(*const fn (Handle, *ws2_32.sockaddr, *ws2_32.socklen_t) callconv(.winapi) Handle, .{ .name = "accept", .library_name = "ws2_32" });
const connectTo = @extern(*const fn (Handle, *const ws2_32.sockaddr, ws2_32.socklen_t) callconv(.winapi) c_int, .{ .name = "connect", .library_name = "ws2_32" });
const shutdownPart = @extern(*const fn (Handle, c_int) callconv(.winapi) c_int, .{ .name = "shutdown", .library_name = "ws2_32" });
extern "ws2_32" fn WSAStartup(version: u16, details: *align(8) [512]u8) callconv(.winapi) c_int;
extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
extern "ws2_32" fn WSASocketW(family: c_int, kind: c_int, protocol: c_int, info: ?*anyopaque, group: u32, flags: u32) callconv(.winapi) Handle;
extern "ws2_32" fn WSARecv(socket: Handle, parts: [*]const Bytes, count: u32, received: *u32, flags: *u32, overlapped: ?*Overlapped, routine: ?*anyopaque) callconv(.winapi) c_int;
extern "ws2_32" fn WSASend(socket: Handle, parts: [*]const Bytes, count: u32, sent: *u32, flags: u32, overlapped: ?*Overlapped, routine: ?*anyopaque) callconv(.winapi) c_int;
extern "ws2_32" fn closesocket(socket: Handle) callconv(.winapi) c_int;
extern "ws2_32" fn bind(socket: Handle, address: *const ws2_32.sockaddr, size: ws2_32.socklen_t) callconv(.winapi) c_int;
extern "ws2_32" fn getsockname(socket: Handle, address: *ws2_32.sockaddr, size: *ws2_32.socklen_t) callconv(.winapi) c_int;
extern "ws2_32" fn getsockopt(socket: Handle, level: c_int, option: c_int, value: *c_int, size: *c_int) callconv(.winapi) c_int;
extern "ws2_32" fn setsockopt(socket: Handle, level: c_int, option: c_int, value: *const c_int, size: c_int) callconv(.winapi) c_int;
extern "ws2_32" fn ioctlsocket(socket: Handle, command: c_int, value: *const u32) callconv(.winapi) c_int;
extern "ws2_32" fn select(ignored: c_int, reading: *SocketSet, writing: *SocketSet, failing: *SocketSet, timeout: *const ws2_32.timeval) callconv(.winapi) c_int;
extern "ws2_32" fn GetAddrInfoExW(name: [*:0]const u16, service: ?[*:0]const u16, space: u32, provider: ?*anyopaque, hints: *const AddressInfo, result: *?*AddressInfo, timeout: ?*anyopaque, overlapped: *Overlapped, routine: ?*anyopaque, request: *?Handle) callconv(.winapi) c_int;
extern "ws2_32" fn GetAddrInfoExOverlappedResult(overlapped: *Overlapped) callconv(.winapi) c_int;
extern "ws2_32" fn GetAddrInfoExCancel(request: *?Handle) callconv(.winapi) c_int;
extern "ws2_32" fn FreeAddrInfoExW(list: *AddressInfo) callconv(.winapi) void;
extern "kernel32" fn LockFileEx(file: Handle, flags: u32, reserved: u32, size_low: u32, size_high: u32, overlapped: *Overlapped) callconv(.winapi) c_int;
