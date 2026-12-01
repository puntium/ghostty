//! Downloads, as a browser's toolbar shows them (deviation 77): every
//! file-browser download of the app, newest first, with a button in the
//! header bar that carries a progress meter while anything is streaming
//! and opens a list of them. A row opens the saved file with its default
//! application; its side buttons show it in the file manager, cancel a
//! running download, or drop the row.
//!
//! The list is the app's, not a connection's: `iface.services.downloadBegin`
//! and `downloadEnd` (register.zig) feed it from any file browser. Finished
//! rows are kept in `$XDG_STATE_HOME/webmux-gtk/downloads.json`, so the
//! history survives a restart. Everything here runs on the main thread;
//! the one exception is an item's `received` counter, which the streaming
//! thread stores into.
const std = @import("std");
const gdk = @import("gdk");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");

const global = @import("../../../global.zig");
const iface = @import("../iface.zig");
const util = @import("../../../webmux/conn/util.zig");
const control = @import("../control.zig");
const hub = @import("hub.zig");

const log = std.log.scoped(.webmux_chrome);
const alloc = std.heap.c_allocator;

/// Finished rows kept (running ones are never dropped).
pub const max_items = 50;
const tick_ms = 150;

pub const State = enum { active, saved, failed, cancelled };

pub const Item = struct {
    id: u64,
    conn: []u8,
    name: []u8,
    dest: []u8,
    total: ?u64,
    received: std.atomic.Value(u64) = .init(0),
    state: State = .active,
    err: ?[]u8 = null,
    /// When it started (unix seconds).
    when: i64,
    cancel: ?iface.services.DownloadCancel = null,

    fn destroy(it: *Item) void {
        alloc.free(it.conn);
        alloc.free(it.name);
        alloc.free(it.dest);
        if (it.err) |e| alloc.free(e);
        alloc.destroy(it);
    }
};

/// Newest first.
var items: std.ArrayList(*Item) = .empty;
var next_id: u64 = 1;
var ui: ?*Ui = null;
var tick_source: c_uint = 0;
/// A download finished since the list was last open.
var unseen: bool = false;

// ---------------------------------------------------------------------------
// The model
// ---------------------------------------------------------------------------

pub fn begin(conn_name: []const u8, name: []const u8, dest: []const u8, total: ?u64, on_cancel: ?iface.services.DownloadCancel) iface.services.DownloadHandle {
    const it = alloc.create(Item) catch @panic("OOM");
    it.* = .{
        .id = next_id,
        .conn = alloc.dupe(u8, conn_name) catch @panic("OOM"),
        .name = alloc.dupe(u8, name) catch @panic("OOM"),
        .dest = alloc.dupe(u8, dest) catch @panic("OOM"),
        .total = total,
        .when = @divTrunc(glib.getRealTime(), std.time.us_per_s),
        .cancel = on_cancel,
    };
    next_id += 1;
    items.insert(alloc, 0, it) catch @panic("OOM");
    prune();
    changed();
    return .{ .id = it.id, .received = &it.received };
}

pub fn end(id: u64, outcome: iface.services.DownloadOutcome, err: ?[]const u8) void {
    const it = find(id) orelse return;
    if (it.state != .active) return;
    it.cancel = null;
    it.state = switch (outcome) {
        .saved => .saved,
        .failed => .failed,
        .cancelled => .cancelled,
    };
    if (err) |e| it.err = alloc.dupe(u8, e) catch null;
    if (outcome == .saved) {
        if (it.total == null) it.total = it.received.load(.monotonic);
        if (ui) |u| {
            if (u.popover.as(gtk.Widget).getVisible() == 0) unseen = true;
        } else unseen = true;
    }
    save();
    changed();
}

fn find(id: u64) ?*Item {
    for (items.items) |it| if (it.id == id) return it;
    return null;
}

