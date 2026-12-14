//! The calculator's faces: Inter (zui's variable copy) at the weights and optical sizes the design
//! uses, and JetBrains Mono for Dot's numbers.

const zui = @import("zui");
const text = zui.text;

/// Where each face is in `make`'s fonts.
pub const Face = enum(u8) {
    /// Inter 400 at text size: history rows, the sheet, the undo card.
    text = 0,
    /// Inter 600: the sheet's heading and "Clear", Dot's Undo.
    strong,
    /// Inter 300 at display size: Quiet's keys.
    light,
    /// Inter 400 at display size: the sum, the answer line, Dot's operators.
    display,
    /// Inter 500: Quiet's Undo.
    medium,
    /// JetBrains Mono Regular: Dot's digits, sum, answer and history.
    mono,

    pub fn id(f: Face) text.FaceId {
        return @intFromEnum(f);
    }
};

const mono_ttf = @embedFile("fonts/JetBrainsMono-Regular.ttf");

/// Every face, in `Face`'s order. The files are embedded, so a failure is a broken build.
pub fn make() text.Fonts {
    var f: text.Fonts = .{};
    const inter = zui.ui.fonts.inter_variable;
    _ = f.addVariable(inter, &.{ .wght(400), .opsz(14) }) catch unreachable;
    _ = f.addVariable(inter, &.{ .wght(600), .opsz(14) }) catch unreachable;
    _ = f.addVariable(inter, &.{ .wght(300), .opsz(32) }) catch unreachable;
    _ = f.addVariable(inter, &.{ .wght(400), .opsz(32) }) catch unreachable;
    _ = f.addVariable(inter, &.{ .wght(500), .opsz(14) }) catch unreachable;
    _ = f.add(mono_ttf) catch unreachable;
    return f;
}
