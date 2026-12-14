//! The calculator's engine, pure and tested on the PC: what each key does to the sum being typed,
//! working it out, and writing numbers and sums for people. It is the engine of the design
//! prototype (ryos/apps/tally/design/prototypes.html, `press`, `evaluate`, `fmt`, `show`), the
//! one tried on the phone, for the phone's keys.
//!
//! A sum is a list of tokens: digits and the point (kept one by one while typed, so ⌫ takes one
//! back), operators, brackets, %, √(, π, and a whole number put in at once (an answer carried on
//! with, or one tapped in the history). Evaluation is f64, by recursive descent:
//!
//!   sum     = term { (+|−) term }        a + b% is a + b% of a (and so is −)
//!   term    = unary { (×|÷) unary | unary-after-implicit-× }   2π, 2(3), 3√(4)
//!   unary   = −unary | +unary | power
//!   power   = postfix [ ^ unary ]        right to left: 2^3^2 is 2^9
//!   postfix = primary { % }              50% is 0.5
//!   primary = number | ( sum [)] | √( sum [)] | π
//!
//! Brackets left open at the end close themselves.

const std = @import("std");

/// Most tokens in a sum.
pub const max_tokens = 160;
/// Most digits in one typed number (f64 keeps 15 to 17).
pub const max_digits = 15;

pub const Op = enum { add, sub, mul, div, pow };

pub const Token = union(enum) {
    /// '0'–'9' or '.'.
    digit: u8,
    op: Op,
    pct,
    open,
    close,
    sqrt,
    pi,
    /// A whole number: an answer carried on with, or one tapped in the history.
    num: f64,
};

/// A key, as the keypad and the history send it.
pub const Key = union(enum) {
    digit: u8,
    point,
    op: Op,
    pct,
    bracket,
    sqrt,
    pi,
    /// x²: ^2 after what is there.
    square,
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
    /// Not a number: √−1, 0 ÷ 0.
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
    open,
    close,
    sqrt,
    pi,
};

const Parse = error{ Unfinished, Invalid };

const Parser = struct {
    l: []const Lexed,
    i: usize = 0,
    /// Something was divided by 0 anywhere in the sum: the whole sum is then "Nothing divides by
    /// 0", even where the infinity went on to make a number (1 ÷ (1 ÷ 0)).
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
            .n, .open, .sqrt, .pi => true,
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
            if (isOp(p.peek(), .mul) or isOp(p.peek(), .div)) {
                op = p.peek().?.op;
                p.i += 1;
            } else if (!starts(p.peek())) break;
            const r = (try p.unary()).v;
            pct = false;
            if (op == .mul) v *= r else {
                if (r == 0) {
                    if (v == 0) p.zero_by_zero = true else p.divided_by_zero = true;
                }
                v /= r;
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
            return .{ .v = std.math.pow(f64, b.v, e.v) };
        }
        return b;
    }

    fn postfix(p: *Parser) Parse!Value {
        var v = try p.primary();
        var pct = false;
        while (p.peek()) |t| {
            if (t != .pct) break;
            p.i += 1;
            v /= 100;
            pct = true;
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
            .open, .sqrt => {
                p.i += 1;
                const v = try p.sum();
                if (p.peek()) |c| if (c == .close) {
                    p.i += 1;
                };
                return if (t == .sqrt) @sqrt(v) else v;
            },
            .pi => {
                p.i += 1;
                return std.math.pi;
            },
            else => return error.Invalid,
        }
    }
};

/// Works out `tokens`.
pub fn evaluate(tokens: []const Token) Result {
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
            .open => .open,
            .close => .close,
            .sqrt => .sqrt,
            .pi => .pi,
            .num => |v| .{ .n = v },
        };
        n += 1;
    }
    if (num_len > 0) {
        lexed[n] = .{ .n = parseNumber(num[0..@min(num_len, num.len)]) orelse return .{ .failed = .unfinished } };
        n += 1;
    }
    var p: Parser = .{ .l = lexed[0..n] };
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

/// `v` for people: "1,234.5", "-0.003", "1.5e15". ASCII '-' (the screen draws "−"). Rounded to 12
/// significant digits first; at 10^15 and up, and below 10^-9, in the e form with up to 9.
pub fn format(v: f64, out: *[max_text]u8) []const u8 {
    const r = rounded(v);
    if (r == 0) return "0";
    const a = @abs(r);
    if (a >= 1e15 or a < 1e-9) {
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
pub const max_shown = max_tokens * (max_text + 4);

/// A sum as the screen shows it: "1,499×12", "−5+2", "√(9)+π". Thousands separators in typed
/// numbers, and no spaces, as calculators write a sum (the user's call: "5 + 5" read as three
/// pieces).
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
            .op => |o| {
                w.put(switch (o) {
                    .add => "+",
                    .sub => "−",
                    .mul => "×",
                    .div => "÷",
                    .pow => "^",
                });
            },
            .pct => w.put("%"),
            .open => w.put("("),
            .close => w.put(")"),
            .sqrt => w.put("√("),
            .pi => w.put("π"),
            .num => |v| {
                var buf: [max_text]u8 = undefined;
                const f = format(v, &buf);
                if (f[0] == '-') {
                    w.put("−");
                    w.put(f[1..]);
                } else w.put(f);
            },
        }
    }
    return w.written();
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

