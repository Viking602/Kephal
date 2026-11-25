package ui

import (
	"bytes"
	"image/png"
	"strings"

	"vortex/internal/app"
	"vortex/internal/domain"
	"vortex/internal/workspace/webcheck"
	"github.com/egoist/mygo/ui"
	"github.com/lobehub/lobe-mygo/pkg/action"
	"github.com/lobehub/lobe-mygo/pkg/choice"
	"github.com/lobehub/lobe-mygo/pkg/display"
	"github.com/lobehub/lobe-mygo/pkg/feedback"
	"github.com/lobehub/lobe-mygo/pkg/field"
	"github.com/lobehub/lobe-mygo/pkg/layout"
	"github.com/lobehub/lobe-mygo/pkg/lucide"
	ltheme "github.com/lobehub/lobe-mygo/pkg/theme"
)

type browserView struct {
	spec              webcheck.Spec
	optional, loading bool
	artifact          string
	evidence          *app.BrowserArtifact
	image             *ui.Bitmap
	issue             string
}

func (s *desktop) browser(c *ui.Context, p palette, t domain.Thread, v *browserView) {
	ui.Scroll(c.Key("browser-body")).Grow(1).MinHeight(0).Padding(12).Children(func() {
		ui.Column(c).Gap(12).FillWidth().Children(func() {
			if t.TaskID == "" {
				cardBg := p.SurfaceRaised
				cardBorder := p.BorderSubtle
				cardRad := float32(10)
				if p.Nebula {
					cardBg = p.Surface
					cardBorder = p.Border
					cardRad = 12
				}
				ui.Column(c).Padding(12).Gap(10).Radius(cardRad).Background(cardBg).Border(1, cardBorder).Children(func() {
					ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
						runtimeLogo(c, "chrome", 16)
						ui.Text(c, s.tr("Browser check")).FontSize(13).FontWeight(620).TextColor(p.Text)
					})
					ui.Column(c).Gap(4).Children(func() {
						fieldLabel(c, p, s.tr("Local URL"))
						field.Input(c.Key("browser-url"), &v.spec.URL, field.InputProps{
							Placeholder: "http://127.0.0.1:3000",
							Prefix:      lucide.Globe(),
							Size:        ltheme.Small,
						}).Label(s.tr("Local URL")).Font(defaultAppFont)
					})
					ui.Column(c).Gap(4).Children(func() {
						fieldLabel(c, p, s.tr("Result CSS selector"))
						field.Input(c.Key("browser-assert"), &v.spec.Assert, field.InputProps{
							Placeholder: s.tr("Result CSS selector"),
							Size:        ltheme.Small,
						}).Label(s.tr("Result CSS selector")).Font(defaultAppFont)
					})
					ui.Column(c).Gap(4).Children(func() {
						fieldLabel(c, p, s.tr("Expected text"))
						field.Input(c.Key("browser-expected"), &v.spec.Expected, field.InputProps{
							Placeholder: s.tr("Expected text"),
							Size:        ltheme.Small,
						}).Label(s.tr("Expected text"))
					})
					choice.Checkbox(c.Key("browser-optional"), &v.optional, s.tr("Service and interaction"), choice.CheckboxProps{})
					if v.optional {
						ui.Column(c).Gap(8).Padding(8, 0, 0, 0).BorderWidth(1, 0, 0, 0).BorderColor(p.BorderSubtle).Children(func() {
							field.Input(c.Key("browser-service"), &v.spec.Service, field.InputProps{
								Placeholder: s.tr("Dev service command (optional)"),
								Size:        ltheme.Small,
							}).Label(s.tr("Dev service command (optional)")).Font(defaultAppFont)
							field.Input(c.Key("browser-ready"), &v.spec.Ready, field.InputProps{
								Placeholder: s.tr("Ready CSS selector"),
								Size:        ltheme.Small,
							}).Label(s.tr("Ready CSS selector")).Font(defaultAppFont)
							field.Input(c.Key("browser-fill"), &v.spec.Fill, field.InputProps{
								Placeholder: s.tr("Input CSS selector"),
								Size:        ltheme.Small,
							}).Label(s.tr("Input CSS selector")).Font(defaultAppFont)
							field.Input(c.Key("browser-value"), &v.spec.Value, field.InputProps{
								Placeholder: s.tr("Test value"),
								Size:        ltheme.Small,
							}).Label(s.tr("Test value"))
							field.Input(c.Key("browser-click"), &v.spec.Click, field.InputProps{
								Placeholder: s.tr("Click CSS selector"),
								Size:        ltheme.Small,
							}).Label(s.tr("Click CSS selector")).Font(defaultAppFont)
						})
					}
					if p.Nebula {
						nebulaGradientButton(c, p, "browser-run", s.tr("Run browser check"), lucide.Play(), 28, !s.connected || v.spec.Validate() != nil, func() {
							spec := v.spec
							spec.URL = strings.TrimSpace(spec.URL)
							s.call("run.browser", app.BrowserParams{ThreadID: t.ID, Spec: spec}, nil, nil)
						}).AlignSelf(ui.Start)
					} else {
						lobeBtn(c, p, "browser-run", s.tr("Run browser check"), btnOpts{
							Variant:  action.Primary,
							Size:     ltheme.Small,
							Icon:     lucide.Play(),
							Disabled: !s.connected || v.spec.Validate() != nil,
						}).AlignSelf(ui.Start).OnClick(func() {
							spec := v.spec
							spec.URL = strings.TrimSpace(spec.URL)
							s.call("run.browser", app.BrowserParams{ThreadID: t.ID, Spec: spec}, nil, nil)
						})
					}
				})
			}

			for _, r := range s.snapshot.Runs {
				if r.ThreadID != t.ID || r.Kind != "browser" {
					continue
				}
				runItem := r
				ui.Column(c).Padding(12).Gap(8).Radius(12).Background(p.Surface).Border(1, p.Border).Children(func() {
					ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
						if p.Nebula {
							nebulaStatusPill(c, s.state(runItem.State), nebulaSessionStatusColor(p.Dark, string(runItem.State)))
						} else {
							display.Tag(c, s.state(runItem.State), display.TagProps{
								Color: s.stateTagColor(runItem.State),
								Size:  ltheme.Small,
								Round: true,
							})
						}
						ui.Text(c, runItem.CreatedAt.Local().Format("15:04")).Font(defaultAppFont).FontFeatures("tnum").FontSize(11).TextColor(p.TextSubtle)
						ui.Spacer(c)
						if runItem.ArtifactID != "" {
							if p.Nebula {
								nebulaSecondaryButton(c, p, "browser-evidence", s.tr("View evidence"), nil, 24, v.loading, func() {
									s.openBrowserEvidence(v, runItem.ArtifactID)
								})
							} else {
								lobeBtn(c, p, "browser-evidence", s.tr("View evidence"), btnOpts{
									Variant: action.Default,
									Size:    ltheme.Small,
									Loading: v.loading,
								}).OnClick(func() { s.openBrowserEvidence(v, runItem.ArtifactID) })
							}
						}
					})
					if v.artifact != runItem.ArtifactID && runItem.Detail != "" {
						ui.Text(c, runItem.Detail).FontSize(12).TextColor(p.TextMuted).Selectable()
					}
				})
				break
			}

			if v.issue != "" {
				feedback.Alert(c, v.issue, feedback.AlertProps{
					Type:       feedback.Warning,
					Variant:    feedback.Soft,
					Selectable: true,
				})
			}

			if v.evidence != nil {
				e := v.evidence.Evidence
				ui.Column(c).Padding(12).Gap(8).Radius(10).Background(p.SurfaceRaised).Border(1, p.Border).Children(func() {
					ui.Text(c, e.URL).Font(defaultAppFont).FontSize(11.5).TextColor(p.Accent).Selectable()
					ui.Text(c, e.Selector+"  ·  "+e.Observed).Font(defaultAppFont).FontSize(11.5).TextColor(p.Text).Selectable()
					if v.image != nil {
						shotBtn := ui.ButtonBase(c.Key("browser-shot-open")).Label(s.tr("Captured browser screenshot")).
							FillWidth().Height(208).Padding(6).Radius(8).Center().Clip().
							Background(p.CodeBg).Border(1, p.CodeBorder).Cursor(ui.CursorZoomIn)
						shotBtn.Children(func() {
							ui.Image(c, v.image).Fill().Fit(ui.Contain).Label(s.tr("Captured browser screenshot"))
							if shotBtn.Hovered() {
								ui.Row(c).Absolute().Top(10).Right(10).Size(26, 26).Radius(7).Center().
									Background(ui.RGBA(15, 23, 42, 0.74)).Children(func() {
									ui.Icon(c, lucide.Maximize2()).FontSize(13).TextColor(ui.RGB(255, 255, 255))
								})
							}
						}).OnClick(func() {
							title := strings.TrimSpace(e.URL)
							if title == "" {
								title = s.tr("Captured browser screenshot")
							}
							s.openImageBitmap(v.image, title)
						})
						ui.Text(c, e.CapturedAt.Local().Format("2006-01-02 15:04:05")+"  ·  "+s.tr("Click image to zoom")).
							Font(defaultAppFont).FontFeatures("tnum").FontSize(10.5).TextColor(p.TextSubtle)
					}
					if e.Detail != "" {
						feedback.Alert(c, e.Detail, feedback.AlertProps{
							Type:       feedback.Warning,
							Variant:    feedback.Soft,
							Selectable: true,
						})
					}
					if len(e.Logs) > 0 {
						layout.Divider(c, layout.DividerProps{})
						ui.Column(c).Padding(8).Radius(8).Gap(3).Background(p.CodeBg).Border(1, p.CodeBorder).Children(func() {
							for _, entry := range e.Logs {
								ui.Text(c, entry).Font(defaultAppFont).FontSize(11).Selectable().TextColor(p.TextMuted)
							}
						})
					}
				})
			}
		})
	})
}

func (s *desktop) openBrowserEvidence(v *browserView, id string) {
	if v.loading || s.ctx == nil {
		return
	}
	v.loading = true
	v.issue = ""
	go func() {
		var a app.BrowserArtifact
		err := s.client.Call(s.ctx, "artifact.content", "", app.ArtifactParams{ID: id}, &a)
		var bitmap *ui.Bitmap
		if err == nil && len(a.Evidence.Screenshot) != 0 {
			im, decodeErr := png.Decode(bytes.NewReader(a.Evidence.Screenshot))
			if decodeErr == nil {
				bitmap = ui.NewBitmap(im)
			} else {
				err = decodeErr
			}
		}
		s.post(func() {
			v.loading = false
			if err != nil {
				v.issue = err.Error()
				return
			}
			v.image, v.artifact, v.evidence = bitmap, id, &a
		})
	}()
}
