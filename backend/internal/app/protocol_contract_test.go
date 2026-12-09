package app

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"kephal/internal/domain"
)

func TestProtocolGoldenFixturesMatchDomain(t *testing.T) {
	fixturesDir := filepath.Join("..", "..", "..", "protocol", "rpc-fixtures")
	cases := []struct {
		file   string
		target func() any
		check  func(t *testing.T, v any)
	}{
		{
			file:   "updater_status.json",
			target: func() any { return &domain.AppUpdateState{} },
			check: func(t *testing.T, v any) {
				st := v.(*domain.AppUpdateState)
				if !st.Check.UpdateAvailable || st.Check.Latest == nil || st.Check.Latest.Version != "0.3.0" {
					t.Fatalf("unexpected updater fixture parse: %+v", st.Check)
				}
				if st.Job.Status != "downloading" || st.Job.Progress != 0.5 {
					t.Fatalf("unexpected updater job parse: %+v", st.Job)
				}
			},
		},
		{
			file:   "computer_status.json",
			target: func() any { return &domain.ComputerState{} },
			check: func(t *testing.T, v any) {
				st := v.(*domain.ComputerState)
				if !st.Config.Enabled || !st.Status.Installed || st.Status.PermissionState.Accessibility != domain.PermGranted {
					t.Fatalf("unexpected computer fixture parse: %+v", st)
				}
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.file, func(t *testing.T) {
			raw, err := os.ReadFile(filepath.Join(fixturesDir, tc.file))
			if err != nil {
				t.Fatalf("read fixture %s: %v", tc.file, err)
			}
			dst := tc.target()
			if err := json.Unmarshal(raw, dst); err != nil {
				t.Fatalf("unmarshal %s: %v", tc.file, err)
			}
			tc.check(t, dst)
		})
	}
}