/// Keep every running download and the newest `max_items` finished ones.
fn prune() void {
    var kept: usize = 0;
    var i: usize = 0;
    while (i < items.items.len) {
        const it = items.items[i];
        if (it.state == .active) {
            i += 1;
            continue;
        }
        kept += 1;
        if (kept > max_items) {
            _ = items.orderedRemove(i);
            it.destroy();
        } else i += 1;
    }
}

pub fn anyActive() bool {
    for (items.items) |it| if (it.state == .active) return true;
    return false;
}

/// How far the running downloads are, as one number: null when nothing is
/// running or a running download's size is unknown.
pub fn fraction() ?f64 {
    var got: u64 = 0;
    var want: u64 = 0;
    var n: usize = 0;
    for (items.items) |it| if (it.state == .active) {
        const total = it.total orelse return null;
        got += @min(it.received.load(.monotonic), total);
        want += total;
        n += 1;
    };
    if (n == 0) return null;
    if (want == 0) return 1;
    return @as(f64, @floatFromInt(got)) / @as(f64, @floatFromInt(want));
}

/// Cancel a running download: the file browser stops it and reports back
/// through `end`.
pub fn cancel(id: u64) bool {
    const it = find(id) orelse return false;
    const c = it.cancel orelse return false;
    c.func(c.ctx);
    return true;
}

/// Drop a finished row (the file stays).
pub fn remove(id: u64) bool {
    for (items.items, 0..) |it, i| if (it.id == id) {
        if (it.state == .active) return false;
        _ = items.orderedRemove(i);
        it.destroy();
        save();
        changed();
        return true;
    };
    return false;
}

/// Drop every finished row.
pub fn clear() void {
    var i: usize = 0;
    while (i < items.items.len) {
        const it = items.items[i];
        if (it.state == .active) {
            i += 1;
        } else {
            _ = items.orderedRemove(i);
            it.destroy();
        }
    }
    unseen = false;
    save();
    changed();
}

/// Open a saved file with its default application.
pub fn open(id: u64) bool {
    const it = find(id) orelse return false;
    if (it.state != .saved or !util.fileExists(it.dest)) return false;
    log.info("download open: {s}", .{it.dest});
    launch(it.dest, false);
    return true;
}

/// Show a saved file in the file manager.
pub fn showInFolder(id: u64) bool {
    const it = find(id) orelse return false;
    if (it.state != .saved) return false;
    log.info("download show in folder: {s}", .{it.dest});
    if (util.fileExists(it.dest)) {
        launch(it.dest, true);
    } else {
        // The file is gone: its folder, if that is still there.
        const dir = std.fs.path.dirname(it.dest) orelse return false;
        if (!util.fileExists(dir)) return false;
        launch(dir, false);
    }
    return true;
}

fn launch(path: []const u8, containing_folder: bool) void {
    const z = alloc.allocSentinel(u8, path.len, 0) catch return;
    @memcpy(z, path);
    defer alloc.free(z);
    const file = gio.File.newForPath(z.ptr);
    defer file.unref();
    const launcher = gtk.FileLauncher.new(file);
    defer launcher.unref();
    const win: ?*gtk.Window = if (hub.hub.window) |w| w.as(gtk.Window) else null;
    if (containing_folder)
        launcher.openContainingFolder(win, null, null, null)
    else
        launcher.launch(win, null, null, null);
}

// ---------------------------------------------------------------------------
// The history file
// ---------------------------------------------------------------------------

const Stored = struct {
    conn: []const u8 = "",
    name: []const u8 = "",
    dest: []const u8 = "",
    bytes: ?u64 = null,
    state: []const u8 = "saved",
    err: ?[]const u8 = null,
    when: i64 = 0,
};
const StoredFile = struct { version: u32 = 1, items: []const Stored = &.{} };

fn historyPath(a: std.mem.Allocator) ?[]u8 {
    if (std.c.getenv("XDG_STATE_HOME")) |p| {
        const s = std.mem.span(p);
        if (s.len > 0) return std.fs.path.join(a, &.{ s, "webmux-gtk", "downloads.json" }) catch null;
    }
    const home = std.mem.span(std.c.getenv("HOME") orelse return null);
    return std.fs.path.join(a, &.{ home, ".local", "state", "webmux-gtk", "downloads.json" }) catch null;
}

