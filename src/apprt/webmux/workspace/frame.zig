//! `WebmuxPaneFrame`: the chrome around one pane (electron/ui/index.html
//! `.pane`): a title bar (type icon, title, ✕) over the pane's own widget,
//! the 1 px border and 8 px corners, the focus ring, and the unfocused
//! fade. The pane widget is the frame's body and is never drawn into.
//!
//! The title bar is drawn here, to fixed measures (`bar`) and in the
//! palette's colours (palette.zig), and takes its clicks, hover and
//! tooltips here too: it is no GtkBox with a GtkButton in it, so a GTK
//! theme's idea of a button or of a box's padding does not reach it and a
//! pane is the same height under every theme. Only the title is a widget
//! (a GtkLabel, for its text layout); a stylesheet above the user's resets
//! it (`palette.title_css`).
//!
//! Drawing is arranged so that every pixel of a pane is touched as few
//! times as possible, which is what a large display on an integrated GPU
//! needs (WEBMUX.md › Performance):
//!
//!   - No rounded clip around the pane. A rounded clip costs every pixel
//!     under it a slower shader, turns into an offscreen pass as soon as
//!     a second clip meets it (the strip's in-flight clip), and keeps the
//!     terminal from being offloaded. The content is drawn square and
//!     the four corners are painted over it afterwards (`drawCorners`):
//!     the strip's background outside the arc, then the border's arc and
//!     the focus ring's.
//!   - No background under what a pane paints itself (`iface.Pane.fade`
//!     says which part of its widget that is; for a terminal, all but
//!     its scrollbar column); the panel colour is drawn behind the title
//!     bar, around that part, and behind other bodies.
//!   - The fade (index.html `.pane:not(.focused) .pane-body` + `::after`):
//!     with k = fade/100 the body is drawn at opacity 1 − 0.375k with a
//!     black layer of alpha 0.7k inside it, over the panel colour. Both
//!     layers together are `out = s·in + 0.375k·panel` with
//!     s = (1 − 0.375k)(1 − 0.7k). A pane that can apply that itself does
//!     (`iface.Pane.fade`: the terminal, in its texture's pass); what is
//!     left of the body gets one quad of alpha 1 − s. A widget opacity
//!     would make GSK render the terminal to an offscreen texture on
//!     every repaint (the reason the Electron client replaced its CSS
//!     filter with an overlay).
const std = @import("std");
const gdk = @import("gdk");
const glib = @import("glib");
const gobject = @import("gobject");
const graphene = @import("graphene");
const gtk = @import("gtk");
const gsk = @import("gsk.zig");
const files_title = @import("../files/title.zig");

const Common = @import("../class.zig").Common;
const iface = @import("../iface.zig");
const palette = @import("../palette.zig");
const anim = @import("anim.zig");
const layout = @import("../../../webmux/layout.zig");
const Workspace = @import("workspace.zig").Workspace;

pub const Kind = layout.Kind;

/// `--panel` (index.html :root / [data-theme=light]), or the theme's.
pub fn panelColor() gdk.RGBA {
    return palette.current().panel;
}

pub const rgb = palette.rgb;

/// Whether the palette in use is a dark one (which half of the
/// stylesheets applies).
pub fn isDark() bool {
    return palette.current().dark;
}

/// `--bg`: what shows between panes (style.css workspace-strip).
pub fn stripColor() gdk.RGBA {
    return palette.current().bg;
}

/// The measures of the title bar, CSS px (index.html `.pane-bar`: padding
/// 3px 6px, a 12 px title with 2 px above and below, a 1 px line under it;
/// 25 with the default UI font, and now with any).
pub const bar = struct {
    /// The bar with its bottom line.
    pub const height: c_int = 25;
    pub const line: f32 = 1;
    pub const pad_x: f32 = 6;
    pub const gap: f32 = 4;
    /// The type icon: 11 px, 4 px in from the padding.
    pub const icon: f32 = 11;
    pub const icon_margin: f32 = 4;
    /// The ✕: a 7 px cross in an 18 px square that takes the click.
    pub const close_box: f32 = 18;
    pub const close_glyph: f32 = 7;

    pub fn labelX() f32 {
        return pad_x + icon_margin + icon + gap;
    }

    /// The ✕'s square in a frame `width` wide.
    pub fn closeRect(width: f32) graphene.Rect {
        const h: f32 = @floatFromInt(height - 1);
        return .{
            .f_origin = .{ .f_x = width - pad_x - close_box, .f_y = (h - close_box) / 2 },
            .f_size = .{ .f_width = close_box, .f_height = close_box },
        };
    }

    pub fn inClose(width: f32, x: f64, y: f64) bool {
        const r = closeRect(width);
        return x >= r.f_origin.f_x and x < r.f_origin.f_x + r.f_size.f_width and
            y >= r.f_origin.f_y and y < r.f_origin.f_y + r.f_size.f_height;
    }
};

