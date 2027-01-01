//! Instanced GLES raster execution over admitted pixel rectangles.
const std = @import("std");
const render = @import("wattle_render");
const gl = @import("gles_abi");
const result = @import("result.zig");
const device = @import("device.zig");
const target = @import("target.zig");
const Error = result.Error;

const command = @import("commands.zig");
const Instance = command.Instance;

/// Exact existing target load semantics.
pub const Load = union(enum) {
    clear: render.Rgb,
    preserve,
};

/// Fixed shader/vertex state and reusable device buffers for one context.
pub const Pipeline = struct {
    program: gl.GLuint = 0,
    vao: gl.GLuint = 0,
    instances: gl.GLuint = 0,
    coordinates: gl.GLuint = 0,
    target_size: gl.GLint = -1,
    instance_bytes: usize = 0,
    coordinate_rows: usize = 0,
    schedule: ?command.Schedule = null,

    /// Build the exact shader for the admitted destination-read capability.
    pub fn init(owner: *const device.Device, allocator: std.mem.Allocator, extent: render.Extent, max_commands: u32) Error!Pipeline {
        var self: Pipeline = .{};
        errdefer self.deinit(allocator);
        if (owner.destination_read == .texture_barrier) {
            self.schedule = try command.Schedule.init(allocator, extent, max_commands);
        }
        self.program = try link(owner.destination_read);
        gl.glUseProgram(self.program);
        try bindUniform(self.program, "source_texture", 0);
        try bindUniform(self.program, "coordinates", 1);
        if (owner.destination_read == .texture_barrier)
            try bindUniform(self.program, "previous_image", 2);
        self.target_size = gl.glGetUniformLocation(self.program, "target_size");
        if (self.target_size < 0) return error.ShaderFailure;
        gl.glGenVertexArrays(1, &self.vao);
        gl.glBindVertexArray(self.vao);
        gl.glGenBuffers(1, &self.instances);
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, self.instances);
        // One bounded upload allocation per renderer avoids per-frame driver storage growth.
        self.instance_bytes = @as(usize, max_commands) * @sizeOf(Instance);
        gl.glBufferData(gl.GL_ARRAY_BUFFER, @intCast(self.instance_bytes), null, gl.GL_STREAM_DRAW);
        for (0..3) |index| {
            gl.glEnableVertexAttribArray(@intCast(index));
            gl.glVertexAttribDivisor(@intCast(index), 1);
        }
        gl.glGenTextures(1, &self.coordinates);
        gl.glActiveTexture(gl.GL_TEXTURE1);
        gl.glBindTexture(gl.GL_TEXTURE_2D, self.coordinates);
        target.textureParameters();
        gl.glActiveTexture(gl.GL_TEXTURE0);
        gl.glDisable(gl.GL_DITHER);
        gl.glDisable(gl.GL_BLEND);
        gl.glDisable(gl.GL_DEPTH_TEST);
        gl.glDisable(gl.GL_SCISSOR_TEST);
        try result.check();
        if (self.vao == 0 or self.instances == 0 or self.coordinates == 0) return error.GlesFailure;
        return self;
    }

    /// Retire owned GL objects in their exact current context.
    pub fn deinit(self: *Pipeline, allocator: std.mem.Allocator) void {
        if (self.schedule) |schedule| schedule.deinit(allocator);
        if (self.instances != 0) gl.glDeleteBuffers(1, &self.instances);
        if (self.coordinates != 0) gl.glDeleteTextures(1, &self.coordinates);
        if (self.vao != 0) gl.glDeleteVertexArrays(1, &self.vao);
        if (self.program != 0) gl.glDeleteProgram(self.program);
    }

    /// Record one admitted ordered frame directly into its DMA-BUF view.
    /// The caller owns completion of the resulting command stream.
    pub fn draw(self: *Pipeline, owner: *const device.Device, image: *const target.Image, load: Load, instances: []Instance, coordinates: []const u32) Error!void {
        const size = image.info.extent;
        gl.glBindFramebuffer(gl.GL_FRAMEBUFFER, image.view.framebuffer);
        gl.glViewport(0, 0, @intCast(size.width), @intCast(size.height));
        if (load == .clear) {
            const color = load.clear;
            gl.glClearColor(@as(f32, @floatFromInt(color.red)) / 255, @as(f32, @floatFromInt(color.green)) / 255, @as(f32, @floatFromInt(color.blue)) / 255, 1);
            gl.glClear(gl.GL_COLOR_BUFFER_BIT);
        }
        if (instances.len == 0) return result.check();
        const orders = if (self.schedule) |*schedule| schedule.arrange(instances, size) else &.{};
        try self.upload(instances, coordinates);
        gl.glUseProgram(self.program);
        gl.glUniform2f(self.target_size, @floatFromInt(size.width), @floatFromInt(size.height));
        gl.glBindVertexArray(self.vao);
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, self.instances);
        if (owner.destination_read == .texture_barrier) {
            gl.glActiveTexture(gl.GL_TEXTURE2);
            gl.glBindTexture(gl.GL_TEXTURE_2D, image.view.texture);
            gl.glActiveTexture(gl.GL_TEXTURE0);
            var first: usize = 0;
            while (first < instances.len) {
                std.debug.assert(orders.len == instances.len);
                var last = first + 1;
                while (last < instances.len and orders[last].layer == orders[first].layer) : (last += 1) {}
                std.debug.assert(last > first);
                owner.barrier.?();
                record(instances, first, last);
                first = last;
            }
        } else {
            record(instances, 0, instances.len);
        }
        try result.check();
    }

    fn upload(self: *Pipeline, instances: []const Instance, coordinates: []const u32) Error!void {
        std.debug.assert(coordinates.len % 1024 == 0);
        if (coordinates.len != 0) {
            const rows = coordinates.len / 1024;
            gl.glActiveTexture(gl.GL_TEXTURE1);
            gl.glBindTexture(gl.GL_TEXTURE_2D, self.coordinates);
            if (rows > self.coordinate_rows) {
                gl.glTexImage2D(gl.GL_TEXTURE_2D, 0, gl.GL_R32UI, 1024, @intCast(rows), 0, gl.GL_RED_INTEGER, gl.GL_UNSIGNED_INT, null);
                try result.check();
                self.coordinate_rows = rows;
            }
            gl.glTexSubImage2D(gl.GL_TEXTURE_2D, 0, 0, 0, 1024, @intCast(rows), gl.GL_RED_INTEGER, gl.GL_UNSIGNED_INT, coordinates.ptr);
        }
        gl.glActiveTexture(gl.GL_TEXTURE0);
        gl.glBindBuffer(gl.GL_ARRAY_BUFFER, self.instances);
        const bytes = instances.len * @sizeOf(Instance);
        std.debug.assert(bytes <= self.instance_bytes);
        gl.glBufferSubData(gl.GL_ARRAY_BUFFER, 0, @intCast(bytes), instances.ptr);
        try result.check();
    }
};

