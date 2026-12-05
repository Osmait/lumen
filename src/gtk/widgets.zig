//! Typed GTK4 widget, window, CSS provider, settings and controller wrappers.

const std = @import("std");
const assert = std.debug.assert;
const c = @import("c");
const glib = @import("glib");
const gdk = @import("gdk.zig");
const pango = @import("pango.zig");

pub const style_provider_priority_user: c_uint = c.GTK_STYLE_PROVIDER_PRIORITY_USER;

/// GtkAlign. Non-exhaustive because `valign` reads it back from GTK, which
/// may hold a value a newer GTK added; `fill` is every widget's default.
pub const Align = enum(c_int) {
    fill = c.GTK_ALIGN_FILL,
    start = c.GTK_ALIGN_START,
    end = c.GTK_ALIGN_END,
    center = c.GTK_ALIGN_CENTER,
    baseline_fill = c.GTK_ALIGN_BASELINE_FILL,
    baseline_center = c.GTK_ALIGN_BASELINE_CENTER,
    _,
};

pub const Orientation = enum(c_int) {
    horizontal = c.GTK_ORIENTATION_HORIZONTAL,
    vertical = c.GTK_ORIENTATION_VERTICAL,
};

pub const Overflow = enum(c_int) {
    hidden = c.GTK_OVERFLOW_HIDDEN,
};

pub const ContentFit = enum(c_int) {
    cover = c.GTK_CONTENT_FIT_COVER,
    scale_down = c.GTK_CONTENT_FIT_SCALE_DOWN,
};

pub const SelectionMode = enum(c_int) {
    single = c.GTK_SELECTION_SINGLE,
};

pub const Policy = enum(c_int) {
    automatic = c.GTK_POLICY_AUTOMATIC,
    never = c.GTK_POLICY_NEVER,
};

pub const PropagationPhase = enum(c_int) {
    capture = c.GTK_PHASE_CAPTURE,
};

pub const EventSequenceState = enum(c_int) {
    claimed = c.GTK_EVENT_SEQUENCE_CLAIMED,
};

pub const Rect = extern struct {
    origin: extern struct { x: f32, y: f32 },
    size: extern struct { width: f32, height: f32 },
};

comptime {
    assert(@sizeOf(Rect) == @sizeOf(c.graphene_rect_t));
}

pub const SizeRequest = struct {
    width: c_int,
    height: c_int,
};

pub const SelectionBounds = struct {
    start: c_int,
    end: c_int,
};

