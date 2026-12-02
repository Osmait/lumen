//! Pango text layout enums used with GtkLabel.

const c = @import("c");

pub const EllipsizeMode = enum(c_int) {
    none = c.PANGO_ELLIPSIZE_NONE,
    start = c.PANGO_ELLIPSIZE_START,
    end = c.PANGO_ELLIPSIZE_END,
};

pub const WrapMode = enum(c_int) {
    word_char = c.PANGO_WRAP_WORD_CHAR,
};
