// SPDX-FileCopyrightText: © 2026 Vladyslav Khardel
// SPDX-License-Identifier: 0BSD

const std = @import("std");
const wayland = @import("wayland");
const xkb = @import("xkbcommon");
const event_codes = @import("event-codes");
const river = wayland.client.river;
const wl = wayland.client.wl;
const fatal = std.process.fatal;

const Output = struct {
    obj: *river.OutputV1,
    removed: bool = false,
    link: wl.list.Link,

    // OutputV1其实还有很多字段我没有注意到
    // 其实他早就维护了每个物理显示器在合成显示屏中的位置
    // 和每个物理显示器的实际窗口大小
    x: i32 = 0,
    y: i32 = 0,

    width: i32 = 0,
    height: i32 = 0,

    fn create(river_output: *river.OutputV1) void {
        const output = wm.gpa.create(Output) catch fatal("Out of memory.", .{});
        output.* = .{ .obj = river_output, .link = undefined };
        output.obj.setListener(*Output, Output.listener, output);
        wm.outputs.append(output);
    }

    fn maybeDestroy(output: *Output) void {
        if (!output.removed) return;

        if (wm.selected_output == output) {
            wm.selected_output = null;
        }
        output.obj.destroy();
        output.link.remove();
        wm.gpa.destroy(output);
    }

    fn listener(_: *river.OutputV1, event: river.OutputV1.Event, output: *Output) void {
        switch (event) {
            .removed => output.removed = true,
            .position => |args| {
                output.x = args.x;
                output.y = args.y;
            },
            .dimensions => |args| {
                output.width = args.width;
                output.height = args.height;
            },
            else => {},
        }
    }
};

const Window = struct {
    obj: *river.WindowV1,
    node: *river.NodeV1,
    link: wl.list.Link,

    new: bool = true,
    closed: bool = false,

    x: i32 = 0,
    y: i32 = 0,
    width: i32,
    height: i32,

    pointer_request: union(enum) {
        move: struct { seat: *Seat },
        resize: struct { seat: *Seat, edges: river.WindowV1.Edges },
        none,
    } = .none,

    fn listener(_: *river.WindowV1, event: river.WindowV1.Event, window: *Window) void {
        switch (event) {
            .closed => window.closed = true,
            .dimensions => |args| {
                window.width = args.width;
                window.height = args.height;
            },
            .pointer_move_requested => |args| if (args.seat) |seat| {
                window.pointer_request = .{ .move = .{
                    .seat = @ptrCast(@alignCast(seat.getUserData())),
                } };
            },
            .pointer_resize_requested => |args| if (args.seat) |seat| {
                window.pointer_request = .{ .resize = .{
                    .seat = @ptrCast(@alignCast(seat.getUserData())),
                    .edges = args.edges,
                } };
            },
            else => {},
        }
    }

    fn create(river_window: *river.WindowV1) void {
        const window = wm.gpa.create(Window) catch fatal("Out of memory.", .{});
        window.* = .{
            .obj = river_window,
            .node = river_window.getNode() catch fatal("Unable to obtain Window's Node.", .{}),
            .link = undefined,
            // the window will not be displayed until the first dimensions event is received,
            // so width and height are guaranteed to be initialized before used.
            .width = undefined,
            .height = undefined,
        };
        window.obj.setListener(*Window, listener, window);
        wm.windows.append(window);
    }

    fn maybeDestroy(window: *Window) void {
        if (!window.closed) return;

        var iter = wm.seats.iterator(.forward);
        while (iter.next()) |seat| {
            if (seat.focused == window) {
                seat.focused = null;
            }
            switch (seat.op) {
                .none => {},
                inline .move, .resize => |args| {
                    if (args.window == window) {
                        seat.obj.opEnd();
                        seat.op = .none;
                    }
                },
            }
        }

        window.obj.destroy();
        window.link.remove();
        wm.gpa.destroy(window);
    }

    fn setPosition(window: *Window, x: i32, y: i32) void {
        window.node.setPosition(x, y);
        window.x = x;
        window.y = y;
    }

    fn manage(window: *Window, selected_output: ?*Output) void {
        if (window.new) {
            const output = selected_output orelse return;
            window.new = false;
            // 针对setPosition这个函数进行修改
            window.setPosition(output.x, output.y);
            // 自行决定的话反而不需要去管他会不会确定好平铺满
            // 他自己会铺满的
            window.obj.proposeDimensions(output.width, output.height);
        }

        switch (window.pointer_request) {
            .none => {},
            .move => |args| args.seat.pointerMove(window),
            .resize => |args| args.seat.pointerResize(window, args.edges),
        }
        window.pointer_request = .none;
    }
};

