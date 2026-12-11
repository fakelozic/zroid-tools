//! The calculator's engine, pure (tested on the PC): the expression being typed, what each key
//! does to it, evaluating it, and writing numbers for people.
//!
//! The expression is kept in ASCII: digits, `.`, `+ - * /`, `%`, `( )`. The screen shows
//! `× ÷ −` and thousands separators (format.zig's job). Evaluation is f64 by recursive descent:
//! precedence, unary minus, implicit multiplication (`2(3)`, `(1)(2)`), and percent as people
//! use it: `50%` is 0.5, and `200 + 10%` is 200 + 10% of 200 = 220 (so is `−`).

const std = @import("std");

pub const max_len = 120;
/// No more digits than this in one number (f64 holds 15 to 17).
pub const max_digits = 15;

pub const Key = enum { d0, d1, d2, d3, d4, d5, d6, d7, d8, d9, dot, add, sub, mul, div, pct, paren, clear, back, equals };

pub const Error = error{ DivideByZero, Invalid, TooBig };

pub const Result = union(enum) {
    value: f64,
    err: Error,
};

pub const Entry = struct {
    expr: [max_len]u8 = undefined,
    expr_len: usize = 0,
    value: f64 = 0,

    pub fn text(e: *const Entry) []const u8 {
        return e.expr[0..e.expr_len];
    }
};

/// What a key did, for feedback.
pub const Outcome = enum { typed, refused, cleared, evaluated, failed };

pub const Calc = struct {
    buf: [max_len]u8 = undefined,
    len: usize = 0,
    /// The expression on screen is a result just shown by `=`: a digit starts afresh, an
    /// operator carries on from it.
    shown: bool = false,
    /// The last `=` failed (shown until the next key).
    failed: ?Error = null,
    history: [history_cap]Entry = undefined,
    history_len: usize = 0,

    pub const history_cap = 24;

    pub fn expr(c: *const Calc) []const u8 {
        return c.buf[0..c.len];
    }

    pub fn set(c: *Calc, s: []const u8) void {
        const n = @min(s.len, max_len);
        @memcpy(c.buf[0..n], s[0..n]);
        c.len = n;
    }

    fn last(c: *const Calc) u8 {
        return if (c.len == 0) 0 else c.buf[c.len - 1];
    }

    fn push(c: *Calc, ch: u8) bool {
        if (c.len == max_len) return false;
        c.buf[c.len] = ch;
        c.len += 1;
        return true;
    }

    /// The number being typed at the end (digits and a dot), if any.
    fn tailNumber(c: *const Calc) []const u8 {
        var i = c.len;
        while (i > 0 and (isDigit(c.buf[i - 1]) or c.buf[i - 1] == '.')) i -= 1;
        return c.buf[i..c.len];
    }

    fn openParens(c: *const Calc) i32 {
        var n: i32 = 0;
        for (c.expr()) |ch| {
            if (ch == '(') n += 1;
            if (ch == ')') n -= 1;
        }
        return n;
    }

    /// The result the expression has so far, for the live preview: what `=` would give, with
    /// a trailing operator or an open bracket left out. Null when there is nothing to preview
    /// (no operator yet: the preview would only repeat the number).
    pub fn preview(c: *const Calc) ?Result {
        var s = c.expr();
        while (s.len > 0 and (isOp(s[s.len - 1]) or s[s.len - 1] == '(' or s[s.len - 1] == '.')) s = s[0 .. s.len - 1];
        if (s.len == 0) return null;
        const body = if (s[0] == '-') s[1..] else s;
        const has_op = for (body) |ch| {
            if (isOp(ch) or ch == '%' or ch == '(') break true;
        } else false;
        if (!has_op) return null;
        return evaluate(s);
    }

    pub fn press(c: *Calc, key: Key) Outcome {
        c.failed = null;
        switch (key) {
            .clear => {
                c.len = 0;
                c.shown = false;
                return .cleared;
            },
            .back => {
                if (c.shown) {
                    c.shown = false;
                    return .refused;
                }
                if (c.len == 0) return .refused;
                c.len -= 1;
                return .typed;
            },
            .equals => {
                if (c.len == 0) return .refused;
                const r = c.preview() orelse return .refused;
                switch (r) {
                    .err => |e| {
                        c.failed = e;
                        return .failed;
                    },
                    .value => |v| {
                        c.remember(v);
                        var tmp: [64]u8 = undefined;
                        c.set(plain(v, &tmp));
                        c.shown = true;
                        return .evaluated;
                    },
                }
            },
            else => {},
        }
        const was_shown = c.shown;
        c.shown = false;
        switch (key) {
            .d0, .d1, .d2, .d3, .d4, .d5, .d6, .d7, .d8, .d9 => {
                if (was_shown) c.len = 0;
                const d: u8 = '0' + @as(u8, @intCast(@backingInt(key)));
                const tail = c.tailNumber();
                var digits: usize = 0;
                for (tail) |ch| digits += @intFromBool(isDigit(ch));
                if (digits >= max_digits) return .refused;
                // No leading zeros: "0" then "5" is "5".
                if (std.mem.eql(u8, tail, "0")) {
                    c.buf[c.len - 1] = d;
                    return .typed;
                }
                if (c.last() == ')' or c.last() == '%') _ = c.push('*');
                return if (c.push(d)) .typed else .refused;
            },
            .dot => {
                if (was_shown) c.len = 0;
                const tail = c.tailNumber();
                if (std.mem.indexOfScalar(u8, tail, '.') != null) return .refused;
                if (c.last() == ')' or c.last() == '%') _ = c.push('*');
                if (tail.len == 0) _ = c.push('0');
                return if (c.push('.')) .typed else .refused;
            },
            .add, .sub, .mul, .div => {
                const op: u8 = switch (key) {
                    .add => '+',
                    .sub => '-',
                    .mul => '*',
                    else => '/',
                };
                if (c.len == 0) {
                    // Only a minus can start an expression.
                    if (op != '-') return .refused;
                    return if (c.push('-')) .typed else .refused;
                }
                const l = c.last();
                if (l == '(') {
                    if (op != '-') return .refused;
                    return if (c.push('-')) .typed else .refused;
                }
                if (isOp(l)) {
                    // "5×−" (a negative factor) is allowed; otherwise the new operator replaces.
                    if (op == '-' and (l == '*' or l == '/')) return if (c.push('-')) .typed else .refused;
                    while (c.len > 0 and isOp(c.last())) c.len -= 1;
                    if (c.len == 0) return .refused;
                }
                if (c.last() == '.') c.len -= 1;
                return if (c.push(op)) .typed else .refused;
            },
            .pct => {
                const l = c.last();
                if (!(isDigit(l) or l == ')' or l == '.')) return .refused;
                if (l == '.') c.len -= 1;
                return if (c.push('%')) .typed else .refused;
            },
            .paren => {
                // A closing bracket where one is open and something closes it, else an opening one.
                const l = c.last();
                if (c.openParens() > 0 and (isDigit(l) or l == ')' or l == '%')) return if (c.push(')')) .typed else .refused;
                if (isDigit(l) or l == ')' or l == '%' or l == '.') {
                    if (l == '.') c.len -= 1;
                    _ = c.push('*');
                }
                return if (c.push('(')) .typed else .refused;
            },
            else => unreachable,
        }
    }

    fn remember(c: *Calc, v: f64) void {
        if (c.history_len == history_cap) {
            std.mem.copyForwards(Entry, c.history[0 .. history_cap - 1], c.history[1..]);
            c.history_len -= 1;
        }
        var e: Entry = .{ .value = v };
        @memcpy(e.expr[0..c.len], c.expr());
        e.expr_len = c.len;
        c.history[c.history_len] = e;
        c.history_len += 1;
    }
};

