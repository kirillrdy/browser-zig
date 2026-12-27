const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const max_bytes = 16 << 20;
const max_count = 4096;

pub fn Inbox(Event: type) type {
    return struct {
        gpa: Allocator,
        io: Io,
        wake: ?std.posix.fd_t,
        mutex: Io.Mutex = .init,
        drained: Io.Condition = .init,
        events: std.ArrayList(Event) = .empty,
        bytes: usize = 0,
        is_abandoned: bool = false,
        done: std.atomic.Value(bool) = .init(false),

        const Self = @This();

        pub fn deinit(b: *Self) void {
            for (b.events.items) |*x| x.deinit(b.gpa);
            b.events.deinit(b.gpa);
        }

        pub fn push(b: *Self, event: Event) (Allocator.Error || Io.Cancelable)!void {
            var owned = event;
            errdefer owned.deinit(b.gpa);
            {
                try b.mutex.lock(b.io);
                defer b.mutex.unlock(b.io);
                while (!b.is_abandoned and b.events.items.len > 0 and (b.bytes + owned.size() > max_bytes or b.events.items.len >= max_count)) try b.drained.wait(b.io, &b.mutex);
                if (b.is_abandoned) {
                    owned.deinit(b.gpa);
                    return;
                }
                try b.events.append(b.gpa, owned);
                b.bytes += owned.size();
            }
            b.notify();
        }

        pub fn take(b: *Self) std.ArrayList(Event) {
            b.mutex.lockUncancelable(b.io);
            defer b.mutex.unlock(b.io);
            const all = b.events;
            b.events = .empty;
            b.bytes = 0;
            b.drained.broadcast(b.io);
            return all;
        }

        pub fn abandon(b: *Self) void {
            b.mutex.lockUncancelable(b.io);
            defer b.mutex.unlock(b.io);
            b.is_abandoned = true;
            b.drained.broadcast(b.io);
        }

        pub fn hasEvents(b: *Self) bool {
            b.mutex.lockUncancelable(b.io);
            defer b.mutex.unlock(b.io);
            return b.events.items.len > 0;
        }

        pub fn finish(b: *Self) void {
            b.done.store(true, .release);
            b.notify();
        }

        pub fn notify(b: *Self) void {
            if (b.wake) |fd| _ = std.os.linux.write(fd, std.mem.asBytes(&@as(u64, 1)), 8);
        }
    };
}
