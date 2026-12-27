//! Desktop OpenGL 3.3 preview on the system GLFW window backend.
const std = @import("std");
pub const gl = @import("gl");
const sampling = @import("sampling.zig");

/// Normalized vertical position on the center line, scaled by the shorter axis.
pub const Sample = sampling.Sample;

const vertex_source =
    \\#version 330 core
    \\void main() {
    \\    vec2 xy = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);
    \\    gl_Position = vec4(xy * 2.0 - 1.0, 0.0, 1.0);
    \\}
;

fn compileShader(kind: gl.GLenum, source: [:0]const u8) !gl.GLuint {
    const shader = gl.glCreateShader(kind);
    if (shader == 0) return error.ShaderCreationFailed;
    errdefer gl.glDeleteShader(shader);
    const text: [*c]const u8 = source.ptr;
    gl.glShaderSource(shader, 1, &text, null);
    gl.glCompileShader(shader);
    var ok: gl.GLint = 0;
    gl.glGetShaderiv(shader, gl.GL_COMPILE_STATUS, &ok);
    if (ok == gl.GL_TRUE) return shader;

    var buf: [1024]u8 = undefined;
    var len: gl.GLsizei = 0;
    gl.glGetShaderInfoLog(shader, buf.len, &len, &buf);
    std.log.err("GLSL compilation failed\n{s}", .{buf[0..@intCast(len)]});
    return error.ShaderCompilationFailed;
}

pub fn linkProgram(vertex_source_text: [:0]const u8, fragment_source: [:0]const u8) !gl.GLuint {
    const vertex = try compileShader(gl.GL_VERTEX_SHADER, vertex_source_text);
    defer gl.glDeleteShader(vertex);
    const fragment = try compileShader(gl.GL_FRAGMENT_SHADER, fragment_source);
    defer gl.glDeleteShader(fragment);
    const program = gl.glCreateProgram();
    if (program == 0) return error.ProgramCreationFailed;
    errdefer gl.glDeleteProgram(program);
    gl.glAttachShader(program, vertex);
    gl.glAttachShader(program, fragment);
    gl.glLinkProgram(program);
    gl.glDetachShader(program, vertex);
    gl.glDetachShader(program, fragment);
    var ok: gl.GLint = 0;
    gl.glGetProgramiv(program, gl.GL_LINK_STATUS, &ok);
    if (ok == gl.GL_TRUE) return program;

    var buf: [1024]u8 = undefined;
    var len: gl.GLsizei = 0;
    gl.glGetProgramInfoLog(program, buf.len, &len, &buf);
    std.log.err("GLSL linking failed\n{s}", .{buf[0..@intCast(len)]});
    return error.ProgramLinkFailed;
}

fn verifyPixels(width: c_int, height: c_int, samples: []const Sample) !void {
    for (samples) |sample| {
        const y = sampling.pixelRow(width, height, sample.y);
        var pixel: [4]u8 = @splat(0);
        gl.glReadPixels(@divTrunc(width, 2), y, 1, 1, gl.GL_RGBA, gl.GL_UNSIGNED_BYTE, &pixel);
        if (gl.glGetError() != gl.GL_NO_ERROR) return error.ReadbackFailed;
        for (sample.rgb, pixel[0..3]) |expected, actual| {
            // Allow for framebuffer quantization and subpixel sample positions.
            if (@abs(@as(i16, expected) - actual) <= 4) continue;
            std.log.err("Row {d} expected RGB {any}, got {any}", .{ y, sample.rgb, pixel[0..3] });
            return error.UnexpectedPixel;
        }
    }
}

fn refresh(window: ?*gl.GLFWwindow) callconv(.c) void {
    const dirty: *bool = @ptrCast(gl.glfwGetWindowUserPointer(window) orelse return);
    dirty.* = true;
}

pub fn checkWindowError() !void {
    var message: [*c]const u8 = null;
    if (gl.glfwGetError(&message) == gl.GLFW_NO_ERROR) return;
    if (message != null) std.log.err("GLFW: {s}", .{message});
    return error.WindowSystemFailed;
}