pub const Widget = opaque {
    pub fn setVisible(self: *Widget, visible: bool) void {
        c.gtk_widget_set_visible(@ptrCast(self), @intFromBool(visible));
    }

    pub fn isVisible(self: *Widget) bool {
        return c.gtk_widget_get_visible(@ptrCast(self)) != 0;
    }

    pub fn grabFocus(self: *Widget) bool {
        return c.gtk_widget_grab_focus(@ptrCast(self)) != 0;
    }

    pub fn hasFocus(self: *Widget) bool {
        return c.gtk_widget_has_focus(@ptrCast(self)) != 0;
    }

    pub fn addCssClass(self: *Widget, class_name: [*:0]const u8) void {
        c.gtk_widget_add_css_class(@ptrCast(self), class_name);
    }

    pub fn removeCssClass(self: *Widget, class_name: [*:0]const u8) void {
        c.gtk_widget_remove_css_class(@ptrCast(self), class_name);
    }

    pub fn setCssClass(self: *Widget, class_name: [*:0]const u8, on: bool) void {
        if (on) {
            self.addCssClass(class_name);
        } else {
            self.removeCssClass(class_name);
        }
    }

    pub fn setHexpand(self: *Widget, expand: bool) void {
        c.gtk_widget_set_hexpand(@ptrCast(self), @intFromBool(expand));
    }

    pub fn setVexpand(self: *Widget, expand: bool) void {
        c.gtk_widget_set_vexpand(@ptrCast(self), @intFromBool(expand));
    }

    pub fn setHalign(self: *Widget, alignment: Align) void {
        c.gtk_widget_set_halign(@ptrCast(self), @backingInt(alignment));
    }

    pub fn setValign(self: *Widget, alignment: Align) void {
        c.gtk_widget_set_valign(@ptrCast(self), @backingInt(alignment));
    }

    pub fn valign(self: *Widget) Align {
        return @fromBackingInt(@intCast(c.gtk_widget_get_valign(@ptrCast(self))));
    }

    pub fn lastChild(self: *Widget) ?*Widget {
        return @ptrCast(c.gtk_widget_get_last_child(@ptrCast(self)) orelse return null);
    }

    pub fn prevSibling(self: *Widget) ?*Widget {
        return @ptrCast(c.gtk_widget_get_prev_sibling(@ptrCast(self)) orelse return null);
    }

    pub fn parent(self: *Widget) ?*Widget {
        return @ptrCast(c.gtk_widget_get_parent(@ptrCast(self)) orelse return null);
    }

    pub fn sizeRequest(self: *Widget) SizeRequest {
        var w: c_int = 0;
        var h: c_int = 0;
        c.gtk_widget_get_size_request(@ptrCast(self), &w, &h);
        return .{ .width = w, .height = h };
    }

    pub fn setSizeRequest(self: *Widget, width_px: c_int, height_px: c_int) void {
        c.gtk_widget_set_size_request(@ptrCast(self), width_px, height_px);
    }

    pub fn scaleFactor(self: *Widget) c_int {
        return c.gtk_widget_get_scale_factor(@ptrCast(self));
    }

    pub fn setMarginBottom(self: *Widget, margin_px: c_int) void {
        c.gtk_widget_set_margin_bottom(@ptrCast(self), margin_px);
    }

    pub fn setFocusable(self: *Widget, focusable: bool) void {
        c.gtk_widget_set_focusable(@ptrCast(self), @intFromBool(focusable));
    }

    pub fn setFocusOnClick(self: *Widget, focus_on_click: bool) void {
        c.gtk_widget_set_focus_on_click(@ptrCast(self), @intFromBool(focus_on_click));
    }

    pub fn setOverflow(self: *Widget, overflow: Overflow) void {
        c.gtk_widget_set_overflow(@ptrCast(self), @backingInt(overflow));
    }

    pub fn setCursorFromName(self: *Widget, name: ?[*:0]const u8) void {
        c.gtk_widget_set_cursor_from_name(@ptrCast(self), name);
    }

    pub fn setTooltipText(self: *Widget, text: ?[*:0]const u8) void {
        c.gtk_widget_set_tooltip_text(@ptrCast(self), text);
    }

    pub fn frameClock(self: *Widget) ?*gdk.FrameClock {
        return @ptrCast(c.gtk_widget_get_frame_clock(@ptrCast(self)) orelse return null);
    }

    pub fn addController(self: *Widget, controller: *EventController) void {
        c.gtk_widget_add_controller(@ptrCast(self), @ptrCast(controller));
    }

    pub fn computeBounds(self: *Widget, target: *Widget) ?Rect {
        var raw: c.graphene_rect_t = undefined;
        if (c.gtk_widget_compute_bounds(@ptrCast(self), @ptrCast(target), &raw) == 0) {
            return null;
        }
        return .{
            .origin = .{ .x = raw.origin.x, .y = raw.origin.y },
            .size = .{ .width = raw.size.width, .height = raw.size.height },
        };
    }

    pub fn addTickCallback(
        self: *Widget,
        comptime T: type,
        context: *T,
        comptime callback: fn (*T) bool,
    ) c_uint {
        const Trampoline = struct {
            fn call(_: ?*c.GtkWidget, _: ?*c.GdkFrameClock, data: ?*anyopaque) callconv(.c) c.gboolean {
                const ctx: *T = @ptrCast(@alignCast(data.?));
                return @intFromBool(callback(ctx));
            }
        };
        return c.gtk_widget_add_tick_callback(@ptrCast(self), &Trampoline.call, context, null);
    }

    pub fn removeTickCallback(self: *Widget, id: c_uint) void {
        c.gtk_widget_remove_tick_callback(@ptrCast(self), id);
    }

    pub fn realize(self: *Widget) void {
        c.gtk_widget_realize(@ptrCast(self));
    }

    pub fn measureMinimum(self: *Widget, orientation: Orientation, for_size: c_int) c_int {
        var min_px: c_int = 0;
        c.gtk_widget_measure(@ptrCast(self), @backingInt(orientation), for_size, &min_px, null, null, null);
        return min_px;
    }
};

