//! Public UI icon identifiers and atlas rasterization. Legacy centerline commands
//! remain available to callers that consume geometry directly.
const std = @import("std");
const kubai = @import("kubai.zig");
const svg = @import("svg.zig");
const kephal_brand = @import("kephal_brand.zig");
const ai_logo = @import("ai_logo.zig");
const file_icons = @import("file_icons.zig");
const Allocator = std.mem.Allocator;

pub const IconId = enum {
    menu,
    sidebar,
    plus,
    search,
    send,
    stop,
    paperclip,
    settings,
    sun,
    moon,
    monitor,
    terminal,
    globe,
    browser,
    folder,
    file,
    code,
    git_branch,
    git_commit,
    git_pr,
    play,
    pause,
    refresh,
    trash,
    copy,
    check,
    x,
    chevron_down,
    chevron_right,
    chevron_up,
    chevron_left,
    alert_triangle,
    info,
    shield,
    plug,
    cpu,
    database,
    radio,
    archive,
    layout_kanban,
    workflow_dag,
    sparkles,
    star,
    pin,
    external_link,
    codex,
    claude,
    agy,
    gemini,
    pi,
    dim,
    kephal,
    rocket,
    box,
    layers,
    wrench,
    flame,
    activity,
    align_left,
    app_window,
    arrow_left,
    arrow_right,
    arrow_up,
    arrow_up_circle,
    ban,
    bar_chart,
    blocks,
    book_open,
    bot,
    brain,
    camera,
    check_circle,
    chevrons_down_up,
    chevrons_up_down,
    circle_alert,
    circle_help,
    circle_pause,
    circle_stop,
    clock,
    coins,
    columns_2,
    command,
    contrast,
    corner_down_right,
    corner_left_up,
    download,
    ellipsis,
    eye,
    file_diff,
    file_text,
    flask_conical,
    folder_git,
    folder_kanban,
    folder_open,
    folder_plus,
    folder_tree,
    gauge,
    git_compare,
    git_fork,
    hammer,
    hard_drive,
    history,
    image,
    image_off,
    inbox,
    keyboard,
    key_round,
    link,
    list_checks,
    list_filter,
    loader,
    locate_fixed,
    lock,
    maximize,
    message_circle,
    message_square,
    minimize,
    mouse_pointer_click,
    palette,
    panel_bottom,
    panel_left,
    panel_left_close,
    panel_right,
    panel_right_open,
    panels_top_left,
    pencil,
    pen_line,
    power,
    puzzle,
    radar,
    rotate_ccw,
    rotate_cw,
    save,
    scroll_text,
    shield_alert,
    shield_check,
    shield_off,
    shuffle,
    skip_forward,
    slash,
    sliders,
    square,
    square_pen,
    square_terminal,
    undo,
    unlock,
    upload,
    user_check,
    users,
    user_x,
    wand_sparkles,
    webhook,
    wifi,
    wifi_off,
    zap,
    zoom_in,
    zoom_out,
    sandbox,
    extensions,
    usage,
    storage,
    relay,
    file_go,
    file_ts,
    file_js,
    file_tsx,
    file_jsx,
    file_vue,
    file_svelte,
    file_html,
    file_css,
    file_scss,
    file_json,
    file_markdown,
    file_python,
    file_rust,
    file_shell,
    file_env,
    file_config,
    file_sql,
    file_docker,
    file_git,
    file_lock,
    file_c,
    file_java,
    file_kotlin,
    file_swift,
    file_ruby,
    file_php,
    file_graphql,
    file_svg,
    file_image,
    file_pdf,
    file_sheet,
    file_doc,
    file_slide,
    file_zig,
    magpie,
    opencode,
    restore,
    window_close,
    sidebar_collapse,
    star_filled,
    sparkles_filled,
    gemini_filled,
    send_horizontal,
    git_pull_request,
    refresh_cw,
    trash_2,
    triangle_alert,
    check_circle_2,
    folder_git_2,
    link_2,
    undo_2,
    file_folder,
    file_generic,
    aperture,
    audio_waveform,
    bell_ring,
    circle_check,
    circle_slash,
    flask,
    hourglass,
    hurricane,
    lightbulb,
    list_todo,
    loader_circle,
    maximize_2,
    minimize_2,
    orbit,
    pencil_line,
    sliders_horizontal,
    sparkle,
    binary,
    book_text,
    braces,
    file_archive,
    file_code,
    file_symlink,
    file_type,
    file_video,
    package,
    pen_tool,
    presentation,
    printer,
    sheet,
    scissors,
    clipboard,
    infinity,
};

/// Coordinates, dimensions, radii and stroke widths are unsigned quarter units.
/// Each command occupies seven bytes including the tag.
pub const Command = union(enum(u8)) {
    moveTo: [2]u8,
    lineTo: [2]u8,
    quadTo: [4]u8,
    cubicTo: [6]u8,
    circle: [3]u8,
    rect: [4]u8,
    stroke_width: u8,
};

fn unit(x: f32) u8 {
    return @intFromFloat(x * 4);
}
fn move(x: f32, y: f32) Command {
    return .{ .moveTo = .{ unit(x), unit(y) } };
}
fn line(x: f32, y: f32) Command {
    return .{ .lineTo = .{ unit(x), unit(y) } };
}
fn quad(x1: f32, y1: f32, x: f32, y: f32) Command {
    return .{ .quadTo = .{ unit(x1), unit(y1), unit(x), unit(y) } };
}
fn cubic(x1: f32, y1: f32, x2: f32, y2: f32, x: f32, y: f32) Command {
    return .{ .cubicTo = .{ unit(x1), unit(y1), unit(x2), unit(y2), unit(x), unit(y) } };
}
fn circle(x: f32, y: f32, radius: f32) Command {
    return .{ .circle = .{ unit(x), unit(y), unit(radius) } };
}
fn rect(x: f32, y: f32, w: f32, h: f32) Command {
    return .{ .rect = .{ unit(x), unit(y), unit(w), unit(h) } };
}
fn width(w: f32) Command {
    return .{ .stroke_width = unit(w) };
}

