//! Idiomatic Zig wrappers over GTK4, GDK4, Pango and gtk4-layer-shell.

pub const gdk = @import("gdk.zig");
pub const pango = @import("pango.zig");
pub const layer_shell = @import("layer_shell.zig");
pub const widgets = @import("widgets.zig");
pub const signal = @import("signal.zig");

pub const connect = signal.connect;
pub const connectId = signal.connectId;

pub const style_provider_priority_user = widgets.style_provider_priority_user;

pub const Align = widgets.Align;
pub const Orientation = widgets.Orientation;
pub const Overflow = widgets.Overflow;
pub const ContentFit = widgets.ContentFit;
pub const SelectionMode = widgets.SelectionMode;
pub const Policy = widgets.Policy;
pub const PropagationPhase = widgets.PropagationPhase;
pub const EventSequenceState = widgets.EventSequenceState;
pub const Rect = widgets.Rect;
pub const SizeRequest = widgets.SizeRequest;
pub const SelectionBounds = widgets.SelectionBounds;

pub const Widget = widgets.Widget;
pub const Application = widgets.Application;
pub const Window = widgets.Window;
pub const Box = widgets.Box;
pub const Overlay = widgets.Overlay;
pub const Label = widgets.Label;
pub const Image = widgets.Image;
pub const Picture = widgets.Picture;
pub const Text = widgets.Text;
pub const Editable = widgets.Editable;
pub const ListBox = widgets.ListBox;
pub const ListBoxRow = widgets.ListBoxRow;
pub const FlowBox = widgets.FlowBox;
pub const FlowBoxChild = widgets.FlowBoxChild;
pub const ScrolledWindow = widgets.ScrolledWindow;
pub const Adjustment = widgets.Adjustment;
pub const CssProvider = widgets.CssProvider;
pub const Settings = widgets.Settings;
pub const EventController = widgets.EventController;
pub const EventControllerKey = widgets.EventControllerKey;

pub const widget = widgets.widget;
pub const editable = widgets.editable;
pub const setVisible = widgets.setVisible;
pub const isVisible = widgets.isVisible;
pub const addClass = widgets.addClass;
pub const setClass = widgets.setClass;
pub const setHexpand = widgets.setHexpand;
pub const setVexpand = widgets.setVexpand;
pub const setHalign = widgets.setHalign;
pub const setValign = widgets.setValign;
pub const setFocusable = widgets.setFocusable;
pub const unfocusable = widgets.unfocusable;
pub const setSizeRequest = widgets.setSizeRequest;
pub const append = widgets.append;
pub const hbox = widgets.hbox;
pub const vbox = widgets.vbox;
pub const label = widgets.label;
pub const listBox = widgets.listBox;
pub const listBoxRow = widgets.listBoxRow;
pub const flowBox = widgets.flowBox;
pub const scrolledWindow = widgets.scrolledWindow;
pub const textField = widgets.textField;
pub const picture = widgets.picture;
pub const imageFromPaintable = widgets.imageFromPaintable;
pub const imageFromGicon = widgets.imageFromGicon;
pub const imageFromIconName = widgets.imageFromIconName;
pub const pictureFromPaintable = widgets.pictureFromPaintable;
pub const overlay = widgets.overlay;
pub const window = widgets.window;
pub const plainWindow = widgets.plainWindow;

test {
    const std = @import("std");
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(gdk);
    std.testing.refAllDecls(pango);
    std.testing.refAllDecls(layer_shell);
    std.testing.refAllDecls(widgets);
    std.testing.refAllDecls(signal);
}
