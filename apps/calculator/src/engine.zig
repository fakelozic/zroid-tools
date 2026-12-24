//! The calculator's engine, pure and tested on the PC: what each key does to the sum being typed,
//! working it out, and writing numbers and sums for people. It is the engine of tally, the PC's
//! calculator (ryos/apps/tally/src/engine.zig), line for line below this comment: change both.
//!
//! A sum is a list of tokens: digits and the point (kept one by one while typed, so ⌫ takes one
//! back), operators, brackets, %, !, a function with its open bracket ("sin("), π, e, and a whole
//! number put in at once (an answer carried on with, or one picked from the history). Evaluation
//! is f64, by recursive descent:
//!
//!   sum     = term { (+|−) term }           a + b% is a + b% of a (and so is −)
//!   term    = unary { (×|÷|mod) unary | unary-after-implicit-× }   2π, 2(3), 3√(4), 2sin(30)
//!   unary   = −unary | +unary | power
//!   power   = postfix [ ^ unary ]           right to left: 2^3^2 is 2^9
//!   postfix = primary { % | ! }             50% is 0.5, 5! is 120
//!   primary = number | ( sum [)] | func( sum [)] | π | e
//!
//! Brackets left open at the end close themselves.

const std = @import("std");

/// Most tokens in a sum.
pub const max_tokens = 160;
/// Most digits in one typed number (f64 keeps 15 to 17).
pub const max_digits = 15;

pub const Op = enum { add, sub, mul, div, pow, mod };

/// A function key: it puts the function and its open bracket in.
pub const Func = enum {
    sin,
    cos,
    tan,
    ln,
    log,
    sqrt,

    /// As the sum shows it, with its bracket.
    pub fn text(f: Func) []const u8 {
        return switch (f) {
            .sin => "sin(",
            .cos => "cos(",
            .tan => "tan(",
            .ln => "ln(",
            .log => "log(",
            .sqrt => "√(",
        };
    }
};

/// How sin, cos and tan read their number.
pub const Angle = enum { deg, rad };

pub const Token = union(enum) {
    /// '0'–'9' or '.'.
    digit: u8,
    op: Op,
    pct,
    /// n!
    fact,
    open,
    close,
    /// A function and its open bracket.
    func: Func,
    pi,
    e,
    /// A whole number: an answer carried on with, or one picked from the history.
    num: f64,
};

/// A key, as the keypad, the keyboard and the history send it.
pub const Key = union(enum) {
    digit: u8,
    point,
    op: Op,
    pct,
    fact,
    /// ( or ), whichever fits: ) while a bracket is open and something is in it.
    bracket,
    /// ( typed on the keyboard.
    open,
    /// ) typed on the keyboard: only while a bracket is open.
    close,
    func: Func,
    pi,
    e,
    /// x²: ^2 after what is there.
    square,
    /// eˣ: e^ to start a power of e.
    exp,
    /// 1/x: the whole sum turned over, 1 ÷ (sum).
    inv,
    /// ±: the sign of the number at the end.
    negate,
    back,
    clear,
    equals,
    /// A number from the history.
    use: f64,
};

/// Why a sum has no answer, as the screen says it.
pub const Failure = enum {
    /// It isn't finished: "2 +", "(".
    unfinished,
    /// Something divides by 0.
    divide_by_zero,
    /// Not a number: √−1, 0 ÷ 0, tan 90°, (−1)!.
    not_a_number,
    /// Too big for a number.
    too_big,

    pub fn text(f: Failure) []const u8 {
        return switch (f) {
            .unfinished => "Not finished",
            .divide_by_zero => "Nothing divides by 0",
            .not_a_number => "Not a number",
            .too_big => "Too big",
        };
    }
};

pub const Result = union(enum) {
    value: f64,
    failed: Failure,
};

// ── evaluation ───────────────────────────────────────────────────────────────────────────────

/// A token after the digits are joined into numbers.
const Lexed = union(enum) {
    n: f64,
    op: Op,
    pct,
    fact,
    open,
    close,
    func: Func,
    pi,
    e,
};

const Parse = error{ Unfinished, Invalid };

