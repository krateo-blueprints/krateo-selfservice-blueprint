package copier

import (
	"strings"
	"testing"
)

const (
	done    = "backup_label=x\nstatus=DONE\nsize=1\n"
	started = "backup_label=x\nstatus=STARTED\n"
	failed  = "status=FAILED\nerror=boom\n"
)

func barmanSrc() *memStore {
	s := newMem()
	s.set("srv/wals/0000000100000000/000000010000000000000001", "wal1")
	s.set("srv/wals/0000000100000000/000000010000000000000002", "wal2")
	s.set("srv/wals/00000002.history", "hist")
	s.set("srv/base/20261201T000000/data.tar", "data-1")
	s.set("srv/base/20261201T000000/16384.tar", "tbs-1")
	s.set("srv/base/20261201T000000/backup.info", done)
	s.set("srv/base/20261202T000000/data.tar", "data-2")
	s.set("srv/base/20261202T000000/backup.info", done)
	s.set("srv/base/20261203T000000/data.tar", "data-3")
	s.set("srv/base/20261203T000000/backup.info", started)
	s.set("srv/base/20261204T000000/data.tar", "data-4")
	s.set("srv/base/20261204T000000/backup.info", failed)
	s.set("srv/base/20261205T000000/data.tar", "data-5-no-info")
	s.set("srv/other/not-copied", "x")
	return s
}

var bcfg = Config{Layout: LayoutBarman, SrcPrefix: "srv", DstPrefix: "bk/srv"}

func TestBarmanCopiesDoneBackupsAndAllWAL(t *testing.T) {
	src, dst := barmanSrc(), newMem()
	r := run(t, src, dst, bcfg)
	if r.Result != "ok" || r.Copied != 8 || r.Skipped != 0 {
		t.Fatalf("%+v ops=%v", r, dst.ops)
	}
	for _, k := range []string{
		"bk/srv/wals/0000000100000000/000000010000000000000001", "bk/srv/wals/0000000100000000/000000010000000000000002", "bk/srv/wals/00000002.history",
		"bk/srv/base/20261201T000000/data.tar", "bk/srv/base/20261201T000000/16384.tar", "bk/srv/base/20261201T000000/backup.info",
		"bk/srv/base/20261202T000000/data.tar", "bk/srv/base/20261202T000000/backup.info",
	} {
		if dst.objs[k] == nil {
			t.Errorf("missing %s", k)
		}
	}
	for k := range dst.objs {
		for _, bad := range []string{"20261203", "20261204", "20261205", "other"} {
			if contains(k, bad) {
				t.Errorf("%s must not be copied", k)
			}
		}
	}
	// A backup that is not DONE is not even written to, and its objects are not read for copying.
	for _, op := range src.ops {
		if contains(op, "get srv/base/20261203T000000/data.tar") || contains(op, "get srv/base/20261204T000000/data.tar") {
			t.Errorf("a non-DONE backup's data was read: %s", op)
		}
	}
}

func contains(s, sub string) bool { return strings.Contains(s, sub) }

func TestBarmanBackupInfoIsWrittenLast(t *testing.T) {
	src, dst := barmanSrc(), newMem()
	run(t, src, dst, bcfg)
	lastData := -1
	for i, op := range dst.ops {
		if len(op) > 3 && op[:3] == "put" && !contains(op, "backup.info") {
			lastData = i
		}
	}
	for _, id := range []string{"20261201T000000", "20261202T000000"} {
		i := dst.index("put bk/srv/base/" + id + "/backup.info")
		if i < 0 || i < lastData {
			t.Fatalf("backup.info of %s at %d, the last data/WAL put at %d: %v", id, i, lastData, dst.ops)
		}
	}
}

func TestBarmanSecondRunSkipsEverything(t *testing.T) {
	src, dst := barmanSrc(), newMem()
	run(t, src, dst, bcfg)
	dst.ops = nil
	r := run(t, src, dst, bcfg)
	if r.Result != "ok" || r.Copied != 0 || r.Skipped != 8 || dst.count("put") != 0 {
		t.Fatalf("%+v %v", r, dst.ops)
	}
}

func TestBarmanDataMismatchWithholdsBackupInfo(t *testing.T) {
	src, dst := barmanSrc(), newMem()
	dst.set("bk/srv/base/20261202T000000/data.tar", "XXXXXX") // same size as data-2, other content
	r := run(t, src, dst, bcfg)
	if r.Result != "failed" || r.Reason != ReasonMismatch {
		t.Fatalf("%+v", r)
	}
	if dst.objs["bk/srv/base/20261202T000000/backup.info"] != nil {
		t.Fatal("backup.info of an incomplete backup was written")
	}
	if dst.objs["bk/srv/base/20261201T000000/backup.info"] == nil {
		t.Fatal("the intact backup lost its backup.info")
	}
	if string(dst.objs["bk/srv/base/20261202T000000/data.tar"].data) != "XXXXXX" {
		t.Fatal("the planted object was changed")
	}
}

