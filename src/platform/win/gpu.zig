//! D3D11 immediate-context submission. The UI thread owns the queue and all views.
const std = @import("std");
const c = @import("win32.zig").c;
const shaders = @import("shaders");
const types = @import("paint_types.zig");
const Rect = types.Rect;
const Color = types.Color;

pub const Float4 = [4]f32;
pub const identity: Float4 = .{ 1, 0, 0, 0 };
pub const max_corners = 15; // Matches the CornerClip array in ui.hlsl.

/// One per-instance TEXCOORD for each float4, in ui.hlsl declaration order.
pub const Quad = extern struct {
    box: Float4,
    shape: Float4 = .{ 0, 0, 0, 1 },
    top: Float4,
    bottom: Float4 = @splat(0),
    bounds: Float4,
    rotation: Float4 = identity,
    uv: Float4 = .{ 0, 0, 1, 1 },
};
comptime {
    std.debug.assert(@sizeOf(Quad) == 112);
    std.debug.assert(@offsetOf(Quad, "uv") == 96);
}

pub const Kind = enum { geometry, texture, glyph };
pub const Source = struct {
    kind: Kind = .geometry,
    view: ?*c.ID3D11ShaderResourceView = null,
};
const Run = struct { source: Source, start: u32, count: u32 };
const CornerClip = extern struct {
    count: u32 = 0,
    padding: [3]u32 = @splat(0),
    corners: [max_corners]Float4 = @splat(@splat(0)),
};
comptime {
    std.debug.assert(@offsetOf(CornerClip, "corners") == 16);
    std.debug.assert(@sizeOf(CornerClip) == 256);
}
const capacity = 512;
const Stream = struct {
    instances: [capacity]Quad = undefined,
    runs: [capacity]Run = undefined,
    count: u32 = 0,
    run_count: u32 = 0,
    clip: CornerClip = .{},
    clip_dirty: bool = true,
};

pub const Texture = struct {
    image: *c.ID3D11Texture2D,
    view: *c.ID3D11ShaderResourceView,
};

pub const Target = struct {
    view: *c.ID3D11RenderTargetView,
    rect: Rect,
};

pub const Pipeline = struct {
    device: *c.ID3D11Device,
    context: *c.ID3D11DeviceContext,
    vs: *c.ID3D11VertexShader,
    ps: [3]*c.ID3D11PixelShader,
    layout: *c.ID3D11InputLayout,
    blend: *c.ID3D11BlendState,
    sampler: *c.ID3D11SamplerState,
    constants: *c.ID3D11Buffer,
    corner_constants: *c.ID3D11Buffer,
    instances: *c.ID3D11Buffer,
    stream: *Stream,
};

pub fn release(ptr: anytype) void {
    _ = ptr.lpVtbl[0].Release.?(ptr);
}

pub fn check(hr: c.HRESULT) !void {
    if (hr >= 0) return;
    return switch (@as(u32, @bitCast(hr))) {
        0x887A0005, 0x887A0006, 0x887A0007, 0x887A0020 => error.DeviceLost,
        0x8007000e => error.OutOfMemory,
        else => {
            std.log.err("D3D11 HRESULT=0x{x}", .{@as(u32, @bitCast(hr))});
            return error.GraphicsCallFailed;
        },
    };
}

test "shader programs are deployable DXBC, not runtime shader sources" {
    inline for (.{ shaders.vertex, shaders.geometry, shaders.texture, shaders.glyph }) |program| {
        try std.testing.expectEqualStrings("DXBC", program[0..4]);
    }
}

test "only adjacent commands with identical state coalesce" {
    var stream = Stream{};
    const q = Quad{ .box = .{ 0, 0, 8, 8 }, .bounds = .{ 0, 0, 8, 8 }, .top = @splat(1) };
    append(&stream, .{}, q);
    append(&stream, .{}, q);
    append(&stream, .{ .kind = .glyph }, q);
    append(&stream, .{}, q);
    try std.testing.expectEqual(3, stream.run_count);
    try std.testing.expectEqual(2, stream.runs[0].count);
    try std.testing.expectEqual(3, stream.runs[2].start);
}