pub const Application = opaque {
    pub fn new(id: [*:0]const u8, flags: glib.ApplicationFlags) ?*Application {
        return @ptrCast(c.gtk_application_new(id, flags.toRaw()) orelse return null);
    }

    pub fn asGApplication(self: *Application) *glib.Application {
        return @ptrCast(self);
    }

    pub fn unref(self: *Application) void {
        glib.object.unref(self);
    }
};

pub const Window = opaque {
    pub fn new(application: *Application) *Window {
        return @ptrCast(c.gtk_application_window_new(@ptrCast(application)));
    }

    pub fn newPlain() *Window {
        return @ptrCast(c.gtk_window_new());
    }

    pub fn setTitle(self: *Window, title: [*:0]const u8) void {
        c.gtk_window_set_title(@ptrCast(self), title);
    }

    pub fn setResizable(self: *Window, resizable: bool) void {
        c.gtk_window_set_resizable(@ptrCast(self), @intFromBool(resizable));
    }

    pub fn setDecorated(self: *Window, decorated: bool) void {
        c.gtk_window_set_decorated(@ptrCast(self), @intFromBool(decorated));
    }

    pub fn setDefaultSize(self: *Window, width_px: c_int, height_px: c_int) void {
        c.gtk_window_set_default_size(@ptrCast(self), width_px, height_px);
    }

    pub fn setChild(self: *Window, child: *Widget) void {
        c.gtk_window_set_child(@ptrCast(self), @ptrCast(child));
    }

    pub fn present(self: *Window) void {
        c.gtk_window_present(@ptrCast(self));
    }

    pub fn surface(self: *Window) ?*gdk.Surface {
        return @ptrCast(c.gtk_native_get_surface(@ptrCast(self)) orelse return null);
    }
};

pub const Box = opaque {
    pub fn new(orientation: Orientation, spacing_px: c_int) *Box {
        return @ptrCast(c.gtk_box_new(@backingInt(orientation), spacing_px));
    }

    pub fn append(self: *Box, child: *Widget) void {
        c.gtk_box_append(@ptrCast(self), @ptrCast(child));
    }

    pub fn prepend(self: *Box, child: *Widget) void {
        c.gtk_box_prepend(@ptrCast(self), @ptrCast(child));
    }

    pub fn remove(self: *Box, child: *Widget) void {
        c.gtk_box_remove(@ptrCast(self), @ptrCast(child));
    }

    pub fn reorderChildAfter(self: *Box, child: *Widget, after: ?*Widget) void {
        c.gtk_box_reorder_child_after(@ptrCast(self), @ptrCast(child), @ptrCast(after));
    }

    pub fn setHomogeneous(self: *Box, homogeneous: bool) void {
        c.gtk_box_set_homogeneous(@ptrCast(self), @intFromBool(homogeneous));
    }

    pub fn setSpacing(self: *Box, spacing_px: c_int) void {
        c.gtk_box_set_spacing(@ptrCast(self), spacing_px);
    }

    pub fn setOrientation(self: *Box, orientation: Orientation) void {
        c.gtk_orientable_set_orientation(self, @backingInt(orientation));
    }
};