const Action = enum {
    none,
    spawn_foot,
    close,
    focus_next,
    switch_output,
    move,
    resize,
    exit,
};

const XkbBinding = struct {
    obj: *river.XkbBindingV1,
    seat: *Seat,
    action: Action = .none,
    link: wl.list.Link,

    fn listener(_: *river.XkbBindingV1, event: river.XkbBindingV1.Event, binding: *XkbBinding) void {
        switch (event) {
            .pressed => binding.seat.pending_action = binding.action,
            else => {},
        }
    }

    fn create(seat: *Seat, mods: river.SeatV1.Modifiers, keysym: xkb.Keysym, action: Action) void {
        const binding = wm.gpa.create(XkbBinding) catch fatal("Out of memory.", .{});
        const obj = wm.xkb_bindings.getXkbBinding(seat.obj, @backingInt(keysym), mods) catch fatal("Out of memory.", .{});
        binding.* = .{
            .obj = obj,
            .seat = seat,
            .action = action,
            .link = undefined,
        };
        seat.xkb_bindings.append(binding);

        binding.obj.setListener(*XkbBinding, listener, binding);
        binding.obj.enable();
    }

    fn destroy(binding: *XkbBinding) void {
        binding.obj.destroy();
        binding.link.remove();
        wm.gpa.destroy(binding);
    }
};

const PointerBinding = struct {
    obj: *river.PointerBindingV1,
    seat: *Seat,
    action: Action = .none,
    link: wl.list.Link,

    fn listener(_: *river.PointerBindingV1, event: river.PointerBindingV1.Event, binding: *PointerBinding) void {
        switch (event) {
            .pressed => binding.seat.pending_action = binding.action,
            else => {},
        }
    }

    fn create(seat: *Seat, mods: river.SeatV1.Modifiers, button: u32, action: Action) void {
        const binding = wm.gpa.create(PointerBinding) catch fatal("Out of memory.", .{});
        const obj = seat.obj.getPointerBinding(button, mods) catch fatal("Out of memory.", .{});
        binding.* = .{
            .obj = obj,
            .seat = seat,
            .action = action,
            .link = undefined,
        };
        seat.pointer_bindings.append(binding);

        binding.obj.setListener(*PointerBinding, listener, binding);
        binding.obj.enable();
    }

    fn destroy(binding: *PointerBinding) void {
        binding.obj.destroy();
        binding.link.remove();
        wm.gpa.destroy(binding);
    }
};

const SeatOp = union(enum) {
    none,
    move: struct {
        window: *Window,
        start_x: i32,
        start_y: i32,
    },
    resize: struct {
        window: *Window,
        start_x: i32,
        start_y: i32,
        start_width: i32,
        start_height: i32,
        edges: river.WindowV1.Edges = .{},
    },
};

