package ui

import (
	"math"
	"strings"

	"github.com/egoist/mygo/style"
	"kephal/internal/domain"
)

// orbLoop selects one of the 25 procedural 3D particle-orb motion loops
// defined in Kephal Section 11.3 (ported line-by-line from orb-engine.js).
type orbLoop uint8

const (
	loopLogo orbLoop = iota
	loopSphere
	loopHalo
	loopKnot
	loopMeridian
	loopCube
	loopCrystal
	loopWave
	loopRings
	loopPulse
	loopBurst
	loopStar4
	loopCrescent
	loopFloat
	loopFlock
	loopHelix
	loopPopcorn
	loopStream
	loopLattice
	loopTwin
	loopBlocks
	loopFrame
	loopWirecube
	loopScatter
	loopFall
	// loopThink is the dedicated 思考 form: a breathing core with a tilted orbit ring and a
	// travelling bright "thought" comet. Reads as "dot inside an ellipse" even at 16px.
	loopThink
	// loopExec is the generic 执行中 spinner form (retained for preset compatibility).
	loopExec
	// loopShape is the dedicated 编辑 / 修改 form: crisp dotted geometric perimeter morphing
	// smoothly through △ Triangle → □ Rounded Square → ○ Circle → ◇ Diamond with a luminous tracer.
	loopShape
	// loopSolve is the dedicated 测试 / 构建 / 求解 form: parallel orbital bands that scramble
	// out of phase and snap cleanly back into alignment with a verification shimmer.
	loopSolve
	// loopOrbitWork is the dedicated 运行命令 / 执行 form: particles racing along 3 tilted
	// intersecting 3D orbital streams with bright comet heads and soft fading trails.
	loopOrbitWork
	// loopListen is the dedicated 网络 / 检索 / MCP form: stacked horizontal dotted latitude
	// rings with a smooth waveform rolling pole-to-pole.
	loopListen
	orbLoopCount
)

// orbPhase represents the agent's current execution or attention state.
type orbPhase uint8

const (
	phaseIdle orbPhase = iota
	phaseThinking
	phaseToolShell
	phaseToolSearch
	phaseToolEdit
	phaseToolTest
	phaseToolWeb
	phaseStreaming
	phaseApproval
	phaseConfirm
	phaseError
	phaseDone
	phaseInterrupted
	phaseToolWait
)

// orbColorMode selects how per-dot colors are computed from the preset palette (Section 11.2).
type orbColorMode uint8

const (
	colorModeBrand orbColorMode = iota
	colorModeMono
	colorModeDual
	colorModeMulti
)

// orbStateAccent tags semantic state-highlight particles (Section 11.4).
type orbStateAccent uint8

const (
	stateAccentNone orbStateAccent = iota
	stateAccentWait
	stateAccentConfirm
	stateAccentFail
	stateAccentDone
)

// satStatus represents a subagent satellite's ring status (Section 11.7).
type satStatus uint8

const (
	satRun satStatus = iota
	satWait
	satDone
	satFail
	satQueued
)

// satOrbSpec describes one orbiting subagent satellite rendered around a parent orb.
type satOrbSpec struct {
	ID       string
	Executor string // canonical agent id ("codex" | "claude" | "agy" | "opencode" | ...)
	Phase    orbPhase
	Status   satStatus
	Label    string // e.g. "Claude Code · 子代理"
	Task     string
	Model    string
	Elapsed  string
}

// orbParams is the fully resolved per-frame parameter set (DEFAULTS -> base -> phaseBase -> preset.phases[phase]).
type orbParams struct {
	Agent          string
	Brand          string
	Phase          orbPhase
	Loop           orbLoop
	Speed          float64
	SpeedMul       float64
	Reverse        bool
	StartAt        float64
	Spin           float64
	Turn           float64 // degrees
	Tilt           float64 // degrees
	Wobble         float64
	Dots           float64
	Spread         float64
	DotSize        float64
	Perspective    float64
	DepthSize      float64
	DepthFade      float64
	Opacity        float64
	ColorMode      orbColorMode
	Primary        style.Color
	Secondary      style.Color
	PrimaryLight   style.Color
	SecondaryLight style.Color
	Multi          []style.Color
	Accent         style.Color
	StateAccent    orbStateAccent
	Highlight      float64
	Chroma         float64
	Glow           float64
	Desat          float64
	LogoMix        float64
	MarkDwell      float64
	StateDwell     float64
	Morph          float64
	CrossMorphMs   float64
	StartMark      bool
	Aura           float64
	Settle         bool
}

type orbPhaseOverride struct {
	hasLoop        bool
	loop           orbLoop
	hasSpeed       bool
	speed          float64
	hasSpeedMul    bool
	speedMul       float64
	hasStateAccent bool
	stateAccent    orbStateAccent
	hasHighlight   bool
	highlight      float64
	hasDesat       bool
	desat          float64
	hasOpacity     bool
	opacity        float64
	hasLogoMix     bool
	logoMix        float64
	hasGlow        bool
	glow           float64
	hasSettle      bool
	settle         bool
}

type orbPreset struct {
	ID          string
	Name        string
	Short       string
	Logo        string
	Motto       string
	Personality string
	Base        orbParams
	Phases      map[orbPhase]orbPhaseOverride
}

// orbStateMorphMs is the particle re-formation time between any two states
// (思考 ↔ 执行 ↔ 审批 ↔ 输出), smoothstep ease-in-out, redirectable mid-flight.
const orbStateMorphMs = 320

// isExecOrbPhase reports the 执行中 phases (commands, tools, edits, tests, web).
func isExecOrbPhase(ph orbPhase) bool {
	switch ph {
	case phaseToolShell, phaseToolSearch, phaseToolEdit, phaseToolTest, phaseToolWeb, phaseToolWait:
		return true
	}
	return false
}

// settledOrbFixedTime returns the canonical still-frame timestamp for each cognitive/tool
// particle orb when rendered at rest (0 FPS) in completed trace rows or under ReduceMotion.
func settledOrbFixedTime(ph orbPhase) float64 {
	switch ph {
	case phaseThinking:
		return 2.6
	case phaseToolSearch:
		return 1.35
	case phaseToolEdit:
		return 0.25 // crisp dotted △ outline
	case phaseToolTest:
		return 0.28 // cleanly aligned & verified horizontal bands
	case phaseToolShell:
		return 2.10 // 3 crisp crossing orbital streams
	case phaseToolWeb:
		return 1.90 // stacked horizontal rings with centered wave
	default:
		return 2.0
	}
}

func defaultOrbParams() orbParams {
	return orbParams{
		Loop:           loopSphere,
		Speed:          1.0,
		SpeedMul:       1.0,
		Spin:           1.0,
		Tilt:           18.0,
		Wobble:         0.2,
		Dots:           1.0,
		Spread:         1.0,
		DotSize:        1.0,
		Perspective:    1.0,
		DepthSize:      1.0,
		DepthFade:      1.0,
		Opacity:        1.0,
		ColorMode:      colorModeBrand,
		Primary:        style.Hex("#8B5CF6"),
		Secondary:      style.Hex("#22D3EE"),
		PrimaryLight:   style.Hex("#6D28D9"),
		SecondaryLight: style.Hex("#0E7490"),
		Accent:         style.Hex("#F59E0B"),
		Highlight:      0.08,
		Chroma:         0.85,
		Glow:           0.25,
		LogoMix:        1.0,
		MarkDwell:      1.8,
		StateDwell:     2.45,
		Morph:          0.95,
		CrossMorphMs:   orbStateMorphMs,
		StartMark:      true,
		Aura:           0.35,
	}
}