const Parser = struct {
    l: []const Lexed,
    angle: Angle,
    i: usize = 0,
    /// Something was divided by 0, or taken mod 0, anywhere in the sum: the whole sum is then
    /// "Nothing divides by 0", even where the infinity went on to make a number (1 ÷ (1 ÷ 0)).
    divided_by_zero: bool = false,
    /// 0 ÷ 0 came up somewhere: the whole sum is not a number, even where it went on to make
    /// one ((0 ÷ 0)^0).
    zero_by_zero: bool = false,

    const Value = struct { v: f64, pct: bool = false };

    fn peek(p: *const Parser) ?Lexed {
        return if (p.i < p.l.len) p.l[p.i] else null;
    }

    fn isOp(t: ?Lexed, op: Op) bool {
        return if (t) |x| x == .op and x.op == op else false;
    }

    /// Whether `t` can start a primary: then "a t" is "a × t".
    fn starts(t: ?Lexed) bool {
        const x = t orelse return false;
        return switch (x) {
            .n, .open, .func, .pi, .e => true,
            else => false,
        };
    }

    fn sum(p: *Parser) Parse!f64 {
        var v = (try p.term()).v;
        while (isOp(p.peek(), .add) or isOp(p.peek(), .sub)) {
            const add = isOp(p.peek(), .add);
            p.i += 1;
            const r = try p.term();
            const by = if (r.pct) v * r.v else r.v;
            v = if (add) v + by else v - by;
        }
        return v;
    }

    fn term(p: *Parser) Parse!Value {
        const f = try p.unary();
        var v = f.v;
        var pct = f.pct;
        while (true) {
            var op: Op = .mul;
            if (isOp(p.peek(), .mul) or isOp(p.peek(), .div) or isOp(p.peek(), .mod)) {
                op = p.peek().?.op;
                p.i += 1;
            } else if (!starts(p.peek())) break;
            const r = (try p.unary()).v;
            pct = false;
            switch (op) {
                .mul => v *= r,
                .div => {
                    if (r == 0) {
                        if (v == 0) p.zero_by_zero = true else p.divided_by_zero = true;
                    }
                    v /= r;
                },
                .mod => {
                    if (r == 0) {
                        p.divided_by_zero = true;
                        v = std.math.inf(f64);
                    } else v = modulo(v, r);
                },
                else => unreachable,
            }
        }
        return .{ .v = v, .pct = pct };
    }

    fn unary(p: *Parser) Parse!Value {
        if (isOp(p.peek(), .sub)) {
            p.i += 1;
            const u = try p.unary();
            // −10% is still a percentage: 200 + −10% is 180.
            return .{ .v = -u.v, .pct = u.pct };
        }
        if (isOp(p.peek(), .add)) {
            p.i += 1;
            return p.unary();
        }
        return p.power();
    }

    fn power(p: *Parser) Parse!Value {
        const b = try p.postfix();
        if (isOp(p.peek(), .pow)) {
            p.i += 1;
            const e = try p.unary();
            // pow says 1 for anything to the 0, and for 1 to anything: even for what is no number.
            if (std.math.isNan(b.v) or std.math.isNan(e.v)) return .{ .v = std.math.nan(f64) };
            return .{ .v = std.math.pow(f64, b.v, e.v) };
        }
        return b;
    }

    fn postfix(p: *Parser) Parse!Value {
        var v = try p.primary();
        var pct = false;
        while (p.peek()) |t| {
            switch (t) {
                .pct => {
                    v /= 100;
                    pct = true;
                },
                .fact => v = factorial(v),
                else => break,
            }
            p.i += 1;
        }
        return .{ .v = v, .pct = pct };
    }

    fn primary(p: *Parser) Parse!f64 {
        const t = p.peek() orelse return error.Unfinished;
        switch (t) {
            .n => |n| {
                p.i += 1;
                return n;
            },
            .open, .func => {
                p.i += 1;
                const v = try p.sum();
                if (p.peek()) |c| if (c == .close) {
                    p.i += 1;
                };
                return if (t == .func) apply(t.func, v, p.angle) else v;
            },
            .pi => {
                p.i += 1;
                return std.math.pi;
            },
            .e => {
                p.i += 1;
                return std.math.e;
            },
            else => return error.Invalid,
        }
    }
};

/// `v` mod `r` with the sign of `r`, as the prototype's ((v % r) + r) % r: −7 mod 3 is 2, 7 mod
/// −3 is −2. `@rem` is fmod, which is exact, so 10^20 mod 3 is 1 (v − r·⌊v ÷ r⌋ lost it).
fn modulo(v: f64, r: f64) f64 {
    const m = @rem(v, r);
    return if (m != 0 and (m < 0) != (r < 0)) m + r else m;
}

/// Whether `x`, worked out from the angle `r` in radians, is 0 but for `r`'s own rounding: the
/// angle is only known to about |r|·2⁻⁵², so sin π (1.2e−16) is 0, while sin 10⁻¹³ (10⁻¹³, from
/// an angle known far more closely) is not. Never more than 10⁻¹² (sin 10²², of a whole number
/// f64 holds exactly, is −0.85, not 0).
fn noise(x: f64, r: f64) bool {
    return @abs(x) <= @min(@abs(r) * std.math.floatEps(f64), 1e-12);
}

/// What sin, cos and tan give at the angle `r` (radians), without the noise in the last bits:
/// sin 180° is 0, not 1.2e−16, and sin 30° is 0.5, not 0.49999999999999994. Rounded to 15
/// significant digits, all of which f64 holds; turning degrees into radians spoils only the
/// 16th and 17th.
fn tidy(x: f64, r: f64) f64 {
    if (noise(x, r)) return 0;
    if (!std.math.isFinite(x)) return x;
    var buf: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{e:.14}", .{x}) catch return x;
    return std.fmt.parseFloat(f64, s) catch x;
}

fn apply(f: Func, a: f64, angle: Angle) f64 {
    // Whole turns off first, exactly (fmod is exact), so 390° is 30° to the last bit.
    const r = if (angle == .deg) @rem(a, 360) * std.math.pi / 180 else a;
    const nan = std.math.nan(f64);
    return switch (f) {
        .sin => tidy(@sin(r), r),
        .cos => tidy(@cos(r), r),
        // tan 90° has no answer: cos is 0 there, but only to the last bits. tan 89.99999999999°
        // has one.
        .tan => if (noise(@cos(r), r)) nan else tidy(@tan(r), r),
        .ln => if (a <= 0) nan else @log(a),
        .log => if (a <= 0) nan else @log10(a),
        .sqrt => @sqrt(a),
    };
}

/// n! for a whole n from 0 to 170 (171! is past f64); anything else is not a number.
fn factorial(v: f64) f64 {
    if (!(v >= 0 and v <= 170) or v != @floor(v)) return std.math.nan(f64);
    var f: f64 = 1;
    var k: f64 = 2;
    while (k <= v) : (k += 1) f *= k;
    return f;
}

/// Works out `tokens`, with sin, cos and tan in `angle`.
pub fn evaluate(tokens: []const Token, angle: Angle) Result {
    var lexed: [max_tokens]Lexed = undefined;
    var n: usize = 0;
    var num: [64]u8 = undefined;
    var num_len: usize = 0;
    for (tokens) |t| {
        if (t == .digit) {
            if (num_len < num.len) num[num_len] = t.digit;
            num_len += 1;
            continue;
        }
        if (num_len > 0) {
            lexed[n] = .{ .n = parseNumber(num[0..@min(num_len, num.len)]) orelse return .{ .failed = .unfinished } };
            n += 1;
            num_len = 0;
        }
        lexed[n] = switch (t) {
            .digit => unreachable,
            .op => |o| .{ .op = o },
            .pct => .pct,
            .fact => .fact,
            .open => .open,
            .close => .close,
            .func => |f| .{ .func = f },
            .pi => .pi,
            .e => .e,
            .num => |v| .{ .n = v },
        };
        n += 1;
    }
    if (num_len > 0) {
        lexed[n] = .{ .n = parseNumber(num[0..@min(num_len, num.len)]) orelse return .{ .failed = .unfinished } };
        n += 1;
    }
    var p: Parser = .{ .l = lexed[0..n], .angle = angle };
    const v = p.sum() catch return .{ .failed = .unfinished };
    if (p.i < n) return .{ .failed = .unfinished };
    if (p.divided_by_zero) return .{ .failed = .divide_by_zero };
    if (p.zero_by_zero or std.math.isNan(v)) return .{ .failed = .not_a_number };
    if (!std.math.isFinite(v)) return .{ .failed = .too_big };
    return .{ .value = v };
}