pub fn isDigit(ch: u8) bool {
    return ch >= '0' and ch <= '9';
}

pub fn isOp(ch: u8) bool {
    return ch == '+' or ch == '-' or ch == '*' or ch == '/';
}

// ---------------------------------------------------------------------------------------------
// Evaluation.

const Value = struct { v: f64, pct: bool = false };

const Parser = struct {
    s: []const u8,
    i: usize = 0,

    fn peek(p: *const Parser) u8 {
        return if (p.i < p.s.len) p.s[p.i] else 0;
    }

    fn expr(p: *Parser) Error!Value {
        var a = try p.term();
        while (true) {
            const op = p.peek();
            if (op != '+' and op != '-') break;
            p.i += 1;
            const b = try p.term();
            // "a + b%" adds b percent of a.
            const rhs = if (b.pct) a.v * b.v else b.v;
            a = .{ .v = if (op == '+') a.v + rhs else a.v - rhs };
        }
        return a;
    }

    fn term(p: *Parser) Error!Value {
        var a = try p.unary();
        var factors: usize = 1;
        while (true) {
            const op = p.peek();
            if (op == '*' or op == '/') {
                p.i += 1;
                const b = try p.unary();
                if (op == '/' and b.v == 0) return error.DivideByZero;
                a = .{ .v = if (op == '*') a.v * b.v else a.v / b.v };
            } else if (op == '(') {
                const b = try p.unary();
                a = .{ .v = a.v * b.v };
            } else break;
            factors += 1;
        }
        if (factors > 1) a.pct = false;
        return a;
    }

    fn unary(p: *Parser) Error!Value {
        if (p.peek() == '-') {
            p.i += 1;
            const v = try p.unary();
            return .{ .v = -v.v, .pct = v.pct };
        }
        var v = try p.primary();
        while (p.peek() == '%') {
            p.i += 1;
            v = .{ .v = v.v / 100, .pct = true };
        }
        return v;
    }

    fn primary(p: *Parser) Error!Value {
        if (p.peek() == '(') {
            p.i += 1;
            const v = try p.expr();
            // Brackets left open at the end close themselves.
            if (p.peek() == ')') p.i += 1 else if (p.i < p.s.len) return error.Invalid;
            return .{ .v = v.v };
        }
        const start = p.i;
        while (isDigit(p.peek()) or p.peek() == '.') p.i += 1;
        if (p.i == start) return error.Invalid;
        // A result carried on with can be in scientific form ("6.02E23"); keys can't type it.
        if (p.peek() == 'E') {
            p.i += 1;
            if (p.peek() == '-') p.i += 1;
            while (isDigit(p.peek())) p.i += 1;
        }
        const v = std.fmt.parseFloat(f64, p.s[start..p.i]) catch return error.Invalid;
        return .{ .v = v };
    }
};