pub const Overlay = opaque {
    pub fn new() *Overlay {
        return @ptrCast(c.gtk_overlay_new());
    }

    pub fn setChild(self: *Overlay, child: *Widget) void {
        c.gtk_overlay_set_child(@ptrCast(self), @ptrCast(child));
    }

    pub fn addOverlay(self: *Overlay, overlay_widget: *Widget) void {
        c.gtk_overlay_add_overlay(@ptrCast(self), @ptrCast(overlay_widget));
    }
};

pub const Label = opaque {
    pub fn new(initial_text: ?[*:0]const u8) *Label {
        return @ptrCast(c.gtk_label_new(initial_text));
    }

    pub fn setText(self: *Label, new_text: [*:0]const u8) void {
        c.gtk_label_set_text(@ptrCast(self), new_text);
    }

    pub fn text(self: *Label) [:0]const u8 {
        return std.mem.span(c.gtk_label_get_text(@ptrCast(self)));
    }

    pub fn setMarkup(self: *Label, markup: [*:0]const u8) void {
        c.gtk_label_set_markup(@ptrCast(self), markup);
    }

    pub fn setXalign(self: *Label, x: f32) void {
        c.gtk_label_set_xalign(@ptrCast(self), x);
    }

    pub fn setYalign(self: *Label, y: f32) void {
        c.gtk_label_set_yalign(@ptrCast(self), y);
    }

    pub fn setEllipsize(self: *Label, mode: pango.EllipsizeMode) void {
        c.gtk_label_set_ellipsize(@ptrCast(self), @backingInt(mode));
    }

    pub fn setMaxWidthChars(self: *Label, chars: c_int) void {
        c.gtk_label_set_max_width_chars(@ptrCast(self), chars);
    }

    pub fn setWrap(self: *Label, wrap: bool) void {
        c.gtk_label_set_wrap(@ptrCast(self), @intFromBool(wrap));
    }

    pub fn setWrapMode(self: *Label, mode: pango.WrapMode) void {
        c.gtk_label_set_wrap_mode(@ptrCast(self), @backingInt(mode));
    }
};

pub const Image = opaque {
    pub fn fromIconName(name: ?[*:0]const u8) *Image {
        return @ptrCast(c.gtk_image_new_from_icon_name(name));
    }

    pub fn fromGicon(icon: glib.Icon) *Image {
        return @ptrCast(c.gtk_image_new_from_gicon(icon.raw()));
    }

    pub fn fromPaintable(paintable: ?*anyopaque) *Image {
        return @ptrCast(c.gtk_image_new_from_paintable(paintable));
    }

    pub fn setPixelSize(self: *Image, size_px: c_int) void {
        c.gtk_image_set_pixel_size(@ptrCast(self), size_px);
    }
};

pub const Picture = opaque {
    pub fn new() *Picture {
        return @ptrCast(c.gtk_picture_new());
    }

    pub fn fromPaintable(paintable: ?*anyopaque) *Picture {
        return @ptrCast(c.gtk_picture_new_for_paintable(paintable));
    }

    pub fn setPaintable(self: *Picture, paintable: ?*anyopaque) void {
        c.gtk_picture_set_paintable(@ptrCast(self), paintable);
    }

    pub fn setContentFit(self: *Picture, fit: ContentFit) void {
        c.gtk_picture_set_content_fit(@ptrCast(self), @backingInt(fit));
    }
};

pub const Text = opaque {
    pub fn new() *Text {
        return @ptrCast(c.gtk_text_new());
    }

    pub fn setPlaceholderText(self: *Text, placeholder: ?[*:0]const u8) void {
        c.gtk_text_set_placeholder_text(@ptrCast(self), placeholder);
    }

    pub fn setVisibility(self: *Text, visible: bool) void {
        c.gtk_text_set_visibility(@ptrCast(self), @intFromBool(visible));
    }

    pub fn grabFocusWithoutSelecting(self: *Text) bool {
        return c.gtk_text_grab_focus_without_selecting(@ptrCast(self)) != 0;
    }

    pub fn asEditable(self: *Text) *Editable {
        return @ptrCast(self);
    }
};

