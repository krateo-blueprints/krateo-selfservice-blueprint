package record

import "regexp"

// Reason is why a record is not acted on. The values are the fixed list the audit trail uses; a new reason is added here, in one place, and
// nowhere else. Reasons that only one command can give (digest_mismatch, digest_unverifiable, foreign_object, chart_address_in_use) are that
// command's own and are not defined here.
type Reason string

const (
	ReasonNone                Reason = ""
	ReasonNotApproved         Reason = "not_approved"
	ReasonNotOCI              Reason = "not_oci"
	ReasonDigestMalformed     Reason = "digest_malformed"
	ReasonNotTested           Reason = "not_tested"
	ReasonSamePerson          Reason = "same_person"
	ReasonSecondPersonMissing Reason = "second_person_missing"
)

// Action is what the caller is about to do with the record.
type Action string

const (
	ActionPublish  Action = "publish"
	ActionUpdate   Action = "update"
	ActionWithdraw Action = "withdraw"
)

var (
	digestRe = regexp.MustCompile(`^sha256:[0-9a-f]{64}$`)
	ociRe    = regexp.MustCompile(`^oci://[^ ]+/[^/ ]+$`)
)

// Check returns the first reason, in this order, that the record must not be acted on, or ReasonNone:
//
//	not_approved            approved.version, digest, by and at are not all present
//	not_oci                 chart.url is not an oci:// address
//	digest_malformed        approved.digest is not sha256:<64 hex>
//	not_tested              the last test did not pass, or it ran against another digest than approved.digest (a nil rollout is a refusal)
//	same_person             the submitter and the approver are the same person
//	second_person_missing   the submitter cannot be established, so two people cannot be shown
//
// The submitter is approved.submittedBy when present; when blank it is chart.by, and only while approved.digest equals chart.digest (a newer
// submission may have replaced chart.by since). Publish and update need two people; withdraw only needs an approved record, because its own
// rule (an approver other than install.presentBy) is the record guard's. The registry check stays with the command that writes definitions.
func Check(r *Record, ro *Rollout, action Action) Reason {
	if r == nil || !r.IsApproved() {
		return ReasonNotApproved
	}
	if action == ActionWithdraw {
		return ReasonNone
	}
	if !ociRe.MatchString(r.ChartURL) {
		return ReasonNotOCI
	}
	if !digestRe.MatchString(r.Approved.Digest) {
		return ReasonDigestMalformed
	}
	if ro == nil || ro.LastTest[r.Name] != "Passed" || ro.TestedDigest[r.Name] != r.Approved.Digest {
		return ReasonNotTested
	}
	submitter := r.Approved.SubmittedBy
	if submitter == "" && r.Approved.Digest == r.ChartDigest {
		submitter = r.ChartBy
	}
	if submitter == "" {
		return ReasonSecondPersonMissing
	}
	if submitter == r.Approved.By {
		return ReasonSamePerson
	}
	return ReasonNone
}