const shapes = struct {
    const binary = [_]Command{ move(4, 5), line(6, 4), line(6, 10), rect(13, 4, 5, 6), rect(4, 14, 5, 6), move(15, 15), line(17, 14), line(17, 20) };
    const book_text = book_open ++ [_]Command{ move(6, 9), line(9, 9), move(15, 9), line(18, 9) };
    const braces = file_json;
    const file_archive = file ++ [_]Command{ move(11, 4), line(11, 13), rect(10, 13, 3, 3) };
    const file_code = file ++ [_]Command{ move(10, 11), line(8, 13), line(10, 15), move(14, 11), line(16, 13), line(14, 15) };
    const file_symlink = file ++ [_]Command{ move(9, 16), line(15, 10), move(10, 10), line(15, 10), line(15, 15) };
    const file_type = file ++ [_]Command{ move(9, 11), line(15, 11), move(12, 11), line(12, 17) };
    const file_video = file ++ [_]Command{ move(10, 10), line(15, 13), line(10, 16), line(10, 10) };
    const package = box;
    const pen_tool = file_svg;
    const presentation = file_slide;
    const printer = [_]Command{ rect(3, 9, 18, 8), rect(7, 3, 10, 6), rect(7, 14, 10, 7), move(16, 12), line(18, 12) };
    const sheet = file_sheet;
    const aperture = [_]Command{ width(2), move(3, 12), cubic(3, 7, 7, 3, 12, 3), cubic(17, 3, 21, 7, 21, 12), cubic(21, 17, 17, 21, 12, 21), cubic(7, 21, 3, 17, 3, 12), width(2), move(9.75, 8), line(20, 8), move(14.25, 8), line(19.5, 17), move(16.5, 12), line(11.5, 21), move(14.25, 16), line(4, 16), move(9.75, 16), line(4.5, 7), move(7.5, 12), line(12.5, 3) };
    const audio_waveform = [_]Command{ width(2), move(4, 13), line(4, 10), cubic(4, 9, 5, 8, 6, 8), line(6, 8), cubic(7, 8, 8, 9, 8, 10), line(8, 18), cubic(8, 19, 9, 20, 10, 20), line(10, 20), cubic(11, 20, 12, 19, 12, 18), line(12, 6), cubic(12, 5, 13, 4, 14, 4), line(14, 4), cubic(15, 4, 16, 5, 16, 6), line(16, 15), cubic(16, 16, 17, 17, 18, 17), line(18, 17), cubic(19, 17, 20, 16, 20, 15), line(20, 11) };
    const bell_ring = [_]Command{ width(2), move(6, 10), cubic(6, 6.75, 8.75, 4, 12, 4), line(12, 4), cubic(15.25, 4, 18, 6.75, 18, 10), line(18, 15), line(6, 15), line(6, 10), width(2), move(4, 15), line(20, 15), width(2), move(10, 18.5), cubic(10, 18.5, 10, 18.25, 10.25, 18.25), cubic(10.25, 18, 10.5, 18, 10.5, 18), line(13.5, 18), cubic(13.5, 18, 13.75, 18, 13.75, 18.25), cubic(14, 18.25, 14, 18.5, 14, 18.5), line(14, 19), cubic(14, 20, 13, 21, 12, 21), line(12, 21), cubic(11, 21, 10, 20, 10, 19), line(10, 18.5), width(2), move(3.5, 6), cubic(4, 4.75, 5, 3.5, 6.25, 2.5), width(2), move(17.75, 2.5), cubic(19, 3.5, 20, 4.75, 20.5, 6) };
    const circle_check = check_circle_2;
    const circle_slash = slash;
    const flask = flask_conical;
    const hourglass = [_]Command{ width(2), move(7.5, 3), line(16.5, 3), line(13.5, 11), cubic(13.5, 11.5, 13.25, 11.75, 13.25, 12), cubic(13.25, 12.25, 13.5, 12.5, 13.5, 13), line(16.5, 21), line(7.5, 21), line(10.5, 13), cubic(10.5, 12.5, 10.75, 12.25, 10.75, 12), cubic(10.75, 11.75, 10.5, 11.5, 10.5, 11), line(7.5, 3), width(2), move(9, 21), line(15, 21), line(13.25, 18.25), cubic(12.75, 17.5, 12.5, 17.25, 12, 17.25), cubic(11.5, 17.25, 11.25, 17.5, 10.75, 18.25), line(9, 21), width(2), move(6, 3), line(18, 3), move(6, 21), line(18, 21) };
    const hurricane = [_]Command{ width(2), move(8.5, 12), cubic(8.5, 10, 10, 8.5, 12, 8.5), cubic(14, 8.5, 15.5, 10, 15.5, 12), cubic(15.5, 14, 14, 15.5, 12, 15.5), cubic(10, 15.5, 8.5, 14, 8.5, 12), width(2), move(4, 4.75), cubic(6.5, 3.5, 9.5, 3.75, 11.75, 5.25), cubic(14, 6.75, 15.5, 9.25, 15.5, 12), width(2), move(20, 19.25), cubic(17.5, 20.5, 14.5, 20.25, 12.25, 18.75), cubic(10, 17.25, 8.5, 14.75, 8.5, 12) };
    const lightbulb = [_]Command{ width(2), move(9, 18), line(9, 13), cubic(7, 11.75, 6, 9.25, 6.75, 7), cubic(7.5, 4.5, 9.5, 3, 12, 3), cubic(14.5, 3, 16.5, 4.5, 17.25, 7), cubic(18, 9.25, 17, 11.75, 15, 13), line(15, 18), cubic(15, 19.75, 13.75, 21, 12, 21), cubic(10.25, 21, 9, 19.75, 9, 18), width(2), move(9, 16), line(15, 16) };
    const list_todo = [_]Command{ width(2), move(4, 6), cubic(4, 5.5, 4, 5.25, 4.25, 5.25), cubic(4.25, 5, 4.5, 5, 5, 5), line(7, 5), cubic(7.5, 5, 7.75, 5, 7.75, 5.25), cubic(8, 5.25, 8, 5.5, 8, 6), line(8, 8), cubic(8, 8.5, 8, 8.75, 7.75, 8.75), cubic(7.75, 9, 7.5, 9, 7, 9), line(5, 9), cubic(4.5, 9, 4.25, 9, 4.25, 8.75), cubic(4, 8.75, 4, 8.5, 4, 8), line(4, 6), width(2), move(4, 17), line(5.75, 18.75), line(8.5, 14.75), width(2), move(12, 4), line(20, 4), width(2), move(12, 9), line(20, 9), width(2), move(12, 14), line(20, 14), width(2), move(12, 19), line(20, 19) };
    const loader_circle = [_]Command{ width(2), move(20.75, 9.75), cubic(21.75, 13.5, 20, 17.75, 16.5, 19.75), cubic(13, 21.75, 8.5, 21.25, 5.75, 18.25), cubic(2.75, 15.5, 2.25, 11, 4.25, 7.5), cubic(6.25, 4, 10.5, 2.25, 14.25, 3.25) };
    const maximize_2 = [_]Command{ width(2), move(10, 4), line(4, 4), line(4, 10), move(4, 4), line(10.25, 10.25), width(2), move(14, 20), line(20, 20), line(20, 14), move(20, 20), line(13.75, 13.75) };
    const minimize_2 = [_]Command{ width(2), move(4, 4), line(10, 10), move(10, 4.25), line(10, 10), line(4.25, 10), width(2), move(20, 20), line(14, 14), move(14, 19.75), line(14, 14), line(19.75, 14) };
    const orbit = [_]Command{ width(2), move(20.75, 9.75), cubic(21.5, 12.75, 20.75, 16, 18.25, 18.25), cubic(16, 20.75, 12.75, 21.5, 9.75, 20.75), move(3.25, 14.25), cubic(2.5, 11.25, 3.25, 8, 5.75, 5.75), cubic(8, 3.25, 11.25, 2.5, 14.25, 3.25), width(2), move(17, 5.75), cubic(17, 5, 17.75, 4.5, 18.25, 4.5), cubic(19, 4.5, 19.5, 5, 19.5, 5.75), cubic(19.5, 6.25, 19, 7, 18.25, 7), cubic(17.75, 7, 17, 6.25, 17, 5.75), width(2), move(4.5, 18.25), cubic(4.5, 17.75, 5, 17, 5.75, 17), cubic(6.25, 17, 7, 17.75, 7, 18.25), cubic(7, 19, 6.25, 19.5, 5.75, 19.5), cubic(5, 19.5, 4.5, 19, 4.5, 18.25), width(2), move(9.5, 12), cubic(9.5, 10.5, 10.5, 9.5, 12, 9.5), cubic(13.5, 9.5, 14.5, 10.5, 14.5, 12), cubic(14.5, 13.5, 13.5, 14.5, 12, 14.5), cubic(10.5, 14.5, 9.5, 13.5, 9.5, 12) };
    const pencil_line = pen_line;
    const sliders_horizontal = sliders;
    const sparkle = [_]Command{ width(2), move(10.5, 6), cubic(11, 3.75, 11.25, 3, 12, 3), cubic(12.75, 3, 13, 3.75, 13.5, 6), line(14.5, 9), cubic(14.5, 9.25, 14.5, 9.25, 14.5, 9.5), cubic(14.75, 9.5, 14.75, 9.5, 15, 9.5), line(18, 10.5), cubic(20.25, 11, 21, 11.25, 21, 12), cubic(21, 12.75, 20.25, 13, 18, 13.5), line(15, 14.5), cubic(14.75, 14.5, 14.75, 14.5, 14.5, 14.5), cubic(14.5, 14.75, 14.5, 14.75, 14.5, 15), line(13.5, 18), cubic(13, 20.25, 12.75, 21, 12, 21), cubic(11.25, 21, 11, 20.25, 10.5, 18), line(9.5, 15), cubic(9.5, 14.75, 9.5, 14.75, 9.5, 14.5), cubic(9.25, 14.5, 9.25, 14.5, 9, 14.5), line(6, 13.5), cubic(3.75, 13, 3, 12.75, 3, 12), cubic(3, 11.25, 3.75, 11, 6, 10.5), line(9, 9.5), cubic(9.25, 9.5, 9.25, 9.5, 9.5, 9.5), cubic(9.5, 9.25, 9.5, 9.25, 9.5, 9), line(10.5, 6) };

    const menu = [_]Command{ move(4, 6), line(20, 6), move(4, 12), line(20, 12), move(4, 18), line(20, 18) };
    const sidebar = [_]Command{ rect(3, 4, 18, 16), move(9, 4), line(9, 20) };
    const send_horizontal = send;
    const git_pull_request = git_pr;
    const refresh_cw = refresh;
    const trash_2 = trash;
    const triangle_alert = alert_triangle;
    const check_circle_2 = check_circle;
    const folder_git_2 = folder_git;
    const link_2 = link;
    const undo_2 = undo;
    const file_folder = folder;
    const file_generic = file;
    const plus = [_]Command{ move(12, 4), line(12, 20), move(4, 12), line(20, 12) };
    const search = [_]Command{ circle(10, 10, 6), move(15, 15), line(21, 21) };
    const send = [_]Command{ move(3, 4), line(21, 12), line(3, 20), line(6, 12), line(3, 4), move(6, 12), line(15, 12) };
    const stop = [_]Command{rect(6, 6, 12, 12)};
    const paperclip = [_]Command{ move(8, 13), line(14, 7), quad(17, 4, 19, 7), quad(21, 9, 18, 12), line(10, 20), quad(6, 23, 3, 19), quad(1, 16, 4, 13), line(14, 3), quad(18, 0, 21, 4) };
    const settings = [_]Command{ move(10, 3), line(14, 3), line(15, 6), line(18, 5), line(21, 9), line(19, 12), line(21, 15), line(18, 19), line(15, 18), line(14, 21), line(10, 21), line(9, 18), line(6, 19), line(3, 15), line(5, 12), line(3, 9), line(6, 5), line(9, 6), line(10, 3), circle(12, 12, 3) };
    const sun = [_]Command{ circle(12, 12, 4), move(12, 2), line(12, 5), move(12, 19), line(12, 22), move(2, 12), line(5, 12), move(19, 12), line(22, 12), move(5, 5), line(7, 7), move(17, 17), line(19, 19), move(19, 5), line(17, 7), move(7, 17), line(5, 19) };
    const moon = [_]Command{ move(19, 16), cubic(9, 18, 5, 11, 9, 4), cubic(1, 7, 2, 18, 10, 20), quad(16, 22, 19, 16) };
    const monitor = [_]Command{ rect(3, 4, 18, 13), move(12, 17), line(12, 21), move(8, 21), line(16, 21) };
    const terminal = [_]Command{ move(4, 6), line(10, 12), line(4, 18), move(12, 18), line(20, 18) };
    const globe = [_]Command{ circle(12, 12, 9), move(3, 12), line(21, 12), move(12, 3), quad(3, 12, 12, 21), quad(21, 12, 12, 3) };
    const browser = [_]Command{ rect(2, 4, 20, 16), move(2, 9), line(22, 9), move(5, 6), line(6, 6) };
    const folder = [_]Command{ move(3, 6), line(10, 6), line(12, 9), line(21, 9), line(21, 19), line(3, 19), line(3, 6) };
    const file = [_]Command{ move(6, 3), line(14, 3), line(19, 8), line(19, 21), line(6, 21), line(6, 3), move(14, 3), line(14, 8), line(19, 8) };
    const code = [_]Command{ move(8, 6), line(3, 12), line(8, 18), move(16, 6), line(21, 12), line(16, 18), move(14, 4), line(10, 20) };
    const git_branch = [_]Command{ circle(6, 5, 2), circle(6, 19, 2), circle(18, 7, 2), move(6, 7), line(6, 17), move(18, 9), quad(18, 14, 12, 14), quad(6, 14, 6, 17) };
    const git_commit = [_]Command{ move(2, 12), line(8, 12), circle(12, 12, 4), move(16, 12), line(22, 12) };
    const git_pr = [_]Command{ circle(6, 5, 2), circle(6, 19, 2), circle(18, 19, 2), move(6, 7), line(6, 17), move(18, 17), line(18, 11), quad(18, 6, 13, 6), move(16, 3), line(13, 6), line(16, 9) };
    const play = [_]Command{ move(7, 4), line(20, 12), line(7, 20), line(7, 4) };
    const pause = [_]Command{ width(3), move(8, 5), line(8, 19), move(16, 5), line(16, 19) };
    const refresh = [_]Command{ move(20, 9), cubic(16, 1, 7, 2, 4, 9), move(20, 4), line(20, 9), line(15, 9), move(4, 15), cubic(8, 23, 17, 22, 20, 15), move(4, 20), line(4, 15), line(9, 15) };
    const trash = [_]Command{ move(3, 6), line(21, 6), move(9, 6), line(9, 3), line(15, 3), line(15, 6), move(6, 6), line(7, 21), line(17, 21), line(18, 6), move(10, 10), line(10, 17), move(14, 10), line(14, 17) };
    const copy = [_]Command{ rect(8, 8, 12, 13), move(16, 5), line(16, 3), line(4, 3), line(4, 16), line(5, 16) };
    const check = [_]Command{ move(4, 12), line(9, 17), line(20, 6) };
    const x = [_]Command{ move(5, 5), line(19, 19), move(19, 5), line(5, 19) };
    const chevron_down = [_]Command{ move(5, 9), line(12, 16), line(19, 9) };
    const chevron_right = [_]Command{ move(9, 5), line(16, 12), line(9, 19) };
    const chevron_up = [_]Command{ move(5, 15), line(12, 8), line(19, 15) };
    const chevron_left = [_]Command{ move(15, 5), line(8, 12), line(15, 19) };
    const alert_triangle = [_]Command{ move(12, 3), line(22, 20), line(2, 20), line(12, 3), move(12, 9), line(12, 13), move(12, 16), line(12, 17) };
    const info = [_]Command{ circle(12, 12, 9), move(12, 11), line(12, 17), move(12, 7), line(12, 7) };
    const shield = [_]Command{ move(12, 3), quad(16, 6, 21, 6), line(20, 13), quad(19, 18, 12, 22), quad(5, 18, 4, 13), line(3, 6), quad(8, 6, 12, 3) };
    const plug = [_]Command{ move(7, 3), line(7, 8), move(15, 3), line(15, 8), move(4, 8), line(18, 8), move(6, 8), line(6, 12), quad(6, 17, 11, 17), quad(16, 17, 16, 12), line(16, 8), move(11, 17), line(11, 19), quad(11, 22, 8, 22) };
    const cpu = [_]Command{ rect(6, 6, 12, 12), rect(9, 9, 6, 6), move(9, 3), line(9, 6), move(15, 3), line(15, 6), move(9, 18), line(9, 21), move(15, 18), line(15, 21), move(3, 9), line(6, 9), move(3, 15), line(6, 15), move(18, 9), line(21, 9), move(18, 15), line(21, 15) };
    const database = [_]Command{ move(4, 6), cubic(4, 2, 20, 2, 20, 6), cubic(20, 10, 4, 10, 4, 6), line(4, 18), cubic(4, 22, 20, 22, 20, 18), line(20, 6), move(4, 12), cubic(4, 16, 20, 16, 20, 12) };
    const radio = [_]Command{ circle(12, 12, 1), move(8, 8), quad(4, 12, 8, 16), move(16, 8), quad(20, 12, 16, 16), move(5, 4), quad(0, 12, 5, 20), move(19, 4), quad(24, 12, 19, 20) };
    const archive = [_]Command{ rect(3, 4, 18, 5), move(5, 9), line(5, 20), line(19, 20), line(19, 9), move(10, 12), line(14, 12) };
    const layout_kanban = [_]Command{ rect(3, 4, 18, 16), move(9, 4), line(9, 20), move(15, 4), line(15, 20), move(5, 8), line(7, 8), move(11, 8), line(13, 8), move(11, 12), line(13, 12) };
    const workflow_dag = [_]Command{ rect(2, 9, 5, 6), rect(16, 3, 6, 5), rect(16, 16, 6, 5), move(7, 12), line(11, 12), line(11, 6), line(16, 6), move(11, 12), line(11, 19), line(16, 19) };
    const sparkles = [_]Command{ move(10, 6), quad(11, 12, 17, 13), quad(11, 14, 10, 20), quad(9, 14, 3, 13), quad(9, 12, 10, 6), move(18, 2), quad(19, 5, 22, 6), quad(19, 7, 18, 10), quad(17, 7, 14, 6), quad(17, 5, 18, 2) };
    const star = [_]Command{ move(12, 3), line(15, 9), line(22, 10), line(17, 15), line(18, 22), line(12, 18), line(6, 22), line(7, 15), line(2, 10), line(9, 9), line(12, 3) };
    const star_filled = star;
    const sparkles_filled = sparkles;
    const gemini_filled = gemini;
    const pin = [_]Command{ move(14, 3), line(21, 10), line(18, 11), line(14, 15), line(14, 18), line(6, 10), line(9, 10), line(13, 6), line(14, 3), move(10, 14), line(4, 20) };
    const external_link = [_]Command{ move(13, 4), line(20, 4), line(20, 11), move(20, 4), line(10, 14), move(9, 6), line(4, 6), line(4, 20), line(18, 20), line(18, 15) };
    const codex = [_]Command{ move(12, 9), line(16, 7), quad(19, 6, 20, 10), quad(22, 16, 17, 18), line(12, 15), move(14.5, 10.5), line(18.5, 13), quad(20.5, 15, 17.5, 18), quad(13.5, 22.5, 9.5, 19.5), line(9.5, 13.5), move(14.5, 13.5), line(14.5, 18), quad(13.5, 21, 9.5, 20), quad(3.5, 18.5, 4.5, 13.5), line(9.5, 10.5), move(12, 15), line(8, 17), quad(5, 18, 4, 14), quad(2, 8, 7, 6), line(12, 9), move(9.5, 13.5), line(5.5, 11), quad(3.5, 9, 6.5, 6), quad(10.5, 1.5, 14.5, 4.5), line(14.5, 10.5), move(9.5, 10.5), line(9.5, 6), quad(10.5, 3, 14.5, 4), quad(20.5, 5.5, 19.5, 10.5), line(14.5, 13.5) };
    const claude = [_]Command{ width(2), move(12, 12), line(9, 2), move(12, 12), line(15, 3), move(12, 12), line(20, 5), move(12, 12), line(22, 11), move(12, 12), line(20, 16), move(12, 12), line(16, 21), move(12, 12), line(10, 22), move(12, 12), line(5, 19), move(12, 12), line(2, 14), move(12, 12), line(3, 8), move(12, 12), line(5, 4) };
    const agy = [_]Command{ move(2, 17), cubic(7, 17, 8, 5, 13, 5), cubic(17, 5, 16, 16, 22, 17), move(5, 20), quad(12, 16, 19, 20) };
    const gemini = [_]Command{ move(12, 2), quad(14, 10, 22, 12), quad(14, 14, 12, 22), quad(10, 14, 2, 12), quad(10, 10, 12, 2) };
    const pi = [_]Command{ width(2), move(3, 6), line(21, 6), move(9, 6), line(9, 15), quad(9, 19, 6, 20), move(15, 6), line(15, 16), quad(15, 21, 20, 18) };
    const dim = [_]Command{ move(12, 2), line(21, 7), line(21, 17), line(12, 22), line(3, 17), line(3, 7), line(12, 2), move(12, 8), line(16, 10), line(16, 14), line(12, 16), line(8, 14), line(8, 10), line(12, 8) };
    const kephal = [_]Command{ move(13, 8), cubic(9, 2, 2, 6, 2, 12), cubic(2, 18, 8, 20, 13, 15), cubic(16, 12, 17, 8, 20, 9), move(4, 15), cubic(8, 18, 10, 13, 13, 10), move(18, 12), quad(19, 15, 22, 16), quad(19, 17, 18, 20), quad(17, 17, 14, 16), quad(17, 15, 18, 12) };
    const rocket = [_]Command{ move(7, 12), quad(10, 5, 21, 3), quad(21, 14, 14, 17), line(7, 12), move(8, 10), line(4, 10), line(2, 15), line(7, 14), move(14, 17), line(13, 22), line(18, 19), line(18, 15), circle(16, 8, 2), move(5, 17), line(2, 21) };
    const box = [_]Command{ move(12, 3), line(21, 7), line(21, 17), line(12, 22), line(3, 17), line(3, 7), line(12, 3), move(3, 7), line(12, 12), line(21, 7), move(12, 12), line(12, 22) };
    const layers = [_]Command{ move(2, 8), line(12, 3), line(22, 8), line(12, 13), line(2, 8), move(3, 13), line(12, 18), line(21, 13), move(5, 18), line(12, 22), line(19, 18) };
    const wrench = [_]Command{ move(20, 3), quad(12, 1, 12, 9), line(4, 17), quad(1, 21, 6, 21), line(15, 12), quad(23, 14, 22, 6), line(18, 9), line(15, 6), line(20, 3) };
    const flame = [_]Command{ move(12, 2), cubic(13, 9, 20, 9, 20, 15), cubic(20, 23, 5, 24, 4, 16), quad(3, 12, 8, 8), quad(7, 13, 10, 13), quad(14, 10, 12, 2) };
    const activity = [_]Command{ move(2, 12), line(6, 12), line(9, 4), line(14, 20), line(17, 12), line(22, 12) };
    const align_left = [_]Command{ move(3, 5), line(21, 5), move(3, 10), line(16, 10), move(3, 15), line(20, 15), move(3, 20), line(13, 20) };
    const app_window = browser;
    const arrow_left = [_]Command{ move(20, 12), line(4, 12), move(10, 6), line(4, 12), line(10, 18) };
    const arrow_right = [_]Command{ move(4, 12), line(20, 12), move(14, 6), line(20, 12), line(14, 18) };
    const arrow_up = [_]Command{ move(12, 20), line(12, 4), move(6, 10), line(12, 4), line(18, 10) };
    const arrow_up_circle = [_]Command{ circle(12, 12, 9), move(12, 17), line(12, 7), move(8, 11), line(12, 7), line(16, 11) };
    const ban = [_]Command{ circle(12, 12, 9), move(6, 6), line(18, 18) };
    const bar_chart = [_]Command{ move(3, 4), line(3, 20), line(21, 20), move(7, 16), line(7, 12), move(12, 16), line(12, 6), move(17, 16), line(17, 9) };
    const blocks = [_]Command{ rect(3, 3, 7, 7), rect(3, 14, 7, 7), rect(14, 14, 7, 7), rect(14, 3, 7, 7) };
    const book_open = [_]Command{ move(12, 6), quad(7, 3, 2, 5), line(2, 18), quad(7, 16, 12, 20), quad(17, 16, 22, 18), line(22, 5), quad(17, 3, 12, 6), line(12, 20) };
    const bot = [_]Command{ rect(3, 8, 18, 12), move(12, 8), line(12, 4), circle(12, 3, 1), move(7, 12), line(7, 14), move(17, 12), line(17, 14), move(9, 17), line(15, 17) };
    const brain = [_]Command{ move(12, 4), cubic(6, 1, 4, 6, 5, 8), cubic(1, 9, 2, 15, 5, 16), cubic(4, 20, 8, 22, 12, 19), cubic(16, 22, 20, 20, 19, 16), cubic(22, 15, 23, 9, 19, 8), cubic(20, 4, 15, 1, 12, 4), line(12, 19), move(5, 8), quad(9, 8, 9, 11), move(19, 13), quad(15, 12, 15, 16) };
    const camera = [_]Command{ move(3, 7), line(8, 7), line(10, 4), line(15, 4), line(17, 7), line(21, 7), line(21, 20), line(3, 20), line(3, 7), circle(12, 13, 4) };
    const check_circle = [_]Command{ circle(12, 12, 9), move(7, 12), line(10, 15), line(17, 8) };
    const chevrons_down_up = [_]Command{ move(7, 3), line(12, 8), line(17, 3), move(7, 21), line(12, 16), line(17, 21) };
    const chevrons_up_down = [_]Command{ move(7, 9), line(12, 4), line(17, 9), move(7, 15), line(12, 20), line(17, 15) };
    const circle_alert = [_]Command{ circle(12, 12, 9), move(12, 7), line(12, 13), move(12, 17), line(12, 17) };
    const circle_help = [_]Command{ circle(12, 12, 9), move(8, 9), quad(8, 5, 13, 6), quad(18, 8, 14, 11), quad(11, 12, 12, 14), move(12, 17), line(12, 17) };
    const circle_pause = [_]Command{ circle(12, 12, 9), move(9, 8), line(9, 16), move(15, 8), line(15, 16) };
    const circle_stop = [_]Command{ circle(12, 12, 9), rect(9, 9, 6, 6) };
    const clock = [_]Command{ circle(12, 12, 9), move(12, 6), line(12, 12), line(16, 15) };
    const coins = [_]Command{ circle(9, 9, 6), move(17, 10), cubic(24, 13, 20, 23, 13, 21), quad(10, 21, 8, 18) };
    const columns_2 = [_]Command{ rect(3, 4, 18, 16), move(12, 4), line(12, 20) };
    const command = [_]Command{ rect(8, 8, 8, 8), move(8, 8), quad(2, 9, 3, 5), quad(3, 1, 7, 3), quad(8, 4, 8, 8), move(16, 8), quad(15, 2, 19, 3), quad(23, 3, 21, 7), quad(20, 8, 16, 8), move(16, 16), quad(22, 15, 21, 19), quad(21, 23, 17, 21), quad(16, 20, 16, 16), move(8, 16), quad(9, 22, 5, 21), quad(1, 21, 3, 17), quad(4, 16, 8, 16) };
    const contrast = [_]Command{ circle(12, 12, 9), move(12, 3), line(12, 21), move(15, 5), line(15, 19), move(18, 7), line(18, 17) };
    const corner_down_right = [_]Command{ move(5, 4), line(5, 12), quad(5, 16, 9, 16), line(20, 16), move(15, 11), line(20, 16), line(15, 21) };
    const corner_left_up = [_]Command{ move(20, 18), line(12, 18), quad(8, 18, 8, 14), line(8, 4), move(3, 9), line(8, 4), line(13, 9) };
    const download = [_]Command{ move(12, 3), line(12, 15), move(7, 10), line(12, 15), line(17, 10), move(4, 16), line(4, 21), line(20, 21), line(20, 16) };
    const ellipsis = [_]Command{ circle(4, 12, 1), circle(12, 12, 1), circle(20, 12, 1) };
    const eye = [_]Command{ move(2, 12), quad(12, 0, 22, 12), quad(12, 24, 2, 12), circle(12, 12, 3) };
    const file_diff = file ++ [_]Command{ move(9, 12), line(15, 12), move(12, 10), line(12, 14), move(9, 17), line(15, 17) };
    const file_text = file ++ [_]Command{ move(9, 12), line(16, 12), move(9, 16), line(15, 16) };
    const flask_conical = [_]Command{ move(8, 3), line(16, 3), move(10, 3), line(10, 10), line(3, 20), quad(3, 21, 5, 21), line(19, 21), quad(21, 21, 21, 20), line(14, 10), line(14, 3), move(7, 15), line(17, 15) };
    const folder_git = folder ++ [_]Command{ move(8, 11), line(8, 16), move(8, 15), quad(12, 15, 13, 12), circle(14, 12, 1) };
    const folder_kanban = folder ++ [_]Command{ move(7, 12), line(7, 16), move(12, 12), line(12, 14), move(17, 12), line(17, 15) };
    const folder_open = [_]Command{ move(3, 18), line(2, 5), line(10, 5), line(12, 8), line(20, 8), line(20, 10), move(3, 19), line(6, 11), line(22, 11), line(19, 19), line(3, 19) };
    const folder_plus = folder ++ [_]Command{ move(12, 11), line(12, 17), move(9, 14), line(15, 14) };
    const folder_tree = [_]Command{ rect(3, 3, 7, 5), rect(14, 11, 7, 4), rect(14, 18, 7, 4), move(6, 8), line(6, 20), line(14, 20), move(6, 13), line(14, 13) };
    const gauge = [_]Command{ move(4, 18), cubic(0, 9, 6, 3, 12, 3), cubic(18, 3, 24, 9, 20, 18), line(4, 18), move(12, 15), line(17, 9) };
    const git_compare = [_]Command{ circle(6, 5, 2), circle(18, 19, 2), move(6, 7), line(6, 17), line(10, 17), move(8, 14), line(11, 17), line(8, 20), move(18, 17), line(18, 7), line(14, 7), move(16, 4), line(13, 7), line(16, 10) };
    const git_fork = [_]Command{ circle(5, 5, 2), circle(19, 5, 2), circle(12, 20, 2), move(5, 7), quad(5, 12, 12, 13), quad(19, 12, 19, 7), move(12, 13), line(12, 18) };
    const hammer = [_]Command{ move(12, 4), line(16, 3), line(22, 9), line(18, 13), line(15, 10), line(6, 20), quad(4, 22, 2, 19), line(12, 8), line(9, 6), line(12, 4) };
    const hard_drive = [_]Command{ move(6, 5), line(18, 5), line(22, 15), line(22, 20), line(2, 20), line(2, 15), line(6, 5), move(2, 15), line(22, 15), move(17, 18), line(19, 18) };
    const history = [_]Command{ move(3, 10), quad(5, 2, 13, 3), cubic(22, 4, 24, 18, 15, 21), quad(8, 23, 4, 17), move(3, 4), line(3, 10), line(9, 10), move(12, 7), line(12, 12), line(16, 14) };
    const image = [_]Command{ rect(3, 3, 18, 18), circle(8, 8, 2), move(3, 18), line(9, 12), line(13, 16), line(17, 11), line(21, 15) };
    const image_off = image ++ [_]Command{ move(2, 2), line(22, 22) };
    const inbox = [_]Command{ move(6, 4), line(18, 4), line(22, 15), line(22, 20), line(2, 20), line(2, 15), line(6, 4), move(3, 14), line(8, 14), line(10, 17), line(14, 17), line(16, 14), line(21, 14) };
    const keyboard = [_]Command{ rect(2, 5, 20, 14), move(5, 9), line(6, 9), move(9, 9), line(10, 9), move(13, 9), line(14, 9), move(17, 9), line(18, 9), move(6, 13), line(8, 13), move(11, 13), line(13, 13), move(16, 13), line(18, 13), move(8, 16), line(15, 16) };
    const key_round = [_]Command{ circle(8, 9, 5), move(12, 12), line(21, 19), line(19, 21), line(16, 18), line(14, 20), line(12, 18), line(14, 16) };
    const link = [_]Command{ move(10, 7), line(12, 5), cubic(18, 0, 24, 7, 18, 12), line(15, 15), move(14, 17), line(12, 19), cubic(6, 24, 0, 17, 6, 12), line(9, 9), move(8, 16), line(16, 8) };
    const list_checks = [_]Command{ move(2, 6), line(4, 8), line(8, 4), move(11, 6), line(21, 6), move(2, 15), line(4, 17), line(8, 13), move(11, 15), line(21, 15) };
    const list_filter = [_]Command{ move(3, 6), line(21, 6), move(6, 12), line(18, 12), move(9, 18), line(15, 18) };
    const loader = [_]Command{ move(12, 3), cubic(17, 3, 21, 7, 21, 12), cubic(21, 17, 17, 21, 12, 21), cubic(7, 21, 3, 17, 3, 12) };
    const locate_fixed = [_]Command{ circle(12, 12, 6), circle(12, 12, 2), move(12, 2), line(12, 6), move(12, 18), line(12, 22), move(2, 12), line(6, 12), move(18, 12), line(22, 12) };
    const lock = [_]Command{ rect(5, 11, 14, 10), move(8, 11), line(8, 7), cubic(8, 1, 16, 1, 16, 7), line(16, 11), move(12, 15), line(12, 17) };
    const maximize = [_]Command{ width(2.3), rect(3.5, 3.5, 17, 17) };
    const restore = [_]Command{ width(2.3), rect(3.5, 7, 13.5, 13.5), move(7.5, 7), line(7.5, 3.5), line(20.5, 3.5), line(20.5, 16.5), line(17, 16.5) };
    const message_circle = [_]Command{ circle(12, 11.5, 8.5), move(4.5, 16), line(2.5, 21.5), line(8, 19.5) };
    const message_square = [_]Command{ move(3, 3), line(21, 3), line(21, 17), line(10, 17), line(4, 21), line(4, 17), line(3, 17), line(3, 3) };
    const minimize = [_]Command{ width(2.4), move(3, 12), line(21, 12) };
    const window_close = [_]Command{ width(2.4), move(4.5, 4.5), line(19.5, 19.5), move(19.5, 4.5), line(4.5, 19.5) };
    const mouse_pointer_click = [_]Command{ move(7, 6), line(11, 21), line(14, 15), line(21, 13), line(7, 6), move(2, 7), line(4, 8), move(8, 2), line(9, 4), move(3, 2), line(5, 4) };
    const palette = [_]Command{ move(20, 14), quad(15, 13, 15, 17), quad(16, 22, 11, 21), cubic(0, 20, 0, 5, 10, 3), cubic(20, 0, 24, 12, 20, 14), circle(7, 11, 1), circle(10, 7, 1), circle(15, 7, 1) };
    const panel_bottom = [_]Command{ rect(3, 4, 18, 16), move(3, 14), line(21, 14) };
    const panel_left = sidebar;
    const panel_left_close = sidebar ++ [_]Command{ move(16, 9), line(13, 12), line(16, 15) };
    const sidebar_collapse = panel_left_close;
    const panel_right = [_]Command{ rect(3, 4, 18, 16), move(15, 4), line(15, 20) };
    const panel_right_open = panel_right ++ [_]Command{ move(7, 9), line(10, 12), line(7, 15) };
    const panels_top_left = sidebar ++ [_]Command{ move(9, 10), line(21, 10) };
    const pencil = [_]Command{ move(3, 20), line(5, 14), line(16, 3), quad(18, 1, 21, 5), line(9, 18), line(3, 20), move(14, 5), line(18, 9) };
    const pen_line = pencil ++ [_]Command{ move(12, 21), line(21, 21) };
    const power = [_]Command{ move(12, 2), line(12, 12), move(7, 5), cubic(0, 10, 3, 21, 12, 21), cubic(21, 21, 24, 10, 17, 5) };
    const puzzle = [_]Command{ move(3, 4), line(8, 4), cubic(7, 0, 15, 0, 14, 4), line(20, 4), line(20, 9), cubic(24, 8, 24, 16, 20, 15), line(20, 21), line(14, 21), cubic(15, 16, 7, 16, 8, 21), line(3, 21), line(3, 15), cubic(7, 16, 7, 8, 3, 9), line(3, 4) };
    const radar = [_]Command{ circle(12, 12, 9), circle(12, 12, 5), move(12, 12), line(20, 4) };
    const rotate_ccw = [_]Command{ move(3, 4), line(3, 10), line(9, 10), move(3, 10), cubic(5, 1, 19, 0, 21, 11), cubic(23, 21, 9, 24, 5, 17) };
    const rotate_cw = [_]Command{ move(21, 4), line(21, 10), line(15, 10), move(21, 10), cubic(19, 1, 5, 0, 3, 11), cubic(1, 21, 15, 24, 19, 17) };
    const save = [_]Command{ move(3, 3), line(17, 3), line(21, 7), line(21, 21), line(3, 21), line(3, 3), move(7, 3), line(7, 9), line(16, 9), line(16, 3), rect(7, 14, 10, 7) };
    const scroll_text = [_]Command{ move(6, 3), line(18, 3), quad(21, 3, 21, 7), line(17, 7), line(17, 18), quad(17, 21, 14, 21), line(5, 21), quad(2, 21, 2, 17), line(6, 17), line(6, 3), move(9, 9), line(14, 9), move(9, 13), line(13, 13) };
    const shield_alert = shield ++ [_]Command{ move(12, 8), line(12, 13), move(12, 16), line(12, 16) };
    const shield_check = shield ++ [_]Command{ move(8, 12), line(11, 15), line(16, 9) };
    const shield_off = shield ++ [_]Command{ move(2, 2), line(22, 22) };
    const shuffle = [_]Command{ move(3, 6), line(6, 6), cubic(11, 6, 13, 18, 18, 18), line(21, 18), move(17, 14), line(21, 18), line(17, 22), move(3, 18), quad(7, 18, 9, 15), move(14, 9), quad(16, 6, 21, 6), move(17, 2), line(21, 6), line(17, 10) };
    const skip_forward = [_]Command{ move(4, 5), line(16, 12), line(4, 19), line(4, 5), move(20, 5), line(20, 19) };
    const slash = [_]Command{ move(5, 20), line(19, 4) };
    const sliders = [_]Command{ move(4, 7), line(9, 7), circle(12, 7, 3), move(15, 7), line(21, 7), move(4, 17), line(12, 17), circle(15, 17, 3), move(18, 17), line(21, 17) };
    const square = [_]Command{rect(4, 4, 16, 16)};
    const square_pen = [_]Command{ move(11, 4), line(4, 4), line(4, 20), line(20, 20), line(20, 13), move(9, 15), line(10, 11), line(19, 2), line(22, 5), line(13, 14), line(9, 15) };
    const square_terminal = [_]Command{ rect(2, 4, 20, 16), move(6, 8), line(10, 12), line(6, 16), move(13, 16), line(18, 16) };
    const undo = [_]Command{ move(3, 5), line(3, 12), line(10, 12), move(3, 12), quad(8, 5, 14, 7), cubic(22, 9, 22, 17, 18, 20) };
    const unlock = [_]Command{ rect(5, 11, 14, 10), move(8, 11), line(8, 7), cubic(8, 1, 16, 1, 16, 7), move(12, 15), line(12, 17) };
    const upload = [_]Command{ move(12, 16), line(12, 3), move(7, 8), line(12, 3), line(17, 8), move(4, 16), line(4, 21), line(20, 21), line(20, 16) };
    const user_check = [_]Command{ circle(8, 7, 4), move(2, 20), quad(2, 13, 8, 13), quad(12, 13, 14, 16), move(15, 10), line(17, 12), line(22, 6) };
    const users = [_]Command{ circle(9, 7, 4), move(2, 20), quad(2, 13, 9, 13), quad(16, 13, 16, 20), move(16, 4), quad(23, 7, 17, 11), move(18, 14), quad(22, 15, 22, 20) };
    const user_x = [_]Command{ circle(8, 7, 4), move(2, 20), quad(2, 13, 8, 13), quad(12, 13, 14, 16), move(16, 6), line(22, 12), move(22, 6), line(16, 12) };
    const wand_sparkles = [_]Command{ move(3, 19), line(15, 7), line(18, 10), line(6, 22), line(3, 19), move(11, 11), line(14, 14), move(6, 2), line(6, 7), move(3, 5), line(9, 5), move(19, 2), line(19, 6), move(17, 4), line(22, 4) };
    const webhook = [_]Command{ circle(6, 17, 4), circle(18, 17, 4), circle(12, 6, 4), move(6, 17), line(10, 10), move(14, 10), line(18, 17), move(10, 18), line(14, 18) };
    const wifi = [_]Command{ move(2, 8), quad(12, 0, 22, 8), move(5, 12), quad(12, 6, 19, 12), move(8, 16), quad(12, 12, 16, 16), circle(12, 19, 1) };
    const wifi_off = wifi ++ [_]Command{ move(2, 2), line(22, 22) };
    const zap = [_]Command{ move(14, 2), line(4, 14), line(11, 14), line(10, 22), line(20, 9), line(13, 9), line(14, 2) };
    const zoom_in = search ++ [_]Command{ move(7, 10), line(13, 10), move(10, 7), line(10, 13) };
    const zoom_out = search ++ [_]Command{ move(7, 10), line(13, 10) };
    const sandbox = shield;
    const extensions = puzzle;
    const usage = bar_chart;
    const storage = database;
    const relay = radio;
    const file_go = [_]Command{ move(2, 9), line(6, 9), move(3, 12), line(6, 12), move(12, 8), quad(7, 6, 7, 12), quad(7, 18, 13, 16), line(13, 12), line(10, 12), circle(18, 12, 4) };
    const file_ts = [_]Command{ rect(3, 3, 18, 18), move(5, 10), line(12, 10), move(9, 10), line(9, 18), move(18, 11), cubic(14, 8, 12, 14, 16, 14), cubic(20, 15, 18, 20, 14, 17) };
    const file_js = [_]Command{ rect(3, 3, 18, 18), move(10, 10), line(10, 16), quad(9, 20, 6, 17), move(18, 11), cubic(14, 8, 12, 14, 16, 14), cubic(20, 15, 18, 20, 14, 17) };
    const file_tsx = [_]Command{ circle(12, 12, 2), move(2, 12), cubic(2, 6, 22, 6, 22, 12), cubic(22, 18, 2, 18, 2, 12), move(7, 3), cubic(12, 0, 23, 20, 17, 21), cubic(12, 24, 1, 4, 7, 3), move(17, 3), cubic(23, 4, 12, 24, 7, 21), cubic(1, 20, 12, 0, 17, 3) };
    const file_jsx = file_tsx;
    const file_vue = [_]Command{ move(2, 4), line(7, 4), line(12, 13), line(17, 4), line(22, 4), line(12, 21), line(2, 4), move(8, 4), line(12, 10), line(16, 4) };
    const file_svelte = [_]Command{ move(19, 4), quad(15, 1, 10, 5), line(6, 8), quad(2, 12, 6, 15), move(17, 8), quad(15, 6, 12, 8), line(9, 10), quad(6, 12, 10, 13), line(14, 11), quad(18, 10, 18, 13), quad(19, 16, 15, 18), line(11, 21), quad(6, 23, 4, 19) };
    const file_html = code;
    const file_css = [_]Command{ move(8, 4), line(6, 20), move(17, 4), line(15, 20), move(3, 9), line(21, 9), move(3, 15), line(21, 15) };
    const file_scss = file_css ++ [_]Command{ move(19, 18), line(21, 20) };
    const file_json = [_]Command{ move(9, 3), quad(6, 3, 6, 7), line(6, 9), quad(6, 12, 3, 12), quad(6, 12, 6, 15), line(6, 17), quad(6, 21, 9, 21), move(15, 3), quad(18, 3, 18, 7), line(18, 9), quad(18, 12, 21, 12), quad(18, 12, 18, 15), line(18, 17), quad(18, 21, 15, 21) };
    const file_markdown = [_]Command{ rect(2, 5, 20, 14), move(5, 15), line(5, 9), line(8, 12), line(11, 9), line(11, 15), move(17, 9), line(17, 15), move(14, 12), line(17, 15), line(20, 12) };
    const file_python = [_]Command{ move(6, 11), line(6, 6), quad(6, 3, 10, 3), line(14, 3), quad(17, 3, 17, 6), line(17, 10), quad(17, 12, 14, 12), line(10, 12), quad(7, 12, 7, 15), line(7, 17), line(4, 17), quad(1, 17, 2, 12), quad(2, 9, 6, 9), move(18, 13), line(18, 18), quad(18, 21, 14, 21), line(10, 21), quad(7, 21, 7, 18), move(18, 15), quad(22, 15, 22, 12), quad(23, 7, 19, 7), circle(10, 6, 1), circle(14, 18, 1) };
    const file_rust = [_]Command{ circle(12, 12, 9), move(8, 17), line(8, 7), line(13, 7), quad(19, 9, 13, 12), line(8, 12), move(12, 12), line(17, 17) };
    const file_shell = square_terminal;
    const file_env = key_round;
    const file_config = sliders;
    const file_sql = database;
    const file_docker = [_]Command{ rect(3, 10, 3, 3), rect(7, 10, 3, 3), rect(11, 10, 3, 3), rect(7, 6, 3, 3), rect(11, 6, 3, 3), move(2, 15), line(16, 15), quad(19, 15, 20, 11), line(22, 12), quad(21, 21, 10, 21), quad(4, 21, 2, 15) };
    const file_git = git_branch;
    const file_lock = lock;
    const file_c = [_]Command{ move(19, 6), cubic(8, 0, 2, 8, 4, 15), quad(7, 24, 19, 18) };
    const file_java = [_]Command{ move(5, 11), line(17, 11), line(16, 16), quad(12, 20, 7, 16), line(5, 11), move(17, 12), quad(23, 10, 19, 15), line(17, 15), move(3, 20), line(20, 20), move(9, 8), quad(7, 6, 11, 3), move(13, 8), quad(16, 6, 15, 4) };
    const file_kotlin = [_]Command{ move(4, 3), line(21, 3), line(12, 12), line(21, 21), line(4, 21), line(4, 3), move(4, 15), line(15, 3) };
    const file_swift = [_]Command{ move(3, 6), quad(11, 13, 15, 13), line(8, 4), quad(14, 9, 18, 10), line(16, 3), quad(23, 9, 20, 16), line(22, 20), line(17, 18), quad(9, 23, 3, 15), quad(8, 18, 12, 16), line(3, 6) };
    const file_ruby = [_]Command{ move(7, 4), line(18, 4), line(22, 10), line(12, 21), line(2, 10), line(7, 4), move(2, 10), line(22, 10), move(7, 4), line(9, 10), line(12, 21), line(16, 10), line(18, 4) };
    const file_php = [_]Command{ move(2, 12), cubic(2, 4, 22, 4, 22, 12), cubic(22, 20, 2, 20, 2, 12), move(6, 15), line(8, 9), quad(14, 9, 11, 12), line(7, 12), move(14, 9), line(13, 14), move(14, 11), line(17, 11), line(16, 14) };
    const file_graphql = [_]Command{ move(12, 3), line(21, 17), line(3, 17), line(12, 3), move(3, 8), line(12, 3), line(21, 8), line(21, 17), line(12, 22), line(3, 17), line(3, 8) };
    const file_svg = [_]Command{ move(3, 17), quad(8, 3, 20, 7), move(4, 11), line(4, 17), line(10, 17), move(14, 7), line(20, 7), line(20, 13) };
    const file_image = image;
    const file_pdf = file ++ [_]Command{ move(8, 17), quad(11, 14, 12, 10), quad(12, 15, 16, 16), quad(12, 15, 8, 17) };
    const file_sheet = [_]Command{ rect(3, 4, 18, 16), move(3, 9), line(21, 9), move(3, 14), line(21, 14), move(10, 4), line(10, 20) };
    const file_doc = file_text;
    const file_slide = [_]Command{ rect(3, 4, 18, 13), move(10, 7), line(16, 11), line(10, 14), line(10, 7), move(12, 17), line(12, 21), move(8, 21), line(16, 21) };
    const file_zig = [_]Command{ move(3, 6), line(12, 6), line(8, 11), line(18, 6), line(21, 6), line(16, 14), line(21, 14), line(18, 18), line(10, 18), line(14, 13), line(4, 18), line(2, 18), line(7, 10), line(3, 10), line(3, 6) };
    const magpie = [_]Command{ move(3, 18), line(10, 7), quad(12, 2, 16, 5), line(19, 7), line(22, 6), line(20, 11), quad(21, 15, 16, 16), line(14, 21), line(11, 17), line(6, 19), line(9, 15), line(3, 18), circle(15, 7, 1) };
    const opencode = [_]Command{ rect(4, 3, 16, 18), rect(8, 7, 8, 10) };
    const scissors = [_]Command{ circle(6, 6, 3), circle(6, 18, 3), move(20, 4), line(8, 16), move(14, 14), line(20, 20), move(8, 8), line(12, 12) };
    const clipboard = [_]Command{ rect(8, 2, 8, 4), move(16, 4), line(18, 4), quad(20, 4, 20, 6), line(20, 20), quad(20, 22, 18, 22), line(6, 22), quad(4, 22, 4, 20), line(4, 6), quad(4, 4, 6, 4), line(8, 4) };
    const infinity = [_]Command{
        width(2),
        move(6.75, 15.75),
        cubic(11, 15.75, 13, 8.25, 17.25, 8.25),
        cubic(19.25, 8.25, 21, 10, 21, 12),
        cubic(21, 14, 19.25, 15.75, 17.25, 15.75),
        cubic(13, 15.75, 11, 8.25, 6.75, 8.25),
        cubic(4.75, 8.25, 3, 10, 3, 12),
        cubic(3, 14, 4.75, 15.75, 6.75, 15.75),
    };
};

