//! Kubai Line (MIT) layers from internal/ui/kubai_motion.go at adcd38f.
//! The atlas rasterizes each path once per physical size, independently of ink and pose.
const brand = @import("rich").kephal_brand;
const dCircle = "M3 12A9 9 0 1 1 21 12A9 9 0 1 1 3 12Z";
const dBrain = "M12 17A3.75 3.75 0 1 1 5.028 15.081A3.75 3.75 0 0 1 5.327 8.281A3.75 3.75 0 0 1 12 4.879A3.75 3.75 0 0 1 18.673 8.281A3.75 3.75 0 0 1 18.972 15.081A3.75 3.75 0 1 1 12 17Z";
const dSparkBig = "M9.441 8.114C10.084 5.831 10.319 5 11 5C11.681 5 11.916 5.831 12.559 8.114L13.154 10.224C13.211 10.424 13.25 10.565 13.343 10.657C13.435 10.75 13.576 10.789 13.776 10.846L15.886 11.441C18.169 12.084 19 12.319 19 13C19 13.681 18.169 13.916 15.886 14.559L13.776 15.154C13.576 15.211 13.435 15.25 13.343 15.343C13.25 15.435 13.211 15.576 13.154 15.776L12.559 17.886C11.916 20.169 11.681 21 11 21C10.319 21 10.084 20.169 9.441 17.886L8.846 15.776C8.789 15.576 8.75 15.435 8.657 15.343C8.565 15.25 8.424 15.211 8.224 15.154L6.114 14.559C3.831 13.916 3 13.681 3 13C3 12.319 3.831 12.084 6.114 11.441L8.224 10.846C8.424 10.789 8.565 10.75 8.657 10.657C8.75 10.565 8.789 10.424 8.846 10.224Z";
const dSparkSm = "M18.396 3.148C18.646 2.314 18.739 2 19 2C19.261 2 19.354 2.314 19.604 3.148L19.835 3.923C19.858 4 19.875 4.054 19.91 4.09C19.946 4.125 20 4.142 20.077 4.165L20.852 4.396C21.686 4.646 22 4.739 22 5C22 5.261 21.686 5.354 20.852 5.604L20.077 5.835C20 5.858 19.946 5.875 19.91 5.91C19.875 5.946 19.858 6 19.835 6.077L19.604 6.852C19.354 7.686 19.261 8 19 8C18.739 8 18.646 7.686 18.396 6.852L18.165 6.077C18.142 6 18.125 5.946 18.09 5.91C18.054 5.875 18 5.858 17.923 5.835L17.148 5.604C16.314 5.354 16 5.261 16 5C16 4.739 16.314 4.646 17.148 4.396L17.923 4.165C18 4.142 18.054 4.125 18.09 4.09C18.125 4.054 18.142 4 18.165 3.923Z";
const dTermWin = "M3 10.4C3 8.171 3 6.757 3.879 5.879C4.757 5 6.171 5 8.4 5L15.6 5C17.829 5 19.243 5 20.121 5.879C21 6.757 21 8.171 21 10.4L21 13.6C21 15.829 21 17.243 20.121 18.121C19.243 19 17.829 19 15.6 19L8.4 19C6.171 19 4.757 19 3.879 18.121C3 17.243 3 15.829 3 13.6Z";
const dPencil = "M6.049 20.061C4.584 20.655 3.919 20.925 3.497 20.503C3.075 20.081 3.345 19.416 3.939 17.951L4.621 16.267L16.996 3.893C17.206 3.683 17.806 3.083 18.551 3.083C19.297 3.083 19.897 3.683 20.107 3.893L20.107 3.893C20.317 4.103 20.917 4.703 20.917 5.449C20.917 6.194 20.317 6.794 20.107 7.004L7.733 19.379Z";
const dFlask = "M10 3.9C10 3.529 10 3.293 10.146 3.146C10.293 3 10.528 3 10.9 3L13.1 3C13.472 3 13.707 3 13.854 3.146C14 3.293 14 3.529 14 3.9L14 8.505C14 8.71 14 8.861 14.03 8.993C14.061 9.125 14.126 9.262 14.215 9.445L17.802 16.867C18.627 18.573 19.075 19.501 18.605 20.25C18.135 21 17.104 21 15.209 21L8.791 21C6.896 21 5.865 21 5.395 20.25C4.925 19.501 5.373 18.573 6.198 16.867L9.785 9.445C9.874 9.262 9.939 9.125 9.97 8.993C10 8.861 10 8.71 10 8.505Z";
const dBell = "M6 10C6 6.686 8.686 4 12 4L12 4C15.314 4 18 6.686 18 10L18 15L6 15Z";
const dGlass = "M7.5 3L16.5 3L13.581 11.083C13.444 11.461 13.345 11.737 13.345 12C13.345 12.263 13.444 12.539 13.581 12.917L16.5 21L7.5 21L10.419 12.917C10.556 12.539 10.655 12.263 10.655 12C10.655 11.737 10.556 11.461 10.419 11.083Z";
const header = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"24\" height=\"24\" viewBox=\"0 0 24 24\">";
fn stroke(comptime path: []const u8, comptime width: []const u8, comptime clip: []const u8) []const u8 {
    const defs = if (clip.len == 0) "" else "<defs><clipPath id=\"c\"><path d=\"" ++ clip ++ "\"/></clipPath></defs>";
    const clipping = if (clip.len == 0) "" else " clip-path=\"url(#c)\"";
    return header ++ defs ++ "<path d=\"" ++ path ++ "\" fill=\"none\" stroke=\"currentColor\" stroke-linecap=\"round\" stroke-linejoin=\"round\" stroke-width=\"" ++ width ++ "\"" ++ clipping ++ "/></svg>";
}
fn fill(comptime path: []const u8, comptime transform: []const u8) []const u8 {
    const attr = if (transform.len == 0) "" else " transform=\"" ++ transform ++ "\"";
    return header ++ "<path fill=\"currentColor\" d=\"" ++ path ++ "\"" ++ attr ++ "/></svg>";
}
fn fillEvenOdd(comptime path: []const u8, comptime transform: []const u8) []const u8 {
    const attr = if (transform.len == 0) "" else " transform=\"" ++ transform ++ "\"";
    return header ++ "<path fill=\"currentColor\" fill-rule=\"evenodd\" d=\"" ++ path ++ "\"" ++ attr ++ "/></svg>";
}
// Exact center of kephalV6SmStarPath is (52.28, 25.29) in 100x50 space.
// Mapping to (12, 12) at scale 0.236 keeps Kephal's iconic horizontal star-ring
// comfortably inside Kubai's 23-unit keyline with zero clipping; the center star
// uses a 0.285 optical boost so its 4-point silhouette stays razor-crisp at 13–17px.
const kephalRibbonXform = "translate(12 12) scale(0.236) translate(-52.28 -25.29)";
const kephalStarXform = "translate(12 12) scale(0.285) translate(-52.28 -25.29)";
const kephalStarHaloSvg = header ++
    "<defs><radialGradient id=\"kh\"><stop offset=\"0\" stop-color=\"#fff\" stop-opacity=\"1\"/>" ++
    "<stop offset=\"0.5\" stop-color=\"#fff\" stop-opacity=\"0.34\"/>" ++
    "<stop offset=\"1\" stop-color=\"#fff\" stop-opacity=\"0\"/></radialGradient></defs>" ++
    "<circle cx=\"12\" cy=\"12\" r=\"4.3\" fill=\"url(#kh)\"/></svg>";
