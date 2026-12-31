# Kephal Atelier design system and engineering specification

Kephal is a local-first desktop workbench for managing several agents, their conversations and their tools. This document defines the shared interface for macOS, Windows and Linux. It covers what users see, when the application should redraw and how to verify a change.

**The main interaction rule is simple.** Switching sessions or navigating inside Settings shows the destination at its final position on the first frame that has the data. Keep feedback for work happening in the current view. When the interface settles, it must request zero frames per second.

- [Layout and window controls](#2-layout-and-window-controls)
- [Themes and selection](#3-themes-and-selection)
- [Glass and wallpaper](#4-glass-and-wallpaper)
- [Geometry and controls](#5-geometry-and-controls)
- [Type, icons and terminals](#6-type-icons-and-terminals)
- [Navigation and motion](#7-navigation-and-motion)
- [Workbench and Settings](#8-workbench-and-settings)
- [Input and accessibility](#9-input-and-accessibility)
- [Rendering and performance](#10-rendering-and-performance)
- [Review checklist](#11-review-checklist)

## 1. Design principles

1. **Use one layout.** Every theme and both appearances share a command bar, a collapsible sidebar, a main stage and an optional workspace. The visible backdrop connects these surfaces across the gaps.
2. **Protect reading.** Resolve contrast against the area each panel covers. Keep small text sharp and separate controls with space, alignment and fine rules. Avoid text outlines, glow and heavy nested panels.
3. **Protect actions.** Compact optional labels before reducing a hit target. A translated label, a larger number or a change of font weight must never move an action out of reach.
4. **Make state changes legible.** Selection, focus, running, waiting and failure convey different information. Each has its own cue. A page change must never replay activity from the previous page.
5. **Spend frames on visible work.** Reuse prepared backgrounds, glyphs and stable layout. Stop scheduling when a transition ends. A long idle gap must leave the next input responsive.

Use the [pinned Zig 0.18 toolchain](.zigversion). The shared [UI layer](gui/src/ui/) owns the color, material, text and interaction primitives. [Views](gui/src/views/) compose them without OS imports. [Desktop](gui/src/desktop/) owns window state and asynchronous data, [platform](gui/src/platform/) owns native integration, and [GPU](gui/src/gpu/) owns backend drawing. All layout measurements below use device-independent pixels (DIP) unless a physical pixel is specified.

## 2. Layout and window controls

### 2.1 Shell

```text
+------------------------------------------------------------------------+
| Command bar     Project and branch     View navigation     Status      |
+------------------------------------------------------------------------+

+----------------+  +--------------------------------+  +----------------+
| Sidebar        |  | Session header                 |  | Workspace      |
| or icon rail   |  | Timeline, board or workflow    |  | Files, diff,   |
|                |  |                                |  | Git, browser   |
|                |  | Approvals and Composer         |  | or agents      |
| Footer         |  | Optional bottom pane           |  |                |
+----------------+  +--------------------------------+  +----------------+
```

Keep 10 DIP around the shell and between islands. Separators use these gaps for resizing. The command bar spans the window above the other islands. Anchor the background to the window so adjacent panels see the same image.

| Geometry | Value | Contract |
| --- | --- | --- |
| Minimum window | 740 x 560 | Keep the rail and primary conversation usable at this size. |
| Command bar | 40 high | Center controls vertically and respect native titlebar insets. |
| Expanded sidebar | 264 default, 216 to 380 | Clamp to the width left after protecting the stage. |
| Collapsed rail | 48 | Preserve New Session, search, navigation and Settings. |
| Sidebar drag | 148 to collapse, 108 to expand | Use separate thresholds for the two directions. |
| Conversation | 652 minimum | Protect the header, editor and toolbar in both languages. |
| Reading column | Up to 780 | Center it with 28 DIP on each side when width allows. |
| Right workspace | 252 minimum when docked | A docked split requires 652 + 10 + 252 = 914 DIP in the stage. |
| Session header | 40 high | Keep the divider inside the bottom edge. |
| Floating Composer | 115 minimum height | Reserve space for writing, the toolbar and the local glass sample. |

### 2.2 Resizing

[Sidebar layout](gui/src/views/workbench/sidebar.zig) reserves the stage width before choosing the sidebar width. [Workbench layout](gui/src/views/workbench/mod.zig) then chooses a split or an overlay.

1. In desktop chat, reserve 652 DIP for the conversation, or 914 DIP when a right split is requested. Subtract the two outer margins and the sidebar gap. Shrink the sidebar toward 216 DIP before collapsing it.
2. If the expanded sidebar cannot fit, use the 48 DIP rail. Opening it in compact mode shows a dismissible drawer. A 740 DIP window leaves 662 DIP for the stage after margins, gap and rail.
3. If the stage still has less than 914 DIP for a right split, overlay the workspace. Keep the conversation width stable. A bottom dock uses height instead of taking a second share of the width. An expanded workspace can own the stage.
4. Keep resize handles, scroll clips and hit regions aligned with the visible rectangles. A direct drag follows the pointer. Preserve the stored width for the next layout that can accommodate it.

### 2.3 Window chrome

The [titlebar](gui/src/views/workbench/titlebar.zig) puts project and branch context on the left, view navigation in the middle and quota, runtime status, appearance and workspace controls on the right. Reserve native controls first. Hide lower-priority labels when space runs out.

- **macOS.** Use the platform's actual titlebar insets to center the bar and clear the traffic lights. Keep the buttons reachable in small windows, including when Settings is open.
- **Custom window controls.** Place minimize, maximize or restore, and close in 32 x 28 rectangles with a 6 DIP inset and radius 8. Dim inactive window icons. Reserve red for the close action on hover. Report the actual maximize rectangle to Windows for Snap Layouts and suppress the hit target when a modal covers it.
- **All platforms.** Keep drag regions clear of controls. Preserve focus outlines, tooltips and menus when compacting the bar. Handle native window semantics in the platform layer.

## 3. Themes and selection

### 3.1 Presets

[`theme.zig`](gui/src/ui/theme.zig) defines seven presets. Each has a light and dark palette. Use the persisted ID for storage and the localized display name in the picker. FireFly is the default. Accept the legacy `nebula` spelling for Nebula Glass.

| Theme | Stored ID | Light marker | Dark marker | Character |
| --- | --- | --- | --- | --- |
| FireFly | `spring-missive` | `#117A6D` | `#4AC2B2` | Ivory and teal by day, indigo and mint at night |
| Nebula Glass | `nebula-glass` | `#8B5CF6` | `#A78BFA` | Violet with cyan secondary accents |
| Graphite | `graphite` | `#1B1D22` | `#EFF1F5` | Neutral silver and charcoal |
| Velvet Eclipse | `velvet-eclipse` | `#8C2743` | `#E5ADCD` | Burgundy and pale rose, with gold for waiting |
| Glacier Violet | `glacier-violet` | `#5B4D9C` | `#ACA0E2` | Cool violet and ice blue |
| Wonder Horizon | `wonder-horizon` | `#A2307E` | `#E078BE` | Rose with a muted blue secondary accent |
| Aurora Slate | `aurora-slate` | `#1E6E68` | `#4FC2B8` | Blue-gray surfaces with teal markers |

Use `Palette.marker` for the theme swatch, session dot, sidebar running ring, active count and running child sessions. Unselected swatches show the sidebar pigment and marker. The selected swatch adds a solid circle and a check. Keep at least 4:1 contrast between the check and its marker and 3:1 between the marker and its halo. Waiting, approval and failure have dedicated colors.

### 3.2 Color roles

Choose colors by meaning. These reference values describe the base palettes before wallpaper protection, accessibility overrides or compositing. Use `palette()` in code so derived values stay consistent.

| Preset | Appearance | Canvas | Opaque panel | Text | Muted | Subtle |
| --- | --- | --- | --- | --- | --- | --- |
| FireFly | Light | `#FCFBF8` | `#FAF8F2` | `#2B303A` | `#4D5666` | `#586273` |
| FireFly | Dark | `#121626` | `#181E32` | `#E1E1DC` | `#B1BACD` | `#A1ADC4` |
| Nebula Glass | Light | `#F4F1FF` | `#F3F2F8` | `#2A2541` | `#504864` | `#5F5675` |
| Nebula Glass | Dark | `#110E24` | `#14102C` | `#E5E1F2` | `#BBB3D4` | `#A59CBF` |
| Graphite | Light | `#F6F7F9` | `#F5F6F9` | `#181A1F` | `#383D46` | `#474C56` |
| Graphite | Dark | `#1E2026` | `#22252C` | `#EFF1F5` | `#B6BCC7` | `#A2A8B5` |
| Velvet Eclipse | Light | `#FAF6F3` | `#F8F2EF` | `#261822` | `#5A424E` | `#705663` |
| Velvet Eclipse | Dark | `#0F0A10` | `#160E18` | `#EFE7E2` | `#C6B3B8` | `#A89199` |
| Glacier Violet | Light | `#F4F6FC` | `#F0F3FA` | `#1C2136` | `#495272` | `#5F698A` |
| Glacier Violet | Dark | `#0D101D` | `#121628` | `#E6ECF8` | `#B6C0DA` | `#95A2C4` |
| Wonder Horizon | Light | `#FAF4F7` | `#F7EFF4` | `#281A2C` | `#59465D` | `#6E5A72` |
| Wonder Horizon | Dark | `#120A1B` | `#180F22` | `#F2E9EE` | `#C8B6C4` | `#A792A4` |
| Aurora Slate | Light | `#F2F8FA` | `#EEF5F8` | `#15242E` | `#3F5868` | `#557080` |
| Aurora Slate | Dark | `#0A1118` | `#0E1721` | `#E4F0F4` | `#A8C2CE` | `#88A4B4` |

Execution traces use the following colors. The last column lists failure first and deletion second when the values differ. Keep a sign, icon or label alongside color.

| Preset | Appearance | Running | Waiting | Success and additions | Failure and deletions |
| --- | --- | --- | --- | --- | --- |
| FireFly | Light | `#117A6D` | `#94560A` | `#0F7B5A` | `#BC3658` |
| FireFly | Dark | `#4AC2B2` | `#DFBA78` | `#4CC39B` | `#DF7690` |
| Nebula Glass | Light | `#6D28D9` | `#9A4A06` | `#047857` | `#BE123C` |
| Nebula Glass | Dark | `#A78BFA` | `#FBBF24` | `#34D399` | `#F87171/#FB7185` |
| Graphite | Light | `#3B4554` | `#765D24` | `#306A4F` | `#944743` |
| Graphite | Dark | `#A5B4C8` | `#D4B46A` | `#6FBF9A` | `#D88A86` |
| Velvet Eclipse | Light | `#9A2E4B` | `#9A6420` | `#0F7B5A` | `#B6284F` |
| Velvet Eclipse | Dark | `#E5ADCD` | `#E0B27C` | `#5BC49B` | `#EA6D8B` |
| Glacier Violet | Light | `#5B4D9C` | `#945B10` | `#0F7A5C` | `#BE2D56` |
| Glacier Violet | Dark | `#A396DE` | `#E0BC7A` | `#5EC9A8` | `#EC7894` |
| Wonder Horizon | Light | `#A2307E` | `#9A5B2A` | `#0F7B5A` | `#BE2258` |
| Wonder Horizon | Dark | `#E078BE` | `#E4BE98` | `#5DC6A4` | `#F07394` |
| Aurora Slate | Light | `#1E6E68` | `#945B10` | `#0F7B5A` | `#BC3056` |
| Aurora Slate | Dark | `#4FC2B8` | `#E2BF7E` | `#4EC9A5` | `#E8748E` |

Use `canvas` and `bg2` for the environment, `panel_opaque` for a solid surface, `surface` and `surface_raised` for controls, and the three border strengths for outlines. Use `message_surface` and `message_border` for sent messages, `code_bg` for code and the terminal palette for terminal text. Keep `primary`, `accent`, `accent2` and their fill and foreground variants distinct. A theme gradient can convey effort or progress while the Send button retains neutral glass.

Derive the soft accent, success, warning, danger and info surfaces by mixing 10% of the corresponding color into the light canvas or 14% into the dark canvas. Use `accent_fill` and `warning_fill` for those two roles. Standard focus uses the accent at 75% opacity. Buttons have their own neutral focus ring.

### 3.3 Selection, hover and focus

Menus, sidebars, segmented controls, option lists, tabs and cards use the same neutral state colors. Resolve the state once. Stacking two selections makes a row appear pressed.

| Token | Light, `#191A1E` | Dark, white |
| --- | --- | --- |
| `surface_hover` | 6% | 8.5% |
| `surface_selected` | 10% | 12.5% |
| `surface_pressed` | 14.5% | 17% |
| `selection_edge` | 18% | 18% |

Keyboard focus remains visible over selection. Keep checks, colored status icons, destructive actions and `selection_bg` for a range of text independent of these surfaces. Suppress the hover plate under a drag. High Contrast multiplies the three state opacities by 1.5 and raises edge opacity to 68%.

## 4. Glass and wallpaper

### 4.1 Independent controls

| Preference | Default | Effect |
| --- | --- | --- |
| `GlassTransparency` | 60% | Interpolate from solid through the calibrated frost at 60% toward clear glass. Preserve a local readability floor. |
| `WallpaperBlur` | 25% | Change the prepared background and panel images. Zero reuses the original image. |
| `WallpaperTextClarity` | 50% | Adjust foreground text and icons over wallpaper. Preserve the background, panel tint and textures. |

A zero glass level, Reduce Transparency or High Contrast hides the wallpaper and disables backdrop blur and optical lenses. Preserve the saved slider values. At high transparency, [`overlayPalette`](gui/src/ui/glass.zig) maps the upper 40 percentage points to 60 through 70% for titles, inputs and overlays. Text behind a menu must remain visually separate from its labels.

### 4.2 Material hierarchy

| Surface | Paint strategy | Cost boundary |
| --- | --- | --- |
| L0 environment | Theme canvas, wallpaper and ambient color | Prepare once per relevant change and reuse the texture. |
| L1 shell | `paintIslandGlass` and `staticPanel` for the command bar, sidebar, stage and right island | Sample the prepared wallpaper in window coordinates. Apply local tint, border and edge light without splitting the render pass for live blur or refraction. |
| Content | Alignment, whitespace, rules and `theme.surfaceFor` | Inherit the parent material. Use `column`, `rail`, `inset`, `keycap` or `section` for grouping. |
| L2 floating controls | Composer, a header above scrolling content and an active selection lens | Sample only the covered area. Ordinary buttons, quiet badges and static metrics need no backdrop sample. |
| L3 overlays | Menus, sheets, dialogs and notifications | Give each surface one main material. Nested modals share one window blur per frame and apply only the remaining dimming allowance. |

Keep the material continuous across a full-width header. A blur on only part of the strip produces a visible seam. Keep the same sampling path throughout an appearance change. Replacing a live control with an opaque placeholder for one frame causes a flash.

Use `theme.fade` to multiply the original alpha during a transition. A translucent white wash on a dark background must stay translucent. Use the known panel pigment behind dark columns and rails. Group cards with the lightest surface that keeps their content readable.

### 4.3 Wallpaper preparation and contrast

[Wallpaper art](gui/src/ui/wallpaper_art.zig) supplies Aurora Peaks, Silk Dusk, Nebula Horizon, Mist Forest, Graphite Wave and Solar Sand. Retain legacy preset aliases. [Managed wallpapers](gui/src/desktop/wallpapers.zig) live under the data directory. File import reads up to 64 MiB. The gallery recognizes PNG, JPEG and WebP. Pasted PNGs receive unique names.

1. [The wallpaper cache](gui/src/desktop/wallpaper_cache.zig) runs at most one preparation job at a time. Decode a custom image to fit within 2560 x 2560 pixels. Reuse the source for blur changes. Match the file version, appearance, blur, fit and relevant viewport extent before publishing. Discard obsolete results and release unused textures in solid mode.
2. Center the image using cover or contain. For normalized blur `b`, the base radius is `26 * b^1.15` DIP. Combine the additional panel blur by variance, giving `sqrt(base^2 + (10 * b)^2)`. Convert to source pixels before filtering. Reuse the nearest prepared image when the difference is negligible.
3. [Wallpaper protection](gui/src/ui/wallpaper.zig) records RGB ranges in a 32 x 20 grid. Use the extremes under each panel's visible crop to find the minimum tint opacity. Use the pre-clarity subtle text color, a 4.75:1 target and headroom for corner lighting. The contrast regression checks at least 4.5:1 against the protected background. Inspect the composed result on each backend.
4. Adjust body, muted, subtle and icon colors toward black in light mode and white in dark mode. Clarity must never trigger a new decode, blur or upload. Scrolling and typing leave the wallpaper cache untouched.
5. [Appearance previews](gui/src/views/settings/appearance_previews.zig) share the actual artwork, textures and panel algorithm. Use independent protection entries for miniatures. Keep captions readable over both bright and dark photographs without obscuring the entire preview.

## 5. Geometry and controls

### 5.1 Corners, dividers and shadows

| Shape | Radius | Examples |
| --- | --- | --- |
| Shell | 14 | Islands, command bar, Composer, Settings and dialogs |
| Inner clip | 13 | A child inset by one pixel inside a shell border |
| Card | 12 | Groups, file summaries, read-only footer and multiline editor |
| Rectangular control | 8 | Navigation rows, preview tiles and window buttons |
| Small badge | 6 | Icon tiles and compact state labels |
| Capsule | Half the height | Buttons, switches, search, single-line inputs and segmented tracks |

Keep nested corners concentric. Inset the clip by one pixel inside the outer edge. A 28 DIP rectangular caption button inside a 40 DIP bar has a 6 DIP inset and radius 8. Square icon buttons elsewhere are circles.

- Use `UiContext.divider` and `theme.dividerColor` for structural rules. Use 1 DIP for regular groups and a pixel-aligned `1 / scale` for hairlines. Light palettes use 15 to 16% dark ink, dark palettes use 15% white and High Contrast uses 48% text. Reserve border tokens for strokes and progress tracks.
- Use an etched divider between the fixed sidebar header and the list. A small, non-interactive shadow can appear as the list scrolls underneath. The conversation and bot headers retain a fixed internal rule and a clean lower edge.
- Keep shell shadows soft and reusable. Lift active floating controls just enough to distinguish them from the surface below. A large sheet can use a 28 DIP vertical offset and 84 DIP blur. Avoid stacking shadows or borders on information capsules.
- Reserve 12 DIP at the trailing edge of standard scroll areas and 10 DIP in compact lists. Keep the track transparent. The reference scrollbar has a 4 DIP thumb in an 8 DIP target, a 2 DIP radius and a minimum length of 28 DIP.

### 5.2 Buttons and inputs

[`ControlMetrics`](gui/src/ui/widgets.zig) defines heights of 28 DIP in compact toolbars, 30 DIP in the Composer and 32 DIP in forms and dialog footers. Leave 8 DIP between independent buttons. Center the combined leading icon, text and trailing icon as a group. Use equal horizontal padding, typically 10 to 11 DIP in compact controls and 12 DIP in forms.

Resolve the role and foreground together with `resolveButtonStyle` and `buttonInk`. All seven themes use neutral glass with dark ink on light surfaces and light ink on dark surfaces.

| Resting face at default transparency | Light white film | Dark white film | Additional cues |
| --- | --- | --- | --- |
| Primary | 72% | 24.5% | Stronger upper highlight and one short shadow |
| Secondary | 49% | 10.4% | Soft rim, stronger at selection |
| Subtle | 29% | 7.2% | Quiet face |
| Ghost and icon tools | Clear | Clear | Reveal the face on interaction |

Use `paintLiquidButtonEx` for a single analytic face and a one-physical-pixel edge. Use `paintHoverLiquidButton` for tools and `paintSoftCapsule` for information. Stop, Reject and Delete use red ink and icons on a neutral face. Send and Confirm use `paintPrimaryTransition` and its returned foreground. Reversing readiness must leave one face and at most one shadow.

A normal press targets 1.018 times the face size. Keep glyphs, hit regions and keyboard focus stable. The focus ring has a 2 DIP gap and a 1.5 DIP stroke, increased to 2 DIP in High Contrast. Disabled controls have no moving light or shadow. Use solid faces in opaque modes.

Keep invalid input feedback local to the field. Preserve the user's selection, insertion point and IME composition. A slider grabbed by its thumb retains the pointer offset throughout the drag. Clicking the rail seeks directly. Use a visible check mark for checkbox state even with all motion disabled.

### 5.3 Segmented controls and independent cards

[`ui.liquid.choose`](gui/src/ui/liquid.zig) separates the preview from the committed value. A press or drag can preview an option. Commit once on release. Keyboard activation follows focus. Retain the option's stable ID when the strip scrolls.

- **Shared track.** Use `bar = true` for short mutually exclusive choices such as language, display units or wallpaper fit. Paint the track before the lens and use `lens.magnify` for the continuous label surface. Keep 2 DIP between segments.
- **Independent cards and chips.** Theme swatches, wallpaper cards, agent chips, filters, shell choices, sandbox options and workspace tabs retain their own outlines and gaps. Set `track_bounds = null`. Paint `lens.paintRest`, the complete cards and their content, then `lens.paintTravelOverlay`. The moving lens samples the finished content at native scale with zero blur. An opaque label lens would erase gaps and crop marks.
- **Vertical lists.** Use a vertical pill or scrub list with `bar = false`. Apply the scroll offset after resolving the logical selection. Keep the selected row clear of any fading drag preview. Session and Settings navigation use the immediate commit described in section 7.
- **Measurement.** Reserve the larger of regular and selected text widths, including localized counts. Apply the same spacing and weight rules when drawing. Keep hit rectangles fixed as weight changes. Recalculate the visible strip and its hit geometry in the same frame as a keyboard jump.

### 5.4 Switches and spacing

Use `switchToggle`, `switchToggleEnabled` or `toggleAt`. A 48 x 22 DIP allocation contains a roughly 48 x 21 track with a white capsule thumb. The on state uses the theme fill and the off state uses neutral gray. Persistent mode has its own gradient in section 8.3.

On press or drag, the thumb may rise to 1.55 times its resting size and become a transparent lens over the rail. Keep the track ends visible. With Reduce Motion, High Contrast or opaque glass, keep a solid thumb. Leave room for the enlarged thumb outside the track.

Right-align switches. Reserve `badge width + 12 + 48` DIP for a status badge and switch, with at least 20 DIP between the label and the control group. Use 12 DIP between neighboring form cards. Measure action labels before assigning button widths.

## 6. Type, icons and terminals

### 6.1 Reading and measurement

Use the system UI family with script, symbol and emoji fallback. Default code to the system monospace family. Offer installed fonts and bundled choices through the searchable preview. A user can reset the UI font, code font and chat size independently. [Font selection](gui/src/ui/font_catalog.zig) and [text layout](gui/src/ui/text.zig) must agree on face, weight, scale and shaping.

| Role | Size | Treatment |
| --- | --- | --- |
| New session heading | 26 | Bold, centered with the empty state |
| Sheet or dialog heading | 14.5 to 16 | Semibold, visually distinct from form labels |
| Session title | 13 to 14 | Semibold, one line with room for state and actions |
| Message, Composer and message editor | 14 default, 8 to 48 | Use the same chat size for all three. |
| Metadata and short status labels | 11.5 to 12 | Medium weight with sufficient contrast |
| Terminal | 13 default, 9 to 32 | Independent size and optional font override |

Show live wrapping previews of prose and highlighted Zig code. Remeasure after a width, scale, font or content change. Preserve grapheme clusters when truncating and leave room for the ellipsis. Use tabular numerals (`tnum`) for timers, token counts, quota, context percentages, cost and added or deleted lines. Reserve enough room for the next digit.

### 6.2 Icons and activity

Use [Kubai Line](gui/src/rich/kubai.zig) vectors on a 24 x 24 grid, typically drawn at 13 to 16 DIP. Inherit the text or muted icon color. Keep the icon and label of a destructive action consistent. Prepare expensive runtime marks at the sizes used by agent tiles, provider rows and extension filters. Reuse matching atlas entries at the current device scale and appearance.

[Phase icons](gui/src/views/workbench/thinking_orb.zig) use [Kubai motion](gui/src/ui/kubai_motion.zig) for thinking, shell, search, edit, test, web, streaming, approval, confirmation, waiting, subagent work and terminal outcomes. A live phase change can use a 340 ms two-stage vector transition. A settled icon must explain the outcome without movement. Idle, paused and reduced-motion views require no animation loop.

### 6.3 Terminal appearance

[Terminal appearance](gui/src/views/settings/terminal_appearance.zig) supports a code-font fallback, text and background colors, background opacity, 16 ANSI colors and cursor style, color and opacity. Preserve the distinction between inheriting a value and explicitly setting zero opacity. Support the application's cursor choice plus block, bar and underline. Keep the cursor legible against the effective background.

Report solid RGB defaults to OSC 10 and 11 queries even over a translucent wallpaper. Preserve the daemon's VT query handling. Measure the initial shell and added tabs before selecting them. Keep terminal focus, split actions and the visible tab consistent with the [terminal pane contract](docs/terminal-panes.md).

## 7. Navigation and motion

### 7.1 Immediate navigation

A zero-duration transition means the first frame with destination data is already in its resting pose. It does not guarantee zero I/O latency. A data completion, pointer event or live job can still require a redraw. **Navigation itself requests no animation frames.**

| Change | First frame | State to discard |
| --- | --- | --- |
| Cached session | Show the selected row, header, marker, metrics, history and Composer together. | Previous pill travel, entry transforms, metric interpolation and pending send effects |
| Uncached session | Clear the old timeline. Draw the matching response at final scale and opacity when it arrives. | Previous running and queue cards, stale replies and any deferred reveal |
| Settings page | Commit the selected item, breadcrumb, page actions, scroll origin and content together. | Previous page offset, scroll momentum, selection travel and hover tied to the old geometry |
| Settings subpage | Show the new details, form or view in the same frame as its selector. | Old step controls, stale hit rectangles and lingering drag effects |
| Direct resize or appearance change | Resolve final control geometry and foreground colors immediately. | Motion caused solely by reflow or recoloring |

- Scope `instant_transition` to the page being drawn. Restore the previous value before drawing sibling overlays or handling later interactions. Keep the sheet's open and close behavior independent.
- Resolve navigation against the last presented hit tree before measuring replacement content. Recompute hover for a button that has moved under a stationary pointer. Publish the final visual bounds and hit rectangles together.
- Allow press, long-press and drag previews. A release commits once. Clear any held lens or pending spring on commit. Programmatic navigation, keyboard selection and pointer selection share the same result.
- Bind arrivals and deltas to the active thread. A first message in a new session may launch from the Composer. Switching away cancels a pending launch even when the destination has no rows. Returning to old history must never restart that launch.

### 7.2 Motion that remains

Use the shared [motion primitives](kits/kephal-core/src/motion.zig). Limit the first time step of a newly started interaction after idle to 1/60 second. Advance subsequent frames using real elapsed time. Reverse in progress from the current value and stop requesting frames once settled.

| Interaction | Normal timing | Behavior |
| --- | --- | --- |
| Session and Settings navigation | 0 ms | Render at rest on commit, including keyboard jumps. |
| Hover | 120 to 140 ms | Use `tweenInteractive` and retain stable geometry. |
| Tooltip | 140 ms | Fade and translate up to 4 DIP. Keep text at native scale. |
| Sidebar and workspace | Sidebar about 220 ms, workspace 280 ms to open and 175 ms to close | Preserve the active conversation and direct resize response. |
| Settings sheet | 220 ms panel fade, 240 ms scrim, 175 ms exit | Move up from 24 DIP on entry and down by 16 DIP on exit. Keep the sheet at unit scale. |
| Centered dialog | 200 ms entry fade, 150 ms exit | A compact dialog may spring from 0.92 scale and exit toward 0.97. |
| Settings disclosure | 260 ms open, 200 ms close | Animate clipped height, a small upward offset and the chevron together. |
| Composer actions | 255 ms expand, 195 ms collapse | Share available width among the active actions. |
| Sent message | 360 ms | Move from the draft slot to the new bubble. Preserve the destination layout. |
| Live message or tool row | About 260 ms | Animate only new activity in the current thread. Include a row arriving at the bottom edge. |
| In-session statistics | 320 to 360 ms, optional 620 ms diff pulse | Interpolate values and width without moving adjacent controls abruptly. |
| Usage chart | 260 ms for changed bars, 280 ms for changed gauges | First data appears at its real value. Animate subsequent changes. |
| Toast | 280 ms enter, 170 ms refresh, 220 ms exit | Pause dismissal on hover and allow 850 ms after leaving. Support horizontal dismissal. |

Use a translation and opacity for sheets, scrolling pickers and archive exits. Preserve text sharpness and the original clip. For a board or grid reorder, move items along their row. When crossing rows, let them leave and enter at row edges so they do not pass diagonally through other cards.

### 7.3 Appearance and live indicators

Anchor the 380 ms theme wave at the initiating point. Compose the old and new device-resolution backgrounds with the shared easing curve. Change static foreground colors together. Keep live glass sampling the correct backdrop through the last frame. Release old resources at completion. Skip the wave on Reduce Motion.

[Live shimmer](gui/src/views/workbench/live_shimmer.zig) shares a 2.4 second period. The sweep occupies 62% of the period, followed by a quiet interval. Preserve at least 55% text opacity and settle over 280 ms. Quantize indicators to the same clock even while the timeline scrolls faster. Apply the frame limits in section 10.

## 8. Workbench and Settings

### 8.1 Sidebar and subagents

Keep primary actions and the footer fixed around the scrollable session list. Group live work and project sessions clearly. Keep settled or archived work discoverable without displacing the active session. A collapsed rail retains high-frequency actions, accessible names and shortcut hints.

Nest child sessions under their parent and suppress duplicate top-level entries. A count control expands or collapses the tree. A child status dialog can show its current phase, elapsed time, step count, streamed steps and conversation without switching the main session. Represent completion and interruption explicitly. The runtime owns cleanup of finished jobs and their resources.

### 8.2 Conversation and history

[The timeline](gui/src/views/workbench/chat.zig) and its [navigation rail](gui/src/views/workbench/chat_navigator.zig) must agree on which prompt the user is reading.

- Paint one continuous header across the stage. When messages scroll beneath it, use `paintIslandHeaderGlass` with a local live sample. Otherwise use the static treatment. Keep the divider fixed, with no shadow below it.
- Show the session marker, a single-line title and relevant worker role on the left. Use a 7 DIP marker with a 2 DIP halo at 8% for idle or 18% for running. Use `wait_accent` for blocked work and pending approvals, and `danger` for failure. Keep reconciliation, telemetry and file changes on the right.
- Apply streamed text incrementally. Retain the current turn and its receipt when loading older history, including partial turns. A bottom-following conversation must land at its final bottom offset on the first populated frame. Offer a jump to the latest message when the reader scrolls away.
- The rail uses prompt anchors. Preserve the active prompt when downsampling a long list. Hold the displayed sample set stable during a scrub and interpolate between adjacent anchors. Long replies still receive the full scroll distance between their prompts. Forward wheel events to the timeline and update the tick emphasis with the same frame's list position.
- Preserve the sent bubble outline when drawing its shadow. Incoming messages and the panel behind the bubble must retain their original colors. Keep code, inline diffs, file reads, plans, tool calls and question cards visually subordinate to the conversation.
- Group related tool and reasoning steps into compact disclosures. Present a single current status for the run. Prioritize user approval, then dispatch, queueing behind an active run, execution, waiting for a child, reasoning or writing. A dispatching runtime is starting. Reserve the queue label for a real wait.

### 8.3 Composer and persistent mode

The [Composer](gui/src/views/workbench/composer.zig) uses radius 14 and a local glass sample. A focused editor can run two opposing highlights once around the rim over 2.6 seconds, then hold a static outline. File drag-over receives a clear drop target. Keep the message editable during a run and expose the appropriate queue, steer or stop action.

Place attachments, speed and permissions on the left. Place context, model and effort, steer, stop and send on the right as applicable. Use 30 DIP controls with 8 DIP gaps. Compact speed and then permissions into labeled icon tools as space tightens. Keep menu anchors and hit targets stable. A context update changes its ring and number without replaying the action group. Read-only tasks display a clear status and locked model in place of an editable dock.

**Persistent mode** has a separate identity from the selected effort level. In the [effort slider](gui/src/ui/effort_slider.zig), the enabled switch interpolates through `#4868E6`, `#8950E4` and `#CE4CA8`. The entire row stays transparent at rest, on hover and during a press. Clicking either the label or switch toggles it. Show keyboard focus with an outline.

Use `persistentInk` for the infinity symbol and label in the popup and the collapsed Composer. Use `#5E30A4` in light mode and `#DEC9FF` in dark mode. Keep the infinity symbol in narrow layouts. High Contrast uses solid controls and text ink. Turning the mode off restores the neutral treatment and the previous effort level. Keep regular effort gradients consistent between the gauge and quick configuration. A model with only a default effort displays Default.

### 8.4 Workspace, browser and studio

Keep the same outer shell and inner clip for files, changes, Git, the browser and subagent views. Offer split and unified diffs, a file tree, Markdown preview, terminal tabs and a browser tab strip with address and ownership controls. Keep the active target clear during keyboard navigation and fullscreen changes. The Git log can open in the lower drawer.

Draw the board and DAG over the existing stage with `paintOnGlass`. A standalone studio can paint its own canvas. Use the column surface for Kanban, the shared divider for structure and semantic ink for node state. Preserve selection and readable labels at canvas zoom levels.

#### Foreground browser activity

The active local conversation can watch browser activity even when the pane is closed. Reading status or taking a snapshot leaves the user's choice in place. A background conversation must never take over the visible tab.

1. A foreground `browser_open` creates a distinct blank tab. A thread-scoped `browser.reveal` requests the target tab. Other operations can reveal their existing tab.
2. The desktop reads the state, opens the right workspace and presents the requested tab. Acknowledge the matching `reveal_id` through `browser.visible` after presentation. A deferred frame cannot acknowledge visibility. A reveal does not transfer control.
3. The worker waits outside the actor lock for up to four seconds. If visibility cannot be confirmed, report `BROWSER_NOT_VISIBLE` and withhold pending navigation or input. Tab closure or a change of control invalidates the request. A blank tab may remain. Inspect status before continuing and never replay a batch automatically.
4. An empty pane requires no engine or frame connection. On disconnect, forget held input, frame IDs and stale buffers. The daemon owns the tabs. Retry only the non-forcing connection check after 0.2, 0.7 and 2 seconds while the pane is eligible. Offer manual Retry after exhaustion. Keep an explicit engine restart separate.
5. On macOS, keep the cleanup helper associated with its engine bundle. Native select controls use type-ahead for repeated labels, cycling through enabled matches from the current option.

See the [browser workflow](docs/browser-mcp.md), [wire contract](protocol/README.md#visible-browser-automation) and [handoff fixture](protocol/rpc-fixtures/browser_handoff.json) for ownership, compatibility and failure paths.

### 8.5 Settings

[Settings](gui/src/views/settings/settings_modal.zig) opens as a centered sheet with radius 14. Keep native window controls accessible even on a short screen. Allow the page to scroll when the available height is below its preferred height.

| Constraint | Below 840 DIP | At or above 840 DIP |
| --- | --- | --- |
| Side inset | 10 | 3.8% of window width, clamped to 24 through 56 |
| Top inset | At least 14 | 3.6% of height, clamped to 28 through 44 |
| Native clearance | At least the native top inset plus 10 | Same clearance |
| Bottom inset | 14 | 3.2% of height, clamped to 20 through 40 |
| Navigation | 44 high header and 34 high scrolling strip | Left rail, 18% of sheet width, clamped to 212 through 256 |
| Content | 16 DIP inset on each side | Center the column with 3.2% padding clamped to 24 through 44 DIP. |

On wide windows, the standard content limit is 980 DIP. Model Providers uses 1060, Agents and Extensions use 1080, and Usage uses 1280. The sheet's wide preferred minimum is 720 x 500. Native clearance takes priority over centering at the preferred height.

The 14 destinations in display order cover Appearance, Projects, Archived, Shortcuts, Agents, Model Providers, CLI and Terminal, Sandbox, Extensions, Automation, Remote Access, Usage, Data and Storage, and About. Keep the same ordering in both navigation layouts.

- **Navigation.** Select the destination before drawing its header actions. Bring a clipped active tab into view on the same frame. Start a changed page at its scroll origin. Keep action targets, breadcrumb and content synchronized after a long idle gap, rapid return or keyboard jump.
- **Subpages.** Switch agent details, Pi options, extension tabs, project extensions, shell and terminal appearance, remote access pages, provider selection, wizard steps and usage views immediately. A project picker opened from Settings follows this rule. The standalone picker keeps its own transitions.
- **Extensions.** [Description previews](gui/src/views/settings/extensions_tab.zig) cache measurements by text, font and scale. Compute row height from the measured width. Wrap a two-line preview only when visible and invalidate its break positions when the width changes. Keep the full count readable for all five tabs at either weight. Verify filtering, refresh, resize and the last import action with long lists.
- **Disclosures.** Use `controls.Disclosure` for nested details, wallpaper controls, ANSI colors, automation diagnostics, worktrees and reset schedules. Update the clip to match the animated height. The next disclosure must still animate after an immediate page switch.

### 8.6 Providers, usage and runtime status

**Provider setup.** [Model Studio](gui/src/views/settings/model_studio.zig) resolves clicks and drag releases before drawing the provider rail and detail pane. The compact cards follow the same selection. Keep the selected provider, wizard step, header actions and form consistent through Add, preset selection, Back, Next, Close and save. Reset model scroll and transient editors when the provider changes.

[Provider synchronization](gui/src/desktop/provider_sync.zig) tracks each provider independently. Show progress for a real save, readback, discovery or model update. A rejected save leaves the wizard ready for correction. After a successful creation, read the confirmed connection, fetch once and wait for the model update to persist. Only then report completion. Preserve hand-added models and extension fields, remove obsolete wizard defaults and keep existing models after empty or failed discovery. Ignore late replies to cancelled jobs. A model-only write must never start another discovery or overwrite newer connection details.

**Usage.** The [quota popover](gui/src/views/workbench/quota_popover.zig) and [Usage page](gui/src/views/settings/usage_tab.zig) use [shared display identities](gui/src/app/quota_display.zig). Show runtimes in the order Codex, Claude, AGY, Pi, Dim and OpenCode. Keep display order independent of protocol and selection indices.

- Distinguish a subscription from a balance even when both belong to one provider. Show the reported balance, status and refresh time. A deep link reveals the intended card once, survives sorting and clears safely if the target disappears. Return focus to the quota control on close.
- Fit up to four provider cards across the wide view. Rebalance the last row before shrinking gauges. Align neighboring footers. A calendar day filters the agenda. Keep distinct resets with identical timestamps and show future windows beyond the current week.
- Show real values on first load and when returning to a warm page. Keep refresh, failure, genuinely empty data and a zero balance distinguishable. Use the header refresh action when visible and avoid duplicate actions in empty states.

**Streaming and accounting.** The [provider bridges](daemon/src/providers/providers.zig) preserve typed conversation history, images, tool namespaces, reasoning and interleaved calls across Responses, Chat and Messages. A streamed answer opens before its text deltas and appears once in history. Tool progress must never create a blank answer. Preserve incomplete outcomes and surface an empty or broken stream. Restrict compatibility retries to explicitly rejected options.

[Usage normalization](daemon/src/providers/bridge_usage.zig) accepts late and split counters. Keep uncached input, cache reads, cache writes and output distinct. Account for whether a source already includes cache tokens in its input total. The [Codex adapter](daemon/src/runtime/codex.zig) and [session telemetry](gui/src/views/workbench/telemetry.zig) must count each contribution once across consecutive tool steps.

**Runtime state.** Isolate installation, upgrade, authentication probes and catalog refresh by runtime. Compare the completion with the active operation before publishing it. An older probe cannot undo a newer installation or block another runtime's ready state. Keep progress attached to the correct item when the user moves elsewhere.

### 8.7 Menus and dialogs

Use [shared overlays](gui/src/ui/widget_overlays.zig). Dropdowns stretch away from their trigger, popovers expand from their anchor and context menus grow toward the available space. Preserve progress when reversing. Use a shared moving highlight for keyboard and pointer navigation. A submenu should remain open while the pointer travels diagonally toward it.

| Menu detail | Value |
| --- | --- |
| Outer radius, inset and inner highlight radius | 22, 6 and 16 DIP |
| Row height and gap | 34 and 2 DIP |
| Text and leading icon | 13 DIP medium and 15 DIP |
| Icon to text gap | 10 DIP |
| Submenu gap | 8 DIP, flip to the other side if necessary |

Use a neutral, borderless highlight. Keep disabled items subdued and destructive actions clearly labeled in red near the end of the menu. Reserve a visible focus ring for keyboard input. A submenu aligns with its parent row, which stays highlighted until the branch closes.

Use a centered `glassModal` with `dialog_material = true` and dialog motion for deletion, removal, reset, unsaved changes, disruptive Git operations, stopping services and other actions requiring confirmation or extra input. Do not insert an expanding confirmation row inside a card, displace the editor with a banner or hide a destructive prompt in a corner popover.

- Use 400 to 440 DIP for a short confirmation and 460 to 480 for extra fields or details, clamped to the viewport width minus 24. Use radius 14 and 20 DIP padding.
- Pair a 28 DIP semantic badge with a clear question. Name the affected object, describe reversibility and show counts of interrupted tasks, terminals or jobs. Place any required fields inside the dialog.
- Put Cancel first and the named action last. An unsaved document may offer Cancel, Discard and Save and Switch. Use 32 DIP actions with 8 DIP gaps. Give each nested dialog its own focus trap and restore the triggering control on dismissal.

## 9. Input and accessibility

### 9.1 Shortcuts and cancellation

Use Command on macOS and Control elsewhere for the primary modifier. Route input to the topmost active surface before dispatching application shortcuts. Honor the terminal's control-key bindings and the browser's keyboard ownership.

| Shortcut | Action and scope |
| --- | --- |
| Primary + K | Command palette and session search |
| Primary + N | New session in the active project, or a new shell in terminal mode |
| Primary + B | Toggle sidebar or compact drawer |
| Primary + comma | Settings |
| Primary + backslash | Toggle workspace in desktop mode |
| Primary + J | Toggle the Git log drawer |
| Primary + M | Model picker when available |
| Primary + Shift + M | Switch between desktop and terminal |
| Primary + E | Archive or restore the active session when available |
| Primary + Enter | Send or queue the current draft |
| Primary + Alt + Up or Down | Navigate by prompt in the conversation |

Escape dismisses one active layer at a time. Give the focused browser, fullscreen view, input composition, modal child, menu or picker first opportunity to consume it. Close transient drawers and editors before considering cancellation of an active run. Escape in a nested confirmation dismisses that confirmation alone. Restore the correct focus target and preserve underlying scroll positions.

### 9.2 Accessibility and language

- **Reduce Motion.** Skip theme waves, elastic movement, looping indicators and pointer effects. Resolve controls and navigation immediately. A modal may use a 150 ms opacity-only transition.
- **Reduce Transparency.** Apply the system or application override immediately, hide wallpaper and use opaque surfaces without blur. Restore the user's saved appearance when the override is removed.
- **High Contrast.** Use solid controls and full text color for focus. Mix borders toward text by 40%, subtle borders by 30%, muted text by 35%, subtle and multiplier text by 24%, and markers by 25%. Keep visible state cues in addition to color.
- **System changes.** Read the platform appearance through the platform abstraction. A change must wake an idle window. On macOS observe accessibility display changes and release observers when the window closes. On Linux consume the pending appearance change when focus returns.
- **Keyboard.** Preserve logical tab order, visible focus, activation with standard keys and focus return after every modal. Update input regions with the geometry users actually see.
- **Localization.** Route all user-facing strings through the English and Chinese translation helpers, including error, empty, retry and disabled states. Test long English words and full-width Chinese text at the same widths. Do not encode a layout assumption in a translation.

## 10. Rendering and performance

### 10.1 Frame budgets

| Activity | Budget | Scheduling rule |
| --- | --- | --- |
| Idle or settled view | **0 FPS** | No persistent animation timer, polling redraw or spin loop. |
| Session or Settings selection | **0 transition frames** | Present the new state once data is ready. |
| Running elapsed time | 1 Hz | Request a wake only for a visible active timer. |
| Shimmer, spinner, breathing indicator or indefinite progress | At most 30 FPS | Share the indicator clock and stop on completion or when hidden. |
| Theme wave | At most 60 FPS | Let the compositor or shader handle the bounded reveal. |
| Dragging and short interactions | Display refresh while active | Stop on release or convergence. |

A change in data, scale, input or window exposure can trigger work at rest. Separate a one-time redraw from a request to continue animation. Keep scroll updates visible when the window loses focus.

### 10.2 Rendering contract

[Scene construction](gui/src/ui/scene.zig) feeds the [shared draw ABI](gui/src/gpu/draw_types.zig). Preserve compile-time size and offset checks. Keep shared geometry in logical coordinates and convert to physical pixels at the rendering boundary.

| Platform | Renderer | Required behavior |
| --- | --- | --- |
| macOS | AppKit and Core Animation | Retain CALayers, IOSurface tiles and cached text. Keep `direct_window`, dirty regions and `scroll_blit`. Use native layer masks for the theme wave. Never link Vulkan or MoltenVK. |
| Windows | Direct3D 11 | Use the common draw records and shader paths for glass and theme composition. Preserve native window hit testing. |
| Linux | Vulkan 1.3 | Reuse cached backdrops, incremental presentation and bounded blur passes. Respect the same material and geometry decisions. |

1. Paint the opaque environment once. Avoid a hidden root fill behind it, a temporary full-window cache above it or a full-screen blit on every scroll tick.
2. Preserve static islands across frames. Key cached images by the relevant physical extent, scale, appearance and content revision. Keep wallpaper and glyph atlas resources valid across resize. Pixel-aligned glyphs must remain eligible for the fast path after atlas growth.
3. Use analytic clips or native layer masks. Avoid CPU rasterization and upload of large animated masks. Keep scrolling content clipped separately from the floating material and translate it at native scale.
4. Restrict live backdrop samples to bounded controls and overlays. Keep the Composer's 115 DIP minimum. Reuse prepared images where possible and limit nested full-window blur to one pass per frame.
5. Clamp scroll offsets before painting. Route wheel input through `layer.wheel` over child rows. Virtualize long lists and reuse measured heights. A list with no scroll range must ignore wheel, trackpad and programmatic movement without changing bottom-follow mode or starting a gesture.
6. Use [virtual list state](kits/kephal-core/src/virtual_list.zig) and stable keys to retain anchors when rows are prepended or remeasured. On macOS, move reusable pixels and repaint the newly exposed or dirty areas. Keep pointer hits and text selection aligned with that frame.
7. Prepare expensive resources off the UI thread. Match the request before adopting a result and free obsolete resources. Avoid a second full repaint at the end of a wave or modal transition.

Changes to shared GLSL require regenerated SPIR-V and Windows DXBC via [the shader compiler](scripts/compile-shaders.sh) and [the D3D11 compiler](scripts/compile-d3d11-shaders.py). Verify native behavior independently. A cross-compile checks types and platform boundaries but cannot measure presentation, font rendering or energy use.

## 11. Review checklist

### 11.1 Visual and interaction checks

- [ ] Check all seven presets in light and dark appearances. Compare the picker, header, sidebar and child markers. Distinguish selected, hovered, pressed, focused, disabled, waiting and failed states.
- [ ] Test 740 x 560, both sides of the 840 DIP Settings breakpoint, sidebar collapse and workspace docking. Exercise English and Chinese at 100%, 125%, 150% and 200% scale. Check native controls, hit regions, counts and toolbar actions.
- [ ] Try no wallpaper, all six presets, a dark photograph and a bright photograph. Check cover and contain, zero and maximum blur, and glass levels of 0%, 60% and 100%. Move only clarity and verify that textures and panel opacity stay fixed.
- [ ] Compare the first populated frame, the following frame and a settled frame for warm, cold and rapid session changes. Check bottom position, pending first sends, late replies and running cards. Current-session streaming must still work.
- [ ] Navigate all 14 Settings pages and their subpages by click, keyboard and drag. Check the header and content together, including after idle. Verify 0 animation requests attributable to navigation and normal feedback on the next toggle or disclosure.
- [ ] Check complete counts and the final actionable row with 64 skills and 380 import entries. Filter, resize and refresh the list. Inspect layout work for offscreen rows.
- [ ] Check provider save, discovery, failure, retry, removal and late completion. Verify subscription and balance links after sorting. Check split cache counters and a stream with interleaved tool calls.
- [ ] Verify a foreground browser reveal, a hidden background conversation, a missing acknowledgement and a disconnected surface. Confirm the correct tab is shown and input is never replayed.
- [ ] Exercise nested confirmation, focus return, menu traversal, persistent mode and all three accessibility overrides. Inspect text and hit regions at rest and during a gesture.
- [ ] Measure idle frame requests, active indicators, wallpaper reuse, glyph caching, blur regions and scroll damage on the native backends affected by the change.

### 11.2 Engineering checks

Use isolated test data. Keep live application data, runtime profiles and credentials untouched. Build the daemon before running desktop integration tests.

```sh
zig version
make build-daemon
make test
```

For a focused macOS run with the local toolchain, use the relevant steps from [the GUI build](gui/build.zig).

```sh
cd gui
zig build test-ui test-workbench test-settings test-desktop test-workspace test-gpu \
  -Ddaemon-exe="$PWD/../bin/kephal" --search-prefix "$(brew --prefix)" --summary all
```

On Linux omit the Homebrew search prefix. On Windows use the configured MSYS2 libraries. Run `zig fmt --check` and `zig ast-check` on changed Zig sources. Use `make smoke-gui` for a live GPU smoke test on supported hosts. When IPC changes, check the shared definitions, daemon, GUI types and [golden fixtures](protocol/rpc-fixtures/) together. Record the platform, viewport, scale, build mode and data set with any measured performance claim.