/// "12.5", "5.", ".5" as a number; null for "." alone.
fn parseNumber(s: []const u8) ?f64 {
    if (std.mem.eql(u8, s, ".")) return null;
    return std.fmt.parseFloat(f64, s) catch null;
}

// ── numbers and sums for people ──────────────────────────────────────────────────────────────

/// `v` rounded to 12 significant digits, as the prototype's `toPrecision(12)`: 0.1 + 0.2 is 0.3.
pub fn rounded(v: f64) f64 {
    if (v == 0 or !std.math.isFinite(v)) return v;
    var buf: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{e:.11}", .{v}) catch return v;
    const r = std.fmt.parseFloat(f64, s) catch return v;
    return if (r == 0) 0 else r;
}

/// The longest number `format` writes.
pub const max_text = 48;

/// `v` for people: "1,234.5", "-0.003", "1.5e15". ASCII '-' (`signed` makes it "−"). Rounded to
/// 12 significant digits first; at 10^15 and up, below 10^-9, and below 10^-4 where ten decimals
/// would lose digits (1.049e-9, not 0.000000001), in the e form with up to 9.
pub fn format(v: f64, out: *[max_text]u8) []const u8 {
    const r = rounded(v);
    if (r == 0) return "0";
    const a = @abs(r);
    if (a >= 1e15 or a < 1e-9 or (a < 1e-4 and !tenDecimals(a))) {
        var tmp: [40]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "{e:.8}", .{r}) catch return "?";
        const e = std.mem.indexOfScalar(u8, s, 'e') orelse return "?";
        var mant = s[0..e];
        if (std.mem.indexOfScalar(u8, mant, '.') != null) {
            while (mant[mant.len - 1] == '0') mant = mant[0 .. mant.len - 1];
            if (mant[mant.len - 1] == '.') mant = mant[0 .. mant.len - 1];
        }
        const exp = std.fmt.parseInt(i32, s[e + 1 ..], 10) catch 0;
        return std.fmt.bufPrint(out, "{s}e{d}", .{ mant, exp }) catch "?";
    }
    var tmp: [64]u8 = undefined;
    var s = std.fmt.bufPrint(&tmp, "{d:.10}", .{a}) catch return "?";
    if (std.mem.indexOfScalar(u8, s, '.') != null) {
        while (s[s.len - 1] == '0') s = s[0 .. s.len - 1];
        if (s[s.len - 1] == '.') s = s[0 .. s.len - 1];
    }
    var n: usize = 0;
    if (r < 0) {
        out[0] = '-';
        n = 1;
    }
    const point = std.mem.indexOfScalar(u8, s, '.') orelse s.len;
    n += group(s[0..point], out[n..]);
    @memcpy(out[n..][0 .. s.len - point], s[point..]);
    return out[0 .. n + s.len - point];
}

/// Whether `a` (rounded) has no digits past the tenth decimal: 0.00001 does, 1.049e-9 doesn't.
fn tenDecimals(a: f64) bool {
    var tmp: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "{d:.10}", .{a}) catch return false;
    return (std.fmt.parseFloat(f64, s) catch return false) == a;
}

/// The longest number `signed` writes.
pub const max_signed = max_text + 2;

/// `format` with a true minus sign ("−3", not "-3"), for the screen. The copied answer keeps the
/// ASCII one, which every program reads.
pub fn signed(v: f64, out: *[max_signed]u8) []const u8 {
    var buf: [max_text]u8 = undefined;
    const s = format(v, &buf);
    if (s.len == 0 or s[0] != '-') {
        @memcpy(out[0..s.len], s);
        return out[0..s.len];
    }
    const minus = "−";
    @memcpy(out[0..minus.len], minus);
    @memcpy(out[minus.len..][0 .. s.len - 1], s[1..]);
    return out[0 .. minus.len + s.len - 1];
}

/// `v` for the clipboard: every digit it has, no separators ("17988", "0.1", "-3"), in the e form
/// at 10^21 and up and below 10^-6 ("1e300", "1.5e-7"), as JavaScript's `Number.toString`. The
/// shortest text that reads back to the same number, so a paste gives it back (`App.paste`).
pub fn plain(v: f64, out: *[max_text]u8) []const u8 {
    const r = rounded(v);
    const a = @abs(r);
    // The longest: "-" and 17 digits, ".", "e-308" in the e form; "-0.000001" and 17 in the
    // other.
    if (r != 0 and (a >= 1e21 or a < 1e-6)) return std.fmt.bufPrint(out, "{e}", .{r}) catch unreachable;
    return std.fmt.bufPrint(out, "{d}", .{r}) catch unreachable;
}

/// Digits with thousands separators: "1234567" is "1,234,567". Returns the length written.
fn group(digits: []const u8, out: []u8) usize {
    var n: usize = 0;
    for (digits, 0..) |d, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) {
            out[n] = ',';
            n += 1;
        }
        out[n] = d;
        n += 1;
    }
    return n;
}

/// The longest sum `show` writes.
pub const max_shown = max_tokens * (max_text + 6);