/// The unfocused fade at strength `k` (0…1) as one affine map per colour
/// channel: `out = scale * in + add`.
pub const Fade = struct {
    scale: f32 = 1,
    add: [3]f32 = .{ 0, 0, 0 },

    pub fn of(k: f64) Fade {
        if (k <= 0.0005) return .{};
        const panel = panelColor();
        const mix: f32 = @floatCast(0.375 * k);
        return .{
            .scale = @floatCast((1 - 0.375 * k) * (1 - 0.7 * k)),
            .add = .{ mix * panel.f_red, mix * panel.f_green, mix * panel.f_blue },
        };
    }

    pub fn none(self: Fade) bool {
        return self.scale >= 1;
    }

    /// The same map as a quad drawn over the pixels: alpha 1 − scale,
    /// colour add / alpha.
    pub fn append(self: Fade, snap: *gtk.Snapshot, rect: graphene.Rect) void {
        if (self.none() or rect.f_size.f_width <= 0 or rect.f_size.f_height <= 0) return;
        const a = 1 - self.scale;
        const c: gdk.RGBA = .{ .f_red = self.add[0] / a, .f_green = self.add[1] / a, .f_blue = self.add[2] / a, .f_alpha = a };
        snap.appendColor(&c, &rect);
    }
};

/// The black layer of the fade alone, over `rect`: for a ghost, which is
/// the panel colour already.
pub fn appendFade(snap: *gtk.Snapshot, rect: graphene.Rect, k: f64) void {
    if (k <= 0.0005) return;
    const black: gdk.RGBA = .{ .f_red = 0, .f_green = 0, .f_blue = 0, .f_alpha = @floatCast(0.7 * k) };
    snap.appendColor(&black, &rect);
}

/// The display's refresh interval as the frame clock knows it, µs.
pub fn refreshUs(fc: *gdk.FrameClock) i64 {
    var interval: i64 = 0;
    var presentation: i64 = 0;
    fc.getRefreshInfo(fc.getFrameTime(), &interval, &presentation);
    return if (interval > 0) interval else 16667;
}