pub fn evaluate(s: []const u8) Result {
    var p: Parser = .{ .s = s };
    const v = p.expr() catch |e| return .{ .err = e };
    if (p.i != s.len) return .{ .err = error.Invalid };
    if (!std.math.isFinite(v.v)) return .{ .err = error.TooBig };
    // -0 shows as 0.
    return .{ .value = if (v.v == 0) 0 else v.v };
}

// ---------------------------------------------------------------------------------------------
// Numbers for people.

/// `v`'s significant digits (at most `sig`, trailing zeros dropped) and its decimal exponent:
/// v ≈ 0.d1 d2 d3 … × 10^exp. Rounded once, by the float printer, so 0.1 + 0.2 is "3", exp 0.
fn digitsOf(v: f64, sig: usize, buf: *[32]u8) struct { digits: []const u8, exp: i32 } {
    var tmp: [64]u8 = undefined;
    const s = std.fmt.float.render(&tmp, @abs(v), .{ .mode = .scientific, .precision = sig - 1 }) catch unreachable;
    // "d.dddde±x"
    const e = std.mem.indexOfScalar(u8, s, 'e').?;
    var n: usize = 0;
    for (s[0..e]) |ch| if (isDigit(ch)) {
        buf[n] = ch;
        n += 1;
    };
    while (n > 1 and buf[n - 1] == '0') n -= 1;
    const exp = std.fmt.parseInt(i32, s[e + 1 ..], 10) catch 0;
    return .{ .digits = buf[0..n], .exp = exp + 1 };
}

pub const Style = struct {
    /// Most significant digits.
    sig: usize = 15,
    /// Thousands separators in the whole part.
    group: bool = true,
};

/// `v` written for people: "1,234.5", "−0.003", "6.02E23". `out` must hold 48 bytes. ASCII
/// '-' for minus (the screen draws it as "−").
pub fn format(v: f64, style: Style, out: []u8) []const u8 {
    if (v == 0) return "0";
    var dbuf: [32]u8 = undefined;
    const d = digitsOf(v, style.sig, &dbuf);
    var n: usize = 0;
    if (v < 0) {
        out[0] = '-';
        n = 1;
    }
    // Positional while it stays short: up to the digit limit before the point, five zeros after.
    if (d.exp > @as(i32, @intCast(style.sig)) or d.exp < -5) {
        out[n] = d.digits[0];
        n += 1;
        if (d.digits.len > 1) {
            out[n] = '.';
            n += 1;
            const frac = d.digits[1..@min(d.digits.len, 10)];
            @memcpy(out[n..][0..frac.len], frac);
            n += frac.len;
        }
        const e = std.fmt.bufPrint(out[n..], "E{d}", .{d.exp - 1}) catch unreachable;
        return out[0 .. n + e.len];
    }
    if (d.exp <= 0) {
        @memcpy(out[n..][0..2], "0.");
        n += 2;
        for (0..@intCast(-d.exp)) |_| {
            out[n] = '0';
            n += 1;
        }
        @memcpy(out[n..][0..d.digits.len], d.digits);
        return out[0 .. n + d.digits.len];
    }
    const whole: usize = @intCast(d.exp);
    for (0..whole) |i| {
        if (style.group and i > 0 and (whole - i) % 3 == 0) {
            out[n] = ',';
            n += 1;
        }
        out[n] = if (i < d.digits.len) d.digits[i] else '0';
        n += 1;
    }
    if (d.digits.len > whole) {
        out[n] = '.';
        n += 1;
        const frac = d.digits[whole..];
        @memcpy(out[n..][0..frac.len], frac);
        n += frac.len;
    }
    return out[0..n];
}

