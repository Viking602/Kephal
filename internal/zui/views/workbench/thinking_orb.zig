//! Activity glyphs share the workbench clock and the theme's Kubai Line inks.
const b = @import("mod.zig");
const motion = b.ui.kubai_motion;
pub const OrbPhase = enum {
    idle,
    thinking,
    tool_shell,
    tool_search,
    tool_edit,
    tool_test,
    tool_web,
    streaming,
    approval,
    confirm,
    tool_wait,
    subagent,
    done,
    error_state,
    interrupted,
    waiting,

    pub fn semantic(phase: OrbPhase) motion.Phase {
        return switch (phase) {
            .subagent => .idle,
            .waiting => .tool_wait,
            inline else => |tag| @field(motion.Phase, @tagName(tag)),
        };
    }
};

pub fn paint(f: *b.Frame, r: b.R, runtime: []const u8, running: bool) !void {
    return paintPhase(f, r, runtime, if (running) .thinking else .idle, running);
}

pub fn paintPhase(f: *b.Frame, r: b.R, _: []const u8, phase: OrbPhase, running: bool) !void {
    const c = f.c;
    const clip = r.intersect(c.layer.clip);
    if (clip.isEmpty()) return;
    const live = running and switch (phase) {
        .idle, .done, .error_state, .interrupted => false,
        else => true,
    };
    // Park live work under a modal so dismissing it wakes the window immediately.
    if (live and !c.scheduler.reduce_motion) try c.scheduler.register(f.s.motionId(), .workbench, true);
    const semantic = phase.semantic();
    try c.scene.pushClip(c.pixels(clip), 0);
    defer c.scene.popClip() catch unreachable;
    try motion.paintIcon(c, motion.kindForPhase(semantic), r, c.workbench_time, motion.resolveThemeColors(c.palette, semantic), 1, live);
}