pub fn preview(fragment_source: [:0]const u8, samples: ?[]const Sample) !void {
    if (gl.glfwInit() != gl.GLFW_TRUE) {
        try checkWindowError();
        return error.WindowInitFailed;
    }
    defer gl.glfwTerminate();
    gl.glfwWindowHint(gl.GLFW_CONTEXT_VERSION_MAJOR, 3);
    gl.glfwWindowHint(gl.GLFW_CONTEXT_VERSION_MINOR, 3);
    gl.glfwWindowHint(gl.GLFW_OPENGL_PROFILE, gl.GLFW_OPENGL_CORE_PROFILE);
    gl.glfwWindowHint(gl.GLFW_DEPTH_BITS, 0);
    gl.glfwWindowHint(gl.GLFW_STENCIL_BITS, 0);
    gl.glfwWindowHint(gl.GLFW_SAMPLES, 0);
    if (samples != null) gl.glfwWindowHint(gl.GLFW_VISIBLE, gl.GLFW_FALSE);

    var dirty = true;
    const window = gl.glfwCreateWindow(800, 500, "EzMinecraftLauncher - OpenGL", null, null) orelse {
        try checkWindowError();
        return error.WindowCreationFailed;
    };
    defer gl.glfwDestroyWindow(window);
    gl.glfwSetWindowUserPointer(window, &dirty);
    _ = gl.glfwSetWindowRefreshCallback(window, refresh);
    // A single glfwWaitEvents call can dispatch both the press and release.
    gl.glfwSetInputMode(window, gl.GLFW_STICKY_KEYS, gl.GLFW_TRUE);
    gl.glfwMakeContextCurrent(window);
    try checkWindowError();
    if (gl.glfwGetCurrentContext() != window) return error.NoCurrentContext;
    std.log.info("OpenGL {s} / {s}", .{ gl.glGetString(gl.GL_VERSION), gl.glGetString(gl.GL_RENDERER) });

    const program = try linkProgram(vertex_source, fragment_source);
    defer gl.glDeleteProgram(program);
    const viewport = gl.glGetUniformLocation(program, "viewport");
    if (viewport < 0) return error.MissingViewportUniform;
    gl.glUseProgram(program);
    defer gl.glUseProgram(0);
    var vao: gl.GLuint = 0;
    gl.glGenVertexArrays(1, &vao);
    defer gl.glDeleteVertexArrays(1, &vao);
    gl.glBindVertexArray(vao);

    var last_width: c_int = 0;
    var last_height: c_int = 0;
    while (gl.glfwWindowShouldClose(window) == gl.GLFW_FALSE) {
        var width: c_int = 0;
        var height: c_int = 0;
        gl.glfwGetFramebufferSize(window, &width, &height);
        try checkWindowError();
        if (width > 0 and height > 0 and (dirty or width != last_width or height != last_height)) {
            dirty = false;
            last_width = width;
            last_height = height;
            gl.glViewport(0, 0, width, height);
            gl.glUniform2f(viewport, @floatFromInt(width), @floatFromInt(height));
            gl.glDrawArrays(gl.GL_TRIANGLES, 0, 3);
            if (gl.glGetError() != gl.GL_NO_ERROR) return error.DrawFailed;
            if (samples) |points| try verifyPixels(width, height, points);
            gl.glfwSwapBuffers(window);
            try checkWindowError();
            if (samples) |points| {
                std.log.info("Verified {d} pixels in the {d}x{d} framebuffer", .{ points.len, width, height });
                return;
            }
        } else if (samples != null) return error.NoFramebuffer;
        gl.glfwWaitEvents();
        try checkWindowError();
        if (gl.glfwGetKey(window, gl.GLFW_KEY_ESCAPE) == gl.GLFW_PRESS) break;
    }
}

pub const draw = @import("draw.zig");
pub const host = @import("window.zig");

test {
    _ = sampling;
    _ = host;
}