/// Read the history (application start, before any window).
pub fn load() void {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const path = historyPath(a) orelse return;
    const text = (util.readFileAlloc(global.io(), a, path, 4 * 1024 * 1024) catch return) orelse return;
    const file = std.json.parseFromSliceLeaky(StoredFile, a, text, .{ .ignore_unknown_fields = true }) catch |err| {
        log.warn("downloads.json ignored: {t}", .{err});
        return;
    };
    for (file.items) |s| {
        if (s.name.len == 0 or s.dest.len == 0) continue;
        const state = std.meta.stringToEnum(State, s.state) orelse continue;
        if (state == .active) continue;
        const it = alloc.create(Item) catch return;
        it.* = .{
            .id = next_id,
            .conn = alloc.dupe(u8, s.conn) catch return,
            .name = alloc.dupe(u8, s.name) catch return,
            .dest = alloc.dupe(u8, s.dest) catch return,
            .total = s.bytes,
            .received = .init(s.bytes orelse 0),
            .state = state,
            .err = if (s.err) |e| alloc.dupe(u8, e) catch null else null,
            .when = s.when,
        };
        next_id += 1;
        items.append(alloc, it) catch return;
    }
    prune();
}

fn save() void {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const path = historyPath(a) orelse return;
    var out: std.ArrayList(Stored) = .empty;
    for (items.items) |it| {
        if (it.state == .active) continue;
        out.append(a, .{
            .conn = it.conn,
            .name = it.name,
            .dest = it.dest,
            .bytes = it.total,
            .state = @tagName(it.state),
            .err = it.err,
            .when = it.when,
        }) catch return;
    }
    const text = std.json.Stringify.valueAlloc(a, StoredFile{ .items = out.items }, .{}) catch return;
    if (std.fs.path.dirname(path)) |dir| util.makePath(global.io(), dir, 0o700) catch {};
    util.atomicWrite(global.io(), path, text, 0o600) catch |err| log.warn("downloads.json not written: {t}", .{err});
}

// ---------------------------------------------------------------------------
// Text
// ---------------------------------------------------------------------------

/// "0 B", "812 B", "3.4 kB", "12.0 MB", "1.25 GB" (decimal units, as file
/// managers show them).
pub fn sizeText(buf: []u8, n: u64) []const u8 {
    const f: f64 = @floatFromInt(n);
    return (if (n < 1000)
        std.fmt.bufPrint(buf, "{d} B", .{n})
    else if (n < 1000 * 1000)
        std.fmt.bufPrint(buf, "{d:.1} kB", .{f / 1e3})
    else if (n < 1000 * 1000 * 1000)
        std.fmt.bufPrint(buf, "{d:.1} MB", .{f / 1e6})
    else
        std.fmt.bufPrint(buf, "{d:.2} GB", .{f / 1e9})) catch "";
}

/// The small line under a row's name.
fn subText(it: *const Item, buf: []u8) [:0]const u8 {
    var w: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
    var sb: [32]u8 = undefined;
    var tb: [32]u8 = undefined;
    switch (it.state) {
        .active => {
            const got = it.received.load(.monotonic);
            if (it.total) |t|
                w.print("{s} of {s}", .{ sizeText(&sb, got), sizeText(&tb, t) }) catch {}
            else
                w.print("{s}", .{sizeText(&sb, got)}) catch {};
        },
        .saved => if (!util.fileExists(it.dest))
            w.writeAll("File moved or deleted") catch {}
        else if (it.total) |t|
            w.print("{s}", .{sizeText(&sb, t)}) catch {}
        else
            w.writeAll("Saved") catch {},
        .failed => w.print("Failed: {s}", .{it.err orelse "unknown error"}) catch {},
        .cancelled => w.writeAll("Cancelled") catch {},
    }
    if (it.conn.len > 0) w.print(" · {s}", .{it.conn}) catch {};
    if (it.state != .active) if (glib.DateTime.newFromUnixLocal(it.when)) |dt| {
        defer dt.unref();
        const now = glib.DateTime.newNowLocal();
        defer if (now) |n| n.unref();
        const today = if (now) |n| n.getYear() == dt.getYear() and n.getDayOfYear() == dt.getDayOfYear() else false;
        if (dt.format(if (today) "%H:%M" else "%e %b %Y")) |s| {
            defer glib.free(s);
            w.print(" · {s}", .{std.mem.trim(u8, std.mem.span(s), " ")}) catch {};
        }
    };
    const len = w.end;
    buf[len] = 0;
    return buf[0..len :0];
}