fn createBuffer(device: *c.ID3D11Device, desc: c.D3D11_BUFFER_DESC) !*c.ID3D11Buffer {
    var buffer: ?*c.ID3D11Buffer = null;
    try check(device.lpVtbl[0].CreateBuffer.?(device, &desc, null, &buffer));
    return buffer orelse error.NoBuffer;
}

/// Device and context are borrowed from the composition host.
pub fn init(device: *c.ID3D11Device, context: *c.ID3D11DeviceContext) !Pipeline {
    // Keep the 68 KiB draw stream out of value copies of Pipeline and Renderer.
    const stream = try std.heap.page_allocator.create(Stream);
    errdefer std.heap.page_allocator.destroy(stream);
    stream.* = .{};
    const api = device.lpVtbl[0];
    var vertex: ?*c.ID3D11VertexShader = null;
    try check(api.CreateVertexShader.?(device, shaders.vertex, shaders.vertex.len, null, &vertex));
    const vs = vertex orelse return error.NoShader;
    errdefer release(vs);

    var ps: [3]*c.ID3D11PixelShader = undefined;
    var initialized: usize = 0;
    errdefer for (ps[0..initialized]) |shader| release(shader);
    inline for (.{ shaders.geometry, shaders.texture, shaders.glyph }, 0..) |code, i| {
        var shader: ?*c.ID3D11PixelShader = null;
        try check(api.CreatePixelShader.?(device, code, code.len, null, &shader));
        ps[i] = shader orelse return error.NoShader;
        initialized += 1;
    }

    var elements: [@sizeOf(Quad) / @sizeOf(Float4)]c.D3D11_INPUT_ELEMENT_DESC = undefined;
    for (&elements, 0..) |*elem, i| elem.* = .{
        .SemanticName = "TEXCOORD",
        .SemanticIndex = @intCast(i),
        .Format = c.DXGI_FORMAT_R32G32B32A32_FLOAT,
        .AlignedByteOffset = @intCast(i * @sizeOf(Float4)),
        .InputSlotClass = c.D3D11_INPUT_PER_INSTANCE_DATA,
        .InstanceDataStepRate = 1,
    };
    var layout: ?*c.ID3D11InputLayout = null;
    try check(api.CreateInputLayout.?(device, &elements, elements.len, shaders.vertex, shaders.vertex.len, &layout));
    const input = layout orelse return error.NoLayout;
    errdefer release(input);

    const premul: c.D3D11_RENDER_TARGET_BLEND_DESC = .{
        .BlendEnable = 1,
        .SrcBlend = c.D3D11_BLEND_ONE,
        .DestBlend = c.D3D11_BLEND_INV_SRC_ALPHA,
        .BlendOp = c.D3D11_BLEND_OP_ADD,
        .SrcBlendAlpha = c.D3D11_BLEND_ONE,
        .DestBlendAlpha = c.D3D11_BLEND_INV_SRC_ALPHA,
        .BlendOpAlpha = c.D3D11_BLEND_OP_ADD,
        .RenderTargetWriteMask = c.D3D11_COLOR_WRITE_ENABLE_ALL,
    };
    var blend_ptr: ?*c.ID3D11BlendState = null;
    try check(api.CreateBlendState.?(device, &c.D3D11_BLEND_DESC{ .RenderTarget = @splat(premul) }, &blend_ptr));
    const blend = blend_ptr orelse return error.NoBlend;
    errdefer release(blend);

    var sampler_ptr: ?*c.ID3D11SamplerState = null;
    try check(api.CreateSamplerState.?(device, &c.D3D11_SAMPLER_DESC{
        .Filter = c.D3D11_FILTER_MIN_MAG_LINEAR_MIP_POINT,
        .AddressU = c.D3D11_TEXTURE_ADDRESS_CLAMP,
        .AddressV = c.D3D11_TEXTURE_ADDRESS_CLAMP,
        .AddressW = c.D3D11_TEXTURE_ADDRESS_CLAMP,
        .ComparisonFunc = c.D3D11_COMPARISON_NEVER,
        .MaxAnisotropy = 1,
    }, &sampler_ptr));
    const sampler = sampler_ptr orelse return error.NoSampler;
    errdefer release(sampler);

    const constants = try createBuffer(device, .{ .ByteWidth = @sizeOf(Float4), .BindFlags = c.D3D11_BIND_CONSTANT_BUFFER });
    errdefer release(constants);
    const corner_constants = try createBuffer(device, .{ .ByteWidth = @sizeOf(CornerClip), .BindFlags = c.D3D11_BIND_CONSTANT_BUFFER });
    errdefer release(corner_constants);
    const instances = try createBuffer(device, .{
        .ByteWidth = capacity * @sizeOf(Quad),
        .BindFlags = c.D3D11_BIND_VERTEX_BUFFER,
        .Usage = c.D3D11_USAGE_DYNAMIC,
        .CPUAccessFlags = c.D3D11_CPU_ACCESS_WRITE,
    });
    return .{ .stream = stream, .device = device, .context = context, .vs = vs, .ps = ps, .layout = input, .blend = blend, .sampler = sampler, .constants = constants, .corner_constants = corner_constants, .instances = instances };
}