/// A sum as the screen shows it: "1,499×12", "−5+2", "√(9)+π", "7 mod 3". Thousands separators
/// in typed numbers, and no spaces, as calculators write a sum (the user's call on the phone:
/// "5 + 5" read as three pieces), but round "mod", which is a word.
pub fn show(tokens: []const Token, out: []u8) []const u8 {
    var w: Writer = .{ .out = out };
    var i: usize = 0;
    while (i < tokens.len) : (i += 1) {
        const t = tokens[i];
        if (t == .digit) {
            var j = i;
            while (j < tokens.len and tokens[j] == .digit) j += 1;
            var num: [64]u8 = undefined;
            var len: usize = 0;
            for (tokens[i..j]) |d| {
                if (len < num.len) num[len] = d.digit;
                len += 1;
            }
            const s = num[0..@min(len, num.len)];
            const point = std.mem.indexOfScalar(u8, s, '.') orelse s.len;
            var g: [96]u8 = undefined;
            // "007" groups as the number it is (7), as the prototype's Number(w).
            var whole = s[0..point];
            while (whole.len > 1 and whole[0] == '0') whole = whole[1..];
            w.put(g[0..group(whole, &g)]);
            w.put(s[point..]);
            i = j - 1;
            continue;
        }
        switch (t) {
            .digit => unreachable,
            .op => |o| w.put(switch (o) {
                .add => "+",
                .sub => "−",
                .mul => "×",
                .div => "÷",
                .pow => "^",
                .mod => " mod ",
            }),
            .pct => w.put("%"),
            .fact => w.put("!"),
            .open => w.put("("),
            .close => w.put(")"),
            .func => |f| w.put(f.text()),
            .pi => w.put("π"),
            .e => w.put("e"),
            .num => |v| {
                var buf: [max_signed]u8 = undefined;
                w.put(signed(v, &buf));
            },
        }
    }
    // A sum that ends in "mod" has no space after it.
    return std.mem.trim(u8, w.written(), " ");
}

const Writer = struct {
    out: []u8,
    n: usize = 0,

    fn put(w: *Writer, bytes: []const u8) void {
        const room = w.out.len - w.n;
        const k = @min(room, bytes.len);
        @memcpy(w.out[w.n..][0..k], bytes[0..k]);
        w.n += k;
    }

    fn written(w: *const Writer) []const u8 {
        return w.out[0..w.n];
    }
};

// ── the calculator ───────────────────────────────────────────────────────────────────────────

/// What a key did, for its feel.
pub const Outcome = enum { typed, ignored, cleared, answered, failed };