var orbPhaseBaseTable = map[orbPhase]orbPhaseOverride{
	phaseIdle: {
		hasLoop: true, loop: loopLogo,
		hasSpeedMul: true, speedMul: 0,
		hasLogoMix: true, logoMix: 1,
		hasGlow: true, glow: 0.1,
	},
	phaseThinking:   {},
	phaseToolShell:  {hasLoop: true, loop: loopOrbitWork},
	phaseToolSearch: {hasLoop: true, loop: loopMeridian},
	phaseToolEdit:   {hasLoop: true, loop: loopShape},
	phaseToolTest:   {hasLoop: true, loop: loopSolve},
	phaseToolWeb:    {hasLoop: true, loop: loopListen},
	phaseToolWait:   {hasLoop: true, loop: loopRings, hasSpeedMul: true, speedMul: 0.65},
	phaseStreaming: {
		hasLoop: true, loop: loopStream,
		hasSpeedMul: true, speedMul: 1.35,
		hasLogoMix: true, logoMix: 0.35,
	},
	phaseApproval: {
		hasLoop: true, loop: loopRings,
		hasSpeedMul: true, speedMul: 0.55,
		hasStateAccent: true, stateAccent: stateAccentWait,
		hasHighlight: true, highlight: 0.38,
		hasLogoMix: true, logoMix: 0.6,
	},
	phaseConfirm: {
		hasLoop: true, loop: loopPulse,
		hasSpeedMul: true, speedMul: 0.7,
		hasStateAccent: true, stateAccent: stateAccentConfirm,
		hasHighlight: true, highlight: 0.42,
		hasLogoMix: true, logoMix: 0.6,
	},
	phaseError: {
		hasLoop: true, loop: loopScatter,
		hasSpeedMul: true, speedMul: 0.5,
		hasStateAccent: true, stateAccent: stateAccentFail,
		hasHighlight: true, highlight: 0.5,
		hasDesat: true, desat: 0.55,
		hasLogoMix: true, logoMix: 0,
		hasGlow: true, glow: 0.15,
	},
	phaseDone: {
		hasLoop: true, loop: loopLogo,
		hasSpeedMul: true, speedMul: 0.35,
		hasStateAccent: true, stateAccent: stateAccentDone,
		hasHighlight: true, highlight: 0.22,
		hasSettle: true, settle: true,
	},
	phaseInterrupted: {
		hasLoop: true, loop: loopFall,
		hasSpeed: true, speed: 1,
		hasDesat: true, desat: 0.85,
		hasOpacity: true, opacity: 0.62,
		hasLogoMix: true, logoMix: 0,
		hasGlow: true, glow: 0,
	},
}

var builtInOrbPresets = map[string]orbPreset{
	"codex": func() orbPreset {
		b := defaultOrbParams()
		b.Primary = style.Hex("#2DD4A4")
		b.Secondary = style.Hex("#10A37F")
		b.PrimaryLight = style.Hex("#0A7456")
		b.SecondaryLight = style.Hex("#065F46")
		b.Loop = loopKnot
		b.ColorMode = colorModeBrand
		b.Speed = 1.0
		b.Wobble = 0.05
		b.Spin = 1.0
		b.Tilt = 24
		b.Dots = 1.0
		b.DotSize = 0.92
		b.Highlight = 0.05
		b.Accent = style.Hex("#E8FFF6")
		b.Chroma = 0.9
		b.Glow = 0.3
		b.Aura = 0.3
		b.MarkDwell = 1.8
		b.StateDwell = 2.45
		b.Morph = 0.95
		return orbPreset{
			ID: "codex", Name: "Codex", Short: "Codex", Logo: "openai",
			Motto:       "精密 · 匀速 · 可预期",
			Personality: "精密节拍器：OpenAI 六瓣花结（2,3 环面结）匀速自转，摆动极小，刀尖般的白色光点沿结线巡航。",
			Base:        b,
			Phases: map[orbPhase]orbPhaseOverride{
				phaseStreaming: {hasLoop: true, loop: loopStream, hasSpeedMul: true, speedMul: 1.5},
				phaseToolShell: {hasLoop: true, loop: loopHelix, hasSpeedMul: true, speedMul: 1.4},
			},
		}
	}(),
	"claude": func() orbPreset {
		b := defaultOrbParams()
		b.Primary = style.Hex("#E8875F")
		b.Secondary = style.Hex("#F2B48F")
		b.PrimaryLight = style.Hex("#A64824")
		b.SecondaryLight = style.Hex("#C2522D")
		b.Loop = loopBurst
		b.ColorMode = colorModeDual
		b.Speed = 0.78
		b.Wobble = 0.35
		b.Spin = 0.5
		b.Tilt = 14
		b.Dots = 1.1
		b.DotSize = 1.08
		b.Highlight = 0.08
		b.Accent = style.Hex("#FFE2C6")
		b.Chroma = 0.92
		b.Glow = 0.4
		b.Aura = 0.45
		b.MarkDwell = 2.1
		b.StateDwell = 3.0
		b.Morph = 1.15
		return orbPreset{
			ID: "claude", Name: "Claude Code", Short: "Claude", Logo: "claude",
			Motto:       "温润 · 呼吸 · 有机",
			Personality: "温润思考者：Claude 星芒辐条由内向外缓慢放射，呼吸节奏偏慢，暖橙光晕更厚。",
			Base:        b,
			Phases: map[orbPhase]orbPhaseOverride{
				phaseStreaming:  {hasLoop: true, loop: loopStream, hasSpeedMul: true, speedMul: 1.1},
				phaseToolSearch: {hasLoop: true, loop: loopMeridian, hasSpeedMul: true, speedMul: 0.85},
			},
		}
	}(),
	"agy": func() orbPreset {
		b := defaultOrbParams()
		b.Primary = style.Hex("#7C9BFF")
		b.Secondary = style.Hex("#4285F4")
		b.PrimaryLight = style.Hex("#3A56D4")
		b.SecondaryLight = style.Hex("#2157E2")
		b.Multi = []style.Color{
			style.Hex("#3186FF"),
			style.Hex("#00B95C"),
			style.Hex("#FFEE48"),
			style.Hex("#FC413D"),
			style.Hex("#3186FF"),
		}
		b.Loop = loopFloat
		b.ColorMode = colorModeMulti
		b.Speed = 0.9
		b.Wobble = 0.25
		b.Spin = 0.35
		b.Tilt = 10
		b.Dots = 1.15
		b.DotSize = 1.0
		b.Highlight = 0
		b.Chroma = 0.95
		b.Glow = 0.3
		b.Aura = 0.35
		b.MarkDwell = 1.6
		b.StateDwell = 2.6
		b.Morph = 1.0
		return orbPreset{
			ID: "agy", Name: "AGY · Antigravity", Short: "AGY", Logo: "antigravity",
			Motto:       "失重 · 上浮 · 四色",
			Personality: "失重漂浮：Antigravity 四色粒子在球体内自下而上持续漂浮、到顶淡出，像反重力气泡。",
			Base:        b,
			Phases: map[orbPhase]orbPhaseOverride{
				phaseStreaming: {hasLoop: true, loop: loopFloat, hasSpeedMul: true, speedMul: 1.6},
				phaseApproval:  {hasLoop: true, loop: loopRings},
			},
		}
	}(),
	"opencode": func() orbPreset {
		b := defaultOrbParams()
		b.Primary = style.Hex("#ECEAF8")
		b.Secondary = style.Hex("#B4AED6")
		b.PrimaryLight = style.Hex("#1C1838")
		b.SecondaryLight = style.Hex("#4F4970")
		b.Loop = loopFrame
		b.ColorMode = colorModeMono
		b.Speed = 1.0
		b.Wobble = 0.2
		b.Spin = 0.6
		b.Tilt = 18
		b.Dots = 1.1
		b.DotSize = 0.9
		b.Highlight = 0
		b.Chroma = 0
		b.Glow = 0.4
		b.Aura = 0.12
		return orbPreset{
			ID: "opencode", Name: "OpenCode", Short: "OpenCode", Logo: "opencode",
			Motto:       "终端 · 方正 · 光标",
			Personality: "终端方框：OpenCode 的双层方框在 3D 中轻转，内框像终端光标一样 1.2Hz 闪烁。",
			Base:        b,
			Phases:      map[orbPhase]orbPhaseOverride{},
		}
	}(),
	"pi": func() orbPreset {
		b := defaultOrbParams()
		b.Primary = style.Hex("#C084FC")
		b.Secondary = style.Hex("#A855F7")
		b.PrimaryLight = style.Hex("#7E22CE")
		b.SecondaryLight = style.Hex("#9333EA")
		b.Loop = loopHelix
		b.ColorMode = colorModeDual
		b.Speed = 1.05
		b.Wobble = 0.08
		b.Spin = 0.9
		b.Tilt = 20
		b.Dots = 1.0
		b.DotSize = 0.94
		b.Highlight = 0.08
		b.Accent = style.Hex("#F5D0FE")
		b.Chroma = 0.9
		b.Glow = 0.32
		b.Aura = 0.28
		return orbPreset{
			ID: "pi", Name: "Pi", Short: "Pi", Logo: "pi",
			Motto:       "极简 · 螺旋 · 可扩展",
			Personality: "极简螺旋：Pi 的紫罗兰双螺旋粒子束以紧凑节奏旋转，兼顾速度、清晰度与多模型扩展性。",
			Base:        b,
			Phases: map[orbPhase]orbPhaseOverride{
				phaseStreaming: {hasLoop: true, loop: loopStream, hasSpeedMul: true, speedMul: 1.45},
				phaseApproval:  {hasLoop: true, loop: loopRings},
			},
		}
	}(),
	"dim": func() orbPreset {
		b := defaultOrbParams()
		b.Primary = style.Hex("#4ADE80")
		b.Secondary = style.Hex("#22C55E")
		b.PrimaryLight = style.Hex("#15803D")
		b.SecondaryLight = style.Hex("#16A34A")
		b.Loop = loopHelix
		b.ColorMode = colorModeDual
		b.Speed = 1.08
		b.Wobble = 0.07
		b.Spin = 0.92
		b.Tilt = 18
		b.Dots = 1.0
		b.DotSize = 0.96
		b.Highlight = 0.1
		b.Accent = style.Hex("#BBF7D0")
		b.Chroma = 0.92
		b.Glow = 0.32
		b.Aura = 0.28
		return orbPreset{
			ID: "dim", Name: "DimAgent", Short: "Dim", Logo: "dim",
			Motto:       "常驻 · 棱镜 · 多路复用",
			Personality: "棱镜阵列：DimAgent 的翠绿粒子束围绕轻量核心同步运转，兼具常驻低延迟与清晰结构。",
			Base:        b,
			Phases: map[orbPhase]orbPhaseOverride{
				phaseStreaming: {hasLoop: true, loop: loopStream, hasSpeedMul: true, speedMul: 1.4},
				phaseApproval:  {hasLoop: true, loop: loopRings},
			},
		}
	}(),
}

