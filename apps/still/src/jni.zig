//! Calling into Android's Java side (permissions, the photo library) through JNI, with the
//! errors a Java exception means turned into Zig errors.

const std = @import("std");
const c = @import("c");
const log = @import("log.zig");

pub const Error = error{Java};

pub const Env = struct {
    e: [*c]c.JNIEnv,

    fn t(self: Env) *const c.struct_JNINativeInterface {
        return self.e.*;
    }

    /// A Java exception, if one is pending: logged, cleared, and an error.
    pub fn check(self: Env) Error!void {
        if (self.t().ExceptionCheck.?(self.e) == 0) return;
        self.t().ExceptionDescribe.?(self.e);
        self.t().ExceptionClear.?(self.e);
        return error.Java;
    }

    pub fn class(self: Env, name: [*:0]const u8) Error!c.jclass {
        const cls = self.t().FindClass.?(self.e, name);
        try self.check();
        return cls orelse error.Java;
    }

    pub fn classOf(self: Env, obj: c.jobject) c.jclass {
        return self.t().GetObjectClass.?(self.e, obj);
    }

    pub fn method(self: Env, cls: c.jclass, name: [*:0]const u8, sig: [*:0]const u8) Error!c.jmethodID {
        const m = self.t().GetMethodID.?(self.e, cls, name, sig);
        try self.check();
        return m orelse error.Java;
    }

    pub fn staticMethod(self: Env, cls: c.jclass, name: [*:0]const u8, sig: [*:0]const u8) Error!c.jmethodID {
        const m = self.t().GetStaticMethodID.?(self.e, cls, name, sig);
        try self.check();
        return m orelse error.Java;
    }

    pub fn string(self: Env, s: [*:0]const u8) Error!c.jstring {
        const js = self.t().NewStringUTF.?(self.e, s);
        try self.check();
        return js orelse error.Java;
    }

    pub fn new(self: Env, cls: c.jclass, ctor: c.jmethodID, args: []const c.jvalue) Error!c.jobject {
        const obj = self.t().NewObjectA.?(self.e, cls, ctor, args.ptr);
        try self.check();
        return obj orelse error.Java;
    }

    pub fn objectArray(self: Env, cls: c.jclass, items: []const c.jobject) Error!c.jobjectArray {
        const arr = self.t().NewObjectArray.?(self.e, @intCast(items.len), cls, null);
        try self.check();
        for (items, 0..) |item, i| self.t().SetObjectArrayElement.?(self.e, arr, @intCast(i), item);
        try self.check();
        return arr orelse error.Java;
    }

    /// `obj.m(args)` returning an object (null is a valid answer).
    pub fn callObject(self: Env, obj: c.jobject, m: c.jmethodID, args: []const c.jvalue) Error!c.jobject {
        const r = self.t().CallObjectMethodA.?(self.e, obj, m, args.ptr);
        try self.check();
        return r;
    }

    pub fn callInt(self: Env, obj: c.jobject, m: c.jmethodID, args: []const c.jvalue) Error!i32 {
        const r = self.t().CallIntMethodA.?(self.e, obj, m, args.ptr);
        try self.check();
        return r;
    }

    pub fn callVoid(self: Env, obj: c.jobject, m: c.jmethodID, args: []const c.jvalue) Error!void {
        self.t().CallVoidMethodA.?(self.e, obj, m, args.ptr);
        try self.check();
    }

    pub fn callFloat(self: Env, obj: c.jobject, m: c.jmethodID, args: []const c.jvalue) Error!f32 {
        const r = self.t().CallFloatMethodA.?(self.e, obj, m, args.ptr);
        try self.check();
        return r;
    }

    pub fn staticObjectField(self: Env, cls: c.jclass, name: [*:0]const u8, sig: [*:0]const u8) Error!c.jobject {
        const f = self.t().GetStaticFieldID.?(self.e, cls, name, sig);
        try self.check();
        const o = self.t().GetStaticObjectField.?(self.e, cls, f);
        try self.check();
        return o;
    }

    pub fn callStaticObject(self: Env, cls: c.jclass, m: c.jmethodID, args: []const c.jvalue) Error!c.jobject {
        const r = self.t().CallStaticObjectMethodA.?(self.e, cls, m, args.ptr);
        try self.check();
        return r;
    }

    pub fn global(self: Env, obj: c.jobject) c.jobject {
        return self.t().NewGlobalRef.?(self.e, obj);
    }

    /// Local references made between `push` and `pop` are freed at `pop`: for threads that
    /// stay in native code and would otherwise pile them up.
    pub fn push(self: Env, capacity: i32) Error!void {
        if (self.t().PushLocalFrame.?(self.e, capacity) != 0) return error.Java;
    }

    pub fn pop(self: Env) void {
        _ = self.t().PopLocalFrame.?(self.e, null);
    }
};

/// This thread's JNI environment, attaching the thread to the Java VM if it isn't yet.
pub fn attach(vm: [*c]c.JavaVM) Error!Env {
    var env: [*c]c.JNIEnv = null;
    if (vm.*.*.AttachCurrentThread.?(vm, &env, null) != c.JNI_OK) return error.Java;
    return .{ .e = env };
}

pub fn detach(vm: [*c]c.JavaVM) void {
    _ = vm.*.*.DetachCurrentThread.?(vm);
}

pub fn ref(o: c.jobject) c.jvalue {
    return .{ .l = o };
}

pub fn int(i: i32) c.jvalue {
    return .{ .i = i };
}

pub fn long(j: i64) c.jvalue {
    return .{ .j = j };
}