/// The sum being typed and what the screen shows of it.
pub const Calc = struct {
    tokens: [max_tokens]Token = undefined,
    len: usize = 0,
    /// The sum on screen is an answer just given by =: a digit starts afresh, an operator carries on.
    done: bool = false,
    /// Why the last = gave no answer, shown until the next key.
    failed: ?Failure = null,
    /// How sin, cos and tan read their number.
    angle: Angle = .deg,

    pub fn sum(c: *const Calc) []const Token {
        return c.tokens[0..c.len];
    }

    fn last(c: *const Calc) ?Token {
        return if (c.len == 0) null else c.tokens[c.len - 1];
    }

    fn push(c: *Calc, t: Token) bool {
        if (c.len == max_tokens) return false;
        c.tokens[c.len] = t;
        c.len += 1;
        return true;
    }

    fn insert(c: *Calc, at: usize, t: Token) void {
        if (c.len == max_tokens) return;
        std.mem.copyBackwards(Token, c.tokens[at + 1 .. c.len + 1], c.tokens[at..c.len]);
        c.tokens[at] = t;
        c.len += 1;
    }

    fn remove(c: *Calc, at: usize) void {
        std.mem.copyForwards(Token, c.tokens[at .. c.len - 1], c.tokens[at + 1 .. c.len]);
        c.len -= 1;
    }

    /// A digit, a function or a constant starts afresh after an answer.
    fn fresh(c: *Calc) void {
        if (c.done) {
            c.len = 0;
            c.done = false;
        }
    }

    /// Where the typed number at the end starts.
    fn numberStart(c: *const Calc) usize {
        var k = c.len;
        while (k > 0 and c.tokens[k - 1] == .digit) k -= 1;
        return k;
    }

    fn isOp(t: ?Token) bool {
        return if (t) |x| x == .op else false;
    }

    /// An open bracket of either kind: "(" or a function's.
    fn opens(t: ?Token) bool {
        const x = t orelse return false;
        return x == .open or x == .func;
    }

    /// What = would give, for the line under the sum: the sum with a trailing operator or open
    /// bracket left off. Null when there is nothing worth showing (no operator yet, or no answer).
    pub fn preview(c: *const Calc) ?f64 {
        if (c.done) return null;
        var t = c.sum();
        while (t.len > 0 and (isOp(t[t.len - 1]) or opens(t[t.len - 1]))) t = t[0 .. t.len - 1];
        if (t.len == 0) return null;
        const any = for (c.sum()) |x| {
            if (x != .digit) break true;
        } else false;
        if (!any) return null;
        return switch (evaluate(t, c.angle)) {
            .value => |v| v,
            .failed => null,
        };
    }

    /// The number on screen as it stands: the answer, or what the sum comes to so far.
    pub fn value(c: *const Calc) ?f64 {
        if (c.done and c.len == 1 and c.tokens[0] == .num) return c.tokens[0].num;
        if (c.preview()) |v| return v;
        if (c.len == 0) return null;
        return switch (evaluate(c.sum(), c.angle)) {
            .value => |v| v,
            .failed => null,
        };
    }

    /// What `key` does. An answer is returned through `answered` (to keep in the history).
    pub fn press(c: *Calc, key: Key, answered: *?f64) Outcome {
        answered.* = null;
        c.failed = null;
        const l = c.last();
        switch (key) {
            .digit => |d| {
                c.fresh();
                const s = c.numberStart();
                var digits: usize = 0;
                for (c.tokens[s..c.len]) |t| digits += @intFromBool(t.digit != '.');
                if (digits >= max_digits) return .ignored;
                return if (c.push(.{ .digit = d })) .typed else .ignored;
            },
            .point => {
                c.fresh();
                // What is last after an answer is cleared: nothing, so ".5" starts afresh.
                const now = c.last();
                const s = c.numberStart();
                const has = for (c.tokens[s..c.len]) |t| {
                    if (t.digit == '.') break true;
                } else false;
                if (has or (now != null and now.? == .num and s == c.len)) return .ignored;
                if (s == c.len) _ = c.push(.{ .digit = '0' });
                return if (c.push(.{ .digit = '.' })) .typed else .ignored;
            },
            .op => |o| {
                c.done = false;
                if (c.len == 0) {
                    if (o != .sub) return .ignored;
                    return if (c.push(.{ .op = .sub })) .typed else .ignored;
                }
                if (isOp(l)) {
                    // "5 × −": a negative factor; otherwise the new operator replaces.
                    if (o == .sub and l.?.op != .sub and l.?.op != .add) return if (c.push(.{ .op = o })) .typed else .ignored;
                    while (isOp(c.last())) c.len -= 1;
                    if (c.len > 0) return if (c.push(.{ .op = o })) .typed else .ignored;
                    return if (o == .sub and c.push(.{ .op = .sub })) .typed else .typed;
                }
                if (opens(l)) {
                    if (o != .sub) return .ignored;
                    return if (c.push(.{ .op = .sub })) .typed else .ignored;
                }
                return if (c.push(.{ .op = o })) .typed else .ignored;
            },
            .pct, .fact => {
                c.done = false;
                const t = l orelse return .ignored;
                const ok = switch (t) {
                    .digit, .num, .close, .pi, .e, .pct, .fact => true,
                    else => false,
                };
                if (!ok) return .ignored;
                return if (c.push(if (key == .pct) .pct else .fact)) .typed else .ignored;
            },
            .bracket => {
                c.done = false;
                return if (c.push(if (c.closes()) .close else .open)) .typed else .ignored;
            },
            .open => {
                c.done = false;
                return if (c.push(.open)) .typed else .ignored;
            },
            .close => {
                c.done = false;
                if (!c.closes()) return .ignored;
                return if (c.push(.close)) .typed else .ignored;
            },
            .func => |f| {
                c.fresh();
                return if (c.push(.{ .func = f })) .typed else .ignored;
            },
            .pi, .e => {
                c.fresh();
                return if (c.push(if (key == .pi) .pi else .e)) .typed else .ignored;
            },
            .exp => {
                c.fresh();
                if (c.len + 2 > max_tokens) return .ignored;
                _ = c.push(.e);
                _ = c.push(.{ .op = .pow });
                return .typed;
            },
            .square => {
                c.done = false;
                if (c.len == 0 or isOp(l) or opens(l)) return .ignored;
                if (c.len + 2 > max_tokens) return .ignored;
                _ = c.push(.{ .op = .pow });
                _ = c.push(.{ .digit = '2' });
                return .typed;
            },
            .inv => {
                c.done = false;
                if (c.len == 0 or c.len + 4 > max_tokens) return .ignored;
                if (evaluate(c.sum(), c.angle) == .failed) return .ignored;
                // 1 ÷ (the sum).
                std.mem.copyBackwards(Token, c.tokens[3 .. c.len + 3], c.tokens[0..c.len]);
                c.tokens[0] = .{ .digit = '1' };
                c.tokens[1] = .{ .op = .div };
                c.tokens[2] = .open;
                c.len += 3;
                _ = c.push(.close);
                return .typed;
            },
            .negate => {
                c.done = false;
                const s = c.numberStart();
                const k = if (s == c.len and l != null and l.? == .num) c.len - 1 else s;
                const before: ?Token = if (k > 0) c.tokens[k - 1] else null;
                const before2: ?Token = if (k > 1) c.tokens[k - 2] else null;
                // After "(" or "sin(" a minus is a sign too.
                if (before != null and isOp(before) and before.?.op == .sub and
                    (k - 1 == 0 or isOp(before2) or opens(before2)))
                {
                    c.remove(k - 1);
                } else if (k == 0 or isOp(before) or opens(before)) {
                    c.insert(k, .{ .op = .sub });
                } else if (isOp(before) and before.?.op == .add) {
                    c.tokens[k - 1] = .{ .op = .sub };
                } else if (isOp(before) and before.?.op == .sub) {
                    c.tokens[k - 1] = .{ .op = .add };
                }
                return .typed;
            },
            .back => {
                if (c.done) {
                    c.len = 0;
                    c.done = false;
                    return .cleared;
                }
                if (c.len == 0) return .ignored;
                c.len -= 1;
                return .typed;
            },
            .clear => {
                c.len = 0;
                c.done = false;
                return .cleared;
            },
            .equals => {
                if (c.len == 0 or c.done) return .ignored;
                switch (evaluate(c.sum(), c.angle)) {
                    .failed => |f| {
                        c.failed = f;
                        return .failed;
                    },
                    .value => |v| {
                        answered.* = rounded(v);
                        c.len = 0;
                        _ = c.push(.{ .num = rounded(v) });
                        c.done = true;
                        return .answered;
                    },
                }
            },
            .use => |v| {
                if (c.done) c.len = 0;
                c.done = false;
                return if (c.push(.{ .num = v })) .typed else .ignored;
            },
        }
    }

    /// A ) would close an open bracket here.
    fn closes(c: *const Calc) bool {
        var open: i32 = 0;
        for (c.sum()) |t| switch (t) {
            .open, .func => open += 1,
            .close => open -= 1,
            else => {},
        };
        const l = c.last() orelse return false;
        return open > 0 and !isOp(l) and !opens(l);
    }
};

// ── tests ────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

/// Types `keys`: digits, . + - * / ^ % !, ( for the bracket key, s √, S sin, C cos, T tan, L ln,
/// G log, p π, E e, m mod, X eˣ, i 1/x, q x², n ±, b ⌫, c AC, = =.
pub fn typeKeys(c: *Calc, keys: []const u8) ?f64 {
    var answer: ?f64 = null;
    for (keys) |k| {
        var a: ?f64 = null;
        _ = c.press(switch (k) {
            '0'...'9' => .{ .digit = k },
            '.' => .point,
            '+' => .{ .op = .add },
            '-' => .{ .op = .sub },
            '*' => .{ .op = .mul },
            '/' => .{ .op = .div },
            '^' => .{ .op = .pow },
            'm' => .{ .op = .mod },
            '%' => .pct,
            '!' => .fact,
            '(' => .bracket,
            '[' => .open,
            ']' => .close,
            's' => .{ .func = .sqrt },
            'S' => .{ .func = .sin },
            'C' => .{ .func = .cos },
            'T' => .{ .func = .tan },
            'L' => .{ .func = .ln },
            'G' => .{ .func = .log },
            'p' => .pi,
            'E' => .e,
            'X' => .exp,
            'i' => .inv,
            'q' => .square,
            'n' => .negate,
            'b' => .back,
            'c' => .clear,
            '=' => .equals,
            else => unreachable,
        }, &a);
        if (a) |v| answer = v;
    }
    return answer;
}