func canonicalOrbAgentID(id string) string {
	norm := strings.ToLower(strings.TrimSpace(id))
	switch norm {
	case "codex", "openai", "chatgpt":
		return "codex"
	case "claude", "claude code", "claudecode", "anthropic":
		return "claude"
	case "agy", "antigravity", "gemini":
		return "agy"
	case "opencode", "open code":
		return "opencode"
	case "pi", "pi-coding-agent":
		return "pi"
	case "dim", "dimcode", "dimagent", "dima":
		return "dim"
	default:
		return norm
	}
}

func orbPresetForAgent(agentID string) orbPreset {
	canon := canonicalOrbAgentID(agentID)
	if pr, ok := builtInOrbPresets[canon]; ok {
		return pr
	}
	// Dynamic fallback for future registered agents using Section 2.3 hue-slot colors.
	darkSpec := agentColors(agentID, true)
	lightSpec := agentColors(agentID, false)
	b := defaultOrbParams()
	b.Primary = darkSpec.Acc
	b.Secondary = darkSpec.Acc2
	b.PrimaryLight = lightSpec.Acc
	b.SecondaryLight = lightSpec.Acc2
	name := runtimeName(agentID)
	if name == "" {
		name = "Agent"
	}
	return orbPreset{
		ID:     canon,
		Name:   name,
		Short:  name,
		Logo:   aiBrandSlug(agentID),
		Base:   b,
		Phases: map[orbPhase]orbPhaseOverride{},
	}
}

func applyOrbPhaseOverride(p *orbParams, ov orbPhaseOverride) {
	if ov.hasLoop {
		p.Loop = ov.loop
	}
	if ov.hasSpeed {
		p.Speed = ov.speed
	}
	if ov.hasSpeedMul {
		p.SpeedMul = ov.speedMul
	}
	if ov.hasStateAccent {
		p.StateAccent = ov.stateAccent
	}
	if ov.hasHighlight {
		p.Highlight = ov.highlight
	}
	if ov.hasDesat {
		p.Desat = ov.desat
	}
	if ov.hasOpacity {
		p.Opacity = ov.opacity
	}
	if ov.hasLogoMix {
		p.LogoMix = ov.logoMix
	}
	if ov.hasGlow {
		p.Glow = ov.glow
	}
	if ov.hasSettle {
		p.Settle = ov.settle
	}
}

// resolveOrbParams resolves DEFAULTS -> preset.base -> phaseBase[phase] -> preset.phases[phase]
// and scales cadence/density subtly with the active Effort level (Spec 11.2 & 11.11).
func resolveOrbParams(agentID string, phase orbPhase, effort domain.EffortLevel) orbParams {
	pr := orbPresetForAgent(agentID)
	p := pr.Base
	pb := orbPhaseBaseTable[phase]
	pp := pr.Phases[phase]

	applyOrbPhaseOverride(&p, pb)
	applyOrbPhaseOverride(&p, pp)

	// Speed rule (Spec 11.2): speed(phase) = base.speed * speedMul unless explicit absolute speed set.
	mul := 1.0
	if pp.hasSpeedMul {
		mul = pp.speedMul
	} else if pb.hasSpeedMul {
		mul = pb.speedMul
	}
	p.SpeedMul = mul
	if pp.hasSpeed {
		p.Speed = pp.speed
	} else if pb.hasSpeed {
		p.Speed = pb.speed
	} else {
		p.Speed = pr.Base.Speed * mul
	}

	// Dedicated, instantly recognisable per-activity particle forms (inspired by Thinking Orbs).
	// They preserve the agent's brand colours, colour mode, dot size and tempo, while never echoing
	// the static logo mid-run so every active step has a crisp, distinct silhouette even at 18px.
	switch phase {
	case phaseThinking:
		p.Loop = loopThink
		p.LogoMix = 0
		p.Tilt = 0
		p.Turn = 0
		p.Spin = 0
		p.Wobble = 0
	case phaseToolSearch:
		p.Loop = loopMeridian
		p.LogoMix = 0
		p.Tilt = 14
		p.Turn = 0
		p.Spin = 0.25
		p.Wobble = 0.05
	case phaseToolEdit:
		p.Loop = loopShape
		p.LogoMix = 0
		p.Tilt = 0
		p.Turn = 0
		p.Spin = 0
		p.Wobble = 0.06
	case phaseToolTest:
		p.Loop = loopSolve
		p.LogoMix = 0
		p.Tilt = 16
		p.Turn = 0
		p.Spin = 0.32
		p.Wobble = 0.06
	case phaseToolShell:
		p.Loop = loopOrbitWork
		p.LogoMix = 0
		p.Tilt = 10
		p.Turn = 0
		p.Spin = 0.28
		p.Wobble = 0.05
	case phaseToolWeb:
		p.Loop = loopListen
		p.LogoMix = 0
		p.Tilt = 18
		p.Turn = 0
		p.Spin = 0.20
		p.Wobble = 0.04
	}
	p.CrossMorphMs = orbStateMorphMs

	// Preserve Thinking Logos effort cadence/density scaling relative to default effort.
	switch domain.NormalizeEffortLevel(effort) {
	case domain.EffortLow:
		p.Dots *= 0.82
		p.Speed *= 1.12
		p.MarkDwell *= 0.86
		p.StateDwell *= 0.82
	case domain.EffortHigh:
		p.Dots *= 1.16
		p.Speed *= 0.94
		p.MarkDwell *= 1.08
		p.StateDwell *= 1.14
	case domain.EffortXHigh:
		p.Dots *= 1.32
		p.Speed *= 0.88
		p.MarkDwell *= 1.12
		p.StateDwell *= 1.24
	case domain.EffortMax, domain.EffortUltra:
		p.Dots *= 1.45
		p.Speed *= 0.84
		p.MarkDwell *= 1.18
		p.StateDwell *= 1.32
	}

	p.Phase = phase
	p.Brand = pr.Logo
	p.Agent = pr.ID
	return p
}

