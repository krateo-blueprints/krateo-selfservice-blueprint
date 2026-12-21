package config

import (
	"strings"
	"testing"
)

func env(m map[string]string) func(string) string { return func(k string) string { return m[k] } }

func good() map[string]string {
	return map[string]string{
		"JOB_NAME": "pg", "LAYOUT": "barman", "SRC_PREFIX": "a/b", "DST_PREFIX": "c",
		"SRC_ENDPOINT": "http://s.ns:9000", "SRC_BUCKET": "sb", "SRC_ACCESS_KEY_ID": "id", "SRC_SECRET_ACCESS_KEY": "sec-src",
		"DST_ENDPOINT": "https://d.example", "DST_BUCKET": "db", "DST_ACCESS_KEY_ID": "id2", "DST_SECRET_ACCESS_KEY": "sec-dst",
		"SRC_PATH_STYLE": "true",
	}
}

func TestLoadOK(t *testing.T) {
	j, err := Load(env(good()))
	if err != nil || j.Copy.Layout != "barman" || !j.Src.PathStyle || j.Dst.PathStyle || j.Dst.Bucket != "db" {
		t.Fatalf("%+v %v", j, err)
	}
}

func TestLoadReportsEveryProblemAndNeverACredential(t *testing.T) {
	m := good()
	delete(m, "SRC_BUCKET")
	m["LAYOUT"] = "zip"
	m["JOB_NAME"] = "Bad_Name"
	m["MAX_ERRORS"] = "0"
	_, err := Load(env(m))
	if err == nil {
		t.Fatal("no error")
	}
	for _, want := range []string{"SRC_BUCKET is not set", "LAYOUT must be", "JOB_NAME is not a DNS label", "MAX_ERRORS"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("missing %q in %v", want, err)
		}
	}
	if strings.Contains(err.Error(), "sec-src") || strings.Contains(err.Error(), "sec-dst") {
		t.Fatal("a secret is in the error")
	}
}

func TestLayoutLockedVersionsIsAccepted(t *testing.T) {
	m := good()
	m["LAYOUT"] = "locked-versions"
	m["DST_CONDITIONAL_WRITE"] = "ifNoneMatch"
	m["LEASE_NAME"] = "backup-copy-pg"
	if j, err := Load(env(m)); err != nil || j.Copy.Layout != "locked-versions" {
		t.Fatalf("%+v %v", j, err)
	}
}

func TestLockedVersionsRequiresAnExplicitConditionalWrite(t *testing.T) {
	m := good()
	if _, err := Load(env(m)); err != nil {
		t.Fatalf("barman needs none: %v", err)
	}
	m["LAYOUT"] = "locked-versions"
	m["LEASE_NAME"] = "backup-copy-pg"
	if _, err := Load(env(m)); err == nil || !strings.Contains(err.Error(), "DST_CONDITIONAL_WRITE is required") {
		t.Fatalf("no setting: %v", err)
	}
	m["DST_CONDITIONAL_WRITE"] = "guess"
	if _, err := Load(env(m)); err == nil || !strings.Contains(err.Error(), "must be ifNoneMatch or gcsGeneration") {
		t.Fatalf("bad value: %v", err)
	}
	for _, v := range []string{"ifNoneMatch", "gcsGeneration"} {
		m["DST_CONDITIONAL_WRITE"] = v
		if j, err := Load(env(m)); err != nil || j.Dst.ConditionalWrite != v {
			t.Errorf("%s: %+v %v", v, j.Dst, err)
		}
	}
}

func TestLockedVersionsRequiresALeaseName(t *testing.T) {
	m := good()
	m["LAYOUT"] = "locked-versions"
	m["DST_CONDITIONAL_WRITE"] = "ifNoneMatch"
	for _, bad := range []string{"", "Bad_Name", strings.Repeat("a", 64)} {
		m["LEASE_NAME"] = bad
		if _, err := Load(env(m)); err == nil || !strings.Contains(err.Error(), "LEASE_NAME is required") {
			t.Errorf("%q: %v", bad, err)
		}
	}
	m["LEASE_NAME"] = "backup-copy-pg"
	if j, err := Load(env(m)); err != nil || j.Copy.LeaseName != "backup-copy-pg" {
		t.Fatalf("%+v %v", j, err)
	}
}