fn shown(c: *const Calc) []const u8 {
    const S = struct {
        var buf: [max_shown]u8 = undefined;
    };
    return show(c.sum(), &S.buf);
}

fn expectAnswerIn(angle: Angle, keys: []const u8, want: f64) !void {
    var c: Calc = .{ .angle = angle };
    const got = typeKeys(&c, keys) orelse {
        std.debug.print("{s}: no answer ({?t})\n", .{ keys, c.failed });
        return error.TestUnexpectedResult;
    };
    if (want == 0) return testing.expectEqual(want, got);
    try testing.expectApproxEqRel(want, got, 1e-12);
}

fn expectAnswer(keys: []const u8, want: f64) !void {
    return expectAnswerIn(.deg, keys, want);
}

fn expectFailure(keys: []const u8, want: Failure) !void {
    var c: Calc = .{};
    try testing.expectEqual(@as(?f64, null), typeKeys(&c, keys));
    try testing.expectEqual(want, c.failed.?);
}

test "precedence, brackets, powers, implicit times" {
    try expectAnswer("2+3*4=", 14);
    try expectAnswer("(2+3(*4=", 20); // ( then ) by the one bracket key
    try expectAnswer("10/4=", 2.5);
    try expectAnswer("2^3^2=", 512);
    try expectAnswer("2q=", 4);
    try expectAnswer("2p=", 2 * std.math.pi);
    try expectAnswer("s9(+1=", 4); // √(9) + 1
    try expectAnswer("2(3+4=", 14); // the open bracket closes itself
    try expectAnswer("-2^2=", -4);
    try expectAnswer("2^-1=", 0.5);
}

test "what isn't a number stays one under a power" {
    for ([_][]const u8{ "s1n]^0=", "T90]^0=", "L0]^0=", "2.5!^0=", "1^s1n=", "1^L0=", "2*s1n]^0+1=" }) |keys| try expectFailure(keys, .not_a_number);
    try expectAnswer("2^0=", 1);
    try expectAnswer("0^0=", 1);
    try expectAnswer("1^5=", 1);
}

test "percent as people use it" {
    try expectAnswer("50%=", 0.5);
    try expectAnswer("200+10%=", 220);
    try expectAnswer("200-10%=", 180);
    try expectAnswer("200*10%=", 20);
    try expectAnswer("340+15%=", 391);
}

test "science keys: degrees and radians, logs, n!, e, mod, eˣ, 1/x" {
    try expectAnswer("S30=", 0.5);
    try expectAnswer("C90=", 0);
    try expectAnswer("S180=", 0);
    try expectAnswer("T45=", 1);
    try expectAnswerIn(.rad, "Sp/2=", 1);
    try expectAnswerIn(.rad, "Cp=", -1);
    try expectAnswer("LE=", 1);
    try expectAnswer("G1000=", 3);
    try expectAnswer("5!=", 120);
    try expectAnswer("0!=", 1);
    try expectAnswer("3!!=", 720);
    try expectAnswer("7m3=", 1);
    try expectAnswer("-7m3=", 2);
    try expectAnswer("7.5m2=", 1.5);
    try expectAnswer("X2=", std.math.e * std.math.e);
    try expectAnswer("2E=", 2 * std.math.e);
    try expectAnswer("4i=", 0.25);
    try expectAnswer("2+2i=", 0.25); // 1 ÷ (2 + 2)
    try expectAnswer("2S30=", 1); // 2 sin 30°
}

test "sin, cos and tan are exact at the angles people type" {
    const exact = [_]struct { []const u8, f64 }{
        .{ "S30=", 0.5 },  .{ "S150=", 0.5 }, .{ "C60=", 0.5 }, .{ "T45=", 1 },
        .{ "S390=", 0.5 }, .{ "S180=", 0 },   .{ "C90=", 0 },   .{ "T135=", -1 },
    };
    for (exact) |e| {
        var c: Calc = .{};
        try testing.expectEqual(@as(?f64, e[1]), typeKeys(&c, e[0]));
    }
}

test "failures say why" {
    try expectFailure("1/0=", .divide_by_zero);
    try expectFailure("0/0=", .not_a_number);
    try expectFailure("s1n=", .not_a_number);
    try expectFailure("T90=", .not_a_number);
    try expectFailure("L0=", .not_a_number);
    try expectFailure("(1n(!=", .not_a_number); // (−1)! isn't
    try expectFailure("2.5!=", .not_a_number);
    try expectFailure("171!=", .not_a_number);
    try expectFailure("5m0=", .divide_by_zero);
    // = works out the whole sum, and "2 +" isn't finished (the preview leaves the + off; = doesn't).
    try expectFailure("2+=", .unfinished);
    try expectFailure("999999999999999^999=", .too_big);
    // The next key clears the message.
    var c: Calc = .{};
    _ = typeKeys(&c, "1/0=b");
    try testing.expectEqual(@as(?Failure, null), c.failed);
}

fn expectFailureIn(angle: Angle, keys: []const u8, want: Failure) !void {
    var c: Calc = .{ .angle = angle };
    try testing.expectEqual(@as(?f64, null), typeKeys(&c, keys));
    try testing.expectEqual(want, c.failed.?);
}

test "a division by 0 anywhere in the sum has no answer, even where it goes on to one" {
    try expectFailure("1/(1/0=", .divide_by_zero); // 1 ÷ ∞ would be 0
    try expectFailure("(1/0(^0=", .divide_by_zero); // ∞⁰ would be 1
    try expectFailure("1/(5m0=", .divide_by_zero);
    try expectFailure("2+(0-1/0(*0=", .divide_by_zero);
    // 0 ÷ 0 is still not a number, wherever it is.
    try expectFailure("(0/0(^0=", .not_a_number);
    // The preview has nothing to show for it either.
    var c: Calc = .{};
    _ = typeKeys(&c, "1/(1/0(+");
    try testing.expectEqual(@as(?f64, null), c.preview());
}