pub const Editable = opaque {
    pub fn text(self: *Editable) [:0]const u8 {
        return std.mem.span(c.gtk_editable_get_text(@ptrCast(self)));
    }

    pub fn setText(self: *Editable, new_text: [*:0]const u8) void {
        c.gtk_editable_set_text(@ptrCast(self), new_text);
    }

    pub fn position(self: *Editable) c_int {
        return c.gtk_editable_get_position(@ptrCast(self));
    }

    pub fn setPosition(self: *Editable, pos: c_int) void {
        c.gtk_editable_set_position(@ptrCast(self), pos);
    }

    pub fn insertText(self: *Editable, new_text: []const u8, pos: *c_int) void {
        c.gtk_editable_insert_text(@ptrCast(self), new_text.ptr, @intCast(new_text.len), pos);
    }

    pub fn selectionBounds(self: *Editable) ?SelectionBounds {
        var start_pos: c_int = 0;
        var end_pos: c_int = 0;
        if (c.gtk_editable_get_selection_bounds(@ptrCast(self), &start_pos, &end_pos) == 0) {
            return null;
        }
        return .{ .start = start_pos, .end = end_pos };
    }
};

pub const ListBox = opaque {
    pub fn new() *ListBox {
        return @ptrCast(c.gtk_list_box_new());
    }

    pub fn append(self: *ListBox, child: *Widget) void {
        c.gtk_list_box_append(@ptrCast(self), @ptrCast(child));
    }

    pub fn removeAll(self: *ListBox) void {
        c.gtk_list_box_remove_all(@ptrCast(self));
    }

    pub fn selectRow(self: *ListBox, row: ?*ListBoxRow) void {
        c.gtk_list_box_select_row(@ptrCast(self), @ptrCast(row));
    }

    pub fn unselectAll(self: *ListBox) void {
        c.gtk_list_box_unselect_all(@ptrCast(self));
    }

    pub fn setSelectionMode(self: *ListBox, mode: SelectionMode) void {
        c.gtk_list_box_set_selection_mode(@ptrCast(self), @backingInt(mode));
    }

    pub fn rowAtIndex(self: *ListBox, idx: c_int) ?*ListBoxRow {
        return @ptrCast(c.gtk_list_box_get_row_at_index(@ptrCast(self), idx) orelse return null);
    }
};

pub const ListBoxRow = opaque {
    pub fn new() *ListBoxRow {
        return @ptrCast(c.gtk_list_box_row_new());
    }

    pub fn setChild(self: *ListBoxRow, child: *Widget) void {
        c.gtk_list_box_row_set_child(@ptrCast(self), @ptrCast(child));
    }

    pub fn setSelectable(self: *ListBoxRow, selectable: bool) void {
        c.gtk_list_box_row_set_selectable(@ptrCast(self), @intFromBool(selectable));
    }

    pub fn setActivatable(self: *ListBoxRow, activatable: bool) void {
        c.gtk_list_box_row_set_activatable(@ptrCast(self), @intFromBool(activatable));
    }

    pub fn index(self: *ListBoxRow) c_int {
        return c.gtk_list_box_row_get_index(@ptrCast(self));
    }
};