/// `v` as the expression's own text (no separators), to carry on calculating with.
pub fn plain(v: f64, out: *[64]u8) []const u8 {
    return format(v, .{ .group = false }, out[0..48]);
}

// ---------------------------------------------------------------------------------------------

const testing = std.testing;

fn expectValue(s: []const u8, want: f64) !void {
    const r = evaluate(s);
    switch (r) {
        .value => |v| try testing.expectApproxEqRel(want, v, 1e-12),
        .err => |e| {
            std.debug.print("{s}: {t}\n", .{ s, e });
            return error.TestUnexpectedResult;
        },
    }
}

test "precedence, brackets, unary minus" {
    try expectValue("2+3*4", 14);
    try expectValue("(2+3)*4", 20);
    try expectValue("-3*-2", 6);
    try expectValue("10/4", 2.5);
    try expectValue("2(3+4)", 14);
    try expectValue("(1+1)(2+2)", 8);
    try expectValue("2*(3+4", 14);
    try expectValue("-(2+3)", -5);
}

test "percent as people use it" {
    try expectValue("50%", 0.5);
    try expectValue("200+10%", 220);
    try expectValue("200-10%", 180);
    try expectValue("200*10%", 20);
    try expectValue("200+10%*2", 200.2);
}

test "errors" {
    try testing.expectEqual(Result{ .err = error.DivideByZero }, evaluate("1/0"));
    try testing.expectEqual(Result{ .err = error.Invalid }, evaluate("1+"));
    try testing.expectEqual(Result{ .err = error.TooBig }, evaluate("1E308*10"));
    try expectValue("6.02E23/2", 3.01e23);
}

test "numbers for people" {
    var out: [48]u8 = undefined;
    try testing.expectEqualStrings("0.3", format(0.1 + 0.2, .{}, &out));
    try testing.expectEqualStrings("1,234,567.89", format(1234567.89, .{}, &out));
    try testing.expectEqualStrings("-0.003", format(-0.003, .{}, &out));
    try testing.expectEqualStrings("1,000", format(1000, .{}, &out));
    try testing.expectEqualStrings("100", format(100, .{}, &out));
    try testing.expectEqualStrings("0.3333333333333333"[0..17], format(1.0 / 3.0, .{}, &out));
    try testing.expectEqualStrings("6.02214076E23", format(6.02214076e23, .{}, &out));
    try testing.expectEqualStrings("1E-7", format(1e-7, .{}, &out));
    try testing.expectEqualStrings("123,456,789,012,345", format(123456789012345, .{}, &out));
    try testing.expectEqualStrings("1.234567890E15"[0..14], format(1234567890123456, .{}, &out));
    try testing.expectEqualStrings("0.00001", format(0.00001, .{}, &out));
}

fn typeKeys(c: *Calc, keys: []const Key) void {
    for (keys) |k| _ = c.press(k);
}

test "typing: operators replace, dots and zeros stay sane, = then carry on" {
    var c: Calc = .{};
    typeKeys(&c, &.{ .d0, .d5, .add, .mul, .dot, .d5, .dot, .d2 });
    try testing.expectEqualStrings("5*0.52", c.expr());
    try testing.expectEqual(@as(f64, 2.6), c.preview().?.value);
    try testing.expectEqual(Outcome.evaluated, c.press(.equals));
    try testing.expectEqualStrings("2.6", c.expr());
    try testing.expectEqual(@as(usize, 1), c.history_len);
    // An operator carries on from the result; a digit starts afresh.
    _ = c.press(.add);
    try testing.expectEqualStrings("2.6+", c.expr());
    // "=" on an unfinished expression does nothing.
    try testing.expectEqual(Outcome.refused, c.press(.equals));
    _ = c.press(.d1);
    _ = c.press(.equals);
    try testing.expectEqualStrings("3.6", c.expr());
    _ = c.press(.d7);
    try testing.expectEqualStrings("7", c.expr());
}

test "typing: brackets, a negative factor, percent, limits" {
    var c: Calc = .{};
    typeKeys(&c, &.{ .d2, .paren, .d3, .add, .d4, .paren, .mul, .sub, .d2 });
    try testing.expectEqualStrings("2*(3+4)*-2", c.expr());
    try testing.expectEqual(@as(f64, -28), c.preview().?.value);
    c = .{};
    typeKeys(&c, &.{ .add, .sub, .d5, .pct, .d2 });
    try testing.expectEqualStrings("-5%*2", c.expr());
    c = .{};
    for (0..20) |_| _ = c.press(.d9);
    try testing.expectEqual(@as(usize, max_digits), c.len);
    try testing.expectEqual(Outcome.failed, blk: {
        c = .{};
        typeKeys(&c, &.{ .d1, .div, .d0 });
        break :blk c.press(.equals);
    });
    try testing.expectEqual(error.DivideByZero, c.failed.?);
}