test "mod is exact for big numbers, with the sign of what it is taken by" {
    try expectAnswer("10^20m3=", 1);
    try expectAnswer("2^1023m2^-1022=", 0);
    try expectAnswer("7m3=", 1);
    try expectAnswer("-7m3=", 2);
    try expectAnswer("7m-3=", -2);
    try expectAnswer("-7m-3=", -1);
    try expectAnswer("6m3=", 0);
    try expectAnswer("7.5m-2=", -0.5);
}

test "a negative percentage is still a percentage" {
    try expectAnswer("200+10n%=", 180);
    try expectAnswer("200-10n%=", 220);
    // A + before it keeps it too: 200 + (+10%).
    const t = [_]Token{ .{ .digit = '2' }, .{ .digit = '0' }, .{ .digit = '0' }, .{ .op = .add }, .{ .op = .add }, .{ .digit = '1' }, .{ .digit = '0' }, .pct };
    try testing.expectEqual(Result{ .value = 220 }, evaluate(&t, .deg));
    const u = [_]Token{ .{ .digit = '2' }, .{ .digit = '0' }, .{ .digit = '0' }, .{ .op = .add }, .{ .op = .sub }, .{ .op = .sub }, .{ .digit = '1' }, .{ .digit = '0' }, .pct };
    try testing.expectEqual(Result{ .value = 220 }, evaluate(&u, .deg));
}

test "sin, cos and tan of angles near their zeros and poles are real numbers" {
    // Tiny angles: sin x is about x, not 0.
    try expectAnswer("S0.00000000001=", rounded(@as(f64, 1e-11) * std.math.pi / 180));
    try expectAnswerIn(.rad, "S0.0000000000001=", 1e-13);
    try expectAnswerIn(.rad, "T0.0000000000001=", 1e-13);
    // Just short of a pole: a big number, not "Not a number". The angle's own rounding leaves
    // these right to about 1 in 10^3.
    for ([_]struct { Angle, []const u8, f64 }{
        .{ .deg, "T89.99999999999=", 1 / @tan(@as(f64, 1e-11) * std.math.pi / 180) },
        .{ .rad, "Tp/2-0.0000000000001=", 1e13 },
    }) |case| {
        var c: Calc = .{ .angle = case[0] };
        const got = typeKeys(&c, case[1]) orelse return error.TestUnexpectedResult;
        try testing.expectApproxEqRel(case[2], got, 1e-2);
    }
    // At the zeros and poles themselves, exactly.
    try expectAnswer("S180=", 0);
    try expectAnswer("S-180=", 0);
    try expectAnswer("S540=", 0);
    try expectAnswer("C90=", 0);
    try expectAnswer("C270=", 0);
    try expectAnswer("T180=", 0);
    try expectAnswerIn(.rad, "Sp=", 0);
    try expectAnswerIn(.rad, "Cp/2=", 0);
    try expectAnswerIn(.rad, "S100p=", 0);
    try expectFailure("T90=", .not_a_number);
    try expectFailure("T270=", .not_a_number);
    try expectFailure("T-90=", .not_a_number);
    try expectFailureIn(.rad, "Tp/2=", .not_a_number);
    // A whole number of radians is exact: sin 10²² is a real answer.
    try expectAnswerIn(.rad, "S10^22=", @sin(@as(f64, 1e22)));
    var c: Calc = .{};
    try testing.expectEqual(@as(?f64, 0.5), typeKeys(&c, "S30="));
}

test "typing: operators replace, a negative factor, the point, = then carry on" {
    var c: Calc = .{};
    _ = typeKeys(&c, "5+*");
    try testing.expectEqualStrings("5×", shown(&c));
    _ = typeKeys(&c, "-");
    try testing.expectEqualStrings("5×−", shown(&c));
    _ = typeKeys(&c, "+");
    try testing.expectEqualStrings("5+", shown(&c));
    c = .{};
    _ = typeKeys(&c, ".5..2");
    try testing.expectEqualStrings("0.52", shown(&c));
    c = .{};
    try testing.expectEqual(@as(?f64, 2.6), typeKeys(&c, "5*.52="));
    try testing.expect(c.done);
    try testing.expectEqualStrings("2.6", shown(&c));
    _ = typeKeys(&c, "+1");
    try testing.expectEqualStrings("2.6+1", shown(&c));
    _ = typeKeys(&c, "=7");
    try testing.expectEqualStrings("7", shown(&c));
    // ⌫ on an answer clears it.
    _ = typeKeys(&c, "=b");
    try testing.expectEqual(@as(usize, 0), c.len);
    // The point after an answer starts a number afresh: 2 = .5 = is 0.5.
    c = .{};
    _ = typeKeys(&c, "2=.");
    try testing.expectEqualStrings("0.", shown(&c));
    try testing.expectEqual(@as(?f64, 0.5), typeKeys(&c, "5="));
    // A function after an answer starts afresh; an operator carries on.
    _ = typeKeys(&c, "2+2=S30");
    try testing.expectEqualStrings("sin(30", shown(&c));
    c = .{};
    _ = typeKeys(&c, "7m3");
    try testing.expectEqualStrings("7 mod 3", shown(&c));
    _ = typeKeys(&c, "b");
    try testing.expectEqualStrings("7 mod", shown(&c));
}

test "typing: only a minus starts a sum, brackets open and close, limits" {
    var c: Calc = .{};
    _ = typeKeys(&c, "*+-5");
    try testing.expectEqualStrings("−5", shown(&c));
    c = .{};
    _ = typeKeys(&c, "((2+3((");
    try testing.expectEqualStrings("((2+3))", shown(&c));
    c = .{};
    _ = typeKeys(&c, "S(");
    try testing.expectEqualStrings("sin((", shown(&c));
    _ = typeKeys(&c, "*");
    try testing.expectEqualStrings("sin((", shown(&c));
    c = .{};
    for (0..20) |_| _ = typeKeys(&c, "9");
    try testing.expectEqual(@as(usize, max_digits), c.len);
    c = .{};
    _ = typeKeys(&c, "%!q");
    try testing.expectEqual(@as(usize, 0), c.len);
}