fn record(instances: []const Instance, first: usize, last: usize) void {
    std.debug.assert(first < last and last <= instances.len);
    var index = first;
    while (index < last) {
        const name = instances[index].texture;
        var end = index + 1;
        while (end < last and instances[end].texture == name) : (end += 1) {}
        if (name != 0) gl.glBindTexture(gl.GL_TEXTURE_2D, name);
        const start = index * @sizeOf(Instance);
        // zig-audit: acknowledge ptr_from_int
        // reason: GL interprets the address as a byte offset into the admitted bound buffer.
        gl.glVertexAttribIPointer(0, 4, gl.GL_INT, @sizeOf(Instance), @ptrFromInt(start + @offsetOf(Instance, "visible")));
        // zig-audit: acknowledge ptr_from_int
        // reason: GL reads the exact typed command field offset in the bound buffer.
        gl.glVertexAttribIPointer(1, 4, gl.GL_INT, @sizeOf(Instance), @ptrFromInt(start + @offsetOf(Instance, "crop")));
        // zig-audit: acknowledge ptr_from_int
        // reason: GL reads the exact typed command field offset in the bound buffer.
        gl.glVertexAttribIPointer(2, 4, gl.GL_UNSIGNED_INT, @sizeOf(Instance), @ptrFromInt(start + @offsetOf(Instance, "metadata")));
        gl.glDrawArraysInstanced(gl.GL_TRIANGLE_STRIP, 0, 4, @intCast(end - index));
        index = end;
    }
}