const Seat = struct {
    obj: *river.SeatV1,
    new: bool = true,
    removed: bool = false,
    link: wl.list.Link,

    focused: ?*Window = null,
    hovered: ?*Window = null,
    interacted: ?*Window = null,

    xkb_bindings: wl.list.Head(XkbBinding, .link),
    pointer_bindings: wl.list.Head(PointerBinding, .link),
    pending_action: Action = .none,

    op: SeatOp = .none,
    op_dx: i32 = 0,
    op_dy: i32 = 0,
    op_release: bool = false,

    fn listener(_: *river.SeatV1, event: river.SeatV1.Event, seat: *Seat) void {
        switch (event) {
            .removed => seat.removed = true,
            .pointer_enter => |args| seat.hovered = if (args.window) |w|
                @ptrCast(@alignCast(w.getUserData()))
            else
                null,
            .pointer_leave => seat.hovered = null,
            .window_interaction => |args| seat.interacted = if (args.window) |w|
                @ptrCast(@alignCast(w.getUserData()))
            else
                null,
            .op_delta => |args| {
                seat.op_dx = args.dx;
                seat.op_dy = args.dy;
            },
            .op_release => seat.op_release = true,
            else => {},
        }
    }

    fn create(river_seat: *river.SeatV1) void {
        const seat = wm.gpa.create(Seat) catch fatal("Out of memory.", .{});
        seat.* = .{
            .obj = river_seat,
            .link = undefined,
            .xkb_bindings = undefined,
            .pointer_bindings = undefined,
        };
        seat.xkb_bindings.init();
        seat.pointer_bindings.init();
        seat.obj.setListener(*Seat, listener, seat);
        wm.seats.append(seat);
    }

    fn maybeDestroy(seat: *Seat) void {
        if (!seat.removed) return;
        while (seat.xkb_bindings.first()) |binding| binding.destroy();
        while (seat.pointer_bindings.first()) |binding| binding.destroy();
        seat.obj.destroy();
        seat.link.remove();
        wm.gpa.destroy(seat);
    }

    fn focus(seat: *Seat, window: ?*Window) void {
        const target = window orelse wm.windows.last();

        if (seat.focused == target) return;

        if (target) |w| {
            seat.obj.focusWindow(w.obj);
            w.node.placeTop();
            w.link.remove();
            wm.windows.append(w);
        } else {
            seat.obj.clearFocus();
        }

        seat.focused = target;
    }

    fn pointerMove(seat: *Seat, window: *Window) void {
        seat.focus(window);
        seat.obj.opStartPointer();
        seat.op = .{ .move = .{
            .window = window,
            .start_x = window.x,
            .start_y = window.y,
        } };
        seat.op_dx = 0;
        seat.op_dy = 0;
    }

    fn pointerResize(seat: *Seat, window: *Window, edges: river.WindowV1.Edges) void {
        seat.focus(window);
        window.obj.informResizeStart();
        seat.obj.opStartPointer();
        seat.op = .{ .resize = .{
            .window = window,
            .start_x = window.x,
            .start_y = window.y,
            .start_width = window.width,
            .start_height = window.height,
            .edges = edges,
        } };
        seat.op_dx = 0;
        seat.op_dy = 0;
    }

    fn handleAction(seat: *Seat, action: Action) void {
        switch (action) {
            .none => {},
            .spawn_foot => _ = std.process.spawn(wm.io, .{ .argv = &.{"kitty"} }) catch return,
            .close => if (seat.focused) |window| window.obj.close(),
            .focus_next => seat.focus(wm.windows.first()),
            .switch_output => wm.switchOutput(),
            .move => if (seat.op == .none) if (seat.hovered) |w| seat.pointerMove(w),
            .resize => if (seat.op == .none) if (seat.hovered) |w| seat.pointerResize(w, .{
                .top = false,
                .left = false,
                .right = true,
                .bottom = true,
            }),
            .exit => wm.obj.exitSession(),
        }
    }

    fn manage(seat: *Seat) void {
        if (seat.new) {
            seat.new = false;
            const super: river.SeatV1.Modifiers = .{ .mod4 = true };
            const alt: river.SeatV1.Modifiers = .{ .mod1 = true };
            _ = alt;
            XkbBinding.create(seat, super, .Return, .spawn_foot);
            XkbBinding.create(seat, super, .q, .close);
            XkbBinding.create(seat, super, .n, .focus_next);
            XkbBinding.create(seat, super, .comma, .switch_output);
            XkbBinding.create(seat, super, .Escape, .exit);
            PointerBinding.create(seat, super, event_codes.BTN_LEFT, .move);
            PointerBinding.create(seat, super, event_codes.BTN_RIGHT, .resize);
        }

        seat.focus(seat.interacted);
        seat.interacted = null;
        seat.handleAction(seat.pending_action);
        seat.pending_action = .none;

        switch (seat.op) {
            .none => {},
            .move => if (seat.op_release) {
                seat.obj.opEnd();
                seat.op = .none;
            },
            .resize => |args| {
                const window = args.window;
                if (seat.op_release) {
                    window.obj.informResizeEnd();
                    seat.obj.opEnd();
                    seat.op = .none;
                } else {
                    var width = args.start_width;
                    var height = args.start_height;
                    if (args.edges.left) width -= seat.op_dx;
                    if (args.edges.right) width += seat.op_dx;
                    if (args.edges.top) height -= seat.op_dy;
                    if (args.edges.bottom) height += seat.op_dy;
                    window.obj.proposeDimensions(@max(1, width), @max(1, height));
                }
            },
        }

        seat.op_release = false;
    }

    fn render(seat: *Seat) void {
        switch (seat.op) {
            .none => {},
            .move => |args| args.window.setPosition(
                args.start_x + seat.op_dx,
                args.start_y + seat.op_dy,
            ),
            .resize => |args| {
                const window = args.window;
                var x = args.start_x;
                var y = args.start_y;
                if (args.edges.left) x += args.start_width - window.width;
                if (args.edges.top) y += args.start_height - window.height;
                window.setPosition(x, y);
            },
        }
    }
};

