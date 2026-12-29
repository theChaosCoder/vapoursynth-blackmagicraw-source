//! Minimal blocking sync primitives on top of the platform's native APIs.
//!
//! Zig 0.16 moved std's blocking primitives into the std.Io interface; this
//! core runs inside host plugin worker threads where no Io context exists,
//! so we go straight to pthreads (Linux/macOS) and SRWLOCK/CONDITION_VARIABLE
//! (Windows) — the same primitives the SDK's own dispatch shim uses.

const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;

const win = if (is_windows) struct {
    pub const SRWLOCK = usize; // SRWLOCK_INIT == 0
    pub const CONDITION_VARIABLE = usize; // CONDITION_VARIABLE_INIT == 0
    pub extern "kernel32" fn AcquireSRWLockExclusive(*SRWLOCK) callconv(.winapi) void;
    pub extern "kernel32" fn ReleaseSRWLockExclusive(*SRWLOCK) callconv(.winapi) void;
    pub extern "kernel32" fn SleepConditionVariableSRW(*CONDITION_VARIABLE, *SRWLOCK, u32, u32) callconv(.winapi) i32;
    pub extern "kernel32" fn WakeConditionVariable(*CONDITION_VARIABLE) callconv(.winapi) void;
    pub extern "kernel32" fn WakeAllConditionVariable(*CONDITION_VARIABLE) callconv(.winapi) void;
} else struct {};

pub const Mutex = struct {
    impl: Impl = init_impl,

    const Impl = if (is_windows) win.SRWLOCK else std.c.pthread_mutex_t;
    const init_impl: Impl = if (is_windows) 0 else .{};

    pub fn lock(self: *Mutex) void {
        if (is_windows) {
            win.AcquireSRWLockExclusive(&self.impl);
        } else {
            _ = std.c.pthread_mutex_lock(&self.impl);
        }
    }

    pub fn unlock(self: *Mutex) void {
        if (is_windows) {
            win.ReleaseSRWLockExclusive(&self.impl);
        } else {
            _ = std.c.pthread_mutex_unlock(&self.impl);
        }
    }
};

/// One-shot event: a waiter blocks until `set` is called (possibly from a
/// foreign, non-Zig thread — the SDK's decoder workers).
pub const Event = struct {
    mutex: Mutex = .{},
    cond: Cond = cond_init,
    flag: bool = false,

    const Cond = if (is_windows) win.CONDITION_VARIABLE else std.c.pthread_cond_t;
    const cond_init: Cond = if (is_windows) 0 else .{};

    pub fn set(self: *Event) void {
        self.mutex.lock();
        self.flag = true;
        if (is_windows) {
            win.WakeAllConditionVariable(&self.cond);
        } else {
            _ = std.c.pthread_cond_broadcast(&self.cond);
        }
        self.mutex.unlock();
    }

    pub fn wait(self: *Event) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (!self.flag) {
            if (is_windows) {
                _ = win.SleepConditionVariableSRW(&self.cond, &self.mutex.impl, 0xFFFFFFFF, 0);
            } else {
                _ = std.c.pthread_cond_wait(&self.cond, &self.mutex.impl);
            }
        }
    }
};

/// Counting semaphore. `acquire(n)` takes all `n` permits at once. Waiters are
/// served in order, so small requests cannot hold up a large one forever.
pub const Semaphore = struct {
    mutex: Mutex = .{},
    cond: Event.Cond = Event.cond_init,
    permits: usize,
    next_ticket: usize = 0,
    serving: usize = 0,

    pub fn acquire(self: *Semaphore, n: usize) void {
        if (n == 0) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        const ticket = self.next_ticket;
        self.next_ticket +%= 1;
        while (ticket != self.serving or self.permits < n) {
            if (is_windows) {
                _ = win.SleepConditionVariableSRW(&self.cond, &self.mutex.impl, 0xFFFFFFFF, 0);
            } else {
                _ = std.c.pthread_cond_wait(&self.cond, &self.mutex.impl);
            }
        }
        self.permits -= n;
        self.serving +%= 1;
        if (self.permits > 0) self.wakeAll();
    }

    pub fn release(self: *Semaphore, n: usize) void {
        if (n == 0) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        self.permits += n;
        self.wakeAll();
    }

    /// All, because only one of the waiters is next.
    fn wakeAll(self: *Semaphore) void {
        if (is_windows) {
            win.WakeAllConditionVariable(&self.cond);
        } else {
            _ = std.c.pthread_cond_broadcast(&self.cond);
        }
    }
};

test "semaphore never hands out more permits than it has" {
    const Shared = struct {
        sem: Semaphore = .{ .permits = 3 },
        active: std.atomic.Value(usize) = .init(0),
        peak: std.atomic.Value(usize) = .init(0),

        fn run(self: *@This(), n: usize) void {
            for (0..200) |_| {
                self.sem.acquire(n);
                defer self.sem.release(n);
                _ = self.peak.fetchMax(self.active.fetchAdd(n, .seq_cst) + n, .seq_cst);
                std.Thread.yield() catch {};
                _ = self.active.fetchSub(n, .seq_cst);
            }
        }
    };
    var shared: Shared = .{};
    var threads: [6]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Shared.run, .{ &shared, 1 + i % 2 });
    for (threads) |t| t.join();
    try std.testing.expect(shared.peak.raw <= 3);
    try std.testing.expectEqual(@as(usize, 3), shared.sem.permits);
}

test "semaphore serves waiters in order" {
    const Shared = struct {
        sem: Semaphore = .{ .permits = 1 },
        order: [2]usize = undefined,
        served: usize = 0,

        fn run(self: *@This(), n: usize) void {
            self.sem.acquire(n);
            self.order[self.served] = n;
            self.served += 1;
            self.sem.release(n);
        }

        fn waitForTickets(self: *@This(), n: usize) void {
            while (true) {
                self.sem.mutex.lock();
                defer self.sem.mutex.unlock();
                if (self.sem.next_ticket == n) return;
                std.Thread.yield() catch {};
            }
        }
    };
    var shared: Shared = .{};
    const large = try std.Thread.spawn(.{}, Shared.run, .{ &shared, 2 });
    shared.waitForTickets(1);
    const small = try std.Thread.spawn(.{}, Shared.run, .{ &shared, 1 });
    shared.waitForTickets(2);
    // one permit is free, but the large request came first
    shared.sem.release(1);
    large.join();
    small.join();
    try std.testing.expectEqual([2]usize{ 2, 1 }, shared.order);
}

test "event set before wait" {
    var ev: Event = .{};
    ev.set();
    ev.wait(); // must not block
}

test "event cross-thread signaling" {
    var ev: Event = .{};
    const t = try std.Thread.spawn(.{}, struct {
        fn run(e: *Event) void {
            // give the waiter time to park before the set
            for (0..1000) |_| std.Thread.yield() catch {};
            e.set();
        }
    }.run, .{&ev});
    defer t.join();
    ev.wait();
}

test "mutex basic" {
    var m: Mutex = .{};
    m.lock();
    m.unlock();
}
