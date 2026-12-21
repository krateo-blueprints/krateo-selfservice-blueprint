// Package config reads one job's settings from the environment the chart renders. Credentials arrive only as environment variables
// the kubelet fills from a Secret reference; nothing here ever prints them.
package config

import (
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/copier"
	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/store"
)

// Job is a validated configuration.
type Job struct {
	Copy copier.Config
	Src  store.Endpoint
	Dst  store.Endpoint
}

var jobName = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`)

// Load reads the job from getenv. Every problem is reported at once, none of them with a value from a credential variable.
func Load(getenv func(string) string) (Job, error) {
	var errs []error
	req := func(name string) string {
		v := getenv(name)
		if v == "" {
			errs = append(errs, fmt.Errorf("%s is not set", name))
		}
		return v
	}
	var j Job
	j.Copy.Job = req("JOB_NAME")
	if j.Copy.Job != "" && !jobName.MatchString(j.Copy.Job) {
		errs = append(errs, errors.New("JOB_NAME is not a DNS label"))
	}
	j.Copy.RunID = getenv("RUN_ID")
	switch l := getenv("LAYOUT"); l {
	case string(copier.LayoutBarman), string(copier.LayoutPlain), string(copier.LayoutLockedVersions):
		j.Copy.Layout = copier.Layout(l)
	default:
		errs = append(errs, fmt.Errorf("LAYOUT must be barman, plain or locked-versions"))
	}
	j.Copy.SrcPrefix = getenv("SRC_PREFIX")
	j.Copy.DstPrefix = getenv("DST_PREFIX")
	if v := getenv("MAX_ERRORS"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 {
			errs = append(errs, errors.New("MAX_ERRORS must be a positive integer"))
		}
		j.Copy.MaxErrors = n
	}
	end := func(p string) store.Endpoint {
		return store.Endpoint{
			URL: req(p + "_ENDPOINT"), Bucket: req(p + "_BUCKET"), Region: getenv(p + "_REGION"),
			PathStyle: strings.EqualFold(getenv(p+"_PATH_STYLE"), "true"),
			AccessKey: req(p + "_ACCESS_KEY_ID"), SecretKey: req(p + "_SECRET_ACCESS_KEY"),
		}
	}
	j.Src, j.Dst = end("SRC"), end("DST")
	j.Dst.ForbiddenIsAbsent = strings.EqualFold(getenv("DST_FORBIDDEN_IS_ABSENT"), "true")
	j.Dst.ConditionalWrite = getenv("DST_CONDITIONAL_WRITE")
	switch j.Dst.ConditionalWrite {
	case "", store.CondIfNoneMatch, store.CondGCSGeneration:
	default:
		errs = append(errs, fmt.Errorf("DST_CONDITIONAL_WRITE must be %s or %s", store.CondIfNoneMatch, store.CondGCSGeneration))
	}
	if j.Copy.Layout == copier.LayoutLockedVersions && j.Dst.ConditionalWrite == "" {
		// Layout locked-versions never relies on its own HEAD alone: the store must refuse a replacement, and which precondition
		// the store understands is the operator's statement, not a guess from the host.
		errs = append(errs, fmt.Errorf("DST_CONDITIONAL_WRITE is required for layout locked-versions: %s or %s", store.CondIfNoneMatch, store.CondGCSGeneration))
	}
	j.Copy.LeaseName = getenv("LEASE_NAME")
	if j.Copy.Layout == copier.LayoutLockedVersions && !leaseName.MatchString(j.Copy.LeaseName) {
		// The Lease that makes two runs of the job impossible: named by the chart after the job, never guessed here.
		errs = append(errs, fmt.Errorf("LEASE_NAME is required for layout locked-versions and must be a DNS-1123 name (at most 63 characters)"))
	}
	return j, errors.Join(errs...)
}

var leaseName = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$`)