pub fn deinit(p: *Pipeline) void {
    p.context.lpVtbl[0].ClearState.?(p.context);
    release(p.instances);
    release(p.corner_constants);
    release(p.constants);
    release(p.sampler);
    release(p.blend);
    release(p.layout);
    for (p.ps) |shader| release(shader);
    release(p.vs);
    std.heap.page_allocator.destroy(p.stream);
}

pub fn createTexture(device: *c.ID3D11Device, desc: c.D3D11_TEXTURE2D_DESC, data: ?*const c.D3D11_SUBRESOURCE_DATA) !Texture {
    var raw: ?*c.ID3D11Texture2D = null;
    try check(device.lpVtbl[0].CreateTexture2D.?(device, &desc, data, &raw));
    const image = raw orelse return error.NoTexture;
    errdefer release(image);
    var srv: ?*c.ID3D11ShaderResourceView = null;
    try check(device.lpVtbl[0].CreateShaderResourceView.?(device, @ptrCast(image), null, &srv));
    return .{ .image = image, .view = srv orelse return error.NoShaderView };
}

pub fn releaseTexture(texture: Texture) void {
    release(texture.view);
    release(texture.image);
}

pub fn createTarget(device: *c.ID3D11Device, image: *c.ID3D11Texture2D, rect: Rect) !Target {
    var view: ?*c.ID3D11RenderTargetView = null;
    try check(device.lpVtbl[0].CreateRenderTargetView.?(device, @ptrCast(image), null, &view));
    return .{ .view = view orelse return error.NoRenderView, .rect = rect };
}

pub fn unbind(context: *c.ID3D11DeviceContext) void {
    context.lpVtbl[0].OMSetRenderTargets.?(context, 0, null, null);
    context.lpVtbl[0].PSSetShaderResources.?(context, 0, 1, &[_][*c]c.ID3D11ShaderResourceView{null});
}

/// The caller must have drained the preceding target's queue.
pub fn bind(p: *Pipeline, target: Target, clear: ?Color) void {
    std.debug.assert(p.stream.count == 0);
    const ctx = p.context;
    const api = ctx.lpVtbl[0];
    const box = target.rect;
    api.PSSetShaderResources.?(ctx, 0, 1, &[_][*c]c.ID3D11ShaderResourceView{null});
    api.OMSetRenderTargets.?(ctx, 1, @ptrCast(&target.view), null);
    api.RSSetViewports.?(ctx, 1, &c.D3D11_VIEWPORT{ .Width = box.w, .Height = box.h, .MaxDepth = 1 });
    const view: Float4 = .{ box.x, box.y, 2.0 / box.w, 2.0 / box.h };
    api.UpdateSubresource.?(ctx, @ptrCast(p.constants), 0, null, &view, 0, 0);
    if (clear) |color| {
        const rgba: Float4 = .{ color.r * color.a, color.g * color.a, color.b * color.a, color.a };
        api.ClearRenderTargetView.?(ctx, target.view, &rgba);
    }
}