// ---------------------------------------------------------------------------
// The header button and its list
// ---------------------------------------------------------------------------

const Row = struct { id: u64, sub: *gtk.Label, bar: *gtk.ProgressBar };

pub const Ui = struct {
    button: *gtk.MenuButton,
    /// The meter under the button's icon.
    meter: *gtk.ProgressBar,
    popover: *gtk.Popover,
    list: *gtk.Box,
    empty: *gtk.Label,
    clear_btn: *gtk.Button,
    /// The running rows' live parts (the widgets belong to `list`).
    rows: std.ArrayList(Row) = .empty,

    pub fn widget(u: *Ui) *gtk.Widget {
        return u.button.as(gtk.Widget);
    }
};

/// The header's download button (one per window; the header owns it).
pub fn createUi(icon: [:0]const u8, close_icon: [:0]const u8, folder_icon: [:0]const u8) *Ui {
    icons = .{ .close = close_icon, .folder = folder_icon };
    const u = alloc.create(Ui) catch @panic("OOM");

    const mb = gtk.MenuButton.new();
    const mw = mb.as(gtk.Widget);
    mw.addCssClass("wm-downloads");
    mw.setTooltipText("Downloads");
    mw.setFocusOnClick(0);
    const face = gtk.Box.new(.vertical, 2);
    face.as(gtk.Widget).setValign(.center);
    const image = gtk.Image.newFromIconName(icon.ptr);
    const meter = gtk.ProgressBar.new();
    meter.as(gtk.Widget).addCssClass("wm-dl-meter");
    face.append(image.as(gtk.Widget));
    face.append(meter.as(gtk.Widget));
    mb.setChild(face.as(gtk.Widget));

    const pop = gtk.Popover.new();
    pop.as(gtk.Widget).addCssClass("wm-dl-pop");
    const body = gtk.Box.new(.vertical, 0);
    const top = gtk.Box.new(.horizontal, 6);
    top.as(gtk.Widget).addCssClass("wm-dl-top");
    const title = gtk.Label.new("Downloads");
    title.as(gtk.Widget).addCssClass("wm-dl-title");
    title.as(gtk.Widget).setHexpand(1);
    title.setXalign(0);
    const clear_btn = gtk.Button.newWithLabel("Clear");
    clear_btn.as(gtk.Widget).addCssClass("wm-dl-clear");
    clear_btn.as(gtk.Widget).addCssClass("flat");
    clear_btn.as(gtk.Widget).setTooltipText("Forget the finished downloads (the files stay)");
    clear_btn.as(gtk.Widget).setFocusOnClick(0);
    top.append(title.as(gtk.Widget));
    top.append(clear_btn.as(gtk.Widget));
    const scroller = gtk.ScrolledWindow.new();
    scroller.setPolicy(.never, .automatic);
    scroller.setPropagateNaturalHeight(1);
    scroller.setMaxContentHeight(380);
    const list = gtk.Box.new(.vertical, 0);
    list.as(gtk.Widget).addCssClass("wm-dl-list");
    scroller.setChild(list.as(gtk.Widget));
    const empty = gtk.Label.new("No downloads");
    empty.as(gtk.Widget).addCssClass("wm-dl-empty");
    body.append(top.as(gtk.Widget));
    body.append(scroller.as(gtk.Widget));
    body.append(empty.as(gtk.Widget));
    pop.setChild(body.as(gtk.Widget));
    mb.setPopover(pop);

    u.* = .{ .button = mb, .meter = meter, .popover = pop, .list = list, .empty = empty, .clear_btn = clear_btn };
    _ = gtk.Button.signals.clicked.connect(clear_btn, ?*anyopaque, onClear, null, .{});
    _ = gtk.Widget.signals.show.connect(pop.as(gtk.Widget), ?*anyopaque, onPopShow, null, .{});
    _ = gtk.Popover.signals.closed.connect(pop, ?*anyopaque, onPopClosed, null, .{});
    ui = u;
    changed();
    return u;
}

