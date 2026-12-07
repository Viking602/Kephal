package ui

import (
	"image"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
	"kephal/internal/domain"
)

func TestComposerLongDraftIMECommitAndUndo(t *testing.T) {
	s := demoDesktop()
	s.snapshot.Approvals = nil
	v := s.session(s.selected)
	longDraft := strings.Repeat("用于测试长草稿的分段排版。\n", 240) + "末尾"
	v.draft = longDraft
	tt := ui.NewTester(s.view, 1280, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	if err := tt.Click(s.tr("Message")); err != nil {
		t.Fatal(err)
	}
	tt.Command("selectAll")
	tt.Key(0, ui.KeyRight)
	tt.Compose("nihao", 5)
	if v.draft != longDraft {
		t.Fatal("IME preedit should leave the saved draft value alone")
	}
	tt.Type("你好")
	if v.draft != longDraft+"你好" {
		t.Fatal("the IME commit should append to the long draft")
	}
	tt.Frame()
	tt.Command("undo")
	if v.draft != longDraft {
		t.Fatal("undo after rebuilding the composer should restore the draft")
	}
	tt.Command("redo")
	if v.draft != longDraft+"你好" {
		t.Fatal("redo should restore the committed text")
	}
}

func TestComposerThemeWavePreservesDraftSelectionAndLayout(t *testing.T) {
	s := demoDesktop()
	s.snapshot.Approvals = nil
	s.prefs.Appearance = "dark"
	s.prefs.ShowWorkspace = false
	v := s.session(s.selected)
	v.draft = "草稿 PDF"
	v.attachments = []domain.Attachment{{ID: "paper", Name: "notes.pdf", MIMEType: "application/pdf"}}
	tt := ui.NewTester(s.view, 1280, 860)
	if err := tt.Click(s.tr("Message")); err != nil {
		t.Fatal(err)
	}
	tt.Command("selectAll")
	tt.Advance(450 * time.Millisecond)
	original, ok := tt.Find(s.tr("Message"))
	if !ok || !tt.Focused(s.tr("Message")) {
		t.Fatal("composer did not receive focus")
	}
	for _, appearance := range []string{"light", "dark"} {
		if err := tt.Click(s.tr("Switch to " + appearance + " mode")); err != nil {
			t.Fatal(err)
		}
		tt.Frame()
		if s.prefs.Appearance != appearance || !s.themeWave.active {
			t.Fatalf("expected the %s wallpaper wave", appearance)
		}
		tt.Advance(90 * time.Millisecond)
		got, ok := tt.Find(s.tr("Message"))
		if !ok || got != original || !tt.Focused(s.tr("Message")) {
			t.Fatalf("composer moved or lost focus during the %s switch: %v -> %v", appearance, original, got)
		}
		if v.draft != "草稿 PDF" || len(v.attachments) != 1 || v.attachments[0].ID != "paper" {
			t.Fatalf("composer draft or attachments changed during the %s switch", appearance)
		}
		saveShotIfRequested(t, "composer-theme-wave-"+appearance, tt.Image())
		tt.Advance(themeWaveDuration)
		if s.themeWave.active {
			t.Fatal("theme wave did not settle")
		}
	}
	tt.Type("替换")
	if v.draft != "替换" {
		t.Fatalf("input selection was lost during the theme switch: %q", v.draft)
	}
}

func TestComposerEditMenuFollowsLanguageAndEditsText(t *testing.T) {
	s := demoDesktop()
	s.snapshot.Approvals = nil
	v := s.session(s.selected)
	v.setDraft("Draft text")
	tt, viewContext := newUITesterWithContext(s.view, 1280, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	openMenu := func() {
		t.Helper()
		if err := tt.RightClick(s.tr("Message")); err != nil {
			t.Fatal(err)
		}
	}
	for _, lang := range []struct {
		tag, paste, selectAll string
	}{
		{"en", "Paste", "Select All"},
		{"zh-Hans", "粘贴", "全选"},
	} {
		viewContext.Post(func() { s.setLanguagePref(lang.tag) })
		tt.SetLocale(lang.tag)
		openMenu()
		for _, label := range []string{lang.paste, lang.selectAll} {
			if _, ok := tt.AccessByRole(ui.RoleMenuItem, label); !ok {
				t.Fatalf("expected the in-window edit menu item %q in %s, got %q", label, lang.tag, tt.Texts())
			}
		}
		tt.Key(0, ui.KeyEscape)
	}
	tt.SetClipboard("新的草稿")
	openMenu()
	want := []string{"剪切", "复制", "粘贴", "全选"}
	if runtime.GOOS == "windows" {
		want = append(want, "撤销", "删除")
	}
	for _, label := range want {
		if _, ok := tt.AccessByRole(ui.RoleMenuItem, label); !ok {
			t.Fatalf("missing edit menu item %q in %q", label, tt.Texts())
		}
	}
	selectAll, _ := tt.AccessByRole(ui.RoleMenuItem, "全选")
	if selectAll.Disabled {
		t.Fatal("expected Select All to be enabled with a nonempty draft")
	}
	tt.ClickAt(selectAll.Bounds.Center())
	openMenu()
	paste, ok := tt.AccessByRole(ui.RoleMenuItem, "粘贴")
	if !ok || paste.Disabled {
		t.Fatalf("expected Paste to be enabled with clipboard text, got %q", tt.Texts())
	}
	tt.ClickAt(paste.Bounds.Center())
	if v.draft != "新的草稿" {
		t.Fatalf("paste should replace the selected draft, got %q", v.draft)
	}
}

func TestLiquidContextMenuRendersAndExecutesActions(t *testing.T) {
	for _, tc := range []struct {
		name string
		dark bool
	}{
		{"light", false},
		{"dark", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := demoDesktop()
			s.prefs.Language = "zh-Hans"
			s.prefs.Theme = "spring-missive"
			s.prefs.Appearance = tc.name
			s.snapshot.Approvals = nil
			if len(s.snapshot.Threads) > 0 {
				if s.titleGenInFlight == nil {
					s.titleGenInFlight = map[string]bool{}
				}
				s.titleGenInFlight[s.snapshot.Threads[0].ID] = true
			}

			tt := ui.NewTester(s.view, 1280, 860)
			tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
			tt.Frame()

			// Right-click the first sidebar thread row to trigger liquidContextMenu.
			if len(s.snapshot.Threads) == 0 {
				t.Fatal("demoDesktop returned no threads")
			}
			firstTitle := s.snapshot.Threads[0].Title
			if err := tt.RightClick(firstTitle); err != nil {
				t.Fatalf("right-click sidebar thread %q: %v", firstTitle, err)
			}
			tt.Advance(220 * time.Millisecond)
			if r, ok := tt.Find("仅看此项目"); ok {
				tt.MoveTo(ui.Point{X: r.X + r.W/2, Y: r.Y + r.H/2})
				tt.Advance(80 * time.Millisecond)
			}

			for _, want := range []string{"归档会话", "正在生成标题…", "项目设置"} {
				if !tt.HasText(want) {
					t.Fatalf("theme=%s liquidContextMenu missing item %q, texts=%v", tc.name, want, tt.Texts())
				}
			}

			// Clicking "项目设置" closes the menu and opens Settings -> Projects tab (5).
			if err := tt.Click("项目设置"); err != nil {
				t.Fatalf("click 项目设置 in liquidContextMenu: %v", err)
			}
			if !s.settings || s.settingsTab != 5 {
				t.Fatalf("expected Settings -> Projects tab after clicking 项目设置, got open=%v tab=%d", s.settings, s.settingsTab)
			}
		})
	}
}

func countRegionDiffPixels(a, b *image.RGBA, rect ui.Rect) int {
	if a == nil || b == nil {
		return 0
	}
	bounds := a.Bounds().Intersect(b.Bounds())
	x0 := max(bounds.Min.X, int(rect.X)-2)
	y0 := max(bounds.Min.Y, int(rect.Y)-2)
	x1 := min(bounds.Max.X, int(rect.X+rect.W)+2)
	y1 := min(bounds.Max.Y, int(rect.Y+rect.H)+2)
	changed := 0
	for y := y0; y < y1; y++ {
		for x := x0; x < x1; x++ {
			pa := a.RGBAAt(x, y)
			pb := b.RGBAAt(x, y)
			dr := int(pa.R) - int(pb.R)
			dg := int(pa.G) - int(pb.G)
			db := int(pa.B) - int(pb.B)
			if dr < 0 {
				dr = -dr
			}
			if dg < 0 {
				dg = -dg
			}
			if db < 0 {
				db = -db
			}
			if dr+dg+db >= 18 {
				changed++
			}
		}
	}
	return changed
}

func countSelectionPixels(img *image.RGBA, rect ui.Rect) (blueCount, yellowCount int) {
	if img == nil {
		return 0, 0
	}
	b := img.Bounds()
	x0 := max(b.Min.X, int(rect.X)-2)
	y0 := max(b.Min.Y, int(rect.Y)-2)
	x1 := min(b.Max.X, int(rect.X+rect.W)+2)
	y1 := min(b.Max.Y, int(rect.Y+rect.H)+2)
	for y := y0; y < y1; y++ {
		for x := x0; x < x1; x++ {
			px := img.RGBAAt(x, y)
			if px.R > 235 && px.G > 220 && px.B < 130 {
				yellowCount++
			}
			if int(px.B)-int(px.R) >= 24 && px.B > 180 && px.R < 225 && px.G < 238 {
				blueCount++
			}
		}
	}
	return blueCount, yellowCount
}

func TestTextSelectionColorAndRightClickPreservesSelection(t *testing.T) {
	// 1. All theme presets, appearances, and font variants must use cool blue (never yellow) for Selection.
	for _, preset := range themePresets {
		for _, dark := range []bool{false, true} {
			for _, fontName := range []string{defaultUIFont, "Inter"} {
				cfg := themeConfigForFont(preset.ID, fontName)
				sel := cfg.Theme(dark).Selection
				if sel.A == 0 {
					t.Fatalf("preset=%s dark=%v font=%q has transparent Selection color", preset.ID, dark, fontName)
				}
				if sel.R > 220 && sel.G > 200 && sel.B < 130 {
					t.Fatalf("preset=%s dark=%v font=%q still uses yellow Selection %+v", preset.ID, dark, fontName, sel)
				}
				if sel.B <= sel.R {
					t.Fatalf("preset=%s dark=%v font=%q expected blue-tinted Selection (B > R), got %+v", preset.ID, dark, fontName, sel)
				}
			}
		}
	}

	// 2. Drag-selecting multi-paragraph Markdown shows blue highlight (never yellow), keeps highlight
	// on right-click (including near edges and on repeat right-clicks), and copies cleanly.
	s := nebulaDemoDesktop("light")
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil

	v := s.session(s.selected)
	const (
		userPrompt = "User bubble text selected and right clicked."
		para1      = "First paragraph words to select across lines."
		para2      = "Second paragraph keeps highlight on right click."
	)
	v.history = []domain.Entry{
		{
			Seq: 1, ID: "u-sel-1", Kind: "input", Title: "User",
			Text: userPrompt,
		},
		{
			Seq: 2, ID: "a-sel-1", Kind: "assistant", Title: "Codex", Status: "completed",
			Text: para1 + "\n\n" + para2,
		},
	}

	tt := ui.NewTester(s.view, 1280, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: true, TextScale: 1})
	tt.Frame()

	r1, ok1 := tt.Find(para1)
	r2, ok2 := tt.Find(para2)
	ru, okU := tt.Find(userPrompt)
	if !ok1 || !ok2 || !okU {
		t.Fatalf("missing test paragraphs: ok1=%v ok2=%v okU=%v texts=%v", ok1, ok2, okU, tt.Texts())
	}
	menuItem := func(label string) ui.AccessInfo {
		t.Helper()
		item, ok := tt.AccessByRole(ui.RoleMenuItem, label)
		if !ok || item.Disabled || item.Bounds.Empty() {
			t.Fatalf("expected enabled selection menu item %q, texts=%v", label, tt.Texts())
		}
		return item
	}

	imgBase := tt.Image()
	baseB1, _ := countSelectionPixels(imgBase, r1)
	baseB2, _ := countSelectionPixels(imgBase, r2)

	// Drag-select across both paragraphs.
	tt.Press(ui.Point{X: r1.X + 40, Y: r1.Y + r1.H/2}, 0)
	tt.MoveTo(ui.Point{X: r2.X + 140, Y: r2.Y + r2.H/2})
	tt.Release(ui.Point{X: r2.X + 140, Y: r2.Y + r2.H/2})
	tt.Frame()

	imgDrag := tt.Image()
	b1, y1 := countSelectionPixels(imgDrag, r1)
	b2, y2 := countSelectionPixels(imgDrag, r2)
	if b1 <= baseB1+30 || b2 <= baseB2+30 || y1 > 0 || y2 > 0 {
		t.Fatalf("after drag select expected blue highlight increase and zero yellow (r1 %d->%d yellow=%d, r2 %d->%d yellow=%d)",
			baseB1, b1, y1, baseB2, b2, y2)
	}

	// Right-click inside selected paragraph -> opens Liquid Glass menu AND preserves blue highlight!
	tt.RightClickAt(ui.Point{X: r1.X + 60, Y: r1.Y + r1.H/2})
	menuItem("复制")
	menuItem("复制全文")
	imgMenu1 := tt.Image()
	mb1, my1 := countSelectionPixels(imgMenu1, r1)
	mb2, my2 := countSelectionPixels(imgMenu1, r2)
	if mb1 <= baseB1+30 || mb2 <= baseB2+30 || my1 > 0 || my2 > 0 {
		t.Fatalf("after right-click expected selection highlight preserved (r1 %d->%d yellow=%d, r2 %d->%d yellow=%d)",
			baseB1, mb1, my1, baseB2, mb2, my2)
	}

	// Second right-click near the end of paragraph -> menu stays open & selection stays highlighted!
	tt.RightClickAt(ui.Point{X: r1.X + r1.W - 4, Y: r1.Y + r1.H/2})
	copySelection := menuItem("复制")
	imgMenu2 := tt.Image()
	rb1, _ := countSelectionPixels(imgMenu2, r1)
	rb2, _ := countSelectionPixels(imgMenu2, r2)
	if rb1 <= baseB1+30 || rb2 <= baseB2+30 {
		t.Fatalf("repeated right-click lost selection highlight (r1 %d->%d, r2 %d->%d)", baseB1, rb1, baseB2, rb2)
	}

	// Click "复制" -> copies multi-paragraph selection, closes menu, and STILL preserves selection highlight!
	tt.ClickAt(copySelection.Bounds.Center())
	if tt.HasText("复制全文") {
		t.Fatal("expected selection menu to close after clicking 复制")
	}
	clip := tt.Clipboard()
	if !strings.Contains(clip, "paragraph") || !strings.Contains(clip, "Second") {
		t.Fatalf("expected multi-paragraph copied selection, got %q", clip)
	}
	imgAfterCopy := tt.Image()
	cb1, _ := countSelectionPixels(imgAfterCopy, r1)
	cb2, _ := countSelectionPixels(imgAfterCopy, r2)
	if cb1 <= baseB1+30 || cb2 <= baseB2+30 {
		t.Fatalf("expected selection highlight kept after KeepFocus copy (r1 %d->%d, r2 %d->%d)", baseB1, cb1, baseB2, cb2)
	}

	// 3. A selectable user message bubble keeps highlight on right-click and copies selection.
	imgBeforeUser := tt.Image()
	tt.Press(ui.Point{X: ru.X + 28, Y: ru.Y + ru.H/2}, 0)
	tt.MoveTo(ui.Point{X: ru.X + 140, Y: ru.Y + ru.H/2})
	tt.Release(ui.Point{X: ru.X + 140, Y: ru.Y + ru.H/2})
	tt.Frame()
	imgUserDrag := tt.Image()
	ubDiff := countRegionDiffPixels(imgBeforeUser, imgUserDrag, ru)
	_, uyDrag := countSelectionPixels(imgUserDrag, ru)
	if ubDiff < 60 || uyDrag > 0 {
		t.Fatalf("user bubble drag selection expected visible non-yellow highlight (diff=%d yellow=%d)", ubDiff, uyDrag)
	}

	tt.SetClipboard("")
	tt.RightClickAt(ui.Point{X: ru.X + 70, Y: ru.Y + ru.H/2})
	copySelection = menuItem("复制")
	menuItem("复制全文")
	imgUserMenu := tt.Image()
	ubMenuDiff := countRegionDiffPixels(imgBeforeUser, imgUserMenu, ru)
	_, uyMenu := countSelectionPixels(imgUserMenu, ru)
	if ubMenuDiff < ubDiff*9/10 || uyMenu > 0 {
		t.Fatalf("user bubble lost highlight on right-click (menuDiff=%d dragDiff=%d yellow=%d)", ubMenuDiff, ubDiff, uyMenu)
	}
	tt.ClickAt(copySelection.Bounds.Center())
	if got := tt.Clipboard(); got == "" || !strings.Contains(userPrompt, got) || len(got) >= len(userPrompt) {
		t.Fatalf("expected partial selected substring from user bubble, got %q", got)
	}
}