pub fn geometry(id: IconId) []const Command {
    return switch (id) {
        inline else => |key| &@field(shapes, @tagName(key)),
    };
}

pub const Point = struct {
    x: f32,
    y: f32,

    fn midpoint(a: Point, b: Point) Point {
        return .{ .x = (a.x + b.x) * 0.5, .y = (a.y + b.y) * 0.5 };
    }
};
/// Decode a command operand into the icon's 24-unit coordinate space.
pub fn toUnits(n: u8) f32 {
    return @as(f32, @floatFromInt(n)) * 0.25;
}
fn point(x: u8, y: u8) Point {
    return .{ .x = toUnits(x), .y = toUnits(y) };
}
fn distanceSquared(p: Point, a: Point, b: Point) f32 {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const len2 = dx * dx + dy * dy;
    const t = if (len2 == 0) 0 else std.math.clamp(((p.x - a.x) * dx + (p.y - a.y) * dy) / len2, 0, 1);
    const x = p.x - (a.x + t * dx);
    const y = p.y - (a.y + t * dy);
    return x * x + y * y;
}

/// A round-capped stroke in normalized icon coordinates, ready for a scene's
/// distance-field shader. For joins, combine coverage using maximum.
pub const Segment = struct {
    a: Point,
    b: Point,
    stroke_width: f32,

    pub fn coverage(self: Segment, center: Point, pixel_width: f32) f32 {
        const d = @sqrt(distanceSquared(center, self.a, self.b));
        return std.math.clamp(0.5 + (self.stroke_width * 0.5 - d) / pixel_width, 0, 1);
    }
};

