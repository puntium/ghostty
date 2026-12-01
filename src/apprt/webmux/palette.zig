//! The colours everything the shell draws itself is drawn in, for each
//! colour mode (Settings › theme):
//!
//!   - `dark`, `light`: the Electron client's two palettes
//!     (electron/ui/index.html `:root` and `[data-theme=light]`). The
//!     stylesheets carry these values themselves (dark by default, `.light`
//!     overrides); the constants here are their twins for what is drawn in
//!     code (workspace/frame.zig).
//!   - `gtk`: the colours of the GTK theme in use, read from its named
//!     colours (`refresh`). A dark or a light theme is told apart by its
//!     background, the stylesheets' matching half applies, and an overlay
//!     stylesheet (palette.css, which refers to the `webmux_*` named
//!     colours defined here) replaces the colours on top of it. The
//!     terminal takes its background, text and selection from the theme and
//!     keeps the ANSI palette of the matching built-in scheme
//!     (`config.zig`).
//!
//! The pane title bar is drawn in code from this palette in every mode and
//! does not follow the GTK theme's widget styles (frame.zig); the one widget
//! in it, the title's label, is styled by a provider above the user's
//! stylesheet (`title_css`).
const std = @import("std");
const gdk = @import("gdk");
const gobject = @import("gobject");
const gtk = @import("gtk");

const log = std.log.scoped(.webmux_palette);

pub const Mode = enum { dark, light, gtk };

pub const Palette = struct {
    /// Which half of the stylesheets, and which ANSI palette, goes with it.
    dark: bool,
    /// `--bg`: the window, and what shows between panes.
    bg: gdk.RGBA,
    /// `--panel`: a pane's own background, the terminal's included.
    panel: gdk.RGBA,
    /// `--border`.
    border: gdk.RGBA,
    /// `--text`: chrome text.
    text: gdk.RGBA,
    /// The terminal's default text colour.
    term_text: gdk.RGBA,
    /// `--accent`: the focus ring, links, selections.
    accent: gdk.RGBA,
    /// `--accent-yellow`: the focused pane's title, and its bar's tint.
    title_focus: gdk.RGBA,
    /// `--danger`: the ✕ under the pointer.
    danger: gdk.RGBA,
    /// Status colours of the header pills.
    ok: gdk.RGBA,
    warn: gdk.RGBA,
};

pub fn rgb(r: u8, g: u8, b: u8) gdk.RGBA {
    return .{
        .f_red = @as(f32, @floatFromInt(r)) / 255,
        .f_green = @as(f32, @floatFromInt(g)) / 255,
        .f_blue = @as(f32, @floatFromInt(b)) / 255,
        .f_alpha = 1,
    };
}

pub const dark_palette: Palette = .{
    .dark = true,
    .bg = rgb(0x16, 0x16, 0x1e),
    .panel = rgb(0x1f, 0x1f, 0x2b),
    .border = rgb(0x34, 0x34, 0x4a),
    .text = rgb(0xc8, 0xc8, 0xd8),
    .term_text = rgb(0xff, 0xff, 0xff),
    .accent = rgb(0x7a, 0xa2, 0xf7),
    .title_focus = rgb(0xe0, 0xaf, 0x68),
    .danger = rgb(0xf7, 0x76, 0x8e),
    .ok = rgb(0x9e, 0xce, 0x6a),
    .warn = rgb(0xe0, 0xaf, 0x68),
};

pub const light_palette: Palette = .{
    .dark = false,
    .bg = rgb(0xdf, 0xe1, 0xe8),
    .panel = rgb(0xf4, 0xf5, 0xf9),
    .border = rgb(0xc4, 0xc8, 0xd8),
    .text = rgb(0x34, 0x3b, 0x58),
    .term_text = rgb(0x34, 0x3b, 0x58),
    .accent = rgb(0x2e, 0x7d, 0xe9),
    .title_focus = rgb(0x8c, 0x6c, 0x3e),
    .danger = rgb(0xc8, 0x28, 0x3f),
    .ok = rgb(0x55, 0xa8, 0x68),
    .warn = rgb(0x8c, 0x6c, 0x3e),
};

var mode: Mode = .dark;
var gtk_palette: Palette = dark_palette;

pub fn currentMode() Mode {
    return mode;
}

/// The palette of the mode in use.
pub fn current() *const Palette {
    return switch (mode) {
        .dark => &dark_palette,
        .light => &light_palette,
        .gtk => &gtk_palette,
    };
}

// ---------------------------------------------------------------------------
// Pure colour arithmetic
// ---------------------------------------------------------------------------

