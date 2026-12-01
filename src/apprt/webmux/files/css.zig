//! The file browser's stylesheet (files.css), installed once for the
//! display above the user's stylesheet (`palette.priority_fixed`; one line
//! in application.zig).
const gdk = @import("gdk");
const gtk = @import("gtk");

var provider: ?*gtk.CssProvider = null;

pub fn install(display: *gdk.Display) void {
    if (provider != null) return;
    const p = gtk.CssProvider.new();
    p.loadFromString(@embedFile("files.css"));
    gtk.StyleContext.addProviderForDisplay(display, p.as(gtk.StyleProvider), @import("../palette.zig").priority_fixed);
    provider = p;
}
