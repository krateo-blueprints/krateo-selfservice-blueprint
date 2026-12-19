package copier

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"
)

func TestPlainCopiesThenSkipsEverything(t *testing.T) {
	src, dst := newMem(), newMem()
	src.set("rec/a/1.webm", "one")
	src.set("rec/a/2.webm", "twotwo")
	src.set("rec/b.json", "{}")
	cfg := Config{Layout: LayoutPlain, SrcPrefix: "rec", DstPrefix: "offsite/rec", RunID: "r1"}

	r := run(t, src, dst, cfg)
	if r.Result != "ok" || r.Reason != ReasonNone || r.Copied != 3 || r.Skipped != 0 || r.Bytes != 11 {
		t.Fatalf("first run: %+v", r)
	}
	for _, k := range []string{"offsite/rec/a/1.webm", "offsite/rec/a/2.webm", "offsite/rec/b.json"} {
		if dst.objs[k] == nil {
			t.Fatalf("%s is not at the destination: %v", k, dst.ops)
		}
	}
	if r.Newest != src.objs["rec/b.json"].mod.Format(time.RFC3339) {
		t.Fatalf("newest = %s", r.Newest)
	}

	src.ops, dst.ops = nil, nil
	r = run(t, src, dst, cfg)
	if r.Result != "ok" || r.Copied != 0 || r.Skipped != 3 || r.Bytes != 0 {
		t.Fatalf("second run: %+v", r)
	}
	if dst.count("put") != 0 {
		t.Fatalf("the second run wrote: %v", dst.ops)
	}
	// The copier's own metadata makes a re-run read nothing at all, on either side.
	if src.count("get") != 0 || dst.count("get") != 0 {
		t.Fatalf("a skip read an object: src %v dst %v", src.ops, dst.ops)
	}
	if r.Newest == "" {
		t.Fatal("newest is empty although everything is present")
	}
}

func TestExistingDifferentContentFailsAndIsNeverTouched(t *testing.T) {
	src, dst := newMem(), newMem()
	src.set("p/x", "AAAA")
	src.set("p/y", "yyyy")
	dst.set("p/x", "BBBB") // same size, other content, no copier metadata
	r := run(t, src, dst, Config{Layout: LayoutPlain, SrcPrefix: "p", DstPrefix: "p"})
	if r.Result != "failed" || r.Reason != ReasonMismatch {
		t.Fatalf("%+v", r)
	}
	if string(dst.objs["p/x"].data) != "BBBB" || dst.puts["p/x"] != 0 {
		t.Fatal("the existing object was written to")
	}
	if r.Copied != 1 || dst.objs["p/y"] == nil {
		t.Fatalf("the other object is still copied: %+v", r)
	}
}

func TestExistingDifferentSizeIsMismatch(t *testing.T) {
	src, dst := newMem(), newMem()
	src.set("p/x", "AAAA")
	dst.set("p/x", "AAAAA")
	r := run(t, src, dst, Config{Layout: LayoutPlain, SrcPrefix: "p", DstPrefix: "p"})
	if r.Reason != ReasonMismatch || dst.puts["p/x"] != 0 {
		t.Fatalf("%+v", r)
	}
}

func TestExistingSameContentWithoutMetadataIsSkipped(t *testing.T) {
	src, dst := newMem(), newMem()
	src.set("p/x", "AAAA")
	dst.set("p/x", "AAAA") // written by something else
	r := run(t, src, dst, Config{Layout: LayoutPlain, SrcPrefix: "p", DstPrefix: "p"})
	if r.Result != "ok" || r.Skipped != 1 || r.Copied != 0 || dst.puts["p/x"] != 0 {
		t.Fatalf("%+v", r)
	}
	if dst.count("get p/x") != 1 {
		t.Fatalf("the destination object must be read to be compared: %v", dst.ops)
	}
}