/// `over` drawn on `under` (which is opaque), as an opaque colour.
pub fn composite(over: gdk.RGBA, under: gdk.RGBA) gdk.RGBA {
    const a = std.math.clamp(over.f_alpha, 0, 1);
    return .{
        .f_red = over.f_red * a + under.f_red * (1 - a),
        .f_green = over.f_green * a + under.f_green * (1 - a),
        .f_blue = over.f_blue * a + under.f_blue * (1 - a),
        .f_alpha = 1,
    };
}

pub fn opaque_(c: gdk.RGBA) gdk.RGBA {
    return .{ .f_red = c.f_red, .f_green = c.f_green, .f_blue = c.f_blue, .f_alpha = 1 };
}

pub fn withAlpha(c: gdk.RGBA, a: f32) gdk.RGBA {
    return .{ .f_red = c.f_red, .f_green = c.f_green, .f_blue = c.f_blue, .f_alpha = c.f_alpha * a };
}

/// Relative luminance (sRGB coefficients on the encoded values: enough to
/// tell a dark background from a light one).
pub fn luminance(c: gdk.RGBA) f32 {
    return 0.2126 * c.f_red + 0.7152 * c.f_green + 0.0722 * c.f_blue;
}

/// `#rrggbb` of an opaque colour.
pub fn hex(c: gdk.RGBA) [7]u8 {
    var out: [7]u8 = undefined;
    const ch = struct {
        fn f(v: f32) u8 {
            return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
        }
    }.f;
    _ = std.fmt.bufPrint(&out, "#{x:0>2}{x:0>2}{x:0>2}", .{ ch(c.f_red), ch(c.f_green), ch(c.f_blue) }) catch unreachable;
    return out;
}

/// What a theme said, by role; null where it defines no such colour.
pub const ThemeColors = struct {
    bg: ?gdk.RGBA = null,
    base: ?gdk.RGBA = null,
    fg: ?gdk.RGBA = null,
    text: ?gdk.RGBA = null,
    selected_bg: ?gdk.RGBA = null,
    borders: ?gdk.RGBA = null,
    @"error": ?gdk.RGBA = null,
    warning: ?gdk.RGBA = null,
    success: ?gdk.RGBA = null,
};

/// The palette for a theme's colours. Whatever the theme leaves out comes
/// from the built-in palette of the same darkness; translucent colours
/// (a selection at half opacity, a border that darkens what is under it)
/// are resolved against what they are drawn on here.
pub fn derive(t: ThemeColors) Palette {
    // Dark or light is the pane background's call (or the window's).
    const probe = t.base orelse t.bg;
    const is_dark = if (probe) |c| luminance(c) < 0.5 else true;
    const base: *const Palette = if (is_dark) &dark_palette else &light_palette;

    const bg = if (t.bg) |c| composite(c, base.bg) else base.bg;
    const panel = if (t.base) |c| composite(c, bg) else if (t.bg != null) bg else base.panel;
    const text = if (t.fg) |c| composite(c, bg) else base.text;
    return .{
        .dark = is_dark,
        .bg = bg,
        .panel = panel,
        .border = border: {
            // A fifth of the way from the background to the text, unless
            // the theme has a border colour that shows: some themes'
            // `borders` only darkens what is under it, and a pane's outline
            // or a divider in it would vanish against the window.
            const mixed = composite(withAlpha(text, 0.2), bg);
            const c = t.borders orelse break :border mixed;
            const own = composite(c, bg);
            break :border if (@abs(luminance(own) - luminance(bg)) < 0.04) mixed else own;
        },
        .text = text,
        .term_text = if (t.text) |c| composite(c, panel) else text,
        // A selection colour is often translucent; as an accent it is the
        // hue that counts.
        .accent = if (t.selected_bg) |c| opaque_(c) else base.accent,
        .title_focus = if (t.selected_bg) |c| opaque_(c) else base.title_focus,
        .danger = if (t.@"error") |c| opaque_(c) else base.danger,
        .ok = if (t.success) |c| opaque_(c) else base.ok,
        .warn = if (t.warning) |c| opaque_(c) else base.warn,
    };
}

// ---------------------------------------------------------------------------
// GTK: reading the theme, and the stylesheets that follow the palette
// ---------------------------------------------------------------------------

/// Named colours by role, most specific first: the classic names a GTK
/// theme defines (libadwaita defines them too, as aliases of its own),
/// then libadwaita's.
const names = struct {
    const bg = [_][:0]const u8{ "theme_bg_color", "window_bg_color" };
    const base = [_][:0]const u8{ "theme_base_color", "view_bg_color" };
    const fg = [_][:0]const u8{ "theme_fg_color", "window_fg_color" };
    const text = [_][:0]const u8{ "theme_text_color", "view_fg_color" };
    const selected_bg = [_][:0]const u8{ "theme_selected_bg_color", "accent_bg_color" };
    const borders = [_][:0]const u8{"borders"};
    const @"error" = [_][:0]const u8{ "error_color", "error_bg_color", "destructive_bg_color" };
    const warning = [_][:0]const u8{ "warning_color", "warning_bg_color" };
    const success = [_][:0]const u8{ "success_color", "success_bg_color" };
};