pub const PaneFrame = extern struct {
    const Self = @This();
    parent_instance: Parent,
    pub const Parent = gtk.Widget;
    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "WebmuxPaneFrame",
        .instanceInit = &init,
        .classInit = &Class.init,
        .parent_class = &Class.parent,
        .private = .{ .Type = Private, .offset = &Private.offset },
    });

    const Private = struct {
        /// The workspace that owns this frame (its parent); cleared when
        /// the frame leaves the layout.
        owner: ?*Workspace = null,
        id: [:0]u8 = undefined,
        kind: Kind = .terminal,
        /// The title: the one widget of the bar (see the top comment).
        label: *gtk.Label = undefined,
        /// The ✕'s square: nothing is drawn by it (the frame draws the
        /// ✕); it gives that spot the hand cursor and its tooltip.
        close_area: *gtk.Widget = undefined,
        /// The pointer is over the ✕.
        close_hover: bool = false,
        /// The press that is down began on the ✕.
        close_armed: bool = false,
        body: ?*gtk.Widget = null,
        /// The pane behind the body, if it is one (not a placeholder).
        pane: ?iface.Pane = null,
        focused: bool = false,
        /// Fade strength the frame is heading for, and where it is.
        fade_target: f64 = 0,
        fade_from: f64 = 0,
        fade_now: f64 = 0,
        /// Frame clock time the transition began; null until its first
        /// tick (the clock's time is stale while it is idle).
        fade_start_us: ?i64 = null,
        fade_tick: c_uint = 0,
        /// A child was allocated more than the frame has (its minimum
        /// size): the children are clipped to the frame.
        overflows: bool = false,
        /// The fade jumps instead of easing (reduced motion).
        instant: bool = false,
        bar_height: c_int = 0,
        /// File browsers (F-15): the full title (the label shows it
        /// fitted by files/title.zig), the label width it was fitted to,
        /// and a pending re-fit after a resize.
        full_title: ?[:0]u8 = null,
        fit_width: c_int = -1,
        fit_idle: c_uint = 0,

        pub var offset: c_int = 0;
    };

    pub fn new(owner: *Workspace, pane_id: []const u8, kind: Kind) *Self {
        const self = gobject.ext.newInstance(Self, .{});
        const priv = self.private();
        priv.owner = owner;
        priv.id = std.heap.c_allocator.dupeSentinel(u8, pane_id, 0) catch @panic("OOM");
        priv.kind = kind;
        priv.label.setText(priv.id.ptr);
        priv.close_area.setTooltipText(if (kind == .files) "Close" else "Kill session");
        return self;
    }

    pub fn id(self: *Self) []const u8 {
        return self.private().id;
    }

    /// Parent the pane's widget (or a placeholder, `pane` null) as the
    /// body.
    pub fn setBody(self: *Self, w: *gtk.Widget, pane: ?iface.Pane) void {
        const priv = self.private();
        std.debug.assert(priv.body == null);
        w.setParent(self.as(gtk.Widget));
        priv.body = w;
        priv.pane = pane;
        _ = self.applyFade();
    }

    pub fn body(self: *Self) ?*gtk.Widget {
        return self.private().body;
    }

    pub fn setTitle(self: *Self, text: [:0]const u8) void {
        const priv = self.private();
        const lbl = priv.label;
        if (priv.kind == .files) {
            if (priv.full_title) |f| if (std.mem.eql(u8, f, text)) return;
            const copy = std.heap.c_allocator.dupeSentinel(u8, text, 0) catch return;
            if (priv.full_title) |f| std.heap.c_allocator.free(f);
            priv.full_title = copy;
            self.refitTitle();
            return;
        }
        if (std.mem.eql(u8, std.mem.span(lbl.getText()), text)) return;
        lbl.setText(text.ptr);
    }

    pub fn title(self: *Self) [:0]const u8 {
        const priv = self.private();
        if (priv.full_title) |f| return f;
        return std.mem.span(priv.label.getText());
    }

    /// File browsers: fit the full path into the label's width (F-15).
    fn refitTitle(self: *Self) void {
        const priv = self.private();
        const full = priv.full_title orelse return;
        priv.fit_width = priv.label.as(gtk.Widget).getWidth();
        files_title.fit(priv.label, full, null);
    }

    fn refitIdle(ud: ?*anyopaque) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(ud.?));
        defer self.unref();
        self.private().fit_idle = 0;
        self.refitTitle();
        return 0;
    }

    /// The frame leaves the layout (closing animation, then gone): no more
    /// input, no more calls into the workspace.
    pub fn detach(self: *Self) void {
        const priv = self.private();
        priv.owner = null;
        const w = self.as(gtk.Widget);
        w.setCanTarget(0);
        w.setCanFocus(0);
    }

    /// Focus ring and fade. `k` is the fade strength for an unfocused pane
    /// (settings › unfocused fade / 100).
    pub fn setFocused(self: *Self, focused: bool, k: f64, instant: bool) void {
        const priv = self.private();
        const w = self.as(gtk.Widget);
        if (focused != priv.focused) {
            priv.focused = focused;
            if (focused) w.addCssClass("focused") else w.removeCssClass("focused");
        }
        priv.instant = instant;
        self.setFadeTarget(if (focused) 0 else k);
    }

    fn setFadeTarget(self: *Self, target: f64) void {
        const priv = self.private();
        if (target == priv.fade_target and (priv.fade_tick != 0 or priv.fade_now == target)) return;
        priv.fade_target = target;
        const w = self.as(gtk.Widget);
        if (priv.instant or w.getMapped() == 0) {
            priv.fade_now = target;
            self.stopFadeTick();
            _ = self.applyFade();
            w.queueDraw();
            return;
        }
        priv.fade_from = priv.fade_now;
        priv.fade_start_us = null;
        if (priv.fade_tick == 0) priv.fade_tick = w.addTickCallback(fadeTick, null, null);
    }

    /// Hand the fade as it is now to the pane. Returns the part of the
    /// frame the pane paints and fades itself (frame coordinates), if
    /// any.
    fn applyFade(self: *Self) ?graphene.Rect {
        const priv = self.private();
        const pane = priv.pane orelse return null;
        const f = Fade.of(priv.fade_now);
        const own = pane.fade(f.scale, f.add) orelse return null;
        return .{
            .f_origin = .{ .f_x = @floatCast(own.x), .f_y = @floatCast(own.y + @as(f64, @floatFromInt(priv.bar_height))) },
            .f_size = .{ .f_width = @floatCast(own.w), .f_height = @floatCast(own.h) },
        };
    }

    fn stopFadeTick(self: *Self) void {
        const priv = self.private();
        if (priv.fade_tick != 0) {
            self.as(gtk.Widget).removeTickCallback(priv.fade_tick);
            priv.fade_tick = 0;
        }
    }

    fn fadeTick(w: *gtk.Widget, fc: *gdk.FrameClock, _: ?*anyopaque) callconv(.c) c_int {
        const self = gobject.ext.cast(Self, w).?;
        const priv = self.private();
        // The frame clock's time, so the steps are as even as the frames;
        // the first tick shows one refresh of progress.
        const now = fc.getFrameTime();
        const start = priv.fade_start_us orelse blk: {
            const s0 = now - refreshUs(fc);
            priv.fade_start_us = s0;
            break :blk s0;
        };
        const ms = @as(f64, @floatFromInt(now - start)) / 1000;
        const x = ms / (anim.fade_ms * Workspace.time_scale);
        if (x >= 1) {
            priv.fade_now = priv.fade_target;
            priv.fade_tick = 0;
            _ = self.applyFade();
            w.queueDraw();
            return 0;
        }
        priv.fade_now = priv.fade_from + (priv.fade_target - priv.fade_from) * anim.cssEase(x);
        _ = self.applyFade();
        w.queueDraw();
        return 1;
    }

    /// Fade strength currently drawn (0 for the focused pane once its
    /// transition ends).
    pub fn fadeNow(self: *Self) f64 {
        return self.private().fade_now;
    }

    pub fn barHeight(self: *Self) c_int {
        return self.private().bar_height;
    }

    // --- input ---------------------------------------------------------

    /// Any press inside the frame focuses the pane first (app.js
    /// pointerdown capture → setFocus). Not claimed: the click goes on.
    fn gcPressed(_: *gtk.GestureClick, _: c_int, _: f64, _: f64, self: *Self) callconv(.c) void {
        self.pressed();
    }

    pub fn pressed(self: *Self) void {
        const owner = self.private().owner orelse return;
        owner.paneClicked(self.id());
    }

    fn inBar(self: *Self, y: f64) bool {
        return y >= 0 and y < @as(f64, @floatFromInt(self.private().bar_height));
    }

    fn overClose(self: *Self, x: f64, y: f64) bool {
        return self.inBar(y) and bar.inClose(@floatFromInt(self.as(gtk.Widget).getWidth()), x, y);
    }

    fn barPressed(_: *gtk.GestureClick, _: c_int, x: f64, y: f64, self: *Self) callconv(.c) void {
        self.private().close_armed = self.overClose(x, y);
    }

    /// A click on the bar moves keyboard focus into the content; one that
    /// began and ended on the ✕ closes the pane instead (as a button: a
    /// press dragged off it does nothing).
    fn barReleased(_: *gtk.GestureClick, _: c_int, x: f64, y: f64, self: *Self) callconv(.c) void {
        const priv = self.private();
        const armed = priv.close_armed;
        priv.close_armed = false;
        if (!self.inBar(y)) return;
        if (self.overClose(x, y)) {
            if (armed) self.closeButton();
        } else if (!armed) {
            self.barClicked();
        }
    }

    fn setCloseHover(self: *Self, hover: bool) void {
        const priv = self.private();
        if (priv.close_hover == hover) return;
        priv.close_hover = hover;
        self.as(gtk.Widget).queueDraw();
    }

    fn onMotion(_: *gtk.EventControllerMotion, x: f64, y: f64, self: *Self) callconv(.c) void {
        self.setCloseHover(self.private().owner != null and self.overClose(x, y));
    }

    fn onLeave(_: *gtk.EventControllerMotion, self: *Self) callconv(.c) void {
        self.setCloseHover(false);
    }

    /// The bar's tooltip names the pane (a file browser's title carries
    /// its own, the full path, and the ✕ its own too).
    fn onQueryTooltip(_: *gtk.Widget, x: c_int, y: c_int, _: c_int, tip: *gtk.Tooltip, self: *Self) callconv(.c) c_int {
        const priv = self.private();
        const fx: f64 = @floatFromInt(x);
        const fy: f64 = @floatFromInt(y);
        if (!self.inBar(fy) or self.overClose(fx, fy)) return 0;
        if (priv.kind == .files) {
            tip.setText("file browser");
            return 1;
        }
        var buf: [256]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buf, "session {s}", .{priv.id}, 0) catch "session";
        tip.setText(text.ptr);
        return 1;
    }

    pub fn barClicked(self: *Self) void {
        const owner = self.private().owner orelse return;
        owner.paneBarClicked(self.id());
    }

    pub fn closeButton(self: *Self) void {
        const owner = self.private().owner orelse return;
        owner.paneCloseClicked(self.id());
    }

    // --- the type icon (app.js PANE_ICON_SVG: 11 px, stroke 2 of 24) ---

    const icon_paths = struct {
        const terminal: [:0]const u8 = "M 4 17 L 10 11 L 4 5 M 12 19 L 20 19";
        const files: [:0]const u8 = "M22 19a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h5l2 3h9a2 2 0 0 1 2 2z";
    };

    /// The colour the bar's text and glyphs are drawn in.
    fn barColor(self: *Self) gdk.RGBA {
        const p = palette.current();
        return if (self.private().focused) p.title_focus else p.text;
    }

    fn drawIcon(self: *Self, snap: *gtk.Snapshot) void {
        const priv = self.private();
        const path = gsk.Path.parse(switch (priv.kind) {
            .terminal => icon_paths.terminal,
            .files => icon_paths.files,
        }) orelse return;
        defer path.unref();
        const stroke = gsk.Stroke.new(2);
        defer stroke.free();
        stroke.setLineCap(.round);
        stroke.setLineJoin(.round);
        const color = palette.withAlpha(self.barColor(), 0.55);
        const size = bar.icon;
        snap.save();
        var o: graphene.Point = .{ .f_x = bar.pad_x + bar.icon_margin, .f_y = (@as(f32, @floatFromInt(bar.height - 1)) - size) / 2 };
        snap.translate(&o);
        snap.scale(size / 24, size / 24);
        snap.appendStroke(path, stroke, &color);
        snap.restore();
    }

    /// The ✕: two strokes, half faded; the danger colour under the pointer.
    fn drawClose(self: *Self, snap: *gtk.Snapshot, width: f32) void {
        const priv = self.private();
        const r = bar.closeRect(width);
        if (r.f_origin.f_x < bar.labelX()) return; // no room: a sliver of a pane
        const path = gsk.Path.parse("M 0 0 L 1 1 M 1 0 L 0 1") orelse return;
        defer path.unref();
        const g = bar.close_glyph;
        const stroke = gsk.Stroke.new(1.2 / g);
        defer stroke.free();
        stroke.setLineCap(.round);
        const color = if (priv.close_hover) palette.current().danger else palette.withAlpha(self.barColor(), 0.5);
        snap.save();
        var o: graphene.Point = .{
            .f_x = r.f_origin.f_x + (r.f_size.f_width - g) / 2,
            .f_y = r.f_origin.f_y + (r.f_size.f_height - g) / 2,
        };
        snap.translate(&o);
        snap.scale(g, g);
        snap.appendStroke(path, stroke, &color);
        snap.restore();
    }

    /// The bar's own background over the panel colour (`--raise`, or the
    /// focused pane's tint) and the line under it.
    fn drawBar(self: *Self, snap: *gtk.Snapshot, width: f32) void {
        const priv = self.private();
        const p = palette.current();
        const bh: f32 = @floatFromInt(priv.bar_height);
        const line = @min(bar.line, bh);
        const tint: gdk.RGBA = if (priv.focused)
            palette.withAlpha(p.title_focus, if (p.dark) 0.22 else 0.18)
        else if (p.dark)
            .{ .f_red = 1, .f_green = 1, .f_blue = 1, .f_alpha = 0.03 }
        else
            .{ .f_red = 0, .f_green = 0, .f_blue = 0, .f_alpha = 0.03 };
        appendRect(snap, &tint, .{ .f_origin = .{ .f_x = 0, .f_y = 0 }, .f_size = .{ .f_width = width, .f_height = bh - line } });
        appendRect(snap, &p.border, .{ .f_origin = .{ .f_x = 0, .f_y = bh - line }, .f_size = .{ .f_width = width, .f_height = line } });
    }

    // --- layout and drawing ----------------------------------------------

    fn measure(
        _: *Self,
        _: gtk.Orientation,
        _: c_int,
        minimum: ?*c_int,
        natural: ?*c_int,
        min_baseline: ?*c_int,
        nat_baseline: ?*c_int,
    ) callconv(.c) void {
        // The strip decides every pane's size; nothing here may push back.
        if (minimum) |m| m.* = 0;
        if (natural) |n| n.* = 0;
        if (min_baseline) |b| b.* = -1;
        if (nat_baseline) |b| b.* = -1;
    }

    fn sizeAllocate(self: *Self, width: c_int, height: c_int, _: c_int) callconv(.c) void {
        const priv = self.private();
        const bh = @min(bar.height, height);
        priv.bar_height = bh;
        // The title: between the icon and the ✕, centred on the bar above
        // its line. Its minimum size is honoured (GTK insists) and
        // clipped where the frame is smaller.
        const lbl = priv.label.as(gtk.Widget);
        var lw_min: c_int = 0;
        lbl.measure(.horizontal, -1, &lw_min, null, null, null);
        var lh_min: c_int = 0;
        lbl.measure(.vertical, -1, &lh_min, null, null, null);
        const label_x: c_int = @intFromFloat(bar.labelX());
        const right: c_int = @intFromFloat(bar.pad_x + bar.close_box + bar.gap);
        const lw_room = width - label_x - right;
        const lh_room = bar.height - 1;
        const lw = @max(lw_room, lw_min);
        const lh = @max(lh_room, lh_min);
        var lp: graphene.Point = .{ .f_x = @floatFromInt(label_x), .f_y = @floatFromInt(@divFloor(lh_room - lh, 2)) };
        lbl.allocate(lw, lh, -1, gsk.Transform.translate(null, &lp));
        var overflows = lw > lw_room or lh > lh_room or bh < bar.height;
        const cr = bar.closeRect(@floatFromInt(width));
        var cp: graphene.Point = cr.f_origin;
        var cw_min: c_int = 0;
        priv.close_area.measure(.horizontal, -1, &cw_min, null, null, null);
        var ch_min: c_int = 0;
        priv.close_area.measure(.vertical, -1, &ch_min, null, null, null);
        priv.close_area.allocate(
            @max(cw_min, @as(c_int, @intFromFloat(cr.f_size.f_width))),
            @max(ch_min, @as(c_int, @intFromFloat(cr.f_size.f_height))),
            -1,
            gsk.Transform.translate(null, &cp),
        );
        // A file browser's title is re-fitted when its label changes width
        // (outside the allocation: fitting changes the label's text).
        if (priv.full_title != null and priv.fit_idle == 0 and priv.label.as(gtk.Widget).getWidth() != priv.fit_width) {
            priv.fit_idle = glib.idleAdd(refitIdle, self.ref());
        }
        if (priv.body) |b| {
            var m: c_int = 0;
            b.measure(.vertical, width, &m, null, null, null);
            var mw: c_int = 0;
            b.measure(.horizontal, -1, &mw, null, null, null);
            var p: graphene.Point = .{ .f_x = 0, .f_y = @floatFromInt(bh) };
            const t = gsk.Transform.translate(null, &p);
            b.allocate(@max(width, mw), @max(height - bh, m), -1, t);
            overflows = overflows or mw > width or m > height - bh;
        }
        priv.overflows = overflows;
    }

    fn snapshot(self: *Self, snap: *gtk.Snapshot) callconv(.c) void {
        const w = self.as(gtk.Widget);
        const priv = self.private();
        const width: f32 = @floatFromInt(w.getWidth());
        const height: f32 = @floatFromInt(w.getHeight());
        const bar_h: f32 = @floatFromInt(priv.bar_height);
        const body_rect: graphene.Rect = .{
            .f_origin = .{ .f_x = 0, .f_y = bar_h },
            .f_size = .{ .f_width = width, .f_height = @max(0, height - bar_h) },
        };

        // Children only reach past the frame when it is smaller than
        // their minimum size; a clip is needed for that case alone.
        const clip = priv.overflows;
        if (clip) snap.pushClip(&.{ .f_origin = .{ .f_x = 0, .f_y = 0 }, .f_size = .{ .f_width = width, .f_height = height } });

        // The panel colour: behind the bar, and behind whatever of the
        // body the pane does not cover with pixels of its own (for a
        // terminal that leaves its scrollbar column).
        const panel = panelColor();
        const fade = Fade.of(priv.fade_now);
        const own: ?graphene.Rect = if (priv.body != null) self.applyFade() else null;
        if (own) |o| {
            snap.appendColor(&panel, &.{ .f_origin = .{ .f_x = 0, .f_y = 0 }, .f_size = .{ .f_width = width, .f_height = @min(bar_h, height) } });
            for (around(body_rect, o)) |r| appendRect(snap, &panel, r);
        } else {
            snap.appendColor(&panel, &.{ .f_origin = .{ .f_x = 0, .f_y = 0 }, .f_size = .{ .f_width = width, .f_height = height } });
        }

        // The bar, clipped to itself: a title taller than the bar (a huge
        // UI font) must not reach into the pane.
        snap.pushClip(&.{ .f_origin = .{ .f_x = 0, .f_y = 0 }, .f_size = .{ .f_width = width, .f_height = bar_h } });
        self.drawBar(snap, width);
        w.snapshotChild(priv.label.as(gtk.Widget), snap);
        self.drawIcon(snap);
        self.drawClose(snap, width);
        snap.pop();
        if (priv.body) |b| {
            w.snapshotChild(b, snap);
            // The pane fades `own` itself; a quad for the rest.
            if (own) |o| {
                for (around(body_rect, o)) |r| fade.append(snap, r);
            } else {
                fade.append(snap, body_rect);
            }
        }
        if (clip) snap.pop();
        self.drawCorners(snap);
    }

    /// What is left of `outer` around `inner`: the bands above and below
    /// it, then left and right of it. Empty ones have no size.
    fn around(outer: graphene.Rect, inner: graphene.Rect) [4]graphene.Rect {
        const x0 = outer.f_origin.f_x;
        const y0 = outer.f_origin.f_y;
        const x1 = x0 + outer.f_size.f_width;
        const y1 = y0 + outer.f_size.f_height;
        const l = std.math.clamp(inner.f_origin.f_x, x0, x1);
        const r = std.math.clamp(inner.f_origin.f_x + inner.f_size.f_width, l, x1);
        const t = std.math.clamp(inner.f_origin.f_y, y0, y1);
        const b = std.math.clamp(inner.f_origin.f_y + inner.f_size.f_height, t, y1);
        return .{
            .{ .f_origin = .{ .f_x = x0, .f_y = y0 }, .f_size = .{ .f_width = x1 - x0, .f_height = t - y0 } },
            .{ .f_origin = .{ .f_x = x0, .f_y = b }, .f_size = .{ .f_width = x1 - x0, .f_height = y1 - b } },
            .{ .f_origin = .{ .f_x = x0, .f_y = t }, .f_size = .{ .f_width = l - x0, .f_height = b - t } },
            .{ .f_origin = .{ .f_x = r, .f_y = t }, .f_size = .{ .f_width = x1 - r, .f_height = b - t } },
        };
    }

    fn appendRect(snap: *gtk.Snapshot, color: *const gdk.RGBA, r: graphene.Rect) void {
        if (r.f_size.f_width <= 0 or r.f_size.f_height <= 0) return;
        snap.appendColor(color, &r);
    }

    /// The rounded corners, painted over the square content: per corner,
    /// the strip's background outside the border's arc, the focus ring's
    /// arc (which that just covered) and the border's own arc (which the
    /// content covered).
    fn drawCorners(self: *Self, snap: *gtk.Snapshot) void {
        const w = self.as(gtk.Widget);
        const priv = self.private();
        const width: f32 = @floatFromInt(w.getWidth());
        const height: f32 = @floatFromInt(w.getHeight());
        // Widget coordinates start at the content box; the 1 px border
        // (style.css) is outside it.
        const border: f32 = 1;
        const radius: f32 = @floatCast(anim.pane_radius);
        const ring: f32 = if (priv.focused) 1 else 0;
        const box: graphene.Rect = .{
            .f_origin = .{ .f_x = -border, .f_y = -border },
            .f_size = .{ .f_width = width + 2 * border, .f_height = height + 2 * border },
        };
        if (box.f_size.f_width < 2 * radius or box.f_size.f_height < 2 * radius) return;
        var outline: gsk.RoundedRect = undefined;
        _ = outline.initFromRect(&box, radius);
        const strip = stripColor();
        const edge = if (priv.focused) palette.current().accent else palette.current().border;
        const widths: [4]f32 = @splat(border);
        const colors: [4]gdk.RGBA = @splat(edge);
        const size = radius + ring;
        const x0 = box.f_origin.f_x - ring;
        const y0 = box.f_origin.f_y - ring;
        const x1 = box.f_origin.f_x + box.f_size.f_width + ring - size;
        const y1 = box.f_origin.f_y + box.f_size.f_height + ring - size;
        const corners = [4]graphene.Point{
            .{ .f_x = x0, .f_y = y0 },
            .{ .f_x = x1, .f_y = y0 },
            .{ .f_x = x0, .f_y = y1 },
            .{ .f_x = x1, .f_y = y1 },
        };
        for (corners) |c| {
            snap.pushClip(&.{ .f_origin = c, .f_size = .{ .f_width = size, .f_height = size } });
            snap.appendOutsetShadow(&outline, &strip, 0, 0, radius, 0);
            if (priv.focused) snap.appendOutsetShadow(&outline, &edge, 0, 0, ring, 0);
            snap.appendBorder(&outline, &widths, &colors);
            snap.pop();
        }
    }

    // --- GObject ----------------------------------------------------------

    fn init(self: *Self, _: *Class) callconv(.c) void {
        const priv = self.private();
        priv.* = .{};
        const w = self.as(gtk.Widget);
        w.setFocusable(0);

        const label = gtk.Label.new("");
        label.setEllipsize(.end);
        label.setXalign(0);
        label.setSingleLineMode(1);
        label.as(gtk.Widget).addCssClass("pane-title");
        priv.label = label;
        label.as(gtk.Widget).setParent(w);

        const close_area = gtk.Box.new(.horizontal, 0).as(gtk.Widget);
        close_area.setCursorFromName("pointer");
        close_area.setParent(w);
        priv.close_area = close_area;

        // The bar's clicks, hover and tooltips (see the top comment).
        const bar_click = gtk.GestureClick.new();
        _ = gtk.GestureClick.signals.pressed.connect(bar_click, *Self, barPressed, self, .{});
        _ = gtk.GestureClick.signals.released.connect(bar_click, *Self, barReleased, self, .{});
        w.addController(bar_click.as(gtk.EventController));
        const motion = gtk.EventControllerMotion.new();
        _ = gtk.EventControllerMotion.signals.motion.connect(motion, *Self, onMotion, self, .{});
        // A pointer that arrives on the ✕ enters there and has not moved yet.
        _ = gtk.EventControllerMotion.signals.enter.connect(motion, *Self, onMotion, self, .{});
        _ = gtk.EventControllerMotion.signals.leave.connect(motion, *Self, onLeave, self, .{});
        w.addController(motion.as(gtk.EventController));
        w.setHasTooltip(1);
        _ = gtk.Widget.signals.query_tooltip.connect(w, *Self, onQueryTooltip, self, .{});

        const press = gtk.GestureClick.new();
        press.as(gtk.GestureSingle).setButton(0);
        press.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.GestureClick.signals.pressed.connect(press, *Self, gcPressed, self, .{});
        w.addController(press.as(gtk.EventController));
    }

    fn dispose(self: *Self) callconv(.c) void {
        const priv = self.private();
        self.stopFadeTick();
        priv.owner = null;
        if (priv.body) |b| {
            b.unparent();
            priv.body = null;
        }
        var child = self.as(gtk.Widget).getFirstChild();
        while (child) |c| {
            child = c.getNextSibling();
            c.unparent();
        }
        gobject.Object.virtual_methods.dispose.call(Class.parent, self.as(Parent));
    }

    fn finalize(self: *Self) callconv(.c) void {
        std.heap.c_allocator.free(self.private().id);
        if (self.private().full_title) |f| std.heap.c_allocator.free(f);
        gobject.Object.virtual_methods.finalize.call(Class.parent, self.as(Parent));
    }

    const C = Common(Self, Private);
    pub const as = C.as;
    pub const ref = C.ref;
    pub const unref = C.unref;
    const private = C.private;

    pub const Class = extern struct {
        parent_class: Parent.Class,
        var parent: *Parent.Class = undefined;
        pub const Instance = Self;
        pub const as = C.Class.as;

        fn init(class: *Class) callconv(.c) void {
            const wc = class.as(gtk.Widget.Class);
            gtk.Widget.Class.setCssName(wc, "pane-frame");
            gtk.Widget.virtual_methods.measure.implement(class, &measure);
            gtk.Widget.virtual_methods.size_allocate.implement(class, &sizeAllocate);
            gtk.Widget.virtual_methods.snapshot.implement(class, &snapshot);
            gobject.Object.virtual_methods.dispose.implement(class, &dispose);
            gobject.Object.virtual_methods.finalize.implement(class, &finalize);
        }
    };
};