test "typed brackets: ( always opens, ) only closes what is open" {
    var c: Calc = .{};
    _ = typeKeys(&c, "]2[[3+4]]]");
    try testing.expectEqualStrings("2((3+4))", shown(&c));
    try testing.expectEqual(@as(?f64, 14), typeKeys(&c, "="));
}

test "± flips the sign of the number at the end" {
    var c: Calc = .{};
    _ = typeKeys(&c, "12n");
    try testing.expectEqualStrings("−12", shown(&c));
    _ = typeKeys(&c, "n");
    try testing.expectEqualStrings("12", shown(&c));
    c = .{};
    _ = typeKeys(&c, "5+3n");
    try testing.expectEqualStrings("5+−3", shown(&c));
    _ = typeKeys(&c, "n");
    try testing.expectEqualStrings("5+3", shown(&c));
    c = .{};
    _ = typeKeys(&c, "S30n");
    try testing.expectEqualStrings("sin(−30", shown(&c));
    // On an answer.
    c = .{};
    _ = typeKeys(&c, "2+2=n");
    try testing.expectEqualStrings("−4", shown(&c));
    try testing.expectEqual(@as(?f64, -4), typeKeys(&c, "="));
}

test "the preview: only with an operator, the end left off" {
    var c: Calc = .{};
    _ = typeKeys(&c, "12");
    try testing.expectEqual(@as(?f64, null), c.preview());
    _ = typeKeys(&c, "+3*");
    try testing.expectEqual(@as(?f64, 15), c.preview());
    _ = typeKeys(&c, "S");
    try testing.expectEqual(@as(?f64, 15), c.preview());
    c = .{};
    _ = typeKeys(&c, "1/0");
    try testing.expectEqual(@as(?f64, null), c.preview());
    c = .{};
    _ = typeKeys(&c, "S30");
    try testing.expectEqual(@as(?f64, 0.5), c.preview());
}

test "numbers for people" {
    var out: [max_text]u8 = undefined;
    try testing.expectEqualStrings("0.3", format(0.1 + 0.2, &out));
    try testing.expectEqualStrings("1,234,567.89", format(1234567.89, &out));
    try testing.expectEqualStrings("-0.003", format(-0.003, &out));
    try testing.expectEqualStrings("1,000", format(1000, &out));
    try testing.expectEqualStrings("0", format(-0.0, &out));
    try testing.expectEqualStrings("0.3333333333", format(1.0 / 3.0, &out));
    try testing.expectEqualStrings("6.02214076e23", format(6.02214076e23, &out));
    try testing.expectEqualStrings("1e15", format(999999999999999, &out));
    try testing.expectEqualStrings("1e-10", format(1e-10, &out));
    try testing.expectEqualStrings("3.1415926536", format(std.math.pi, &out));
    var s: [max_signed]u8 = undefined;
    try testing.expectEqualStrings("−1,234", signed(-1234, &s));
    try testing.expectEqualStrings("5", signed(5, &s));
    try testing.expectEqualStrings("17988", plain(17988, &out));
    try testing.expectEqualStrings("-0.3", plain(-0.1 - 0.2, &out));
    // Small numbers keep their digits: in the e form when ten decimals would lose them.
    try testing.expectEqualStrings("1.049e-9", format(1.049e-9, &out));
    try testing.expectEqualStrings("1.23456789e-5", format(1.23456789e-5, &out));
    try testing.expectEqualStrings("0.00001", format(0.00001, &out));
    try testing.expectEqualStrings("0.000015", format(0.000015, &out));
    try testing.expectEqualStrings("0.0001234568", format(0.000123456789, &out));
}

test "the copied number is never a question mark, and reads back the same" {
    var out: [max_text]u8 = undefined;
    try testing.expectEqualStrings("1e300", plain(1e300, &out));
    try testing.expectEqualStrings("1e-300", plain(1e-300, &out));
    try testing.expectEqualStrings("7.25741561531e306", plain(factorial(170), &out));
    try testing.expectEqualStrings("5e-324", plain(5e-324, &out));
    try testing.expectEqualStrings("-1.5e-7", plain(-1.5e-7, &out));
    try testing.expectEqualStrings("1e21", plain(1e21, &out));
    try testing.expectEqualStrings("100000000000000000000", plain(1e20, &out));
    try testing.expectEqualStrings("0.000001", plain(1e-6, &out));
    const vals = [_]f64{
        1e300,     1e-300, factorial(170),  5e-324,           std.math.floatMax(f64), -std.math.floatMax(f64),
        1.0 / 3.0, -2e-7,  123456789012345, 9.99999999999e20, 1.0 / 7.0 * 1e-6,       0.1 + 0.2,
    };
    for (vals) |v| {
        const s = plain(v, &out);
        try testing.expect(std.mem.indexOfScalar(u8, s, '?') == null);
        try testing.expectEqual(rounded(v), try std.fmt.parseFloat(f64, s));
    }
}

test "sums for people" {
    var buf: [max_shown]u8 = undefined;
    const t = [_]Token{ .{ .digit = '1' }, .{ .digit = '4' }, .{ .digit = '9' }, .{ .digit = '9' }, .{ .op = .mul }, .{ .digit = '1' }, .{ .digit = '2' } };
    try testing.expectEqualStrings("1,499×12", show(&t, &buf));
    const u = [_]Token{ .{ .num = -5 }, .{ .op = .add }, .{ .func = .sqrt }, .{ .digit = '9' }, .close, .pct, .{ .op = .pow }, .pi };
    try testing.expectEqualStrings("−5+√(9)%^π", show(&u, &buf));
    const v = [_]Token{ .{ .func = .log }, .{ .digit = '2' }, .close, .fact, .{ .op = .mod }, .e };
    try testing.expectEqualStrings("log(2)! mod e", show(&v, &buf));
}
