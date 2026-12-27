const std = @import("std");
const Allocator = std.mem.Allocator;
const Ask = @import("Ask.zig");
const Message = @import("Message.zig");

pub const Mail = union(enum) {
    none,
    from_page: Message,
    from_worker: struct { id: u32, message: Message },
    failed: struct { id: u32, text: ?[]const u8, url: []const u8 },
    ended: u32,
    port: u32,
    broadcast: struct { origin: []const u8, name: []const u8, message: Message },
    ask: *Ask,
    answer: *Ask,
    saved: struct { ticket: u32, ok: bool },
    cleared: struct { origin: []const u8, storage: bool },
    lock: struct { page: u32, id: u32 },
    upgrade: struct { page: u32, area: []const u8, old: f64, new: ?f64 },
    freed: struct { page: u32, area: []const u8 },

    pub fn weight(m: *const Mail) usize {
        return switch (m.*) {
            .from_page => |*x| x.weight(),
            .from_worker => |*x| x.message.weight(),
            .broadcast => |*x| x.message.weight() + x.origin.len + x.name.len,
            else => 0,
        };
    }

    pub fn deinit(m: *Mail, gpa: Allocator) void {
        switch (m.*) {
            .from_page => |*x| x.deinit(gpa),
            .from_worker => |*x| x.message.deinit(gpa),
            .failed => |x| {
                if (x.text) |t| gpa.free(t);
                gpa.free(x.url);
            },
            .broadcast => |*x| {
                gpa.free(x.origin);
                gpa.free(x.name);
                x.message.deinit(gpa);
            },
            .ask => |x| x.decline(),
            .answer => |x| x.destroy(),
            .cleared => |x| gpa.free(x.origin),
            .upgrade => |x| gpa.free(x.area),
            .freed => |x| gpa.free(x.area),
            .none, .ended, .port, .saved, .lock => {},
        }
    }
};