const Stroker = struct {
    allocator: Allocator,
    segments: std.ArrayList(Segment) = .empty,
    last: Point = .{ .x = 0, .y = 0 },
    pen: f32 = 1.75,
    tolerance: f32,

    fn to(self: *Stroker, end: Point) !void {
        try self.segments.append(self.allocator, .{ .a = self.last, .b = end, .stroke_width = self.pen });
        self.last = end;
    }

    fn bezier(self: *Stroker, c1: Point, c2: Point, end: Point, depth: usize) Allocator.Error!void {
        const limit = self.tolerance * self.tolerance;
        if (depth == 12 or (distanceSquared(c1, self.last, end) <= limit and distanceSquared(c2, self.last, end) <= limit)) {
            return self.to(end);
        }
        const a = self.last.midpoint(c1);
        const b = c1.midpoint(c2);
        const c = c2.midpoint(end);
        const d = a.midpoint(b);
        const e = b.midpoint(c);
        try self.bezier(a, d, d.midpoint(e), depth + 1);
        try self.bezier(e, c, end, depth + 1);
    }

    fn draw(self: *Stroker, cmd: Command) !void {
        switch (cmd) {
            .moveTo => |p| self.last = point(p[0], p[1]),
            .lineTo => |p| try self.to(point(p[0], p[1])),
            .stroke_width => |w| self.pen = toUnits(w),
            .quadTo => |p| {
                const q = point(p[0], p[1]);
                const end = point(p[2], p[3]);
                const c1: Point = .{ .x = (self.last.x + 2 * q.x) / 3, .y = (self.last.y + 2 * q.y) / 3 };
                const c2: Point = .{ .x = (end.x + 2 * q.x) / 3, .y = (end.y + 2 * q.y) / 3 };
                try self.bezier(c1, c2, end, 0);
            },
            .cubicTo => |p| try self.bezier(point(p[0], p[1]), point(p[2], p[3]), point(p[4], p[5]), 0),
            .rect => |p| {
                const saved = self.last;
                const origin = point(p[0], p[1]);
                const w = toUnits(p[2]);
                const h = toUnits(p[3]);
                self.last = origin;
                try self.to(.{ .x = origin.x + w, .y = origin.y });
                try self.to(.{ .x = origin.x + w, .y = origin.y + h });
                try self.to(.{ .x = origin.x, .y = origin.y + h });
                try self.to(origin);
                self.last = saved;
            },
            .circle => |p| {
                const saved = self.last;
                const center = point(p[0], p[1]);
                const r = toUnits(p[2]);
                // A chord's sagitta bounds its deviation from the circle.
                var n: usize = 8;
                while (n < 4096 and r * (1 - @cos(std.math.pi / @as(f32, @floatFromInt(n)))) > self.tolerance) n *= 2;
                const first: Point = .{ .x = center.x + r, .y = center.y };
                self.last = first;
                for (1..n) |i| {
                    const angle = (2 * std.math.pi) * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
                    try self.to(.{ .x = center.x + r * @cos(angle), .y = center.y + r * @sin(angle) });
                }
                try self.to(first);
                self.last = saved;
            },
        }
    }
};