func TestMetadataThatDisagreesWithTheSourceIsMismatch(t *testing.T) {
	src, dst := newMem(), newMem()
	src.set("p/x", "AAAA")
	dst.set("p/x", "BBBB")
	dst.objs["p/x"].meta[MetaSHA256] = strings.Repeat("0", 64)
	dst.objs["p/x"].meta[MetaSrcETag] = "not-the-source-etag"
	r := run(t, src, dst, Config{Layout: LayoutPlain, SrcPrefix: "p", DstPrefix: "p"})
	if r.Reason != ReasonMismatch {
		t.Fatalf("%+v", r)
	}
}

func TestVerifyFailsWhenTheWrittenObjectDiffers(t *testing.T) {
	src, dst := newMem(), newMem()
	src.set("p/x", "payload")
	dst.corrupt = true
	r := run(t, src, dst, Config{Layout: LayoutPlain, SrcPrefix: "p", DstPrefix: "p"})
	if r.Result != "failed" || r.Reason != ReasonVerify || r.Copied != 0 {
		t.Fatalf("%+v", r)
	}
}

func TestDestinationIsNeverListed(t *testing.T) {
	// memStore records list calls; the Destination interface has no List, so this also holds at compile time. The assertion is on the
	// two real runs, barman and plain.
	for _, l := range []Layout{LayoutPlain, LayoutBarman} {
		src, dst := newMem(), newMem()
		src.set("s/wals/0001/a", "a")
		src.set("s/base/b1/backup.info", "status=DONE\n")
		src.set("s/base/b1/data.tar", "d")
		run(t, src, dst, Config{Layout: l, SrcPrefix: "s", DstPrefix: "d"})
		if dst.count("list") != 0 {
			t.Fatalf("%s: the destination was listed: %v", l, dst.ops)
		}
	}
}

func TestStatErrorIsADestinationFailureNotAbsence(t *testing.T) {
	src, dst := newMem(), newMem()
	src.set("p/x", "AAAA")
	dst.forbid["p/x"] = true
	r := run(t, src, dst, Config{Layout: LayoutPlain, SrcPrefix: "p", DstPrefix: "p"})
	if r.Reason != ReasonDestination || dst.puts["p/x"] != 0 {
		t.Fatalf("a forbidden HEAD was taken for a free key: %+v", r)
	}
}

func TestSourceListFailure(t *testing.T) {
	src, dst := newMem(), newMem()
	src.listErr = errors.New("connection refused")
	r := run(t, src, dst, Config{Layout: LayoutPlain})
	if r.Result != "failed" || r.Reason != ReasonSource || r.Newest != "" {
		t.Fatalf("%+v", r)
	}
}

func TestEmptySourceIsOkWithNoNewest(t *testing.T) {
	r := run(t, newMem(), newMem(), Config{Layout: LayoutPlain})
	if r.Result != "ok" || r.Newest != "" {
		t.Fatalf("%+v", r)
	}
}

func TestMaxErrorsStopsTheRun(t *testing.T) {
	src, dst := newMem(), newMem()
	for _, k := range []string{"a", "b", "c", "d", "e"} {
		src.set("p/"+k, "x")
		dst.forbid["p/"+k] = true
	}
	r := run(t, src, dst, Config{Layout: LayoutPlain, SrcPrefix: "p", DstPrefix: "p", MaxErrors: 2})
	if r.Reason != ReasonDestination || dst.count("stat") != 2 {
		t.Fatalf("%+v %v", r, dst.ops)
	}
}

func TestResultLineKeyOrder(t *testing.T) {
	b, _ := json.Marshal(Result{Event: Event, Job: "j", Result: "ok", Reason: ReasonNone, Newest: "2026-12-01T00:00:00Z", RunID: "r"})
	want := `{"event":"krateo.backup.copy","job":"j","result":"ok","reason":"none","copied":0,"skipped":0,"bytes":0,"newest":"2026-12-01T00:00:00Z","run_id":"r"}`
	if string(b) != want {
		t.Fatalf("%s", b)
	}
}
