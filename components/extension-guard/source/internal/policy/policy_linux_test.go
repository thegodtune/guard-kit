//go:build linux

package policy

import "testing"

// Chromium shares Chrome's Target field rather than having one of its own -
// same reasoning Zen shares Firefox's (see Extension.Target's doc comment).
// This is the one thing that would silently stop locking anything in Chromium
// if it regressed: a Chromium entry with no target wired through would read
// as "no id for this browser" (GapNoID) forever, exactly the Edge gap
// GapKind's own doc comment warns about.
func TestChromiumTargetSharesChrome(t *testing.T) {
	want := Target{ExtensionID: "fiecjgpoilkhmoieaboolkfmgbnhlhop", UpdateURL: chromeStore}
	e := Extension{Name: "blocknsfw", Chrome: want}

	if got := e.Target(Chromium); got != want {
		t.Errorf("Target(Chromium) = %+v, want Chrome's target %+v", got, want)
	}
	if got := e.Target(Chrome); got != want {
		t.Errorf("Target(Chrome) = %+v, want %+v (sanity check)", got, want)
	}
}

// setTarget's Chromium case has the same failure mode in the other direction:
// AdoptCatalog writes through setTarget, so if Chromium ever stopped routing
// to the Chrome field, adopting a newly-published Chrome Web Store id would
// silently never reach Chromium's own lock.
func TestChromiumSetTargetWritesChromeField(t *testing.T) {
	var e Extension
	want := Target{ExtensionID: "ipdgekalafnmgejbgapendbhdidjgdeg", UpdateURL: chromeStore}

	e.setTarget(Chromium, want)

	if e.Chrome != want {
		t.Errorf("setTarget(Chromium, ...) wrote %+v to Chrome field, want %+v", e.Chrome, want)
	}
}

// chromiumKindsHere is what every Linux writer/verifier actually iterates
// (Apply, Verify, Remove, the three Hardening equivalents, and AllKinds). If
// Chromium ever fell out of this list, every one of those stops covering it
// at once - this is the one seam all of them share.
func TestChromiumKindsHereIncludesChromiumOnLinux(t *testing.T) {
	kinds := chromiumKindsHere()

	found := false
	for _, k := range kinds {
		if k == Chromium {
			found = true
		}
	}
	if !found {
		t.Errorf("chromiumKindsHere() = %v, want it to include Chromium on Linux", kinds)
	}
	// Chrome, Edge and Brave must still be there too - this is additive, not a
	// replacement of the compiled-in-everywhere list.
	for _, want := range []Kind{Chrome, Edge, Brave} {
		has := false
		for _, k := range kinds {
			if k == want {
				has = true
			}
		}
		if !has {
			t.Errorf("chromiumKindsHere() = %v, missing %q", kinds, want)
		}
	}
}

// AllKinds is the one every status table and `guard detect` actually reads
// (see cmd/guard/main.go's detect case) - it has to carry the same addition
// chromiumKindsHere does, or Chromium can be fully wired everywhere else and
// still never appear on screen.
func TestAllKindsIncludesChromiumOnLinux(t *testing.T) {
	found := false
	for _, k := range AllKinds() {
		if k == Chromium {
			found = true
		}
	}
	if !found {
		t.Errorf("AllKinds() = %v, want it to include Chromium on Linux", AllKinds())
	}
}

// Chromium's managed-policy directory has to be its own, separate path from
// Chrome's real one - they are two different browser builds that happen to
// read the same policy key shape, not the same install under two names. A
// collision here would mean Apply silently writes Chrome's force-install
// list into Chromium's directory (or vice versa) instead of each browser's
// own.
func TestChromiumManagedDirIsDistinctFromChrome(t *testing.T) {
	chromiumDir, ok := chromiumManagedDir[Chromium]
	if !ok || chromiumDir == "" {
		t.Fatalf("chromiumManagedDir[Chromium] is unset")
	}
	if chromiumDir == chromiumManagedDir[Chrome] {
		t.Errorf("chromiumManagedDir[Chromium] (%q) must not equal Chrome's (%q)", chromiumDir, chromiumManagedDir[Chrome])
	}
}

// DetectBrowsers only finds a browser via the names in linuxBrowserBins - a
// Chromium entry missing from this map is exactly the original bug report:
// `guard detect` reporting chrome:false with chromium installed, because
// detection only ever looked for google-chrome/google-chrome-stable.
func TestLinuxBrowserBinsHasChromium(t *testing.T) {
	bins, ok := linuxBrowserBins[Chromium]
	if !ok || len(bins) == 0 {
		t.Fatalf("linuxBrowserBins[Chromium] is unset")
	}
	want := map[string]bool{"chromium": false, "chromium-browser": false}
	for _, b := range bins {
		if _, ok := want[b]; ok {
			want[b] = true
		}
	}
	for name, seen := range want {
		if !seen {
			t.Errorf("linuxBrowserBins[Chromium] = %v, missing %q", bins, name)
		}
	}
}

// The private-browsing knob has to actually name Chromium as supported, or
// `guard harden private-browsing` silently skips writing
// IncognitoModeAvailability/BrowserGuestModeEnabled into Chromium's own
// managed directory while still reporting the knob as "ok" everywhere it is
// supported - the exact Edge-shaped gap GapKind's own doc comment warns
// about, just for a different knob.
func TestChromiumSupportsPrivateBrowsingKnob(t *testing.T) {
	if !KnobSupported(KnobPrivateBrowsing, Chromium) {
		t.Errorf("KnobSupported(KnobPrivateBrowsing, Chromium) = false, want true")
	}
}