/// Tolerance is the maximum chord error in icon units. Caller owns the result.
pub fn tessellate(allocator: Allocator, id: IconId, tolerance: f32) ![]Segment {
    if (!std.math.isFinite(tolerance) or tolerance <= 0) return error.InvalidTolerance;
    var stroker: Stroker = .{ .allocator = allocator, .tolerance = tolerance };
    defer stroker.segments.deinit(allocator);
    for (geometry(id)) |cmd| try stroker.draw(cmd);
    return stroker.segments.toOwnedSlice(allocator);
}

const IconMap = std.static_string_map.StaticStringMapWithEql(IconId, std.static_string_map.eqlAsciiIgnoreCase);
const brands = IconMap.initComptime(.{
    .{ "codex", .codex },
    .{ "openai", .codex },
    .{ "openai-codex", .codex },
    .{ "chatgpt", .codex },
    .{ "claude", .claude },
    .{ "anthropic", .claude },
    .{ "claudecode", .claude },
    .{ "agy", .agy },
    .{ "antigravity", .agy },
    .{ "google", .gemini },
    .{ "gemini", .gemini },
    .{ "pi", .pi },
    .{ "pi-coding-agent", .pi },
    .{ "dim", .dim },
    .{ "dimcode", .dim },
    .{ "dimagent", .dim },
    .{ "dima", .dim },
    .{ "kephal", .kephal },
    .{ "magpie", .magpie },
    .{ "opencode", .opencode },
});

