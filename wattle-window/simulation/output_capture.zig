//! Private compositor witness: one explicitly named output, two real copies.
const std = @import("std");
const linux = std.os.linux;
const native = @import("zig-cpu");
const Display = native.Window.Display;

fn drive(d: *Display, deadline: u64) !void {
    switch (try d.flushSome()) {
        .idle, .blocked, .interrupted, .transferred => {},
    }
    var interest = try d.interest();
    var pending = true;
    defer if (pending) d.cancel(interest) catch |err| std.log.err("capture witness lease: {t}", .{err});
    var fds = [_]linux.pollfd{interest.poll};
    switch (try native.wait.until(&fds, deadline)) {
        .timeout => return error.CaptureWitnessTimedOut,
        .interrupted => return,
        .ready => {},
    }
    interest.poll.revents = fds[0].revents;
    pending = false;
    try d.advance(interest);
}

/// Print two ordered captures, with the caller controlling the repaint between them.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.ExpectedOutputAndCursorMode;
    const embedded = if (std.mem.eql(u8, args[2], "embedded")) true else if (std.mem.eql(u8, args[2], "hidden")) false else return error.ExpectedOutputAndCursorMode;
    var domain = native.Domain.init(1);
    defer domain.deinit() catch |err| std.log.err("capture witness domain: {t}", .{err});
    const display = try Display.open(init.gpa, &domain, init.environ_map, .{
        .surfaces = 1,
        .buffers_per_surface = 1,
        .max_side = 4096,
        .max_buffer_bytes = 40 * 1024 * 1024,
        .mapped_bytes = 40 * 1024 * 1024,
        .output_capture = true,
    });
    defer display.destroy() catch |err| std.log.err("capture witness display: {t}", .{err});
    var deadline = (try native.wait.nowNs()) + 4 * std.time.ns_per_s;
    while (!display.ready()) try drive(display, deadline);
    var output: ?native.Window.OutputId = null;
    for (display.outputSnapshot()) |slot| if (slot) |info| {
        if (std.mem.eql(u8, info.name, args[1])) {
            if (output != null) return error.AmbiguousOutput;
            output = info.id;
        }
    };
    try display.beginCapture(output orelse return error.OutputNotFound, embedded);
    while (display.captureStatus() == .constraints) try drive(display, deadline);
    const out = std.Io.File.stdout();
    for (0..2) |index| {
        if (index != 0) {
            var gate: [1]u8 = undefined;
            if (try std.Io.File.stdin().readStreaming(init.io, &.{&gate}) != 1) return error.RepaintGateClosed;
        }
        try display.requestCapture();
        if (display.capturedPixels() != null) return error.PartialCaptureVisible;
        deadline = (try native.wait.nowNs()) + 4 * std.time.ns_per_s;
        while (display.captureStatus() == .copying) try drive(display, deadline);
        const frame = display.capturedPixels() orelse return error.CaptureNotReady;
        const packed_rgb = frame.format == .bgr888;
        const pixel_bytes: usize = if (packed_rgb) 3 else 4;
        const sample_offset = (frame.extent.height / 2) * frame.stride + (frame.extent.width / 2) * pixel_bytes;
        const pixel = frame.bytes[sample_offset..][0..3];
        const sample = if (packed_rgb) [3]u8{ pixel[2], pixel[1], pixel[0] } else pixel.*;

        var status: [200]u8 = undefined;
        const json = try std.fmt.bufPrint(&status, "{{\"width\":{d},\"height\":{d},\"pts\":{d},\"bgr\":[{d},{d},{d}]}}\n", .{ frame.extent.width, frame.extent.height, frame.presentation_ns, sample[0], sample[1], sample[2] });
        try out.writeStreamingAll(init.io, json);
    }
    // Withdraw a queued next frame and fence the destruction on the real
    // compositor. A stale ready event must not bring the capture back.
    try display.requestCapture();
    try display.endCapture();
    const sync = display.syncs;
    try display.barrier();
    deadline = (try native.wait.nowNs()) + 4 * std.time.ns_per_s;
    while (display.syncs == sync) try drive(display, deadline);
    if (display.captureStatus() != .idle or display.capturedPixels() != null) return error.RetiredCaptureVisible;
}