func TestSelectionAddToConversationAnnotationsFlow(t *testing.T) {
	// 1. Unit tests for prompt serialization helper formatAnnotationsForPrompt.
	if got := formatAnnotationsForPrompt(nil, "  hello  "); got != "hello" {
		t.Fatalf("0 annotations expected trimmed draft %q, got %q", "hello", got)
	}
	single := []chatQuoteAnnotation{{Quote: "line1\nline2"}}
	if got, want := formatAnnotationsForPrompt(single, "please fix"), "> line1\n> line2\n\nplease fix"; got != want {
		t.Fatalf("1 annotation without note got %q, want %q", got, want)
	}
	singleNote := []chatQuoteAnnotation{{Quote: "quoted snippet", Note: "why this?"}}
	if got, want := formatAnnotationsForPrompt(singleNote, ""), "> quoted snippet\nwhy this?"; got != want {
		t.Fatalf("1 annotation with note and empty draft got %q, want %q", got, want)
	}
	multi := []chatQuoteAnnotation{
		{Quote: "first quote", Note: "first note"},
		{Quote: "second quote"},
	}
	wantMulti := "[1]\n> first quote\nfirst note\n\n[2]\n> second quote\n\nfollowup"
	if got := formatAnnotationsForPrompt(multi, "followup"); got != wantMulti {
		t.Fatalf("multi annotations got %q, want %q", got, wantMulti)
	}

	// 2. Interactive flow: drag selection -> floating pill -> Add to conversation -> numbered pin ->
	// second annotation via right-click menu -> composer popover -> remove #1 -> renumber -> pin popover -> Send -> 0 FPS idle.
	s := nebulaDemoDesktop("light")
	s.prefs.Language = "zh-Hans"
	s.prefs.ShowWorkspace = false
	s.prefs.ShowChecks = false
	s.snapshot.Approvals = nil
	s.snapshot.Runs = nil

	v := s.session(s.selected)
	const (
		para1 = "First snippet for inline quote annotation."
		para2 = "Second snippet added from context menu."
	)
	v.history = []domain.Entry{
		{
			Seq: 1, ID: "a-ann-1", Kind: "assistant", Title: "Codex", Status: "completed",
			Text: para1 + "\n\n" + para2,
		},
	}

	tt, viewContext := newUITesterWithContext(s.view, 1280, 860)
	tt.SetPreferences(ui.Preferences{ReduceMotion: false, TextScale: 1})
	tt.Frame()
	for elapsed := time.Duration(0); tt.FrameRequested() && elapsed < 1000*time.Millisecond; elapsed += 16 * time.Millisecond {
		tt.Frame()
	}

	r1, ok1 := tt.Find(para1)
	r2, ok2 := tt.Find(para2)
	if !ok1 || !ok2 {
		t.Fatalf("missing test paragraphs: ok1=%v ok2=%v texts=%v", ok1, ok2, tt.Texts())
	}

	// While dragging with primary button held down, floating pill must stay hidden.
	tt.Press(ui.Point{X: r1.X + 16, Y: r1.Y + r1.H/2}, 0)
	tt.MoveTo(ui.Point{X: r1.X + 180, Y: r1.Y + r1.H/2})
	tt.Frame()
	if !s.primaryPointerDown {
		t.Fatal("expected primaryPointerDown true during drag")
	}
	if tt.HasText("添加到对话") {
		t.Fatal("floating selection pill must wait until pointer release before showing")
	}

	// On release, floating pill appears with "添加到对话" and "复制".
	tt.Release(ui.Point{X: r1.X + 180, Y: r1.Y + r1.H/2})
	tt.Frame()
	if s.primaryPointerDown {
		t.Fatal("expected primaryPointerDown false after release")
	}
	if !tt.HasText("添加到对话") || !tt.HasText("复制") {
		t.Fatalf("expected floating selection pill after release, texts=%v", tt.Texts())
	}

	// Click "添加到对话" -> composer shows "1 条注释", message displays numbered blue pin "注释 1", pill closes.
	if err := tt.Click("添加到对话"); err != nil {
		t.Fatalf("click floating pill 添加到对话: %v", err)
	}
	if !tt.HasText("1 条注释") {
		t.Fatalf("expected composer badge '1 条注释', texts=%v", tt.Texts())
	}
	if _, ok := tt.AccessByRole(ui.RoleButton, "注释 1"); !ok {
		t.Fatalf("expected numbered message pin '注释 1', access=%v", tt.AccessAll())
	}
	if tt.HasText("添加到对话") {
		t.Fatal("expected floating selection pill to dismiss after 添加到对话")
	}

	// Select text in paragraph 2 and add via right-click selection menu.
	tt.Press(ui.Point{X: r2.X + 16, Y: r2.Y + r2.H/2}, 0)
	tt.MoveTo(ui.Point{X: r2.X + 190, Y: r2.Y + r2.H/2})
	tt.Release(ui.Point{X: r2.X + 190, Y: r2.Y + r2.H/2})
	tt.Frame()
	tt.RightClickAt(ui.Point{X: r2.X + 80, Y: r2.Y + r2.H/2})
	addFromMenu, ok := tt.AccessByRole(ui.RoleMenuItem, "添加到对话")
	if !ok || addFromMenu.Disabled || addFromMenu.Bounds.Empty() {
		t.Fatalf("expected '添加到对话' inside right-click selection menu, texts=%v", tt.Texts())
	}
	tt.ClickAt(addFromMenu.Bounds.Center())
	if !tt.HasText("2 条注释") {
		t.Fatalf("expected composer badge '2 条注释', texts=%v", tt.Texts())
	}
	if _, ok := tt.AccessByRole(ui.RoleButton, "注释 2"); !ok {
		t.Fatalf("expected numbered message pin '注释 2', access=%v", tt.AccessAll())
	}

	// Click "2 条注释" pill in composer -> Liquid Glass popover opens.
	if err := tt.Click("2 条注释"); err != nil {
		t.Fatalf("click composer '2 条注释' pill: %v", err)
	}
	if !tt.HasText("已添加的注释 (2)") || !tt.HasText("清空") {
		t.Fatalf("expected annotations popover listing 2 items, texts=%v", tt.Texts())
	}

	// Click remove #1 inside composer popover -> drops to "1 条注释" and renumbers pin cleanly to "注释 1".
	if err := tt.Click("移除 #1"); err != nil {
		t.Fatalf("click 移除 #1: %v", err)
	}
	if !tt.HasText("1 条注释") {
		t.Fatalf("expected count updated to '1 条注释', texts=%v", tt.Texts())
	}
	if _, ok := tt.AccessByRole(ui.RoleButton, "注释 2"); ok {
		t.Fatal("expected '注释 2' to renumber cleanly to '注释 1' after removing #1")
	}
	if _, ok := tt.AccessByRole(ui.RoleButton, "注释 1"); !ok {
		t.Fatal("expected remaining annotation pin to be '注释 1'")
	}

	// Click message pin "注释 1" -> opens inline pin popover with quoted text and Remove button.
	if err := tt.Click("注释 1"); err != nil {
		t.Fatalf("click pin '注释 1': %v", err)
	}
	if !tt.HasText("移除") || !tt.HasText("snippet") {
		t.Fatalf("expected pin detail popover with quote snippet & 移除, texts=%v", tt.Texts())
	}

	// Type follow-up text and click Send -> serializes blockquote + text into Run.Input and clears annotations.
	viewContext.Post(func() { v.setDraft("请帮我优化这段逻辑") })
	tt.Frame()
	if err := tt.Click("发送"); err != nil {
		t.Fatalf("click 发送: %v", err)
	}
	if len(s.snapshot.Runs) == 0 {
		t.Fatal("expected queued/sent Run after clicking 发送")
	}
	sentInput := s.snapshot.Runs[0].Input
	if !strings.Contains(sentInput, "> ") || !strings.Contains(sentInput, "请帮我优化这段逻辑") {
		t.Fatalf("expected serialized blockquote + followup in Run.Input, got %q", sentInput)
	}
	if len(v.annotations) != 0 || tt.HasText("1 条注释") {
		t.Fatalf("expected annotations cleared after send (len=%d)", len(v.annotations))
	}
	if _, ok := tt.AccessByRole(ui.RoleButton, "注释 1"); ok {
		t.Fatal("expected message pin cleared after send")
	}

	// Settle finite animations cleanly back to 0 FPS idle.
	for elapsed := time.Duration(0); tt.FrameRequested() && elapsed < 1200*time.Millisecond; elapsed += 16 * time.Millisecond {
		tt.Frame()
	}
	if tt.FrameRequested() {
		t.Fatal("expected 0 FPS idle after annotation send transition settles")
	}
}