pub fn iconForFile(id: file_icons.FileIconId) IconId {
    return switch (id) {
        inline else => |f| if (comptime file_icons.lineIcon(f)) |mark|
            @field(IconId, @tagName(mark))
        else
            @field(IconId, @tagName(f)),
    };
}

pub fn fileIconForPath(path: []const u8) IconId {
    return iconForFile(file_icons.iconForPath(path));
}

pub fn brandIcon(name: []const u8) ?IconId {
    return brands.get(std.mem.trim(u8, name, " \t\r\n"));
}

const caption_svg_start = "<svg xmlns='http://www.w3.org/2000/svg' width='12' height='12' viewBox='0 0 12 12' fill='none'>";
fn iconSvg(comptime id: IconId) []const u8 {
    if (@hasField(file_icons.FileIconId, @tagName(id))) return file_icons.svgForFileIcon(@field(file_icons.FileIconId, @tagName(id)));
    return switch (id) {
        .minimize => caption_svg_start ++ "<path d='M1.5 6H10.5' fill='none' stroke='currentColor' stroke-width='1.2' stroke-linecap='round'/></svg>",
        .maximize => caption_svg_start ++ "<path d='M3.25 1.75H8.75A1.5 1.5 0 0 1 10.25 3.25V8.75A1.5 1.5 0 0 1 8.75 10.25H3.25A1.5 1.5 0 0 1 1.75 8.75V3.25A1.5 1.5 0 0 1 3.25 1.75Z' fill='none' stroke='currentColor' stroke-width='1.15' stroke-linejoin='round'/></svg>",
        .restore => caption_svg_start ++ "<path d='M3 3.5H7.25A1.25 1.25 0 0 1 8.5 4.75V9A1.25 1.25 0 0 1 7.25 10.25H3A1.25 1.25 0 0 1 1.75 9V4.75A1.25 1.25 0 0 1 3 3.5Z' fill='none' stroke='currentColor' stroke-width='1.15' stroke-linejoin='round'/><path d='M3.75 3.5V3A1.25 1.25 0 0 1 5 1.75H9A1.25 1.25 0 0 1 10.25 3V7A1.25 1.25 0 0 1 9 8.25H8.5' fill='none' stroke='currentColor' stroke-width='1.15' stroke-linecap='round' stroke-linejoin='round'/></svg>",
        .window_close => caption_svg_start ++ "<path d='M2.25 2.25L9.75 9.75M9.75 2.25L2.25 9.75' fill='none' stroke='currentColor' stroke-width='1.2' stroke-linecap='round'/></svg>",
        .message_circle => "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"24\" height=\"24\" viewBox=\"0 0 24 24\" fill=\"none\"><path d=\"M7.9 20A9 9 0 1 0 4 16.1L2 22Z\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"/></svg>",
        .scissors => "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"24\" height=\"24\" viewBox=\"0 0 24 24\" fill=\"none\"><circle cx=\"6\" cy=\"6\" r=\"3\" stroke=\"currentColor\" stroke-width=\"2\"/><circle cx=\"6\" cy=\"18\" r=\"3\" stroke=\"currentColor\" stroke-width=\"2\"/><path d=\"M20 4 8.12 15.88M14.47 14.48 20 20M8.12 8.12 12 12\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"/></svg>",
        .clipboard => "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"24\" height=\"24\" viewBox=\"0 0 24 24\" fill=\"none\"><rect width=\"8\" height=\"4\" x=\"8\" y=\"2\" rx=\"1\" ry=\"1\" stroke=\"currentColor\" stroke-width=\"2\"/><path d=\"M16 4h2a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2h2\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"/></svg>",
        .infinity => "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"24\" height=\"24\" viewBox=\"0 0 24 24\" fill=\"none\"><path d=\"M6.75 15.75C11.1 15.75 12.9 8.25 17.25 8.25A3.75 3.75 0 0 1 17.25 15.75C12.9 15.75 11.1 8.25 6.75 8.25A3.75 3.75 0 0 0 6.75 15.75Z\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"/></svg>",
        .star_filled => filled(.star),
        .sparkles_filled => filled(.sparkles),
        .menu => kubai.svgData(.align_left),
        .sidebar => kubai.svgData(.panel_left),
        .send => kubai.svgData(.send_horizontal),
        .stop => kubai.svgData(.square),
        .browser => kubai.svgData(.app_window),
        .git_pr => kubai.svgData(.git_pull_request),
        .pause => kubai.svgData(.circle_pause),
        .refresh => kubai.svgData(.refresh_cw),
        .trash => kubai.svgData(.trash_2),
        .alert_triangle => kubai.svgData(.triangle_alert),
        .shield => kubai.svgData(.shield_check),
        .radio => kubai.svgData(.radar),
        .layout_kanban => kubai.svgData(.folder_kanban),
        .workflow_dag => kubai.svgData(.git_fork),
        .check_circle => kubai.svgData(.check_circle_2),
        .folder_git => kubai.svgData(.folder_git_2),
        .link => kubai.svgData(.link_2),
        .undo => kubai.svgData(.undo_2),
        .sandbox => kubai.svgData(.shield_check),
        .extensions => kubai.svgData(.puzzle),
        .usage => kubai.svgData(.bar_chart),
        .storage => kubai.svgData(.database),
        .relay => kubai.svgData(.radar),
        .sidebar_collapse => kubai.svgData(.panel_left_close),
        else => kubai.svgData(@field(kubai.KubaiId, @tagName(id))),
    };
}