const WindowManager = struct {
    gpa: std.mem.Allocator,
    io: std.Io,

    obj: *river.WindowManagerV1,
    xkb_bindings: *river.XkbBindingsV1,

    outputs: wl.list.Head(Output, .link),
    windows: wl.list.Head(Window, .link),
    seats: wl.list.Head(Seat, .link),

    selected_output: ?*Output = null,
    fn manageStart(window_manager: *WindowManager) void {
        var windows_iter = window_manager.windows.iterator(.forward);
        var outputs_iter = window_manager.outputs.iterator(.forward);
        var seats_iter = window_manager.seats.iterator(.forward);
        while (windows_iter.next()) |window| window.maybeDestroy();
        while (outputs_iter.next()) |output| output.maybeDestroy();
        while (seats_iter.next()) |seat| seat.maybeDestroy();
        if (window_manager.selected_output == null) {
            window_manager.selected_output = window_manager.outputs.first();
        }
        seats_iter = window_manager.seats.iterator(.forward);
        windows_iter = window_manager.windows.iterator(.forward);
        while (seats_iter.next()) |seat| seat.manage();
        while (windows_iter.next()) |window| window.manage(window_manager.selected_output);

        window_manager.obj.manageFinish();
    }

    fn renderStart(window_manager: *WindowManager) void {
        var seats_iter = window_manager.seats.iterator(.forward);
        while (seats_iter.next()) |seat| seat.render();
        window_manager.obj.renderFinish();
    }

    fn listener(_: *river.WindowManagerV1, event: river.WindowManagerV1.Event, _: ?*anyopaque) void {
        switch (event) {
            .unavailable => fatal("Another window manager is already running.", .{}),
            .finished => std.process.exit(0),
            .manage_start => wm.manageStart(),
            .render_start => wm.renderStart(),
            .window => |ev| Window.create(ev.id),
            .output => |ev| Output.create(ev.id),
            .seat => |ev| Seat.create(ev.id),
            else => {},
        }
    }

    fn switchOutput(self: *WindowManager) void {
        var iter = self.outputs.iterator(.forward);
        while (iter.next()) |output| {
            if (output == self.selected_output) {
                // 如果说seat现在focus的显示器跟迭代器的值一样那就切
                // 如果下一个是空的话就回第一个
                self.selected_output = iter.next() orelse wm.outputs.first();
                return;
            }
        }

        self.selected_output = wm.outputs.first();
    }
};

const Globals = struct {
    river_window_manager_v1: ?*river.WindowManagerV1 = null,
    river_xkb_bindings_v1: ?*river.XkbBindingsV1 = null,
};

fn registryListener(
    registry: *wl.Registry,
    event: wl.Registry.Event,
    globals: *Globals,
) void {
    switch (event) {
        .global => |ev| {
            if (std.mem.orderZ(u8, river.WindowManagerV1.interface.name, ev.interface) == .eq) {
                if (ev.version < 4) fatal("Expected river wm version to be a least 4.", .{});
                const river_wm = registry.bind(ev.name, river.WindowManagerV1, 4) catch
                    fatal("Out of memory.", .{});
                globals.river_window_manager_v1 = river_wm;
                river_wm.setListener(?*anyopaque, WindowManager.listener, null);
            } else if (std.mem.orderZ(u8, river.XkbBindingsV1.interface.name, ev.interface) == .eq) {
                globals.river_xkb_bindings_v1 = registry.bind(ev.name, river.XkbBindingsV1, 3) catch
                    fatal("Out of memory.", .{});
            }
        },
        else => {},
    }
}

var wm: WindowManager = undefined;

pub fn main(init: std.process.Init) !void {
    const display = try wl.Display.connect(null);
    defer display.disconnect();

    var globals: Globals = .{};
    const registry = try display.getRegistry();
    registry.setListener(*Globals, registryListener, &globals);

    if (display.roundtrip() != .SUCCESS) fatal("Roundtrip failed.", .{});

    wm = .{
        .gpa = init.gpa,
        .io = init.io,

        .obj = globals.river_window_manager_v1 orelse
            fatal("river_window_manager_v1 not supported by the Wayland server.", .{}),
        .xkb_bindings = globals.river_xkb_bindings_v1 orelse
            fatal("river_xkb_bindings_v1 not supported by the Wayland server.", .{}),

        .seats = undefined,
        .outputs = undefined,
        .windows = undefined,
    };
    wm.seats.init();
    wm.outputs.init();
    wm.windows.init();

    while (true) {
        if (display.dispatch() != .SUCCESS) {
            fatal("Dispatch failed.", .{});
        }
    }
}
