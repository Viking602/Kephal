//! Retained lens for the native window. The WindowServer samples the layers
//! behind the moving shape, including text and the frozen scene prefix.
const std = @import("std");
const surface = @import("ca_surface.zig");
const Instance = @import("draw_types.zig").Instance;
const Obj = surface.Obj;
const send = surface.send;
const string = surface.string;
const source_name = "KephalLens";

const Support = struct {
    refraction: bool = false,
    dispersion: bool = false,
    bevel: bool = false,
    bleed: bool = false,
    fifth_blur_stop: bool = false,
    face_fill: bool = false,
    face_max_luma: bool = false,
};

// This is both the capability check and the set of numeric inputs we send.
// Keep optional color separation, bevel highlight, edge glassification and
// face tinting independent so older OS versions degrade gracefully.
const Inputs = struct {
    inputInnerRefractionHeight: f64,
    inputInnerRefractionAmount: f64,
    inputRefractionDistance0: f64 = -1,
    inputRefractionDistance1: f64 = 0,
    // The inner refraction already bends the image. A second contribution
    // at the silhouette creates a bright seam on contrasting backgrounds.
    inputRefractionOpacity: f64 = 0,
    inputBlurRadius: f64,
    inputBlurOpacity0: f64,
    inputBlurOpacity1: f64,
    inputBlurOpacity2: f64,
    inputBlurOpacity3: f64,
    inputFaceOpacity: f64 = 1,
    inputFaceColorMatrixWhite: f64 = 1,
    inputFaceColorMatrixBlack: f64 = 0,
    inputFaceColorMatrixSaturation: f64 = 1,
};

// Directional rim specular highlight matching glass_fast.frag's exponential
// crystal specular rim (`0.54 + 0.46 * |n·L|^1.25`).
const BevelInputs = struct {
    inputKeyFillHighlightHeight: f64,
    inputKeyFillHighlightAngle: f64,
    inputKeyFillHighlightSpread: f64,
    inputKeyFillHighlightAmount: f64,
    inputKeyFillHighlightEffectOffset: f64,
    inputKeyFillHighlightColorBias: f64,
};

// Let the refracted backdrop show through the tint at the curved edge.
const BleedInputs = struct {
    inputBleedAmount: f64,
    inputBleedHeight: f64,
    inputBleedBlurRadius: f64,
    inputBleedDistance0: f64,
    inputBleedDistance1: f64,
    inputBleedOpacity: f64,
    inputBleedDarkenBlend: f64,
    inputBleedColorMatrixWhite: f64,
    inputBleedColorMatrixBlack: f64,
    inputBleedColorMatrixSaturation: f64,
};

fn hasInput(keys: Obj, name: [:0]const u8) bool {
    return send(bool, keys, "containsObject:", .{string(name)});
}

fn hasInputs(keys: Obj, comptime T: type) bool {
    for (@typeInfo(T).@"struct".field_names) |name| if (!hasInput(keys, name)) return false;
    return true;
}

fn setInputs(effect: Obj, inputs: anytype) void {
    inline for (@typeInfo(@TypeOf(inputs)).@"struct".field_names) |name| set(effect, name, @field(inputs, name));
}

fn glassFilter() Obj {
    return send(Obj, surface.class("CAFilter"), "filterWithType:", .{string("glassBackground")});
}

fn probe() Support {
    if (surface.class("CASDFLayer") == null or surface.class("CASDFElementLayer") == null or
        !surface.respondsTo(surface.class("CAFilter"), "filterWithType:")) return .{};
    // CAFilter can return a non-null placeholder for an unknown filter.
    // Check the actual inputs before using KVC on different OS versions.
    const filter = glassFilter();
    if (!surface.respondsTo(filter, "inputKeys")) return .{};
    const keys = surface.get(filter, "inputKeys") orelse return .{};
    if (!hasInput(keys, "inputSourceSublayerName") or !hasInputs(keys, Inputs)) return .{};
    return .{
        .refraction = true,
        .dispersion = hasInput(keys, "inputAberrationAmount") and hasInput(keys, "inputAberrationHeight"),
        .bevel = hasInputs(keys, BevelInputs),
        .bleed = hasInputs(keys, BleedInputs),
        .fifth_blur_stop = hasInput(keys, "inputBlurOpacity4"),
        .face_fill = hasInput(keys, "inputFaceColorMatrixFillColor"),
        .face_max_luma = hasInput(keys, "inputFaceColorMatrixMaxLuma") and hasInput(keys, "inputFaceColorMatrixMaxLumaSDR"),
    };
}

pub fn support() Support {
    const S = struct {
        threadlocal var cached: ?Support = null;
    };
    if (S.cached == null) S.cached = probe();
    return S.cached.?;
}