fn lookup(ctx: *gtk.StyleContext, comptime list: []const [:0]const u8) ?gdk.RGBA {
    inline for (list) |name| {
        var c: gdk.RGBA = undefined;
        if (ctx.lookupColor(name.ptr, &c) != 0) return c;
    }
    return null;
}

/// Read the theme's named colours as the display's stylesheets define them
/// now (theme, application and the user's gtk.css alike).
fn readTheme() ThemeColors {
    // Any widget's style context sees the display's providers; this one is
    // never shown.
    const probe = gtk.Label.new("");
    _ = probe.as(gobject.Object).refSink();
    defer probe.as(gobject.Object).unref();
    const ctx = probe.as(gtk.Widget).getStyleContext();
    return .{
        .bg = lookup(ctx, &names.bg),
        .base = lookup(ctx, &names.base),
        .fg = lookup(ctx, &names.fg),
        .text = lookup(ctx, &names.text),
        .selected_bg = lookup(ctx, &names.selected_bg),
        .borders = lookup(ctx, &names.borders),
        .@"error" = lookup(ctx, &names.@"error"),
        .warning = lookup(ctx, &names.warning),
        .success = lookup(ctx, &names.success),
    };
}

/// Above the user's stylesheet (~/.config/gtk-4.0/gtk.css, priority USER),
/// where every stylesheet of the shell goes: its rules are for its own
/// widgets, and a stylesheet at USER wins over one at APPLICATION whatever
/// the selectors, so a theme's `* { padding: 0 }` or its idea of a button
/// would otherwise reshape them.
pub const priority_fixed = gtk.STYLE_PROVIDER_PRIORITY_USER + 1;
/// Above all of those: the `gtk` mode's colours.
const priority_overlay = priority_fixed + 1;

var title_provider: ?*gtk.CssProvider = null;
var overlay_provider: ?*gtk.CssProvider = null;
var overlay_on = false;
var listeners: std.ArrayList(Listener) = .empty;

const Listener = struct {
    ctx: ?*anyopaque,
    func: *const fn (ctx: ?*anyopaque) void,
};

/// Call `func` after every change of the palette (mode or theme). For what
/// draws in code and caches nothing but needs a redraw, or bakes colours in.
pub fn subscribe(ctx: ?*anyopaque, func: *const fn (ctx: ?*anyopaque) void) void {
    listeners.append(std.heap.c_allocator, .{ .ctx = ctx, .func = func }) catch {};
}

pub fn unsubscribe(ctx: ?*anyopaque) void {
    var i: usize = 0;
    while (i < listeners.items.len) {
        if (listeners.items[i].ctx == ctx) _ = listeners.swapRemove(i) else i += 1;
    }
}

/// Switch the colour mode. In `gtk` mode the theme is read now; `refresh`
/// reads it again.
pub fn setMode(m: Mode) void {
    mode = m;
    refresh();
}

/// Bring everything in line with the mode and, in `gtk` mode, with the
/// theme as it is now. Returns nothing; the stylesheets are reloaded and
/// the listeners called either way (cheap, and rare).
pub fn refresh() void {
    const display = gdk.Display.getDefault() orelse return;
    if (mode == .gtk) {
        // Read with the overlay off: it defines no theme colour, but a
        // provider that is being replaced should not take part.
        gtk_palette = derive(readTheme());
    }
    applyTitleCss(display);
    applyOverlay(display);
    // A copy: a listener may unsubscribe.
    const snapshot = std.heap.c_allocator.dupe(Listener, listeners.items) catch return;
    defer std.heap.c_allocator.free(snapshot);
    for (snapshot) |l| l.func(l.ctx);
}

/// The pane title's label (frame.zig): everything a theme could have set
/// on it is dropped, then its size and colours given. The rest of the bar
/// is drawn, not styled.
fn titleCss(buf: []u8, p: *const Palette) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf,
        \\pane-frame > label.pane-title {{
        \\  all: unset;
        \\  font-size: 12px;
        \\  font-weight: normal;
        \\  color: {s};
        \\}}
        \\pane-frame.focused > label.pane-title {{
        \\  font-weight: 600;
        \\  color: {s};
        \\}}
        \\
    , .{ hex(p.text), hex(p.title_focus) }, 0) catch unreachable;
}

fn applyTitleCss(display: *gdk.Display) void {
    const provider = title_provider orelse blk: {
        const p = gtk.CssProvider.new();
        gtk.StyleContext.addProviderForDisplay(display, p.as(gtk.StyleProvider), priority_fixed);
        title_provider = p;
        break :blk p;
    };
    var buf: [512]u8 = undefined;
    provider.loadFromString(titleCss(&buf, current()).ptr);
}

