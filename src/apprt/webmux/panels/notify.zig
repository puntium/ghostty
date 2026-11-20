//! Desktop notifications: a program in a session asked for one (OSC 9 or
//! OSC 777; the host turns those into `notification` frames, see
//! terminal/remote.zig for which of them are shown).
//!
//! They go to org.freedesktop.Notifications directly rather than through
//! GNotification: GNOME Shell only accepts a GNotification from an
//! application with an installed desktop file, which a build run from the
//! checkout does not have.
//!
//! A click on one raises the window and shows the pane it came from
//! (`clicked`): the notification carries the `default` action, and the
//! server reports the click with `ActionInvoked`, preceded on Wayland by
//! `ActivationToken`, without which the compositor would not let the
//! window take focus.
//!
//! Like a link, a notification leaves the client, so it follows the URL
//! sink (url.zig): in `record` mode (a test run) nothing is sent. Either
//! way the most recent ones are kept for `notify-dump`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");

const dbus = @import("../chrome/dbus.zig");
const iface = @import("../iface.zig");
const Application = @import("../application.zig").Application;
const displayTitle = @import("../pane.zig").displayTitle;
const url = @import("url.zig");

const log = std.log.scoped(.webmux_panels);
const alloc = std.heap.c_allocator;

/// Where a click on a notification leads.
pub const Target = struct {
    /// The connection it came from, or null.
    conn: ?[]u8,
    /// The pane (for a terminal: its session id), or null.
    pane: ?[]u8,

    fn init(conn: ?[]const u8, pane: ?[]const u8) Allocator.Error!Target {
        const c = if (conn) |x| try alloc.dupe(u8, x) else null;
        errdefer if (c) |x| alloc.free(x);
        return .{ .conn = c, .pane = if (pane) |x| try alloc.dupe(u8, x) else null };
    }

    fn free(self: Target) void {
        if (self.conn) |c| alloc.free(c);
        if (self.pane) |p| alloc.free(p);
    }
};

pub const Shown = struct {
    target: Target,
    summary: [:0]u8,
    body: [:0]u8,
    /// Handed to the notification service (false: the sink recorded it).
    sent: bool,

    fn free(self: Shown) void {
        self.target.free();
        alloc.free(self.summary);
        alloc.free(self.body);
    }
};

/// The most recent notifications, oldest first.
pub var recent: std.ArrayList(Shown) = .empty;
const recent_max = 32;

pub fn clearRecent() void {
    for (recent.items) |s| s.free();
    recent.clearRetainingCapacity();
}

/// `iface.services.notify`.
pub fn service(conn_name: ?[]const u8, pane_id: ?[]const u8, title: []const u8, body: []const u8) void {
    show(conn_name, pane_id, title, body) catch log.warn("out of memory showing a notification; dropped", .{});
}

fn show(conn_name: ?[]const u8, pane_id: ?[]const u8, title: []const u8, body: []const u8) !void {
    // The text is whatever a program printed: one line each, control
    // characters made visible, as a pane title.
    const summary = try displayTitle(alloc, if (title.len > 0) title else conn_name orelse "webmux");
    errdefer alloc.free(summary);
    const text = try displayTitle(alloc, body);
    errdefer alloc.free(text);
    const target: Target = try .init(conn_name, pane_id);
    errdefer target.free();

    const sent = url.sink == .launch and send(summary, text, target);
    log.info("notification [{s}] {s}: {s}{s}", .{ conn_name orelse "-", summary, text, if (sent) "" else " (not sent)" });

    if (recent.items.len == recent_max) recent.orderedRemove(0).free();
    try recent.append(alloc, .{ .target = target, .summary = summary, .body = text, .sent = sent });
}

/// A click on a notification: the window comes to the front, showing the
/// connection with the pane focused and in view. `token` is the
/// compositor's permission to take focus, when the server gave one.
pub fn clicked(target: Target, token: ?[*:0]const u8) void {
    log.info("notification clicked [{s}] pane {s}", .{ target.conn orelse "-", target.pane orelse "-" });
    if (target.pane) |pane| iface.services.revealPane(target.conn, pane);
    const win = Application.default().activeWindow() orelse return;
    if (token) |t| win.as(gtk.Window).setStartupId(t);
    win.as(gtk.Window).present();
}

// ---------------------------------------------------------------------------
// org.freedesktop.Notifications

const service_name = "org.freedesktop.Notifications";
const service_path = "/org/freedesktop/Notifications";