/// Device-pixel draw parameters converted to layer-local points, calibrated
/// to match Windows (`glass_fast.dxbc`) and Linux (`glass_fast.spv`).
pub const Lens = extern struct {
    height: f32,
    amount: f32,
    dispersion: f32,
    bleed: f32,
    light_angle: f32,
    rim_strength: f32,
    rim_width: f32,
    face_black: f32,
    face_white: f32,
    face_sat: f32,
    face_fill: [4]f32,
    use_face_tint: u32,

    pub fn from(i: *const Instance, scale: f64) ?Lens {
        if (i.border[2] <= 0.5 or i.inner[0] <= 0 or i.inner[1] <= 0) return null;
        // Scene compilation has already calibrated the bend and dispersion.
        const height: f32 = @floatCast(i.inner[0] / scale);
        const amount: f32 = @floatCast(i.inner[1] / scale);
        const rim = std.math.clamp(i.inner[2], 0.0, 1.0);
        const rim_width: f32 = @floatCast(i.inner[3] / scale);

        // glassBackground takes an absolute chroma gain. The shared shader
        // uses saturation relative to the black-to-white interval. Passing
        // saturation directly clips saturated pixels, especially on dark glass.
        const lo = std.math.clamp(i.color2[0], 0.0, 1.0);
        const hi = std.math.clamp(i.color2[1], lo, 1.0);
        const chroma = (hi - lo) * std.math.clamp(i.color2[3], 0.0, 1.0);

        return .{
            .height = height,
            .amount = amount,
            .dispersion = amount * i.border[3],
            .bleed = i.grad[1],
            .light_angle = std.math.atan2(-i.border[1], i.border[0]),
            .rim_strength = rim,
            .rim_width = rim_width,
            .face_black = lo,
            .face_white = hi,
            .face_sat = chroma,
            .face_fill = i.color,
            .use_face_tint = @intFromBool(support().face_fill),
        };
    }

    pub fn filter(lens: Lens, blur_pt: f64) Obj {
        const effect = glassFilter() orelse return null;
        send(void, effect, "setValue:forKey:", .{ string(source_name), string("inputSourceSublayerName") });
        const caps = support();
        if (caps.dispersion) {
            set(effect, "inputAberrationAmount", lens.dispersion);
            set(effect, "inputAberrationHeight", lens.height * 0.50);
        }

        // Keep one capture. Negative displacement samples towards the centre
        // in Core Animation, stretching the backdrop around the perimeter.
        // The radius controls frost. Keep every stop on the same blurred
        // source, including the curved edge, or sharp glyphs bleed back in.
        const radius = blur_pt * 0.5;
        const opacity: f64 = if (radius > 0) 1 else 0;
        setInputs(effect, Inputs{
            .inputInnerRefractionHeight = lens.height,
            .inputInnerRefractionAmount = -lens.amount,
            .inputBlurRadius = radius,
            .inputBlurOpacity0 = opacity,
            .inputBlurOpacity1 = opacity,
            .inputBlurOpacity2 = opacity,
            .inputBlurOpacity3 = opacity,
            .inputFaceColorMatrixBlack = if (lens.use_face_tint != 0) lens.face_black else 0.0,
            .inputFaceColorMatrixWhite = if (lens.use_face_tint != 0) lens.face_white else 1.0,
            .inputFaceColorMatrixSaturation = if (lens.use_face_tint != 0) lens.face_sat else 1.0,
        });
        if (caps.fifth_blur_stop) set(effect, "inputBlurOpacity4", opacity);
        if (lens.use_face_tint != 0) {
            if (caps.face_max_luma) {
                // White already sets the highlight endpoint. A lower MaxLuma
                // applies a second compression to the sampled luminance.
                set(effect, "inputFaceColorMatrixMaxLuma", 1);
                set(effect, "inputFaceColorMatrixMaxLumaSDR", 1);
            }
            if (lens.face_fill[3] > 0.0005) {
                const col = surface.cgColorSRGB(lens.face_fill);
                defer if (col != null) surface.CGColorRelease(col);
                send(void, effect, "setValue:forKey:", .{ col, string("inputFaceColorMatrixFillColor") });
            }
        }
        if (caps.bevel and lens.rim_strength > 0 and lens.rim_width > 0) {
            setInputs(effect, BevelInputs{
                .inputKeyFillHighlightHeight = lens.rim_width * 1.40,
                .inputKeyFillHighlightAngle = lens.light_angle,
                .inputKeyFillHighlightSpread = 2.6,
                .inputKeyFillHighlightAmount = lens.rim_strength * 1.08,
                .inputKeyFillHighlightEffectOffset = -0.25 * lens.rim_width,
                .inputKeyFillHighlightColorBias = 0.92,
            });
        }
        if (caps.bleed and lens.bleed > 0) {
            setInputs(effect, BleedInputs{
                .inputBleedAmount = -lens.amount,
                .inputBleedHeight = lens.height,
                .inputBleedBlurRadius = radius,
                .inputBleedDistance0 = -lens.height * 0.95,
                .inputBleedDistance1 = 0.0,
                .inputBleedOpacity = lens.bleed,
                .inputBleedDarkenBlend = 0.0,
                .inputBleedColorMatrixWhite = 1.0,
                .inputBleedColorMatrixBlack = 0.0,
                .inputBleedColorMatrixSaturation = 1.0,
            });
        }
        return effect;
    }
};

fn set(filter: Obj, key: [:0]const u8, value: f64) void {
    send(void, filter, "setValue:forKey:", .{ surface.nsNumberDouble(value), string(key) });
}

pub fn attach(backdrop: Obj, field: Obj, shape: Obj) void {
    send(void, field, "setName:", .{string(source_name)});
    // Anchor the capture to the full signed distance field, even when
    // only part of the text below it moves. Keep the layer and pipeline
    // retained, but don't reuse partially filtered pixels across commits.
    if (surface.respondsTo(field, "setEffect:")) {
        if (surface.get(surface.class("CASDFOutputEffect"), "new")) |output| {
            defer surface.objc_release(output);
            send(void, field, "setEffect:", .{output});
        }
    }
    if (surface.respondsTo(backdrop, "setSourceSublayerDefinesBounds:"))
        send(void, backdrop, "setSourceSublayerDefinesBounds:", .{true});
    if (surface.respondsTo(backdrop, "setDisableFilterCache:"))
        send(void, backdrop, "setDisableFilterCache:", .{true});
    send(void, field, "addSublayer:", .{shape});
    send(void, backdrop, "addSublayer:", .{field});
}