fn bindUniform(program: gl.GLuint, name: [:0]const u8, unit: gl.GLint) Error!void {
    const location = gl.glGetUniformLocation(program, name);
    if (location < 0) return error.ShaderFailure;
    gl.glUniform1i(location, unit);
}

fn compile(kind: gl.GLenum, sources: []const []const u8) Error!gl.GLuint {
    std.debug.assert(sources.len > 0 and sources.len <= 5);
    const shader = gl.glCreateShader(kind);
    if (shader == 0) return error.ShaderFailure;
    errdefer gl.glDeleteShader(shader);
    var pointers: [5][*c]const gl.GLchar = undefined;
    var lengths: [5]gl.GLint = undefined;
    for (sources, 0..) |source, index| {
        pointers[index] = source.ptr;
        lengths[index] = @intCast(source.len);
    }
    gl.glShaderSource(shader, @intCast(sources.len), &pointers, &lengths);
    gl.glCompileShader(shader);
    var status: gl.GLint = 0;
    gl.glGetShaderiv(shader, gl.GL_COMPILE_STATUS, &status);
    if (status != gl.GL_TRUE) {
        var log: [4096]u8 = undefined;
        var written: gl.GLsizei = 0;
        gl.glGetShaderInfoLog(shader, log.len, &written, &log);
        if (written > 0 and written <= log.len) std.log.err("GLES shader: {s}", .{log[0..@intCast(written)]});
        return error.ShaderFailure;
    }
    return shader;
}

fn link(read: device.DestinationRead) Error!gl.GLuint {
    const vertex = try compile(gl.GL_VERTEX_SHADER, &.{@embedFile("draw.vert")});
    defer gl.glDeleteShader(vertex);
    const header = switch (read) {
        .texture_barrier => "#version 310 es\n",
        .framebuffer_fetch => "#version 310 es\n#extension GL_EXT_shader_framebuffer_fetch : require\n#define WATTLE_FETCH 1\n",
    };
    const precision = "precision highp float;\nprecision highp int;\nprecision highp sampler2D;\nprecision highp usampler2D;\n";
    const fragment = try compile(gl.GL_FRAGMENT_SHADER, &.{ header, precision, @embedFile("composite.glsl"), @embedFile("rounded.glsl"), @embedFile("draw.frag") });
    defer gl.glDeleteShader(fragment);
    const program = gl.glCreateProgram();
    if (program == 0) return error.ShaderFailure;
    errdefer gl.glDeleteProgram(program);
    gl.glAttachShader(program, vertex);
    gl.glAttachShader(program, fragment);
    gl.glLinkProgram(program);
    var status: gl.GLint = 0;
    gl.glGetProgramiv(program, gl.GL_LINK_STATUS, &status);
    if (status != gl.GL_TRUE) {
        var log: [4096]u8 = undefined;
        var written: gl.GLsizei = 0;
        gl.glGetProgramInfoLog(program, log.len, &written, &log);
        if (written > 0 and written <= log.len) std.log.err("GLES program: {s}", .{log[0..@intCast(written)]});
        return error.ShaderFailure;
    }
    // The linked executable owns its program state. Detach before the
    // deferred deletion so neither shader remains resident until teardown.
    gl.glDetachShader(program, vertex);
    gl.glDetachShader(program, fragment);
    return program;
}