/// Notifications on screen (as far as we know), by the server's id, for
/// the click. Bounded: the oldest are forgotten first.
const Live = struct { id: u32, target: Target };
var on_screen: std.ArrayList(Live) = .empty;
const on_screen_max = 64;

/// The focus token the server announced for a notification's click.
var token_id: u32 = 0;
var token_buf: [512:0]u8 = @splat(0);

var subscription: c_uint = 0;

fn send(summary: [:0]const u8, body: [:0]const u8, target: Target) bool {
    const bus = Application.default().as(gio.Application).getDbusConnection() orelse {
        log.warn("no session bus: notification not shown", .{});
        return false;
    };
    if (subscription == 0) subscription = bus.signalSubscribe(
        service_name,
        service_name,
        null, // ActionInvoked, ActivationToken, NotificationClosed
        service_path,
        null,
        .{},
        onSignal,
        null,
        null,
    );
    // The reply's id is what a click names; keep the target for it.
    const pending = alloc.create(Target) catch return false;
    pending.* = Target.init(target.conn, target.pane) catch {
        alloc.destroy(pending);
        return false;
    };
    // The body is markup to most notification servers.
    const escaped = glib.markupEscapeText(body.ptr, -1);
    defer glib.free(escaped);
    const hints = dbus.array("{sv}", &.{
        dbus.entry(dbus.str("desktop-entry"), dbus.variant(dbus.str(Application.application_id))),
    });
    const params = dbus.tuple(&.{
        dbus.str("webmux"), // app_name
        glib.Variant.newUint32(0), // replaces_id: none
        dbus.str(""), // app_icon
        dbus.str(summary.ptr),
        dbus.str(escaped),
        // `default` is the click on the notification itself.
        dbus.array("s", &.{ dbus.str("default"), dbus.str("Show") }),
        hints,
        glib.Variant.newInt32(-1), // expire_timeout: the server's default
    });
    bus.call(service_name, service_path, service_name, "Notify", params, dbus.vtype("(u)"), .{}, -1, null, onSent, pending);
    return true;
}

fn onSent(source: ?*gobject.Object, res: *gio.AsyncResult, ud: ?*anyopaque) callconv(.c) void {
    const pending: *Target = @ptrCast(@alignCast(ud.?));
    defer alloc.destroy(pending);
    const bus: *gio.DBusConnection = @ptrCast(source orelse return pending.free());
    var err: ?*glib.Error = null;
    const reply = bus.callFinish(res, &err) orelse {
        if (err) |e| {
            defer e.free();
            log.warn("the notification service refused a notification: {s}", .{e.f_message orelse "?"});
        }
        return pending.free();
    };
    defer reply.unref();
    const id = childU32(reply, 0) orelse return pending.free();
    if (on_screen.items.len == on_screen_max) on_screen.orderedRemove(0).target.free();
    on_screen.append(alloc, .{ .id = id, .target = pending.* }) catch pending.free();
}

fn onSignal(_: *gio.DBusConnection, _: ?[*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, signal: [*:0]const u8, params: *glib.Variant, _: ?*anyopaque) callconv(.c) void {
    const name = std.mem.span(signal);
    const id = childU32(params, 0) orelse return;
    if (std.mem.eql(u8, name, "ActivationToken")) {
        // Sent just before the ActionInvoked it belongs to.
        if (params.nChildren() < 2) return;
        const v = params.getChildValue(1);
        defer v.unref();
        if (v.isOfType(dbus.vtype("s")) == 0) return;
        const token = dbus.getStr(v);
        if (token.len >= token_buf.len) return;
        @memcpy(token_buf[0..token.len], token);
        token_buf[token.len] = 0;
        token_id = id;
    } else if (std.mem.eql(u8, name, "ActionInvoked")) {
        const i = indexOf(id) orelse return;
        clicked(on_screen.items[i].target, if (token_id == id and token_buf[0] != 0) &token_buf else null);
        token_buf[0] = 0;
    } else if (std.mem.eql(u8, name, "NotificationClosed")) {
        const i = indexOf(id) orelse return;
        on_screen.orderedRemove(i).target.free();
    }
}

fn indexOf(id: u32) ?usize {
    for (on_screen.items, 0..) |l, i| if (l.id == id) return i;
    return null;
}

fn childU32(tuple: *glib.Variant, i: usize) ?u32 {
    if (tuple.nChildren() <= i) return null;
    const v = tuple.getChildValue(i);
    defer v.unref();
    if (v.isOfType(dbus.vtype("u")) == 0) return null;
    return v.getUint32();
}
