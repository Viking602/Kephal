//go:build darwin || linux || windows

package terminal

import (
	"os"
	"testing"
)

func TestSessionDefaultColorsAcrossSplits(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	root := Options{Command: []string{exe, "-test.run=^$"}, Colors: DefaultColors{Foreground: RGBColor(1, 2, 3)}}
	split := Options{Command: root.Command, Colors: DefaultColors{Background: RGBColor(4, 5, 6)}}
	s, err := Start(root, split)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		_ = s.Close()
		s.Wait()
	}()
	check := func(want ...DefaultColors) {
		t.Helper()
		s.mu.Lock()
		defer s.mu.Unlock()
		for i, colors := range want {
			if got := s.panes[i+1].screen.defaultColors; got != colors {
				t.Errorf("pane %d colors = %+v, want %+v", i+1, got, colors)
			}
		}
	}
	if err := s.Split(1, true); err != nil {
		t.Fatal(err)
	}
	check(root.Colors, split.Colors)
	updated := DefaultColors{Foreground: RGBColor(12, 34, 56), Background: RGBColor(78, 90, 12)}
	s.SetDefaultColors(updated)
	if err := s.Split(2, false); err != nil {
		t.Fatal(err)
	}
	check(updated, updated, updated)
	s.SetDefaultColors(DefaultColors{})
	check(DefaultColors{}, DefaultColors{}, DefaultColors{})
}