pub fn destroyUi(u: *Ui) void {
    if (ui == u) ui = null;
    u.rows.deinit(alloc);
    alloc.destroy(u);
}

var icons: struct { close: [:0]const u8, folder: [:0]const u8 } = .{ .close = "window-close-symbolic", .folder = "folder-symbolic" };

/// The list changed shape: rebuild the rows, and run the ticker while
/// anything is streaming.
fn changed() void {
    if (anyActive() and tick_source == 0) tick_source = glib.timeoutAdd(tick_ms, onTick, null);
    const u = ui orelse return;
    // Emptied while its list is open: the button stays until that closes.
    u.widget().setVisible(@intFromBool(items.items.len > 0 or u.popover.as(gtk.Widget).getVisible() != 0));
    while (u.list.as(gtk.Widget).getFirstChild()) |c| u.list.remove(c);
    u.rows.clearRetainingCapacity();
    var finished: usize = 0;
    for (items.items) |it| {
        if (it.state != .active) finished += 1;
        u.list.append(buildRow(u, it));
    }
    u.empty.as(gtk.Widget).setVisible(@intFromBool(items.items.len == 0));
    u.clear_btn.as(gtk.Widget).setSensitive(@intFromBool(finished > 0));
    refresh();
}

fn buildRow(u: *Ui, it: *Item) *gtk.Widget {
    const id_ptr: ?*anyopaque = @ptrFromInt(it.id);
    const row = gtk.Box.new(.horizontal, 2);
    const rw = row.as(gtk.Widget);
    rw.addCssClass("wm-dl-row");
    rw.addCssClass(@tagName(it.state));

    // The row itself: a click opens the saved file.
    const main = gtk.Button.new();
    const main_w = main.as(gtk.Widget);
    main_w.addCssClass("wm-dl-open");
    main_w.addCssClass("flat");
    main_w.setHexpand(1);
    main_w.setFocusOnClick(0);
    const exists = it.state == .saved and util.fileExists(it.dest);
    main_w.setSensitive(@intFromBool(exists));
    var tip: [4608]u8 = undefined;
    if (std.fmt.bufPrintSentinel(&tip, "{s}", .{it.dest}, 0)) |t| main_w.setTooltipText(t.ptr) else |_| {}
    const text = gtk.Box.new(.vertical, 2);
    var nb: [1024]u8 = undefined;
    const name_z: [:0]const u8 = std.fmt.bufPrintSentinel(&nb, "{s}", .{it.name}, 0) catch "?";
    const name = gtk.Label.new(name_z.ptr);
    name.as(gtk.Widget).addCssClass("wm-dl-name");
    name.setXalign(0);
    name.setEllipsize(.middle);
    name.setMaxWidthChars(34);
    var sb: [512]u8 = undefined;
    const sub = gtk.Label.new(subText(it, &sb).ptr);
    sub.as(gtk.Widget).addCssClass("wm-dl-sub");
    sub.setXalign(0);
    sub.setEllipsize(.end);
    sub.setMaxWidthChars(34);
    const bar = gtk.ProgressBar.new();
    bar.as(gtk.Widget).addCssClass("wm-dl-bar");
    bar.as(gtk.Widget).setVisible(@intFromBool(it.state == .active));
    text.append(name.as(gtk.Widget));
    text.append(bar.as(gtk.Widget));
    text.append(sub.as(gtk.Widget));
    main.setChild(text.as(gtk.Widget));
    _ = gtk.Button.signals.clicked.connect(main, ?*anyopaque, onOpen, id_ptr, .{});
    row.append(main_w);

    switch (it.state) {
        .active => {
            u.rows.append(alloc, .{ .id = it.id, .sub = sub, .bar = bar }) catch {};
            row.append(sideButton(icons.close, "Cancel", onCancel, id_ptr));
        },
        .saved => {
            row.append(sideButton(icons.folder, "Show in folder", onFolder, id_ptr));
            row.append(sideButton(icons.close, "Remove from the list", onRemove, id_ptr));
        },
        .failed, .cancelled => row.append(sideButton(icons.close, "Remove from the list", onRemove, id_ptr)),
    }
    return rw;
}