fn overlayCss(alloc: std.mem.Allocator, p: *const Palette) ![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    inline for (.{
        .{ "bg", p.bg },
        .{ "panel", p.panel },
        .{ "border", p.border },
        .{ "text", p.text },
        .{ "accent", p.accent },
        .{ "title_focus", p.title_focus },
        .{ "danger", p.danger },
        .{ "ok", p.ok },
        .{ "warn", p.warn },
    }) |entry| {
        try out.print(alloc, "@define-color webmux_{s} {s};\n", .{ entry[0], hex(entry[1]) });
    }
    try out.appendSlice(alloc, @embedFile("palette.css"));
    return out.toOwnedSliceSentinel(alloc, 0);
}

fn applyOverlay(display: *gdk.Display) void {
    const want = mode == .gtk;
    if (!want) {
        if (overlay_on) {
            gtk.StyleContext.removeProviderForDisplay(display, overlay_provider.?.as(gtk.StyleProvider));
            overlay_on = false;
        }
        return;
    }
    const provider = overlay_provider orelse blk: {
        const p = gtk.CssProvider.new();
        overlay_provider = p;
        break :blk p;
    };
    const css = overlayCss(std.heap.c_allocator, &gtk_palette) catch return;
    defer std.heap.c_allocator.free(css);
    provider.loadFromString(css.ptr);
    if (!overlay_on) {
        gtk.StyleContext.addProviderForDisplay(display, provider.as(gtk.StyleProvider), priority_overlay);
        overlay_on = true;
    }
}

// ---------------------------------------------------------------------------

test "composite and hex" {
    const t = std.testing;
    const half_white: gdk.RGBA = .{ .f_red = 1, .f_green = 1, .f_blue = 1, .f_alpha = 0.5 };
    try t.expectEqualStrings("#808080", &hex(composite(half_white, rgb(0, 0, 0))));
    try t.expectEqualStrings("#1f1f2b", &hex(dark_palette.panel));
    try t.expectEqualStrings("#f4f5f9", &hex(light_palette.panel));
}

test "derive: a dark theme with translucent selection and borders" {
    const t = std.testing;
    // The Dracula GTK theme's named colours.
    const p = derive(.{
        .bg = rgb(0x1e, 0x1f, 0x29),
        .base = rgb(0x28, 0x2a, 0x36),
        .fg = rgb(0xf8, 0xf8, 0xf2),
        .text = rgb(0xf8, 0xf8, 0xf2),
        .selected_bg = .{ .f_red = 189.0 / 255.0, .f_green = 147.0 / 255.0, .f_blue = 249.0 / 255.0, .f_alpha = 0.5 },
        .borders = .{ .f_red = 25.0 / 255.0, .f_green = 26.0 / 255.0, .f_blue = 34.0 / 255.0, .f_alpha = 0.9 },
        .@"error" = rgb(0xff, 0x3c, 0x3c),
    });
    try t.expect(p.dark);
    try t.expectEqualStrings("#1e1f29", &hex(p.bg));
    try t.expectEqualStrings("#282a36", &hex(p.panel));
    try t.expectEqualStrings("#f8f8f2", &hex(p.text));
    try t.expectEqualStrings("#bd93f9", &hex(p.accent));
    // Its `borders` is the background a shade darker: not used.
    try t.expectEqualStrings("#4a4a51", &hex(p.border));
    try t.expectEqualStrings("#ff3c3c", &hex(p.danger));
    // Not in the theme: the built-in dark value.
    try t.expectEqualStrings("#9ece6a", &hex(p.ok));
}

test "derive: a light theme, and a theme that says nothing" {
    const t = std.testing;
    const p = derive(.{ .bg = rgb(0xfa, 0xfa, 0xfa), .base = rgb(0xff, 0xff, 0xff), .fg = rgb(0x20, 0x20, 0x20) });
    try t.expect(!p.dark);
    try t.expectEqualStrings("#ffffff", &hex(p.panel));
    try t.expectEqualStrings("#2e7de9", &hex(p.accent));
    // A fifth of the way from #fafafa to #202020.
    try t.expectEqualStrings("#cecece", &hex(p.border));
    try t.expectEqualStrings("#202020", &hex(p.term_text));

    const none = derive(.{});
    try t.expect(none.dark);
    try t.expectEqualStrings("#16161e", &hex(none.bg));
    try t.expectEqualStrings("#1f1f2b", &hex(none.panel));
}

test "title css names both states" {
    var buf: [512]u8 = undefined;
    const css = titleCss(&buf, &light_palette);
    try std.testing.expect(std.mem.indexOf(u8, css, "color: #343b58;") != null);
    try std.testing.expect(std.mem.indexOf(u8, css, "color: #8c6c3e;") != null);
    try std.testing.expect(std.mem.indexOf(u8, css, "all: unset;") != null);
}