pub fn begin(p: *Pipeline, target: Target, color: Color) void {
    const ctx = p.context;
    const api = ctx.lpVtbl[0];
    p.stream.count = 0;
    p.stream.run_count = 0;
    api.IASetInputLayout.?(ctx, p.layout);
    api.IASetPrimitiveTopology.?(ctx, c.D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
    api.IASetVertexBuffers.?(ctx, 0, 1, @ptrCast(&p.instances), &@as(u32, @sizeOf(Quad)), &@as(u32, 0));
    api.VSSetShader.?(ctx, p.vs, null, 0);
    api.VSSetConstantBuffers.?(ctx, 0, 1, @ptrCast(&p.constants));
    const pixel_constants = [_]*c.ID3D11Buffer{ p.constants, p.corner_constants };
    api.PSSetConstantBuffers.?(ctx, 0, pixel_constants.len, @ptrCast(&pixel_constants));
    api.OMSetBlendState.?(ctx, p.blend, null, 0xffffffff);
    api.PSSetSamplers.?(ctx, 0, 1, @ptrCast(&p.sampler));
    bind(p, target, color);
}

fn append(stream: *Stream, src: Source, quad: Quad) void {
    const n = stream.run_count;
    if (n == 0 or !std.meta.eql(stream.runs[n - 1].source, src)) {
        stream.runs[n] = .{ .source = src, .start = stream.count, .count = 0 };
        stream.run_count += 1;
    }
    stream.runs[stream.run_count - 1].count += 1;
    stream.instances[stream.count] = quad;
    stream.count += 1;
}

pub fn queue(p: *Pipeline, src: Source, quad: Quad, corners: []const Float4) !void {
    const stream = p.stream;
    const queued = stream.clip.corners[0..stream.clip.count];
    if (!std.mem.eql(u8, std.mem.sliceAsBytes(queued), std.mem.sliceAsBytes(corners))) {
        try flush(p);
        @memcpy(stream.clip.corners[0..corners.len], corners);
        stream.clip.count = @intCast(corners.len);
        stream.clip_dirty = true;
    }
    if (stream.count == capacity) try flush(p);
    append(stream, src, quad);
}

pub fn flush(p: *Pipeline) !void {
    const stream = p.stream;
    if (stream.count == 0) return;
    const ctx = p.context;
    const api = ctx.lpVtbl[0];
    {
        var mapped: c.D3D11_MAPPED_SUBRESOURCE = undefined;
        try check(api.Map.?(ctx, @ptrCast(p.instances), 0, c.D3D11_MAP_WRITE_DISCARD, 0, &mapped));
        defer api.Unmap.?(ctx, @ptrCast(p.instances), 0);
        const bytes = std.mem.sliceAsBytes(stream.instances[0..stream.count]);
        const dst: [*]u8 = @ptrCast(mapped.pData orelse return error.NoMappedBuffer);
        @memcpy(dst[0..bytes.len], bytes);
    }
    if (stream.clip_dirty) {
        api.UpdateSubresource.?(ctx, @ptrCast(p.corner_constants), 0, null, &stream.clip, 0, 0);
        stream.clip_dirty = false;
    }
    for (stream.runs[0..stream.run_count]) |*run| {
        api.PSSetShader.?(ctx, p.ps[@backingInt(run.source.kind)], null, 0);
        if (run.source.view != null) api.PSSetShaderResources.?(ctx, 0, 1, @ptrCast(&run.source.view));
        api.DrawInstanced.?(ctx, 4, run.count, 0, run.start);
    }
    api.PSSetShaderResources.?(ctx, 0, 1, &[_][*c]c.ID3D11ShaderResourceView{null});
    stream.count = 0;
    stream.run_count = 0;
}

test "device removal and reset request reconstruction, not a failed ordinary draw" {
    for ([_]u32{ 0x887A0005, 0x887A0006, 0x887A0007, 0x887A0020 }) |hr| {
        try std.testing.expectError(error.DeviceLost, check(@bitCast(hr)));
    }
    try std.testing.expectError(error.OutOfMemory, check(@bitCast(@as(u32, 0x8007000e))));
    try check(0);
}