pub const FlowBox = opaque {
    pub fn new() *FlowBox {
        return @ptrCast(c.gtk_flow_box_new());
    }

    pub fn append(self: *FlowBox, child: *Widget) void {
        c.gtk_flow_box_append(@ptrCast(self), @ptrCast(child));
    }

    pub fn removeAll(self: *FlowBox) void {
        c.gtk_flow_box_remove_all(@ptrCast(self));
    }

    /// Removes `child`: a FlowBoxChild of `self`, or the widget one holds.
    pub fn remove(self: *FlowBox, child: *Widget) void {
        c.gtk_flow_box_remove(@ptrCast(self), @ptrCast(child));
    }

    pub fn childAtIndex(self: *FlowBox, idx: c_int) ?*FlowBoxChild {
        return @ptrCast(c.gtk_flow_box_get_child_at_index(@ptrCast(self), idx) orelse return null);
    }

    pub fn selectChild(self: *FlowBox, child: *FlowBoxChild) void {
        c.gtk_flow_box_select_child(@ptrCast(self), @ptrCast(child));
    }

    pub fn unselectAll(self: *FlowBox) void {
        c.gtk_flow_box_unselect_all(@ptrCast(self));
    }

    pub fn setSelectionMode(self: *FlowBox, mode: SelectionMode) void {
        c.gtk_flow_box_set_selection_mode(@ptrCast(self), @backingInt(mode));
    }

    pub fn setMinChildrenPerLine(self: *FlowBox, children: c_uint) void {
        c.gtk_flow_box_set_min_children_per_line(@ptrCast(self), children);
    }

    pub fn setMaxChildrenPerLine(self: *FlowBox, children: c_uint) void {
        c.gtk_flow_box_set_max_children_per_line(@ptrCast(self), children);
    }

    pub fn setHomogeneous(self: *FlowBox, homogeneous: bool) void {
        c.gtk_flow_box_set_homogeneous(@ptrCast(self), @intFromBool(homogeneous));
    }

    pub fn setActivateOnSingleClick(self: *FlowBox, single: bool) void {
        c.gtk_flow_box_set_activate_on_single_click(@ptrCast(self), @intFromBool(single));
    }

    pub fn setRowSpacing(self: *FlowBox, spacing: c_uint) void {
        c.gtk_flow_box_set_row_spacing(@ptrCast(self), spacing);
    }

    pub fn setColumnSpacing(self: *FlowBox, spacing: c_uint) void {
        c.gtk_flow_box_set_column_spacing(@ptrCast(self), spacing);
    }
};

pub const FlowBoxChild = opaque {
    pub fn index(self: *FlowBoxChild) c_int {
        return c.gtk_flow_box_child_get_index(@ptrCast(self));
    }
};

pub const ScrolledWindow = opaque {
    pub fn new() *ScrolledWindow {
        return @ptrCast(c.gtk_scrolled_window_new());
    }

    pub fn setChild(self: *ScrolledWindow, child: *Widget) void {
        c.gtk_scrolled_window_set_child(@ptrCast(self), @ptrCast(child));
    }

    pub fn setPolicy(self: *ScrolledWindow, horizontal: Policy, vertical: Policy) void {
        c.gtk_scrolled_window_set_policy(
            @ptrCast(self),
            @backingInt(horizontal),
            @backingInt(vertical),
        );
    }

    pub fn setPropagateNaturalHeight(self: *ScrolledWindow, propagate: bool) void {
        c.gtk_scrolled_window_set_propagate_natural_height(
            @ptrCast(self),
            @intFromBool(propagate),
        );
    }

    pub fn setMaxContentHeight(self: *ScrolledWindow, height_px: c_int) void {
        c.gtk_scrolled_window_set_max_content_height(@ptrCast(self), height_px);
    }

    pub fn vadjustment(self: *ScrolledWindow) *Adjustment {
        return @ptrCast(c.gtk_scrolled_window_get_vadjustment(@ptrCast(self)));
    }
};

pub const Adjustment = opaque {
    pub fn value(self: *Adjustment) f64 {
        return c.gtk_adjustment_get_value(@ptrCast(self));
    }

    pub fn setValue(self: *Adjustment, val: f64) void {
        c.gtk_adjustment_set_value(@ptrCast(self), val);
    }

    pub fn pageSize(self: *Adjustment) f64 {
        return c.gtk_adjustment_get_page_size(@ptrCast(self));
    }
};

pub const CssProvider = opaque {
    pub fn new() *CssProvider {
        return @ptrCast(c.gtk_css_provider_new());
    }

    pub fn loadFromString(self: *CssProvider, css_text: [*:0]const u8) void {
        c.gtk_css_provider_load_from_string(@ptrCast(self), css_text);
    }

    pub fn unref(self: *CssProvider) void {
        glib.object.unref(self);
    }
};

