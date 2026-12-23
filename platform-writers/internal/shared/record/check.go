package record

import "regexp"

// Reason is why an approved record is not acted on. The values are the fixed list the audit trail uses; a new reason is added here, in one place,
// and nowhere else (the exact names are agreed with observability).
type Reason string

const (
	ReasonNone           Reason = ""
	ReasonNotApproved    Reason = "not-approved"
	ReasonURLNotOCI      Reason = "chart-url-not-oci"
	ReasonDigestShape    Reason = "approved-digest-malformed"
	ReasonNotTested      Reason = "last-test-not-passed"
	ReasonTestedMismatch Reason = "tested-digest-differs"
)

var (
	digestRe = regexp.MustCompile(`^sha256:[0-9a-f]{64}$`)
	ociRe    = regexp.MustCompile(`^oci://[^ ]+/[^/ ]+$`)
)

// Check returns the first reason an approved record must not be acted on, or ReasonNone. It needs no registry and no network: the registry
// check (the manifest digest of chart.url:approved.version) stays in the command that writes definitions. The rollout argument is required: a nil
// rollout is a refusal, never a pass.
func Check(r *Record, ro *Rollout) Reason {
	if r == nil || !r.IsApproved() {
		return ReasonNotApproved
	}
	if !ociRe.MatchString(r.ChartURL) {
		return ReasonURLNotOCI
	}
	if !digestRe.MatchString(r.Approved.Digest) {
		return ReasonDigestShape
	}
	if ro == nil || ro.LastTest[r.Name] != "Passed" {
		return ReasonNotTested
	}
	if ro.TestedDigest[r.Name] != r.Approved.Digest {
		return ReasonTestedMismatch
	}
	return ReasonNone
}