/// One answered sum.
pub const Entry = struct {
    /// The sum as it was shown.
    sum: []const u8,
    value: f64,
    /// When, wall-clock ms since 1970.
    ms: i64,
};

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

    /// A digit or π starts afresh after an answer.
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

    /// What = would give, for the line under the sum: the sum with a trailing operator or open
    /// bracket left off. Null when there is nothing worth showing (no operator yet, or no answer).
    pub fn preview(c: *const Calc) ?f64 {
        if (c.done) return null;
        var t = c.sum();
        while (t.len > 0 and (isOp(t[t.len - 1]) or t[t.len - 1] == .open or t[t.len - 1] == .sqrt)) t = t[0 .. t.len - 1];
        if (t.len == 0) return null;
        const any = for (c.sum()) |x| {
            if (x != .digit) break true;
        } else false;
        if (!any) return null;
        return switch (evaluate(t)) {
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
                if (l.? == .open or l.? == .sqrt) {
                    if (o != .sub) return .ignored;
                    return if (c.push(.{ .op = .sub })) .typed else .ignored;
                }
                return if (c.push(.{ .op = o })) .typed else .ignored;
            },
            .pct => {
                c.done = false;
                const t = l orelse return .ignored;
                const ok = switch (t) {
                    .digit, .num, .close, .pi, .pct => true,
                    else => false,
                };
                if (!ok) return .ignored;
                return if (c.push(.pct)) .typed else .ignored;
            },
            .bracket => {
                c.done = false;
                return if (c.push(if (c.closes()) .close else .open)) .typed else .ignored;
            },
            .sqrt, .pi => {
                c.fresh();
                return if (c.push(if (key == .sqrt) .sqrt else .pi)) .typed else .ignored;
            },
            .square => {
                c.done = false;
                if (c.len == 0 or isOp(l)) return .ignored;
                if (c.len + 2 > max_tokens) return .ignored;
                _ = c.push(.{ .op = .pow });
                _ = c.push(.{ .digit = '2' });
                return .typed;
            },
            .negate => {
                c.done = false;
                const s = c.numberStart();
                const k = if (s == c.len and l != null and l.? == .num) c.len - 1 else s;
                const before: ?Token = if (k > 0) c.tokens[k - 1] else null;
                const before2: ?Token = if (k > 1) c.tokens[k - 2] else null;
                // After "(" or "√(" a minus is a sign too (the prototype left "√(" out).
                if (before != null and isOp(before) and before.?.op == .sub and
                    (k - 1 == 0 or isOp(before2) or before2.? == .open or before2.? == .sqrt))
                {
                    c.remove(k - 1);
                } else if (k == 0 or isOp(before) or before.? == .open or before.? == .sqrt) {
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
                switch (evaluate(c.sum())) {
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
            .open, .sqrt => open += 1,
            .close => open -= 1,
            else => {},
        };
        const l = c.last() orelse return false;
        return open > 0 and !isOp(l) and l != .open and l != .sqrt;
    }
};

// ── tests ────────────────────────────────────────────────────────────────────────────────────

const testing = std.testing;

/// Types `keys` ("12+3=" style: digits, . + - * / ^ % ( for bracket, s for √, p for π, q for x²,
/// n for ±, b for ⌫, c for AC, = for =).
fn typeKeys(c: *Calc, keys: []const u8) ?f64 {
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
            '%' => .pct,
            '(' => .bracket,
            's' => .sqrt,
            'p' => .pi,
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

fn expectAnswer(keys: []const u8, want: f64) !void {
    var c: Calc = .{};
    const got = typeKeys(&c, keys) orelse {
        std.debug.print("{s}: no answer ({?t})\n", .{ keys, c.failed });
        return error.TestUnexpectedResult;
    };
    try testing.expectApproxEqRel(want, got, 1e-12);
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

test "percent as people use it" {
    try expectAnswer("50%=", 0.5);
    try expectAnswer("200+10%=", 220);
    try expectAnswer("200-10%=", 180);
    try expectAnswer("200*10%=", 20);
    try expectAnswer("340+15%=", 391);
}

test "failures say why" {
    var c: Calc = .{};
    try testing.expectEqual(@as(?f64, null), typeKeys(&c, "1/0="));
    try testing.expectEqual(Failure.divide_by_zero, c.failed.?);
    c = .{};
    _ = typeKeys(&c, "0/0=");
    try testing.expectEqual(Failure.not_a_number, c.failed.?);
    c = .{};
    _ = typeKeys(&c, "s1n=");
    try testing.expectEqual(Failure.not_a_number, c.failed.?);
    c = .{};
    // = works out the whole sum, and "2 +" isn't finished (the preview leaves the + off; = doesn't).
    _ = typeKeys(&c, "2+=");
    try testing.expectEqual(Failure.unfinished, c.failed.?);
    c = .{};
    _ = typeKeys(&c, "999999999999999^999=");
    try testing.expectEqual(Failure.too_big, c.failed.?);
    // The next key clears the message.
    _ = typeKeys(&c, "b");
    try testing.expectEqual(@as(?Failure, null), c.failed);
}

fn expectFailure(keys: []const u8, want: Failure) !void {
    var c: Calc = .{};
    try testing.expectEqual(@as(?f64, null), typeKeys(&c, keys));
    try testing.expectEqual(want, c.failed.?);
}

test "a division by 0 anywhere in the sum has no answer, even where it goes on to one" {
    try expectFailure("1/(1/0=", .divide_by_zero); // 1 ÷ ∞ would be 0
    try expectFailure("(1/0(^0=", .divide_by_zero); // ∞⁰ would be 1
    try expectFailure("2+(0-1/0(*0=", .divide_by_zero);
    // 0 ÷ 0 is still not a number, wherever it is.
    try expectFailure("(0/0(^0=", .not_a_number);
    var c: Calc = .{};
    _ = typeKeys(&c, "1/(1/0(+");
    try testing.expectEqual(@as(?f64, null), c.preview());
}

test "a negative percentage is still a percentage" {
    try expectAnswer("200+10n%=", 180);
    try expectAnswer("200-10n%=", 220);
    // A + before it keeps it too: 200 + (+10%).
    const t = [_]Token{ .{ .digit = '2' }, .{ .digit = '0' }, .{ .digit = '0' }, .{ .op = .add }, .{ .op = .add }, .{ .digit = '1' }, .{ .digit = '0' }, .pct };
    try testing.expectEqual(Result{ .value = 220 }, evaluate(&t));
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
}

test "typing: only a minus starts a sum, brackets open and close, limits" {
    var c: Calc = .{};
    _ = typeKeys(&c, "*+-5");
    try testing.expectEqualStrings("−5", shown(&c));
    c = .{};
    _ = typeKeys(&c, "((2+3((");
    try testing.expectEqualStrings("((2+3))", shown(&c));
    c = .{};
    for (0..20) |_| _ = typeKeys(&c, "9");
    try testing.expectEqual(@as(usize, max_digits), c.len);
    c = .{};
    _ = typeKeys(&c, "%");
    try testing.expectEqual(@as(usize, 0), c.len);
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
    _ = typeKeys(&c, "5*3n");
    try testing.expectEqualStrings("5×−3", shown(&c));
    _ = typeKeys(&c, "n");
    try testing.expectEqualStrings("5×3", shown(&c));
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
    _ = typeKeys(&c, "(");
    try testing.expectEqual(@as(?f64, 15), c.preview());
    c = .{};
    _ = typeKeys(&c, "1/0");
    try testing.expectEqual(@as(?f64, null), c.preview());
}

test "numbers for people" {
    var out: [max_text]u8 = undefined;
    try testing.expectEqualStrings("0.3", format(0.1 + 0.2, &out));
    try testing.expectEqualStrings("1,234,567.89", format(1234567.89, &out));
    try testing.expectEqualStrings("-0.003", format(-0.003, &out));
    try testing.expectEqualStrings("1,000", format(1000, &out));
    try testing.expectEqualStrings("0", format(-0.0, &out));
    try testing.expectEqualStrings("0.3333333333", format(1.0 / 3.0, &out));
    try testing.expectEqualStrings("17,988", format(1499 * 12, &out));
    try testing.expectEqualStrings("14,390.4", format(17988 * 0.8, &out));
    try testing.expectEqualStrings("6.02214076e23", format(6.02214076e23, &out));
    try testing.expectEqualStrings("1e15", format(1e15, &out));
    // Rounded to 12 digits first, as the prototype: it is 10^15, so the e form.
    try testing.expectEqualStrings("1e15", format(999999999999999, &out));
    try testing.expectEqualStrings("123,456,789,012", format(123456789012, &out));
    try testing.expectEqualStrings("1e-10", format(1e-10, &out));
    try testing.expectEqualStrings("0.000000001", format(1e-9, &out));
    try testing.expectEqualStrings("3.1415926536", format(std.math.pi, &out));
}

test "sums for people" {
    var buf: [max_shown]u8 = undefined;
    const t = [_]Token{ .{ .digit = '1' }, .{ .digit = '4' }, .{ .digit = '9' }, .{ .digit = '9' }, .{ .op = .mul }, .{ .digit = '1' }, .{ .digit = '2' } };
    try testing.expectEqualStrings("1,499×12", show(&t, &buf));
    const u = [_]Token{ .{ .num = -5 }, .{ .op = .add }, .sqrt, .{ .digit = '9' }, .close, .pct, .{ .op = .pow }, .pi };
    try testing.expectEqualStrings("−5+√(9)%^π", show(&u, &buf));
    const v = [_]Token{ .{ .digit = '0' }, .{ .digit = '.' }, .{ .digit = '5' }, .{ .op = .div }, .{ .op = .sub }, .{ .digit = '2' } };
    try testing.expectEqualStrings("0.5÷−2", show(&v, &buf));
}