pub const Settings = opaque {
    /// GtkFontRendering's MANUAL: the gtk-xft-* settings are used as set.
    const font_rendering_manual: c_int = 1;

    pub fn default() ?*Settings {
        return @ptrCast(c.gtk_settings_get_default() orelse return null);
    }

    pub fn resetProperty(self: *Settings, name: [*:0]const u8) void {
        c.gtk_settings_reset_property(@ptrCast(self), name);
    }

    pub fn setStringProperty(self: *Settings, name: [*:0]const u8, val: [*:0]const u8) void {
        c.g_object_set(self, name, val, @as(?*anyopaque, null));
    }

    /// Turns font hinting off. Each property is set on its own:
    /// `gtk-font-rendering` only exists since GTK 4.16, and on 4.12/4.14
    /// `g_object_set` stops at an unknown property (with a CRITICAL) and
    /// would leave the hint style unset too.
    pub fn setFontRenderingUnhinted(self: *Settings) void {
        c.g_object_set(self, "gtk-xft-hintstyle", "hintnone", @as(?*anyopaque, null));
        if (hasProperty("gtk-font-rendering")) {
            c.g_object_set(
                self,
                "gtk-font-rendering",
                font_rendering_manual,
                @as(?*anyopaque, null),
            );
        }
    }

    /// Whether this GTK's GtkSettings has the property `name`.
    fn hasProperty(name: [*:0]const u8) bool {
        const class = c.g_type_class_ref(c.gtk_settings_get_type());
        defer c.g_type_class_unref(class);
        return c.g_object_class_find_property(class, name) != null;
    }
};

pub const EventController = opaque {
    pub fn newKey() *EventControllerKey {
        return @ptrCast(c.gtk_event_controller_key_new());
    }

    pub fn newClick() *GestureClick {
        return @ptrCast(c.gtk_gesture_click_new());
    }

    pub fn setPropagationPhase(self: *EventController, phase: PropagationPhase) void {
        c.gtk_event_controller_set_propagation_phase(@ptrCast(self), @backingInt(phase));
    }
};

pub const EventControllerKey = opaque {
    pub fn asController(self: *EventControllerKey) *EventController {
        return @ptrCast(self);
    }

    pub fn setPropagationPhase(self: *EventControllerKey, phase: PropagationPhase) void {
        self.asController().setPropagationPhase(phase);
    }
};

pub const GestureClick = opaque {
    pub fn asController(self: *GestureClick) *EventController {
        return @ptrCast(self);
    }

    pub fn setPropagationPhase(self: *GestureClick, phase: PropagationPhase) void {
        self.asController().setPropagationPhase(phase);
    }

    pub fn setGestureState(self: *GestureClick, state: EventSequenceState) bool {
        return c.gtk_gesture_set_state(@ptrCast(self), @backingInt(state)) != 0;
    }
};

/// The GTK classes Lumen makes; all of them are Widgets.
const widget_types = [_]type{
    Widget,
    Window,
    Box,
    Label,
    Image,
    Picture,
    Text,
    ListBox,
    ListBoxRow,
    FlowBox,
    FlowBoxChild,
    ScrolledWindow,
    Overlay,
};

fn isWidgetType(comptime T: type) bool {
    inline for (widget_types) |W| {
        if (T == W) return true;
    }
    return false;
}

/// `object` as the Widget it is, for Widget methods.
pub fn widget(object: anytype) *Widget {
    const Object = @typeInfo(@TypeOf(object)).pointer.child;
    comptime assert(isWidgetType(Object));
    return @ptrCast(object);
}

/// A text field's Editable interface, which Text implements.
pub fn editable(text_field: *Text) *Editable {
    return text_field.asEditable();
}

pub fn setVisible(object: anytype, visible: bool) void {
    widget(object).setVisible(visible);
}

pub fn isVisible(object: anytype) bool {
    return widget(object).isVisible();
}

