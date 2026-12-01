//! When bytes last arrived from each host socket. Every `Conn` stamps its
//! socket path's slot on each successful read, so the connection
//! supervisor can tell a slow link (probes time out, sessions still
//! receive output) from a dead one (probes time out and nothing arrives).
//!
//! A fixed open-addressed table keyed by a hash of the path, lock-free:
//! reads happen on every session's reader thread. Slots are never
//! released (a process talks to a handful of sockets); once the table is
//! full further paths are simply not tracked and `sinceMs` reports null.
const std = @import("std");

const Slot = struct {
    key: std.atomic.Value(u64) = .init(0),
    last_ns: std.atomic.Value(i64) = .init(0),
};

var slots: [128]Slot = @splat(.{});

fn keyOf(path: []const u8) u64 {
    const h = std.hash.Wyhash.hash(0, path);
    return if (h == 0) 1 else h;
}

/// The slot for `path`, claimed on first use. Null when the table is full.
pub fn slot(path: []const u8) ?*std.atomic.Value(i64) {
    const k = keyOf(path);
    var i: usize = @intCast(k % slots.len);
    for (0..slots.len) |_| {
        const s = &slots[i];
        const cur = s.key.load(.acquire);
        if (cur == k) return &s.last_ns;
        if (cur == 0) {
            const lost = s.key.cmpxchgStrong(0, k, .acq_rel, .acquire);
            if (lost == null or lost.? == k) return &s.last_ns;
        }
        i = (i + 1) % slots.len;
    }
    return null;
}

fn find(path: []const u8) ?*Slot {
    const k = keyOf(path);
    var i: usize = @intCast(k % slots.len);
    for (0..slots.len) |_| {
        const s = &slots[i];
        const cur = s.key.load(.acquire);
        if (cur == k) return s;
        if (cur == 0) return null;
        i = (i + 1) % slots.len;
    }
    return null;
}

/// Milliseconds since bytes last arrived on any connection to `path`
/// (`now_ns` on the clock `Conn.now` reads). Null when nothing has ever
/// arrived, or the path is not tracked.
pub fn sinceMs(path: []const u8, now_ns: i64) ?u64 {
    const s = find(path) orelse return null;
    const last = s.last_ns.load(.monotonic);
    if (last == 0) return null;
    return @intCast(@divTrunc(@max(now_ns - last, 0), std.time.ns_per_ms));
}

test "activity: stamps are per path" {
    const testing = std.testing;
    try testing.expectEqual(@as(?u64, null), sinceMs("/activity-test/a", 5_000_000));
    const a = slot("/activity-test/a").?;
    try testing.expectEqual(@as(?u64, null), sinceMs("/activity-test/a", 5_000_000));
    a.store(2_000_000, .monotonic);
    try testing.expectEqual(@as(?u64, 3), sinceMs("/activity-test/a", 5_000_000));
    try testing.expectEqual(@as(?u64, null), sinceMs("/activity-test/b", 5_000_000));
    try testing.expectEqual(a, slot("/activity-test/a").?);
}