fn filled(comptime id: kubai.KubaiId) []const u8 {
    @setEvalBranchQuota(100000);
    const src = kubai.svgData(id);
    const needle = "fill=\"none\"";
    const replacement = "fill=\"currentColor\"";
    const T = struct {
        const bytes = blk: {
            @setEvalBranchQuota(100000);
            var out: [src.len + std.mem.count(u8, src, needle) * (replacement.len - needle.len)]u8 = undefined;
            _ = std.mem.replace(u8, src, needle, replacement, &out);
            break :blk out;
        };
    };
    return &T.bytes;
}
pub fn rasterizeRgba(a: Allocator, id: IconId, w_px: u16, h_px: u16, ink_rgba: svg.Color, dark: bool) ![]u8 {
    return switch (id) {
        .kephal => kephal_brand.rasterizeMarkColor(a, w_px, h_px, ink_rgba[0..3].*, dark),
        .codex, .claude, .agy, .gemini, .gemini_filled, .pi, .dim, .magpie, .opencode => (try ai_logo.rasterizeBrandRect(a, if (id == .gemini_filled) "gemini" else ai_logo.aiBrandSlug(@tagName(id)), true, w_px, h_px, ink_rgba, dark)).rgba,
        inline else => |key| svg.rasterizeRgba(a, comptime iconSvg(key), w_px, h_px, ink_rgba, dark),
    };
}
/// Caller-owned square A8 coverage mask.
pub fn rasterize(allocator: Allocator, id: IconId, size: u16) ![]u8 {
    return switch (id) {
        .kephal => kephal_brand.rasterizeMarkMono(allocator, size, size),
        .codex, .claude, .agy, .gemini, .gemini_filled, .pi, .dim, .magpie, .opencode => blk: {
            const brand = try ai_logo.resolveBrandSvg(allocator, if (id == .gemini_filled) "gemini" else ai_logo.aiBrandSlug(@tagName(id)), false);
            defer brand.deinit(allocator);
            break :blk try svg.rasterizeAlphaMask(allocator, brand.svg, size, size);
        },
        inline else => |key| svg.rasterizeAlphaMask(allocator, comptime iconSvg(key), size, size),
    };
}
