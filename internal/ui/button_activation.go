package ui

import "github.com/egoist/mygo/ui"

// onSingleActivation is for buttons that change the controls under the pointer.
// Observe the platform click count before MyGo restarts it for the new target.
func onSingleActivation(button ui.Element, activate func()) {
	type press struct {
		x, y     float32
		down     bool
		multiple bool
		skip     bool
	}
	state := ui.Local(button, "activation-press", func() press { return press{} })
	button.ObserveInput(func(ev ui.InputEvent) {
		switch ev.Kind {
		case ui.InputPointerDown:
			if ev.Button == 0 {
				*state = press{x: ev.X, y: ev.Y, down: true, multiple: ev.Clicks > 1}
			}
		case ui.InputPointerUp:
			if ev.Button == 0 && state.down {
				state.down = false
				const dragSlop = 8 // DIPs, allowing a little motion during a tap.
				dx, dy := ev.X-state.x, ev.Y-state.y
				state.skip = !ev.Canceled && (state.multiple || dx*dx+dy*dy > dragSlop*dragSlop)
			}
		case ui.InputKeyDown:
			state.skip = ev.Repeat && (ev.Key == ui.KeyEnter || ev.Key == ui.KeySpace)
		}
	}).OnClick(func() {
		if state.skip {
			state.skip = false
			return
		}
		activate()
	})
}