func orbStateAccentColor(dark bool, acc orbStateAccent) style.Color {
	switch acc {
	case stateAccentWait:
		if dark {
			return style.Hex("#FBBF24")
		}
		return style.Hex("#D97706")
	case stateAccentConfirm:
		if dark {
			return style.Hex("#F472B6")
		}
		return style.Hex("#BE185D")
	case stateAccentFail:
		if dark {
			return style.Hex("#F87171")
		}
		return style.Hex("#BE123C")
	case stateAccentDone:
		if dark {
			return style.Hex("#34D399")
		}
		return style.Hex("#047857")
	default:
		if dark {
			return style.Hex("#22D3EE")
		}
		return style.Hex("#0E7490")
	}
}

func satStatusColor(dark bool, st satStatus, execPrimary style.Color) style.Color {
	switch st {
	case satRun:
		return execPrimary
	case satWait:
		return orbStateAccentColor(dark, stateAccentWait)
	case satDone:
		return orbStateAccentColor(dark, stateAccentDone)
	case satFail:
		return orbStateAccentColor(dark, stateAccentFail)
	default:
		if dark {
			return style.Hex("#7C76A3")
		}
		return style.Hex("#8E88B0")
	}
}

func orbPhaseStatusText(phase orbPhase, zh bool) string {
	if zh {
		switch phase {
		case phaseIdle:
			return "空闲"
		case phaseThinking:
			return "思考中…"
		case phaseToolShell:
			return "运行命令…"
		case phaseToolSearch:
			return "搜索中…"
		case phaseToolEdit:
			return "修改文件…"
		case phaseToolTest:
			return "运行测试…"
		case phaseToolWeb:
			return "调用工具…"
		case phaseToolWait:
			return "等待中…"
		case phaseStreaming:
			return "输出中…"
		case phaseApproval:
			return "等待审批…"
		case phaseConfirm:
			return "需要你确认"
		case phaseError:
			return "出错了"
		case phaseDone:
			return "已完成"
		case phaseInterrupted:
			return "已中断"
		default:
			return "运行中…"
		}
	}
	switch phase {
	case phaseIdle:
		return "Idle"
	case phaseThinking:
		return "Thinking…"
	case phaseToolShell:
		return "Running command…"
	case phaseToolSearch:
		return "Searching…"
	case phaseToolEdit:
		return "Editing files…"
	case phaseToolTest:
		return "Running tests…"
	case phaseToolWeb:
		return "Calling tool…"
	case phaseToolWait:
		return "Waiting…"
	case phaseStreaming:
		return "Streaming…"
	case phaseApproval:
		return "Awaiting approval…"
	case phaseConfirm:
		return "Needs confirmation"
	case phaseError:
		return "Error"
	case phaseDone:
		return "Completed"
	case phaseInterrupted:
		return "Interrupted"
	default:
		return "Working…"
	}
}

func orbPhaseShortBadge(phase orbPhase, zh bool) string {
	if zh {
		switch phase {
		case phaseThinking:
			return "思考中"
		case phaseToolShell:
			return "运行中"
		case phaseToolSearch:
			return "搜索中"
		case phaseToolEdit:
			return "修改中"
		case phaseToolTest:
			return "验证中"
		case phaseToolWeb:
			return "调用中"
		case phaseToolWait:
			return "等待中"
		case phaseStreaming:
			return "输出中"
		case phaseApproval:
			return "等待审批"
		case phaseConfirm:
			return "需要确认"
		case phaseError:
			return "出错了"
		case phaseDone:
			return "已完成"
		case phaseInterrupted:
			return "已中断"
		default:
			return "空闲"
		}
	}
	return strings.TrimSuffix(orbPhaseStatusText(phase, false), "…")
}

// inferActiveOrbPhase derives activity from the timeline. Only a pending approval
// request can put a running tool into phaseApproval.
func inferActiveOrbPhase(history []domain.Entry, runID string, state domain.State, awaitingApproval, needsUserConfirm bool) orbPhase {
	switch state {
	case "":
		return phaseIdle
	case domain.Completed:
		return phaseDone
	case domain.Failed:
		return phaseError
	case domain.Interrupted, domain.Cancelled:
		return phaseInterrupted
	case domain.NeedsReconcile:
		return phaseConfirm
	case domain.Queued, domain.Dispatching:
		return phaseThinking
	}
	if needsUserConfirm {
		return phaseConfirm
	}
	if awaitingApproval {
		return phaseApproval
	}
	if runID == "" {
		return phaseThinking
	}
	inFlight := func(st string) bool { return st == "" || st == "inProgress" || st == "running" }
	// runningTool finds the newest still-running tool of the run. Runtimes stream reasoning
	// summaries while a long command is executing; the chat's live bar keeps showing the
	// command ("正在测试"), so the sidebar card and composer telemetry must not flip to
	// "思考中" just because a reasoning entry landed after it.
	runningTool := func() (orbPhase, bool) {
		for i := len(history) - 1; i >= 0; i-- {
			e := history[i]
			if e.RunID == runID && e.Kind == "tool" && inFlight(e.Status) {
				return orbPhaseForOrbMode(classifyActiveToolOrbMode(e)), true
			}
		}
		return phaseIdle, false
	}
	for i := len(history) - 1; i >= 0; i-- {
		e := history[i]
		if e.RunID != runID {
			continue
		}
		switch e.Kind {
		case "usage", "event", "diagnostic", "changes":
			continue
		case "plan":
			return phaseToolTest
		case "reasoning":
			if inFlight(e.Status) {
				if ph, ok := runningTool(); ok {
					return ph
				}
				return phaseThinking
			}
		case "tool":
			if inFlight(e.Status) {
				return orbPhaseForOrbMode(classifyActiveToolOrbMode(e))
			}
		case "assistant":
			if strings.TrimSpace(e.Text) != "" && e.Status != "completed" && e.Status != "failed" && e.Status != "interrupted" {
				return phaseStreaming
			}
		}
		break
	}
	if ph, ok := runningTool(); ok {
		return ph
	}
	return phaseThinking
}

// inferSubagentExecutor resolves the real executing agent for a subagent
// strictly following Section 11.7 precedence:
// subagentInfo.ProviderHint -> modelBrandSlug(runtime, Model) -> AgentType -> parentRuntime.
func inferSubagentExecutor(info subagentInfo, parentRuntime string) string {
	if h := canonicalOrbAgentID(info.ProviderHint); h != "" && isKnownOrbAgent(h) {
		return h
	}
	if strings.TrimSpace(info.Model) != "" {
		slug := modelBrandSlug("", info.Model)
		if c := canonicalOrbAgentID(slug); c != "" && isKnownOrbAgent(c) {
			return c
		}
	}
	if t := canonicalOrbAgentID(info.AgentType); t != "" && isKnownOrbAgent(t) {
		return t
	}
	if p := canonicalOrbAgentID(parentRuntime); p != "" {
		return p
	}
	return "codex"
}

func isKnownOrbAgent(id string) bool {
	switch id {
	case "codex", "claude", "agy", "opencode":
		return true
	default:
		return domain.IsKnownRuntime(id)
	}
}