pub fn float(f: f32) c.jvalue {
    return .{ .f = f };
}

// ---------------------------------------------------------------------------------------------
// The window, on the main thread.

/// Hides the status bar (a swipe from the top brings it back for a moment). Android 15 and
/// later ignore the old "fullscreen" window flag for apps built for them.
pub fn hideStatusBar(env: Env, activity: c.jobject) void {
    hideBars(env, activity) catch log.warn("couldn't hide the status bar", .{});
}

fn hideBars(env: Env, activity: c.jobject) Error!void {
    try env.push(8);
    defer env.pop();
    const window = try env.callObject(activity, try env.method(env.classOf(activity), "getWindow", "()Landroid/view/Window;"), &.{}) orelse return error.Java;
    const controller = try env.callObject(window, try env.method(env.classOf(window), "getInsetsController", "()Landroid/view/WindowInsetsController;"), &.{}) orelse return error.Java;
    const types = try env.class("android/view/WindowInsets$Type");
    const status_bars = env.t().CallStaticIntMethodA.?(env.e, types, try env.staticMethod(types, "statusBars", "()I"), null);
    try env.check();
    const controller_class = env.classOf(controller);
    // BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
    try env.callVoid(controller, try env.method(controller_class, "setSystemBarsBehavior", "(I)V"), &.{int(2)});
    try env.callVoid(controller, try env.method(controller_class, "hide", "(I)V"), &.{int(status_bars)});
}

/// This window's brightness while it is in front: full, or the phone's own again. It's a wish of
/// the window, so the brightness setting is never touched and Android drops it with the window.
pub fn brightWindow(env: Env, activity: c.jobject, full: bool) Error!void {
    try env.push(8);
    defer env.pop();
    const window = try env.callObject(activity, try env.method(env.classOf(activity), "getWindow", "()Landroid/view/Window;"), &.{}) orelse return error.Java;
    const window_class = env.classOf(window);
    const wishes = try env.callObject(window, try env.method(window_class, "getAttributes", "()Landroid/view/WindowManager$LayoutParams;"), &.{}) orelse return error.Java;
    const field = env.t().GetFieldID.?(env.e, env.classOf(wishes), "screenBrightness", "F");
    try env.check();
    // BRIGHTNESS_OVERRIDE_FULL, BRIGHTNESS_OVERRIDE_NONE
    env.t().SetFloatField.?(env.e, wishes, field, if (full) 1.0 else -1.0);
    try env.check();
    try env.callVoid(window, try env.method(window_class, "setAttributes", "(Landroid/view/WindowManager$LayoutParams;)V"), &.{ref(wishes)});
}

// ---------------------------------------------------------------------------------------------
// The camera permission, asked on the main thread (the one the activity's callbacks run on).

const camera_permission = "android.permission.CAMERA";

pub fn cameraAllowed(env: Env, activity: c.jobject) bool {
    return checkCamera(env, activity) catch false;
}

fn checkCamera(env: Env, activity: c.jobject) Error!bool {
    try env.push(8);
    defer env.pop();
    const m = try env.method(env.classOf(activity), "checkSelfPermission", "(Ljava/lang/String;)I");
    return try env.callInt(activity, m, &.{ref(try env.string(camera_permission))}) == 0;
}

pub fn askCamera(env: Env, activity: c.jobject) void {
    requestCamera(env, activity) catch log.err("couldn't ask for the camera permission", .{});
}

fn requestCamera(env: Env, activity: c.jobject) Error!void {
    try env.push(8);
    defer env.pop();
    const names = try env.objectArray(try env.class("java/lang/String"), &.{try env.string(camera_permission)});
    const m = try env.method(env.classOf(activity), "requestPermissions", "([Ljava/lang/String;I)V");
    try env.callVoid(activity, m, &.{ ref(names), int(1) });
}

// ---------------------------------------------------------------------------------------------
// Haptics: the window's own feedback, so the phone's "touch feedback" setting is respected.

pub const Haptics = struct {
    view: c.jobject = null,
    perform: c.jmethodID = null,
    broken: bool = false,

    /// A firm click (the shutter).
    pub const click = 1; // HapticFeedbackConstants.VIRTUAL_KEY
    /// A light tick (a dial passing a stop).
    pub const tick = 4; // HapticFeedbackConstants.CLOCK_TICK

    pub fn feel(self: *Haptics, env: Env, activity: c.jobject, kind: i32) void {
        if (self.broken) return;
        if (self.view == null) self.lookUp(env, activity) catch {
            self.broken = true;
            return;
        };
        _ = env.t().CallBooleanMethodA.?(env.e, self.view, self.perform, &[_]c.jvalue{int(kind)});
        env.check() catch {
            self.broken = true;
        };
    }

    /// The decor view keeps its activity alive until this reference is released.
    pub fn deinit(self: *Haptics, env: Env) void {
        if (self.view) |view| env.t().DeleteGlobalRef.?(env.e, view);
        self.* = .{};
    }

    fn lookUp(self: *Haptics, env: Env, activity: c.jobject) Error!void {
        try env.push(8);
        defer env.pop();
        const window = try env.callObject(activity, try env.method(env.classOf(activity), "getWindow", "()Landroid/view/Window;"), &.{}) orelse return error.Java;
        const decor = try env.callObject(window, try env.method(env.classOf(window), "getDecorView", "()Landroid/view/View;"), &.{}) orelse return error.Java;
        self.perform = try env.method(try env.class("android/view/View"), "performHapticFeedback", "(I)Z");
        self.view = env.global(decor);
    }
};