fn sideButton(icon: [:0]const u8, tip: [:0]const u8, comptime cb: fn (*gtk.Button, ?*anyopaque) callconv(.c) void, id_ptr: ?*anyopaque) *gtk.Widget {
    const b = gtk.Button.newFromIconName(icon.ptr);
    const w = b.as(gtk.Widget);
    w.addCssClass("wm-dl-side");
    w.addCssClass("flat");
    w.setTooltipText(tip.ptr);
    w.setValign(.center);
    w.setFocusOnClick(0);
    _ = gtk.Button.signals.clicked.connect(b, ?*anyopaque, cb, id_ptr, .{});
    return w;
}

/// The moving parts: the button's meter and the running rows.
fn refresh() void {
    const u = ui orelse return;
    const active = anyActive();
    const bw = u.widget();
    if (active) bw.addCssClass("busy") else bw.removeCssClass("busy");
    if (unseen) bw.addCssClass("unseen") else bw.removeCssClass("unseen");
    if (active) {
        if (fraction()) |f| u.meter.setFraction(f) else u.meter.pulse();
    } else u.meter.setFraction(0);
    for (u.rows.items) |r| {
        const it = find(r.id) orelse continue;
        var sb: [512]u8 = undefined;
        r.sub.setText(subText(it, &sb).ptr);
        if (it.total) |t| {
            const got: f64 = @floatFromInt(@min(it.received.load(.monotonic), t));
            r.bar.setFraction(if (t == 0) 1 else got / @as(f64, @floatFromInt(t)));
        } else r.bar.pulse();
    }
}

fn onTick(_: ?*anyopaque) callconv(.c) c_int {
    refresh();
    if (anyActive()) return 1;
    tick_source = 0;
    return 0;
}

fn idOf(p: ?*anyopaque) u64 {
    return @intFromPtr(p);
}

fn onOpen(_: *gtk.Button, p: ?*anyopaque) callconv(.c) void {
    if (open(idOf(p))) if (ui) |u| u.popover.popdown();
}
fn onFolder(_: *gtk.Button, p: ?*anyopaque) callconv(.c) void {
    if (showInFolder(idOf(p))) if (ui) |u| u.popover.popdown();
}
fn onCancel(_: *gtk.Button, p: ?*anyopaque) callconv(.c) void {
    _ = cancel(idOf(p));
}
fn onRemove(_: *gtk.Button, p: ?*anyopaque) callconv(.c) void {
    const id = idOf(p);
    // Not from inside the click of a button this destroys.
    mainloop.post(id, struct {
        fn run(v: *u64) void {
            _ = remove(v.*);
        }
    }.run);
}
fn onClear(_: *gtk.Button, _: ?*anyopaque) callconv(.c) void {
    clear();
}
fn onPopShow(_: *gtk.Widget, _: ?*anyopaque) callconv(.c) void {
    // Opening the list is having seen it; a file may have moved since the
    // rows were built.
    unseen = false;
    changed();
}
fn onPopClosed(_: *gtk.Popover, _: ?*anyopaque) callconv(.c) void {
    if (ui) |u| u.widget().setVisible(@intFromBool(items.items.len > 0));
    hub.scheduleFocusRestore();
}