func TestBarmanWALFailureWithholdsEveryBackupInfo(t *testing.T) {
	src, dst := barmanSrc(), newMem()
	dst.set("bk/srv/wals/00000002.history", "HIST") // same size, other content
	r := run(t, src, dst, bcfg)
	if r.Reason != ReasonMismatch {
		t.Fatalf("%+v", r)
	}
	for k := range dst.objs {
		if contains(k, "backup.info") {
			t.Fatalf("%s written although the WAL is incomplete", k)
		}
	}
}

func TestBarmanBackupInfoAtTheDestinationIsCheckedToo(t *testing.T) {
	src, dst := barmanSrc(), newMem()
	dst.set("bk/srv/base/20261201T000000/backup.info", "backup_label=x\nstatus=XXXX\nsize=1\n")
	r := run(t, src, dst, bcfg)
	if r.Reason != ReasonMismatch {
		t.Fatalf("%+v", r)
	}
}

func TestBarmanWALListedAfterBackupsAreInspected(t *testing.T) {
	src, dst := barmanSrc(), newMem()
	run(t, src, dst, bcfg)
	if src.index("list srv/base/") > src.index("list srv/wals/") || src.index("list srv/base/") < 0 {
		t.Fatalf("the WAL must be listed after the backups are inspected: %v", src.ops)
	}
}

func TestBarmanDoneAfterFirstRunIsCopiedNextRun(t *testing.T) {
	src, dst := barmanSrc(), newMem()
	run(t, src, dst, bcfg)
	// The STARTED backup completes at the source.
	src.set("srv/base/20261203T000000/backup.info", done)
	r := run(t, src, dst, bcfg)
	if r.Result != "ok" || r.Copied != 2 || dst.objs["bk/srv/base/20261203T000000/backup.info"] == nil {
		t.Fatalf("%+v", r)
	}
}

func TestBackupStatus(t *testing.T) {
	for in, want := range map[string]string{"status=DONE\n": "DONE", "a=b\n status = FAILED \n": "FAILED", "x=1\n": "", "status=STARTED": "STARTED", "": ""} {
		if got := backupStatus([]byte(in)); got != want {
			t.Errorf("%q -> %q, want %q", in, got, want)
		}
	}
}

func TestBarmanSkipsPartialAndNewestIsTheNewestWAL(t *testing.T) {
	src, dst := barmanSrc(), newMem()
	src.set("srv/wals/0000000100000000/000000010000000000000003.partial", "growing")
	last := src.objs["srv/wals/0000000100000000/000000010000000000000002"].mod
	src.set("srv/base/20261202T000000/data-late.tar", "x") // newer than any WAL, must not count
	src.set("srv/wals/00000003.history", "hist3")          // a history file does not count either
	r := run(t, src, dst, bcfg)
	if r.Result != "ok" || dst.objs["bk/srv/wals/0000000100000000/000000010000000000000003.partial"] != nil {
		t.Fatalf("%+v", r)
	}
	if dst.objs["bk/srv/wals/00000003.history"] == nil {
		t.Fatal("history files must be copied")
	}
	if r.Newest != last.UTC().Format("2006-01-02T15:04:05Z") {
		t.Fatalf("newest %s, want the newest WAL segment %s", r.Newest, last)
	}
}

func TestIsWALSegment(t *testing.T) {
	for k, want := range map[string]bool{
		"p/wals/0000000100000000/000000010000000000000001": true, "p/wals/0000000100000000/000000010000000000000001.gz": true,
		"x/00000002.history": false, "x/000000010000000000000001.partial": false, "x/000000010000000000000001.00000028.backup": false, "x/abc": false,
	} {
		if isWALSegment(k) != want {
			t.Errorf("%s: %v", k, !want)
		}
	}
}

func TestBarmanPrePopulatedDestination(t *testing.T) {
	src, dst := barmanSrc(), newMem()
	same := "srv/wals/0000000100000000/000000010000000000000001"
	diff := "srv/wals/0000000100000000/000000010000000000000002"
	dst.set("bk/"+same, "wal1") // identical, written straight there with no metadata
	dst.set("bk/"+diff, "WAL2") // same size, other content
	r := run(t, src, dst, bcfg)
	if r.Result != "failed" || r.Reason != ReasonMismatch || r.Skipped != 1 {
		t.Fatalf("%+v", r)
	}
	if string(dst.objs["bk/"+diff].data) != "WAL2" || dst.puts["bk/"+diff] != 0 || dst.puts["bk/"+same] != 0 {
		t.Fatal("a pre-existing object was written to")
	}
	if dst.objs["bk/srv/wals/00000002.history"] == nil || dst.objs["bk/srv/base/20261201T000000/data.tar"] == nil {
		t.Fatal("the rest is copied")
	}
	for k := range dst.objs {
		if contains(k, "backup.info") {
			t.Fatal("backup.info written although the WAL is not complete")
		}
	}
}