func orbAgentDisplayName(id string) string {
	pr := orbPresetForAgent(id)
	if pr.Name != "" {
		return pr.Name
	}
	return runtimeName(id)
}

func orbAgentShortName(id string) string {
	pr := orbPresetForAgent(id)
	if pr.Short != "" {
		return pr.Short
	}
	return runtimeName(id)
}

// ── 25 Procedural 3D Particle Loops (Exact Line-by-Line Port of orb-engine.js LOOPS) ──

type orbLoopCtx struct {
	cloud []bakedLogoPoint
	pt    float64 // elapsed seconds since phase start (for scatter/fall)
	small bool    // true for inline ≤24px orbs; uses crisp low-clutter dot layouts
}

// evalShapePerimeter samples one of 4 closed geometric outlines at u ∈ [0, 1),
// all starting at top (0, +y) and winding clockwise so cross-shape morphs never twist:
// 0 = △ Triangle, 1 = □ Rounded Square, 2 = ○ Circle, 3 = ◇ Diamond.
func evalShapePerimeter(shape int, u float64) (float64, float64) {
	u = fractF64(u)
	switch shape % 4 {
	case 0: // Equilateral Triangle △
		vx := [4]float64{0, 0.79, -0.79, 0}
		vy := [4]float64{0.88, -0.52, -0.52, 0.88}
		s := u * 3.0
		e := int(s) % 3
		f := s - math.Floor(s)
		return vx[e] + (vx[e+1]-vx[e])*f, vy[e] + (vy[e+1]-vy[e])*f
	case 1: // Rounded Square □ (top-midpoint start, clockwise)
		const h = 0.72
		var x, y float64
		switch {
		case u < 0.125:
			f := u / 0.125
			x, y = h*f, h
		case u < 0.375:
			f := (u - 0.125) / 0.25
			x, y = h, h-2*h*f
		case u < 0.625:
			f := (u - 0.375) / 0.25
			x, y = h-2*h*f, -h
		case u < 0.875:
			f := (u - 0.625) / 0.25
			x, y = -h, -h+2*h*f
		default:
			f := (u - 0.875) / 0.125
			x, y = -h+h*f, h
		}
		if r := math.Hypot(x, y); r > 0.85 {
			sc := (0.85 + (r-0.85)*0.30) / r
			x *= sc
			y *= sc
		}
		return x, y
	case 2: // Circle ○ (top start, clockwise)
		a := math.Pi*0.5 - thinkingLogosTwoPi*u
		return math.Cos(a) * 0.80, math.Sin(a) * 0.80
	default: // Diamond ◇ (top start, clockwise)
		vx := [5]float64{0, 0.84, 0, -0.84, 0}
		vy := [5]float64{0.88, 0, -0.88, 0, 0.88}
		s := u * 4.0
		e := int(s) % 4
		f := s - math.Floor(s)
		return vx[e] + (vx[e+1]-vx[e])*f, vy[e] + (vy[e+1]-vy[e])*f
	}
}

var blocksCells = [][2]float64{
	{0, 0}, {4, 0},
	{0, 1}, {1, 1}, {3, 1}, {4, 1},
	{0, 2}, {2, 2}, {4, 2},
	{0, 3}, {4, 3},
	{0, 4}, {4, 4},
}

var wireCubeEdges = [12][2]int{
	{0, 1}, {1, 3}, {3, 2}, {2, 0},
	{4, 5}, {5, 7}, {7, 6}, {6, 4},
	{0, 4}, {1, 5}, {2, 6}, {3, 7},
}

func rot2D(x, y, a float64) (float64, float64) {
	c, s := math.Cos(a), math.Sin(a)
	return x*c - y*s, x*s + y*c
}

func fractF64(v float64) float64 {
	return v - math.Floor(v)
}

func smoothStepF64(e float64) float64 {
	return e * e * (3.0 - 2.0*e)
}

func smootherStepF64(e float64) float64 {
	return e * e * e * (e*(e*6.0-15.0) + 10.0)
}

func signF64(v float64) float64 {
	if v < 0 {
		return -1
	}
	if v > 0 {
		return 1
	}
	return 0
}