const mainloop = @import("../mainloop.zig");

// ---------------------------------------------------------------------------
// Control socket
// ---------------------------------------------------------------------------

pub fn registerControl() void {
    control.register(.{ .name = "downloads", .help = "the download list: items (newest first: id, conn, name, dest, total, received, state, error, exists), and the header button (visible, busy, unseen, fraction, open)", .handler = &dumpCmd });
    control.register(.{ .name = "downloads-act", .help = "{action: open|folder|cancel|remove|clear|toggle, id}: what a click in the download list does (toggle: the header button)", .handler = &actCmd });
}

const ItemDump = struct {
    id: u64,
    conn: []const u8,
    name: []const u8,
    dest: []const u8,
    total: ?u64,
    received: u64,
    state: []const u8,
    @"error": ?[]const u8,
    exists: bool,
    text: []const u8,
};

fn dumpCmd(req: *control.Request) void {
    const a = req.allocator();
    var out: std.ArrayList(ItemDump) = .empty;
    for (items.items) |it| {
        var sb: [512]u8 = undefined;
        out.append(a, .{
            .id = it.id,
            .conn = it.conn,
            .name = it.name,
            .dest = it.dest,
            .total = it.total,
            .received = it.received.load(.monotonic),
            .state = @tagName(it.state),
            .@"error" = it.err,
            .exists = util.fileExists(it.dest),
            .text = a.dupe(u8, subText(it, &sb)) catch "",
        }) catch return req.fail("out of memory", .{});
    }
    req.ok(.{
        .items = out.items,
        .button = .{
            .present = ui != null,
            .visible = if (ui) |u| u.widget().getVisible() != 0 else false,
            .busy = anyActive(),
            .unseen = unseen,
            .fraction = fraction(),
            .open = if (ui) |u| u.popover.as(gtk.Widget).getVisible() != 0 else false,
        },
    });
}

fn actCmd(req: *control.Request) void {
    const action = req.string("action") orelse return req.fail("action required", .{});
    const eq = std.mem.eql;
    if (eq(u8, action, "clear")) {
        clear();
        return req.ok(.{ .done = true });
    }
    if (eq(u8, action, "toggle")) {
        const u = ui orelse return req.fail("no header", .{});
        if (u.popover.as(gtk.Widget).getVisible() != 0) u.popover.popdown() else u.button.popup();
        return req.ok(.{ .done = true });
    }
    const id: u64 = @intCast(@max(0, req.int("id") orelse return req.fail("id required", .{})));
    const done = if (eq(u8, action, "open"))
        open(id)
    else if (eq(u8, action, "folder"))
        showInFolder(id)
    else if (eq(u8, action, "cancel"))
        cancel(id)
    else if (eq(u8, action, "remove"))
        remove(id)
    else
        return req.fail("unknown action {s}", .{action});
    req.ok(.{ .done = done });
}

/// The header button's box, for `chrome-bounds`.
pub fn buttonWidget() ?*gtk.Widget {
    return if (ui) |u| u.widget() else null;
}

// ---------------------------------------------------------------------------

test "sizes read like a file manager's" {
    const t = std.testing;
    var b: [32]u8 = undefined;
    try t.expectEqualStrings("0 B", sizeText(&b, 0));
    try t.expectEqualStrings("999 B", sizeText(&b, 999));
    try t.expectEqualStrings("1.0 kB", sizeText(&b, 1000));
    try t.expectEqualStrings("12.3 MB", sizeText(&b, 12_300_000));
    try t.expectEqualStrings("1.25 GB", sizeText(&b, 1_250_000_000));
}

comptime {
    _ = gdk;
    _ = gobject;
}