pub fn addClass(object: anytype, class: [*:0]const u8) void {
    widget(object).addCssClass(class);
}

pub fn setClass(object: anytype, class: [*:0]const u8, on: bool) void {
    widget(object).setCssClass(class, on);
}

pub fn setHexpand(object: anytype, expand: bool) void {
    widget(object).setHexpand(expand);
}

pub fn setVexpand(object: anytype, expand: bool) void {
    widget(object).setVexpand(expand);
}

pub fn setHalign(object: anytype, alignment: Align) void {
    widget(object).setHalign(alignment);
}

pub fn setValign(object: anytype, alignment: Align) void {
    widget(object).setValign(alignment);
}

pub fn setFocusable(object: anytype, focusable: bool) void {
    widget(object).setFocusable(focusable);
}

/// `object` neither takes the keyboard nor is given it by a click.
pub fn unfocusable(object: anytype) void {
    const w = widget(object);
    w.setFocusable(false);
    w.setFocusOnClick(false);
}

pub fn setSizeRequest(object: anytype, width_px: c_int, height_px: c_int) void {
    widget(object).setSizeRequest(width_px, height_px);
}

pub fn append(box: *Box, child: anytype) void {
    box.append(widget(child));
}

pub fn hbox(spacing_px: c_int) *Box {
    return Box.new(.horizontal, spacing_px);
}

pub fn vbox(spacing_px: c_int) *Box {
    return Box.new(.vertical, spacing_px);
}

pub fn label(text: ?[*:0]const u8) *Label {
    return Label.new(text);
}

pub fn listBox() *ListBox {
    return ListBox.new();
}

/// A list row that never takes the keyboard: clicked, a focusable row took
/// it from the search bar, and what was typed next was lost (MYP-552).
/// Lumen's key controller moves the selection itself.
pub fn listBoxRow() *ListBoxRow {
    const row = ListBoxRow.new();
    unfocusable(row);
    return row;
}

pub fn flowBox() *FlowBox {
    return FlowBox.new();
}

pub fn scrolledWindow() *ScrolledWindow {
    return ScrolledWindow.new();
}

pub fn textField() *Text {
    return Text.new();
}

pub fn picture() *Picture {
    return Picture.new();
}

pub fn imageFromPaintable(paintable: ?*anyopaque) *Image {
    return Image.fromPaintable(paintable);
}

pub fn imageFromGicon(icon: glib.Icon) *Image {
    return Image.fromGicon(icon);
}

pub fn imageFromIconName(name: ?[*:0]const u8) *Image {
    return Image.fromIconName(name);
}

pub fn pictureFromPaintable(paintable: ?*anyopaque) *Picture {
    return Picture.fromPaintable(paintable);
}

pub fn overlay() *Overlay {
    return Overlay.new();
}

pub fn window(application: *Application) *Window {
    return Window.new(application);
}

/// A top-level window that belongs to no application (the backdrops).
pub fn plainWindow() *Window {
    return Window.newPlain();
}

test "only widget classes upcast to Widget" {
    comptime assert(isWidgetType(Label));
    comptime assert(!isWidgetType(CssProvider));
    comptime assert(!isWidgetType(Adjustment));
}

test "Align names every GtkAlign value valign can read back" {
    for (0..6) |raw| {
        const alignment: Align = @fromBackingInt(@as(c_int, @intCast(raw)));
        try std.testing.expect(std.enums.tagName(Align, alignment) != null);
    }
    try std.testing.expectEqual(Align.fill, @as(Align, @fromBackingInt(0)));
}

test "Settings.hasProperty sees only what this GTK has" {
    try std.testing.expect(Settings.hasProperty("gtk-xft-hintstyle"));
    try std.testing.expect(!Settings.hasProperty("gtk-no-such-property"));
    const font_rendering_exists = c.gtk_get_minor_version() >= 16;
    try std.testing.expectEqual(font_rendering_exists, Settings.hasProperty("gtk-font-rendering"));
}