// evalOrbLoop computes unit-sphere coordinates (x, y, z; Y-up), sizeMul, highlight [0..1], and alpha [0..1]
// for particle index i of n at simulation time t. Zero allocations.
func evalOrbLoop(loop orbLoop, i, n int, t float64, ctx *orbLoopCtx) (x, y, z, sizeMul, hl, alpha float64) {
	fi := float64(i)
	fn := float64(max(n, 1))

	switch loop {
	case loopLogo:
		if ctx != nil && len(ctx.cloud) > 0 {
			p := ctx.cloud[i%len(ctx.cloud)]
			return float64(p.x) * 0.92, float64(p.y) * 0.92, float64(p.z), 1, 0, 1
		}
		sx, sy, sz := fibSphere(i, n)
		return sx * 0.9, sy * 0.9, sz * 0.9, 1, 0, 1

	case loopSphere:
		sx, sy, sz := fibSphere(i, n)
		r := 0.9 * (1.0 + 0.1*(valueNoise2D(sx*2.0+t*0.7, sz*2.0+sy)-0.5)*2.0)
		return sx * r, sy * r, sz * r, 1, 0, 1

	case loopHalo:
		a := thinkingLogosTwoPi*fi/fn + t*0.55
		j := hash2D(fi, 3.1)
		r := 0.86 + 0.08*math.Sin(a*9.0+t*4.0) + 0.05*(j-0.5)
		beam := math.Pow(math.Max(0, math.Cos(a-t*1.6)), 24.0)
		return math.Cos(a) * r, 0.07*math.Sin(a*5.0-t*3.0) + 0.04*(j-0.5), math.Sin(a) * r, 1, beam, 1

	case loopKnot:
		u := thinkingLogosTwoPi * fi / fn
		r := 0.5 + 0.24*math.Cos(3.0*u)
		tj := 0.07 * (hash2D(fi, 1.3) - 0.5)
		tk := 0.07 * (hash2D(fi, 2.7) - 0.5)
		hd := (fractF64(fi/fn-t*0.22) - 0.5) * fn / 10.0
		head := math.Exp(-(hd * hd))
		return (r + tj) * math.Cos(2.0*u), (r + tj) * math.Sin(2.0*u), 0.26*math.Sin(3.0*u) + tk, 1.0 + head*0.9, head, 1

	case loopMeridian:
		small := (ctx != nil && ctx.small) || n <= 64
		var lat, lon float64
		if small {
			const arms = 8
			rows := 5
			active := min(n, arms*rows)
			if i >= active {
				return 0, 0, 0, 0, 0, 0
			}
			arm := i % arms
			row := i / arms
			lat = (float64(row)/float64(max(rows-1, 1))*2.0 - 1.0) * (math.Pi * 0.36)
			lon = thinkingLogosTwoPi * float64(arm) / float64(arms)
		} else {
			const arms = 13
			rows := max((n+arms-1)/arms, 2)
			arm := i % arms
			row := i / arms
			lat = ((float64(row)+0.5)/float64(rows)*2.0 - 1.0) * (math.Pi * 0.42)
			lon = thinkingLogosTwoPi * float64(arm) / float64(arms)
		}
		scanLon := math.Mod(t*2.3, thinkingLogosTwoPi)
		dLon := math.Remainder(lon-scanLon, thinkingLogosTwoPi)
		beam := math.Exp(-(dLon * dLon) / 0.16)
		const rad = 0.88
		if small {
			return rad * math.Cos(lat) * math.Cos(lon), rad * math.Sin(lat), rad * math.Cos(lat) * math.Sin(lon), 0.86 + beam*0.72, beam, 0.50 + 0.50*beam
		}
		return rad * math.Cos(lat) * math.Cos(lon), rad * math.Sin(lat), rad * math.Cos(lat) * math.Sin(lon), 0.74 + beam*0.92, beam, 0.34 + 0.66*beam

	case loopCube:
		sx, sy, sz := fibSphere(i, n)
		m := math.Max(math.Abs(sx), math.Max(math.Abs(sy), math.Abs(sz)))
		if m < 1e-6 {
			m = 1
		}
		cx, cy, cz := sx/m*0.58, sy/m*0.58, sz/m*0.58
		stepF := math.Floor(t / 0.9)
		step := int(stepF)
		ax := ((step % 3) + 3) % 3
		ph := smootherStepF64(clamp01F64(fractF64(t/0.9) / 0.7))
		var coord float64
		switch ax {
		case 0:
			coord = cx
		case 1:
			coord = cy
		default:
			coord = cz
		}
		act := 0.0
		if coord > 0.19 {
			act = 1.0
			dir := -1.0
			if hash2D(stepF, 1) < 0.5 {
				dir = 1.0
			}
			ang := ph * math.Pi * 0.5 * dir
			switch ax {
			case 0:
				cy, cz = rot2D(cy, cz, ang)
			case 1:
				cx, cz = rot2D(cx, cz, ang)
			default:
				cx, cy = rot2D(cx, cy, ang)
			}
		}
		return cx, cy, cz, 1, act * (1.0 - ph) * 0.8, 1

	case loopCrystal:
		sx, sy, sz := fibSphere(i, n)
		l := math.Max(1e-6, math.Abs(sx)+math.Abs(sy)+math.Abs(sz))
		front := fractF64(t * 0.3)
		rank := fi / fn
		lit := clamp01F64((front - rank) / 0.05)
		hd := (rank - front) / 0.02
		head := math.Exp(-(hd * hd))
		return sx / l * 0.94, sy / l * 0.94, sz / l * 0.94, 0.85 + head*0.9, head, 0.35 + 0.65*lit

	case loopWave:
		g := int(math.Ceil(math.Sqrt(fn * 1.3)))
		if g < 2 {
			g = 2
		}
		a := float64(i%g)/float64(g-1)*2.0 - 1.0
		b := float64(i/g)/float64(g-1)*2.0 - 1.0
		wx, wz := a*0.88, b*0.88
		inside := 0.0
		if wx*wx+wz*wz < 0.8 {
			inside = 1.0
		}
		wy := 0.2 * math.Sin(3.2*wx+t*2.2) * math.Cos(3.0*wz+t*1.5)
		return wx, wy, wz, 1, math.Max(0, wy*4.0-0.5), inside

	case loopRings:
		const R = 9
		ring := i % R
		j := i / R
		m := (n + R - 1) / R
		ry := (float64(ring)/float64(R-1)*2.0 - 1.0) * 0.72
		br := 0.5 + 0.5*math.Sin(t*2.4-float64(ring)*0.7)
		rad := math.Sqrt(math.Max(0, 1.0-ry*ry/0.6)) * (0.62 + 0.28*br)
		ang := thinkingLogosTwoPi*float64(j)/float64(max(m, 1)) + float64(ring)*0.35 + t*0.25
		h := 0.0
		if br > 0.92 {
			h = 1.0
		}
		return math.Cos(ang) * rad, ry, math.Sin(ang) * rad, 0.8 + br*0.4, h, 0.55 + 0.45*br

	case loopPulse:
		sx, sy, sz := fibSphere(i, n)
		ph := fractF64(t * 0.9)
		beat := math.Exp(-ph*7.0)*0.22 + math.Exp(-math.Abs(ph-0.22)*14.0)*0.12
		r := 0.8 + beat
		clampedY := math.Max(-1.0, math.Min(1.0, sy))
		rd := (math.Acos(clampedY)/math.Pi - ph*1.4) / 0.06
		ring := math.Exp(-(rd * rd))
		return sx * r, sy * r, sz * r, 1.0 + ring*0.6, ring, 1

	case loopBurst:
		const K = 11
		s := i % K
		u := hash2D(fi, 9.2)
		dx, dy, dz := fibSphere(s, K)
		d := 0.22 + 0.72*fractF64(u+t*0.32)
		sw := 0.06 * math.Sin(t*2.0+float64(s))
		tip := 1.0
		if d > 0.8 {
			tip = 1.0 - (d-0.8)/0.14
		}
		h := 0.0
		if d < 0.3 {
			h = 0.7
		}
		return dx*d + sw*dz, dy * d, dz*d - sw*dx, 0.7 + 0.6*(1.0-d), h, clamp01F64(tip)

	case loopStar4:
		a := thinkingLogosTwoPi * hash2D(fi, 1.7)
		s := math.Sqrt(hash2D(fi, 4.4))
		tw := 0.86 + 0.14*math.Sin(t*3.1)
		ca, sa := math.Cos(a), math.Sin(a)
		px := s * math.Pow(math.Abs(ca), 3.0) * signF64(ca) * 0.95 * tw
		py := s * math.Pow(math.Abs(sa), 3.0) * signF64(sa) * 0.95 * tw
		px, py = rot2D(px, py, math.Sin(t*0.6)*0.25)
		pz := 0.3 * (1.0 - s) * math.Cos(a*2.0+t)
		h := 0.0
		if s < 0.18 {
			h = 1.0
		}
		return px, py, pz, 0.8 + 0.7*(1.0-s), h, 1

	case loopCrescent:
		sx, sy, sz := fibSphere(i, n)
		lx, ly, lz := math.Sin(t*0.55), 0.15, math.Cos(t*0.55)
		d := sx*lx + sy*ly + sz*lz
		lit := smoothStepF64(clamp01F64((d + 0.15) / 0.45))
		td := (d + 0.05) / 0.1
		term := math.Exp(-(td * td))
		return sx * 0.9, sy * 0.9, sz * 0.9, 0.7 + 0.5*lit, term * 0.9, 0.1 + 0.9*lit

	case loopFloat:
		yy := fractF64(hash2D(fi, 2.2)+t*0.16)*2.0 - 1.0
		rr := math.Sqrt(math.Max(0, 1.0-yy*yy)) * math.Sqrt(hash2D(fi, 5.5))
		a := thinkingLogosTwoPi*hash2D(fi, 8.1) + yy*1.3 + t*0.3
		edge := math.Min(1.0, (1.0-math.Abs(yy))*4.0)
		h := 0.0
		if yy > 0.7 {
			h = 0.8
		}
		return math.Cos(a) * rr * 0.9, yy * 0.9, math.Sin(a) * rr * 0.9, 0.7 + 0.6*hash2D(fi, 3.0), h, edge

	case loopFlock:
		g := i % 3
		k := i / 3
		m := float64((n + 2) / 3)
		side := -1.0
		if k%2 == 1 {
			side = 1.0
		}
		pos := float64(k/2) / math.Max(1.0, m*0.5)
		ca := t*0.7 + float64(g)*thinkingLogosTwoPi/3.0
		cx, cz := math.Cos(ca)*0.55, math.Sin(ca)*0.55
		cy := 0.25 * math.Sin(ca*2.0+float64(g))
		hx, hz := -math.Sin(ca), math.Cos(ca)
		back, lat := pos*0.55, side*pos*0.38
		flap := 0.05 * math.Sin(t*8.0+float64(k))
		sz := 1.0
		h := 0.0
		if k < 2 {
			sz = 1.6
			h = 1.0
		}
		return cx - hx*back + hz*lat, cy + flap + 0.02*hash2D(fi, 1.0), cz - hz*back - hx*lat, sz, h, 1.0 - pos*0.4

	case loopHelix:
		u := fi / fn
		s := float64(i % 2)
		a := thinkingLogosTwoPi*2.4*u + t*1.3 + math.Pi*s
		hy := (u*2.0 - 1.0) * 0.86
		r := 0.42 + 0.08*math.Sin(u*9.0+t)
		hd := (fractF64(u-t*0.25) - 0.5) * 14.0
		return math.Cos(a) * r, hy, math.Sin(a) * r, 1, math.Exp(-(hd * hd)), 1

	case loopPopcorn:
		sx, sy, sz := fibSphere(i, n)
		ph := fractF64(hash2D(fi, 7.3)*7.0 + t*0.55)
		r, h := 0.86, 0.0
		if ph < 0.14 {
			k := ph / 0.14
			s := math.Sin(k * math.Pi)
			r += 0.3 * s
			h = s
		}
		return sx * r, sy * r, sz * r, 1.0 + h*0.8, h, 1

	case loopStream:
		sx, sy, sz := fibSphere(i, n)
		k := fractF64(hash2D(fi, 2.9) + t*0.5)
		r := 0.2 + 0.76*smoothStepF64(k)
		h := 0.0
		if k < 0.12 {
			h = 1.0
		}
		return sx * r, sy * r, sz * r, 1.25 - k*0.5, h, math.Sin(k*math.Pi)*0.9 + 0.1

	case loopLattice:
		g := int(math.Round(math.Cbrt(fn)))
		if g < 3 {
			g = 3
		}
		a := i % g
		b := (i / g) % g
		cc := (i / (g * g)) % g
		lx := (float64(a)/float64(g-1)*2.0 - 1.0) * 0.58
		ly := (float64(b)/float64(g-1)*2.0 - 1.0) * 0.58
		lz := (float64(cc)/float64(g-1)*2.0 - 1.0) * 0.58
		sw := math.Sin(t*1.4) * 0.62
		hd := (lx + ly*0.3 - sw) / 0.1
		h := math.Exp(-(hd * hd))
		al := 0.0
		if i < g*g*g {
			al = 1.0
		}
		return lx, ly, lz, 1.0 + h*0.7, h, al

	case loopTwin:
		side := -1.0
		if i%2 == 1 {
			side = 1.0
		}
		sx, sy, sz := fibSphere(i/2, (n+1)/2)
		blink := 1.0
		if fractF64(t/3.2) > 0.955 {
			blink = 0.12
		}
		look := 0.08 * math.Sin(t*0.9)
		return side*0.44 + sx*0.36 + look, sy*0.36*blink + 0.02, sz * 0.36, 1, 0, 1

	case loopBlocks:
		cell := blocksCells[i%len(blocksCells)]
		bounce := 0.08 * math.Max(0, math.Sin(t*3.2-cell[0]*0.8))
		jx := hash2D(fi, 1.0) - 0.5
		jy := hash2D(fi, 2.0) - 0.5
		jz := hash2D(fi, 3.0) - 0.5
		h := 0.0
		if bounce > 0.06 {
			h = 1.0
		}
		return (cell[0]-2.0)*0.36 + jx*0.26, (2.0-cell[1])*0.36 + jy*0.26 + bounce, jz * 0.3, 1, h, 1

	case loopFrame:
		q := fi / fn * 4.0
		side := int(math.Floor(q)) % 4
		u := fractF64(q)*2.0 - 1.0
		inner := i%3 == 0
		hh, ww := 0.78, 0.60
		if inner {
			hh, ww = 0.42, 0.30
		}
		var fx, fy float64
		switch side {
		case 0:
			fx, fy = u*ww, hh
		case 1:
			fx, fy = ww, -u*hh
		case 2:
			fx, fy = -u*ww, -hh
		default:
			fx, fy = -ww, u*hh
		}
		caret := 0.0
		if inner && fractF64(t*1.2) < 0.5 {
			caret = 0.8
		}
		return fx, fy, 0.12 * math.Sin(u*3.0+t), 1, caret, 1

	case loopWirecube:
		e := wireCubeEdges[i%12]
		u := fractF64(float64(i)/12.0*0.618 + hash2D(fi, 4.0))
		vert := func(k int) (float64, float64, float64) {
			vx, vy, vz := -0.5, -0.5, -0.5
			if k&1 != 0 {
				vx = 0.5
			}
			if k&2 != 0 {
				vy = 0.5
			}
			if k&4 != 0 {
				vz = 0.5
			}
			return vx, vy, vz
		}
		ax, ay, az := vert(e[0])
		bx, by, bz := vert(e[1])
		hd := (fractF64(u-t*0.5) - 0.5) * 9.0
		head := math.Exp(-(hd * hd))
		return ax + (bx-ax)*u, ay + (by-ay)*u, az + (bz-az)*u, 1.0 + head*0.6, head, 1

	case loopThink:
		nc := max(int(fn*0.4), 5)
		if i < nc {
			// breathing core, slowly turning
			sx, sy, sz := fibSphere(i, nc)
			sx, sz = rot2D(sx, sz, t*0.6)
			r := 0.42 * (1.0 + 0.1*math.Sin(t*2.1))
			return sx * r, sy * r, sz * r, 1.05, 0, 0.95
		}
		m := float64(max(n-nc, 1))
		j := float64(i - nc)
		a := thinkingLogosTwoPi*j/m + t*0.55
		head := math.Mod(t*1.9, thinkingLogosTwoPi)
		d := math.Remainder(a-head, thinkingLogosTwoPi)
		comet := math.Exp(-(d * d) * 9.0)
		// orbit ring inclined 42° toward the viewer, then rolled 30° in the screen plane:
		// an upright, diagonal "atom" ellipse — never a flat, lying-down disc.
		rx, rz := math.Cos(a)*0.9, math.Sin(a)*0.9
		const inc, roll = 42.0 * math.Pi / 180.0, 30.0 * math.Pi / 180.0
		ry := rz * math.Sin(inc)
		rz = rz * math.Cos(inc)
		rx, ry = rot2D(rx, ry, roll)
		return rx, ry, rz, 0.72 + 0.75*comet, comet, 0.5 + 0.5*comet

	case loopExec:
		nt := max(int(fn*0.24), 6)
		if i < nt {
			// ▶ triangle, gently pulsing
			u := fi / float64(nt) * 3.0
			e := int(u)
			k := u - float64(e)
			vx := [4]float64{0.34, -0.2, -0.2, 0.34}
			vy := [4]float64{0, 0.3, -0.3, 0}
			sc := 1.0 + 0.06*math.Sin(t*3.2)
			x := (vx[e] + (vx[e+1]-vx[e])*k) * sc
			y := (vy[e] + (vy[e+1]-vy[e])*k) * sc
			return x, y, 0.02, 0.95, 0.15, 1
		}
		m := float64(max(n-nt, 1))
		u := (fi - float64(nt)) / m * 3.0
		seg := math.Floor(u)
		loc := u - seg
		a := thinkingLogosTwoPi/3.0*seg + loc*(thinkingLogosTwoPi/3.0*0.66) - t*2.3
		h := math.Pow(loc, 6.0)
		r := 0.86
		return math.Cos(a) * r, math.Sin(a) * r, 0.03 * (hash2D(fi, 4.4) - 0.5), 0.85 + 0.55*h, h, 0.6 + 0.4*loc

	case loopShape:
		small := (ctx != nil && ctx.small) || n <= 64
		step := t * 0.68
		idx := int(math.Floor(step))
		curShape := ((idx % 4) + 4) % 4
		nextShape := (curShape + 1) % 4
		frac := fractF64(step)
		morph := 0.0
		if frac > 0.56 {
			morph = smootherStepF64((frac - 0.56) / 0.44)
		}
		if small {
			outer := min(n, 21)
			if i >= outer {
				return 0, 0, 0, 0, 0, 0
			}
			u := float64(i) / float64(max(outer, 1))
			x0, y0 := evalShapePerimeter(curShape, u)
			x1, y1 := evalShapePerimeter(nextShape, u)
			px := x0 + (x1-x0)*morph
			py := y0 + (y1-y0)*morph
			pz := 0.10 * math.Sin(u*thinkingLogosTwoPi*2.0+t*1.4)
			d := math.Remainder(u-fractF64(t*0.55), 1.0)
			hl := math.Exp(-(d * d) / 0.010)
			return px, py, pz, 0.90 + 0.50*hl, hl, 0.70 + 0.30*hl
		}
		outer := max(int(fn*0.74), 32)
		if i < outer {
			u := float64(i) / float64(outer)
			x0, y0 := evalShapePerimeter(curShape, u)
			x1, y1 := evalShapePerimeter(nextShape, u)
			px := x0 + (x1-x0)*morph
			py := y0 + (y1-y0)*morph
			pz := 0.14 * math.Sin(u*thinkingLogosTwoPi*2.0+t*1.4)
			d := math.Remainder(u-fractF64(t*0.55), 1.0)
			hl := math.Exp(-(d * d) / 0.006)
			return px, py, pz, 0.85 + 0.65*hl, hl, 0.64 + 0.36*hl
		}
		innerN := max(n-outer, 1)
		u := float64(i-outer) / float64(innerN)
		x0, y0 := evalShapePerimeter(curShape, u)
		x1, y1 := evalShapePerimeter(nextShape, u)
		px := (x0 + (x1-x0)*morph) * 0.56
		py := (y0 + (y1-y0)*morph) * 0.56
		return px, py, -0.30, 0.70, 0, 0.34

	case loopSolve:
		small := (ctx != nil && ctx.small) || n <= 64
		bands, perBand := 6, max(n/6, 6)
		if small {
			bands, perBand = 4, 9
		}
		active := min(n, bands*perBand)
		if i >= active {
			return 0, 0, 0, 0, 0, 0
		}
		band := i / perBand
		col := i % perBand
		cyc := fractF64(t * 0.36)
		scramble := 0.0
		switch {
		case cyc >= 0.30 && cyc < 0.56:
			scramble = smoothStepF64((cyc - 0.30) / 0.26)
		case cyc >= 0.56 && cyc < 0.90:
			scramble = 1.0 - smootherStepF64((cyc-0.56)/0.34)
		}
		bandNorm := float64(band) / float64(max(bands-1, 1))
		lat := (bandNorm*2.0 - 1.0) * (math.Pi * 0.35)
		dir := 1.0
		if band%2 == 1 {
			dir = -1.0
		}
		lon := thinkingLogosTwoPi*float64(col)/float64(max(perBand, 1)) + t*0.50*dir + scramble*dir*1.45
		const rad = 0.86
		px := rad * math.Cos(lat) * math.Cos(lon)
		py := rad * math.Sin(lat)
		pz := rad * math.Cos(lat) * math.Sin(lon)
		if scramble > 0.001 {
			shear := 0.95
			jitter := 0.16
			if small {
				shear = 0.55
				jitter = 0.06
			}
			ang := scramble * shear * dir
			switch band % 3 {
			case 0:
				py, pz = rot2D(py, pz, ang)
			case 1:
				px, py = rot2D(px, py, ang)
			default:
				px, pz = rot2D(px, pz, ang)
			}
			px += scramble * jitter * (hash2D(fi, 3.1) - 0.5)
			py += scramble * jitter * (hash2D(fi, 7.3) - 0.5)
			pz += scramble * jitter * (hash2D(fi, 11.7) - 0.5)
		}
		hl := 0.0
		if cyc < 0.26 {
			sweep := cyc / 0.26
			dl := (bandNorm - sweep) / 0.22
			hl = math.Exp(-(dl * dl))
		} else if scramble > 0.1 {
			hl = scramble * 0.35 * hash2D(fi, 5.1)
		}
		if small {
			return px, py, pz, 0.92 + 0.55*hl, hl, 0.68 + 0.32*hl
		}
		al := 0.44 + 0.56*math.Max(hl, 1.0-scramble*0.35)
		return px, py, pz, 0.78 + 0.65*hl, hl, al

	case loopOrbitWork:
		small := (ctx != nil && ctx.small) || n <= 64
		const orbits = 3
		perOrbit := max(n/orbits, 6)
		if small {
			perOrbit = min(max(n/orbits, 8), 12)
		}
		active := min(n, orbits*perOrbit)
		if i >= active {
			return 0, 0, 0, 0, 0, 0
		}
		orb := i % orbits
		col := i / orbits
		var incDeg, rollDeg, spd float64
		switch orb {
		case 0:
			incDeg, rollDeg, spd = 36, 22, 1.75
		case 1:
			incDeg, rollDeg, spd = -44, -36, -1.45
		default:
			incDeg, rollDeg, spd = 68, 82, 2.05
		}
		u := float64(col) / float64(max(perOrbit, 1))
		a := thinkingLogosTwoPi * u
		pkt := fractF64(u*2.0 - t*spd*0.26 + float64(orb)*0.33)
		head := math.Pow(pkt, 5.0)
		trail := math.Pow(pkt, 1.5)
		rad := 0.88 + 0.03*(hash2D(fi, 2.3)-0.5)
		ox, oz := math.Cos(a)*rad, math.Sin(a)*rad
		inc := incDeg * math.Pi / 180.0
		roll := rollDeg * math.Pi / 180.0
		oy := oz * math.Sin(inc)
		oz = oz * math.Cos(inc)
		ox, oy = rot2D(ox, oy, roll)
		if small {
			return ox, oy, oz, 0.82 + 0.72*head, head, 0.42 + 0.58*trail
		}
		return ox, oy, oz, 0.66 + 0.90*head, head, 0.18 + 0.82*trail

	case loopListen:
		small := (ctx != nil && ctx.small) || n <= 64
		rings, perRing := 8, max(n/8, 6)
		if small {
			rings, perRing = 5, 9
		}
		active := min(n, rings*perRing)
		if i >= active {
			return 0, 0, 0, 0, 0, 0
		}
		ring := i / perRing
		col := i % perRing
		ringNorm := float64(ring) / float64(max(rings-1, 1))
		lat := (ringNorm*2.0 - 1.0) * (math.Pi * 0.37)
		wavePhase := ringNorm*math.Pi*1.8 - t*3.4
		crest := 0.5 + 0.5*math.Sin(wavePhase)
		sharp := crest * crest
		rad := math.Cos(lat) * (0.82 + 0.14*crest)
		wy := math.Sin(lat)*0.84 + 0.045*math.Cos(wavePhase)
		ang := thinkingLogosTwoPi*float64(col)/float64(max(perRing, 1)) + t*0.35
		if small {
			return math.Cos(ang) * rad, wy, math.Sin(ang) * rad, 0.82 + 0.60*sharp, sharp * 0.9, 0.48 + 0.52*crest
		}
		return math.Cos(ang) * rad, wy, math.Sin(ang) * rad, 0.70 + 0.70*sharp, sharp * 0.9, 0.30 + 0.70*crest

	case loopScatter:
		sx, sy, sz := fibSphere(i, n)
		pt := 2.0
		if ctx != nil {
			pt = ctx.pt
		}
		k := math.Min(1.0, pt/0.5)
		j := 0.06 * math.Sin(t*40.0+fi) * math.Max(0, 1.0-pt/1.2)
		r := 0.86 + 0.28*hash2D(fi, 6.0)*smoothStepF64(k) + j
		h := 0.0
		if hash2D(fi, 2.0) < 0.5 {
			h = 1.0
		}
		return sx * r, sy * r, sz * r, 0.9, h, 1

	case loopFall:
		sx, sy, sz := fibSphere(i, n)
		pt := 2.0
		if ctx != nil {
			pt = ctx.pt
		}
		k := smoothStepF64(math.Min(1.0, pt/0.9))
		fy := -0.82 + hash2D(fi, 5.0)*0.08
		k2 := k * k
		return sx * 0.86 * (1.0 + 0.25*k), sy*0.86 + (fy-sy*0.86)*k2, sz * 0.86 * (1.0 - 0.4*k), 1, 0, 1

	default:
		sx, sy, sz := fibSphere(i, n)
		return sx * 0.9, sy * 0.9, sz * 0.9, 1, 0, 1
	}
}
