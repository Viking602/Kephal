package browser

import "time"

const (
	// FreezeAfter is how long an eligible hidden tab waits before Tier 2 CDP Freeze.
	FreezeAfter = 120 * time.Second
	// HibernateAfter is how long an eligible hidden/frozen tab waits before Tier 3 Hibernation.
	HibernateAfter = 15 * time.Minute
)

// ResidencyPhase models the 3-tier memory reclamation lifecycle of a managed tab.
type ResidencyPhase string

const (
	PhaseActive     ResidencyPhase = "active"     // Visible in GUI or held awake by active agent RPC
	PhaseHidden     ResidencyPhase = "hidden"     // Tier 1: was_hidden(1), 1 FPS, GPU/SHM released
	PhaseFrozen     ResidencyPhase = "frozen"     // Tier 2: Page.setWebLifecycleState("frozen")
	PhaseHibernated ResidencyPhase = "hibernated" // Tier 3: CEF browser torn down, metadata kept
	PhaseWaking     ResidencyPhase = "waking"     // Hibernated tab re-opening in engine
)

type ResidencyState struct {
	Phase ResidencyPhase `json:"phase"`
	Since time.Time      `json:"since"`
}

type ResidencyEventKind int

const (
	ResBecameAwake ResidencyEventKind = iota
	ResBecameHidden
	ResSetFrozen
	ResHibernate
	ResBeginWake
	ResWakeFailed
	ResEngineConfirmed
)

type ResidencyEvent struct {
	Kind   ResidencyEventKind
	Now    time.Time
	Frozen bool
	Awake  bool
}

type ResidencyEffects struct {
	SendFreeze    *bool
	SendHibernate bool
}

// StepResidency is the pure state transition function for a tab's 3-tier lifecycle.
func StepResidency(st *ResidencyState, ev ResidencyEvent) ResidencyEffects {
	if st.Phase == "" {
		st.Phase = PhaseActive
	}
	switch ev.Kind {
	case ResBecameAwake:
		if st.Phase == PhaseHidden || st.Phase == PhaseFrozen {
			st.Phase = PhaseActive
			st.Since = ev.Now
		}
	case ResBecameHidden:
		if st.Phase == PhaseActive {
			st.Phase = PhaseHidden
			st.Since = ev.Now
		}
	case ResSetFrozen:
		if ev.Frozen && st.Phase == PhaseHidden {
			st.Phase = PhaseFrozen
			f := true
			return ResidencyEffects{SendFreeze: &f}
		}
		if !ev.Frozen && st.Phase == PhaseFrozen {
			st.Phase = PhaseHidden
			st.Since = ev.Now
			f := false
			return ResidencyEffects{SendFreeze: &f}
		}
	case ResHibernate:
		if st.Phase == PhaseHidden || st.Phase == PhaseFrozen || st.Phase == PhaseWaking {
			st.Phase = PhaseHibernated
			st.Since = ev.Now
			return ResidencyEffects{SendHibernate: true}
		}
	case ResBeginWake:
		if st.Phase == PhaseHibernated {
			st.Phase = PhaseWaking
			st.Since = ev.Now
		}
	case ResWakeFailed:
		if st.Phase == PhaseWaking {
			st.Phase = PhaseHibernated
			st.Since = ev.Now
		}
	case ResEngineConfirmed:
		if st.Phase == PhaseWaking {
			if ev.Awake {
				st.Phase = PhaseActive
			} else {
				st.Phase = PhaseHidden
			}
			st.Since = ev.Now
		}
	}
	return ResidencyEffects{}
}

// ResidencyBlockers summarizes live conditions that prevent freezing or hibernating a tab.
type ResidencyBlockers struct {
	Visible        bool
	Unthrottled    bool
	Loading        bool
	Audible        bool
	HasPrompt      bool
	PendingDL      bool
	HasActiveCDP   bool
	IsPrivate      bool
	BlankOrEmpty   bool
	ForThreadClose bool
}

func CanFreeze(st ResidencyState, b ResidencyBlockers, now time.Time) bool {
	if st.Phase != PhaseHidden || b.Visible || b.Unthrottled || b.Loading || b.Audible || b.HasPrompt || b.PendingDL || b.HasActiveCDP {
		return false
	}
	return !st.Since.IsZero() && now.Sub(st.Since) >= FreezeAfter
}

func CanHibernate(st ResidencyState, b ResidencyBlockers, now time.Time) bool {
	if st.Phase == PhaseHibernated || st.Phase == PhaseWaking {
		return false
	}
	if b.Loading || b.HasPrompt || b.PendingDL || b.HasActiveCDP || b.Unthrottled || b.BlankOrEmpty {
		return false
	}
	if b.ForThreadClose {
		return true
	}
	if b.Visible || b.Audible || b.IsPrivate {
		return false
	}
	if st.Phase != PhaseHidden && st.Phase != PhaseFrozen {
		return false
	}
	return !st.Since.IsZero() && now.Sub(st.Since) >= HibernateAfter
}