// Soft-core circular orb mask reused by GPU affine transforms to form continuous
// tangent-aligned orbital comet streams along Kephal's figure-8 star-ring.
const kephalOrbitOrbSvg = header ++
    "<defs><radialGradient id=\"ko\"><stop offset=\"0\" stop-color=\"#fff\" stop-opacity=\"1\"/>" ++
    "<stop offset=\"0.58\" stop-color=\"#fff\" stop-opacity=\"0.86\"/>" ++
    "<stop offset=\"1\" stop-color=\"#fff\" stop-opacity=\"0\"/></radialGradient></defs>" ++
    "<circle cx=\"12\" cy=\"12\" r=\"2.0\" fill=\"url(#ko)\"/></svg>";
pub const Part = enum {
    sparkles_big_fill,
    sparkles_big_stroke,
    sparkles_small,
    brain_fill,
    brain_stroke,
    brain_folds,
    term_win_fill,
    term_win_stroke,
    term_prompt,
    term_cursor,
    radar_ring_fill,
    radar_ring_stroke,
    radar_inner,
    radar_sweep,
    radar_dot,
    pencil_fill,
    pencil_stroke,
    pencil_band,
    pencil_ink,
    flask_fill,
    flask_stroke,
    flask_rim,
    flask_liquid,
    globe_fill,
    globe_ring,
    globe_equator,
    globe_west,
    globe_east,
    hurr_eye_fill,
    hurr_eye_stroke,
    hurr_arm0,
    hurr_arm1,
    bell_fill,
    bell_stroke,
    bell_rim,
    bell_clapper,
    bell_wl,
    bell_wr,
    hg_fill,
    hg_stroke,
    hg_bars,
    hg_sand,
    list_c1,
    list_c2,
    list_box,
    list_lines0,
    list_lines1,
    list_lines2,
    list_lines3,
    loader_spokes0,
    loader_spokes1,
    loader_spokes2,
    loader_spokes3,
    loader_spokes4,
    loader_spokes5,
    loader_spokes6,
    loader_spokes7,
    circle_ring_fill,
    circle_ring_stroke,
    circle_check_mark,
    circle_alert_stem,
    circle_alert_dot,
    circle_pause_p1,
    circle_pause_p2,
    radar_trail,
    kephal_loop_left,
    kephal_loop_right,
    kephal_orbit_orb,
    kephal_star_halo,
    kephal_star,
    imessage_tail_out,
    imessage_tail_in,
    pub fn svg(part: Part) []const u8 {
        return switch (part) {
            .sparkles_big_fill => fill(dSparkBig, ""),
            .sparkles_big_stroke => stroke(dSparkBig, "2", ""),
            .sparkles_small => fill(dSparkSm, ""),
            .brain_fill => fill(dBrain, ""),
            .brain_stroke => stroke(dBrain, "2", ""),
            .brain_folds => stroke("M12 4.879L12 17M5.028 15.081L7.778 14.331M18.972 15.081L16.222 14.331", "2", dBrain),
            .term_win_fill => fill(dTermWin, ""),
            .term_win_stroke => stroke(dTermWin, "2", ""),
            .term_prompt => stroke("M7 9L10 12L7 15", "2", ""),
            .term_cursor => stroke("M12.5 15L16.5 15", "2", ""),
            .radar_ring_fill => fill(dCircle, ""),
            .radar_ring_stroke => stroke(dCircle, "2", ""),
            .radar_inner => stroke("M7 12A5 5 0 1 1 17 12A5 5 0 1 1 7 12Z", "1.75", ""),
            .radar_sweep => stroke("M12 12L18.364 5.636", "2", dCircle),
            .radar_dot => fill("M10.4 12A1.6 1.6 0 1 1 13.6 12A1.6 1.6 0 1 1 10.4 12Z", ""),
            .pencil_fill => fill(dPencil, ""),
            .pencil_stroke => stroke(dPencil, "2", ""),
            .pencil_band => stroke("M15.794 5.095L18.905 8.206", "2", ""),
            .pencil_ink => stroke("M13 20L20 20", "2", ""),
            .flask_fill => fill(dFlask, ""),
            .flask_stroke => stroke(dFlask, "2", ""),
            .flask_rim => stroke("M8 3L16 3", "2", ""),
            .flask_liquid => stroke("M7.583 14L16.417 14", "2", dFlask),
            .globe_fill => fill(dCircle, ""),
            .globe_ring => stroke(dCircle, "2", ""),
            .globe_equator => stroke("M3 12L21 12", "1.85", dCircle),
            .globe_west => stroke("M12 3A4.6 9 0 0 0 12 21", "1.85", dCircle),
            .globe_east => stroke("M12 3A4.6 9 0 0 1 12 21", "1.85", dCircle),
            .hurr_eye_fill => fill("M8.5 12A3.5 3.5 0 1 1 15.5 12A3.5 3.5 0 1 1 8.5 12Z", ""),
            .hurr_eye_stroke => stroke("M8.5 12A3.5 3.5 0 1 1 15.5 12A3.5 3.5 0 1 1 8.5 12Z", "2", ""),
            .hurr_arm0 => stroke("M3.993 4.81A8 8 0 0 1 15.5 12", "2", ""),
            .hurr_arm1 => stroke("M20.007 19.19A8 8 0 0 1 8.5 12", "2", ""),
            .bell_fill => fill(dBell, ""),
            .bell_stroke => stroke(dBell, "2", ""),
            .bell_rim => stroke("M4 15L20 15", "2", ""),
            .bell_clapper => fill("M10 18.6C10 18.529 10 18.293 10.146 18.146C10.293 18 10.528 18 10.6 18L13.4 18C13.472 18 13.707 18 13.854 18.146C14 18.293 14 18.529 14 18.6L14 19C14 20.105 13.105 21 12 21L12 21C10.895 21 10 20.105 10 19Z", ""),
            .bell_wl => stroke("M3.39 5.985A9.5 9.5 0 0 1 6.151 2.514", "2", ""),
            .bell_wr => stroke("M17.849 2.514A9.5 9.5 0 0 1 20.61 5.985", "2", ""),
            .hg_fill => fill(dGlass, ""),
            .hg_stroke => stroke(dGlass, "2", ""),
            .hg_bars => stroke("M6 3L18 3M6 21L18 21", "2", ""),
            .hg_sand => fill("M9 21L15 21L13.198 18.297C12.704 17.555 12.428 17.142 12 17.142C11.572 17.142 11.296 17.555 10.802 18.297Z", ""),
            .list_c1 => stroke("M4 7L5.7 8.7L8.4 4.8", "2.1", ""),
            .list_c2 => stroke("M4 17L5.7 18.7L8.4 14.8", "2.1", ""),
            .list_box => stroke("M4 5.9C4 5.529 4 5.293 4.146 5.146C4.293 5 4.529 5 4.9 5L7.1 5C7.471 5 7.707 5 7.854 5.146C8 5.293 8 5.529 8 5.9L8 8.1C8 8.472 8 8.707 7.854 8.854C7.707 9 7.471 9 7.1 9L4.9 9C4.529 9 4.293 9 4.146 8.854C4 8.707 4 8.472 4 8.1Z", "2", ""),
            .list_lines0 => stroke("M12 4L20 4", "2", ""),
            .list_lines1 => stroke("M12 9L20 9", "2", ""),
            .list_lines2 => stroke("M12 14L20 14", "2", ""),
            .list_lines3 => stroke("M12 19L20 19", "2", ""),
            .loader_spokes0 => stroke("M12 6.5L12 3", "2.15", ""),
            .loader_spokes1 => stroke("M15.889 8.111L18.364 5.636", "2.15", ""),
            .loader_spokes2 => stroke("M17.5 12L21 12", "2.15", ""),
            .loader_spokes3 => stroke("M15.889 15.889L18.364 18.364", "2.15", ""),
            .loader_spokes4 => stroke("M12 17.5L12 21", "2.15", ""),
            .loader_spokes5 => stroke("M8.111 15.889L5.636 18.364", "2.15", ""),
            .loader_spokes6 => stroke("M6.5 12L3 12", "2.15", ""),
            .loader_spokes7 => stroke("M8.111 8.111L5.636 5.636", "2.15", ""),
            .circle_ring_fill => fill(dCircle, ""),
            .circle_ring_stroke => stroke(dCircle, "2", ""),
            .circle_check_mark => stroke("M7.652 12.385L10.705 15.438L16.348 9.24", "2.1", ""),
            .circle_alert_stem => stroke("M12 6.5L12 12.5", "2.1", ""),
            .circle_alert_dot => fill("M10.4 16.75A1.6 1.6 0 1 1 13.6 16.75A1.6 1.6 0 1 1 10.4 16.75Z", ""),
            .circle_pause_p1 => fill("M4.8 5.6C4.8 4.164 5.964 3 7.4 3L7.4 3C8.836 3 10 4.164 10 5.6L10 18.4C10 19.836 8.836 21 7.4 21L7.4 21C5.964 21 4.8 19.836 4.8 18.4Z", "translate(12 12) scale(0.5) translate(-12 -12)"),
            .circle_pause_p2 => fill("M14 5.6C14 4.164 15.164 3 16.6 3L16.6 3C18.036 3 19.2 4.164 19.2 5.6L19.2 18.4C19.2 19.836 18.036 21 16.6 21L16.6 21C15.164 21 14 19.836 14 18.4Z", "translate(12 12) scale(0.5) translate(-12 -12)"),
            .radar_trail => stroke("M10.814 4.898A7.2 7.2 0 0 1 17.091 6.909", "2.16", ""),
            .kephal_loop_left => fillEvenOdd(brand.kephalV6SmLoopLeft, kephalRibbonXform),
            .kephal_loop_right => fillEvenOdd(brand.kephalV6SmLoopRight, kephalRibbonXform),
            .kephal_orbit_orb => kephalOrbitOrbSvg,
            .kephal_star_halo => kephalStarHaloSvg,
            .kephal_star => fill(brand.kephalV6SmStarPath, kephalStarXform),
            // Authentic Apple iMessage curved speech-bubble tails (24x24 viewBox mapped to 18x18 DIP).
            // Straight vertical tangent along x=16 (outgoing) / x=8 (incoming) joins flush with R=16.5 DIP bubble corners.
            .imessage_tail_out => fill("M16 2C16 11.4 17.9 18.8 23.2 22.7C23.8 23.1 23.5 23.9 22.7 23.9C16.8 23.9 11.4 22.6 6.5 20.1L5 18.5L10.5 2Z", ""),
            .imessage_tail_in => fill("M8 2C8 11.4 6.1 18.8 0.8 22.7C0.2 23.1 0.5 23.9 1.3 23.9C7.2 23.9 12.6 22.6 17.5 20.1L19 18.5L13.5 2Z", ""),
        };
    }
};
