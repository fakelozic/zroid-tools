//! The calculator's faces: Inter (zui's variable copy) at the weights and optical sizes the design
//! uses, and JetBrains Mono for Dot's numbers. One step heavier than the prototype's, as tally's
//! are: thin strokes lose contrast on a dark background.

const zui = @import("zui");
const text = zui.text;

/// Where each face is in `make`'s fonts.
pub const Face = enum(u8) {
    /// Inter 500 at text size: history rows, the sheet, the undo card.
    text = 0,
    /// Inter 700: the sheet's heading and "Clear", Dot's Undo.
    strong,
    /// Inter 400 at display size: Quiet's keys.
    light,
    /// Inter 500 at display size: the sum, the answer line, Dot's operators.
    display,
    /// Inter 600: Quiet's Undo.
    medium,
    /// JetBrains Mono Medium: Dot's digits, sum, answer and history.
    mono,

    pub fn id(f: Face) text.FaceId {
        return @backingInt(f);
    }
};

const mono_ttf = @embedFile("fonts/JetBrainsMono-Medium.ttf");

/// Every face, in `Face`'s order. The files are embedded, so a failure is a broken build.
pub fn make() text.Fonts {
    var f: text.Fonts = .{};
    const inter = zui.ui.fonts.inter_variable;
    _ = f.addVariable(inter, &.{ .wght(500), .opsz(14) }) catch unreachable;
    _ = f.addVariable(inter, &.{ .wght(700), .opsz(14) }) catch unreachable;
    _ = f.addVariable(inter, &.{ .wght(400), .opsz(32) }) catch unreachable;
    _ = f.addVariable(inter, &.{ .wght(500), .opsz(32) }) catch unreachable;
    _ = f.addVariable(inter, &.{ .wght(600), .opsz(14) }) catch unreachable;
    _ = f.add(mono_ttf) catch unreachable;
    return f;
}
