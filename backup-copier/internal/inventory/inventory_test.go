package inventory

import (
	"bytes"
	"context"
	"errors"
	"io"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/store"
)

// mem is an in-memory source: it can only list and read, like the interface it implements.
type mem struct {
	objs    map[string]string
	listErr map[string]error // by prefix
	getErr  map[string]error // by key
	ops     []string
}

func newMem() *mem {
	return &mem{objs: map[string]string{}, listErr: map[string]error{}, getErr: map[string]error{}}
}

func (m *mem) List(_ context.Context, prefix string) ([]store.Object, error) {
	m.ops = append(m.ops, "list "+prefix)
	if err := m.listErr[prefix]; err != nil {
		return nil, err
	}
	var out []store.Object
	for k, v := range m.objs {
		if strings.HasPrefix(k, prefix) {
			out = append(out, store.Object{Key: k, Size: int64(len(v)), LastModified: time.Unix(0, 0)})
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Key < out[j].Key })
	return out, nil
}

func (m *mem) Get(_ context.Context, key string) (io.ReadCloser, error) {
	m.ops = append(m.ops, "get "+key)
	if err := m.getErr[key]; err != nil {
		return nil, err
	}
	v, ok := m.objs[key]
	if !ok {
		return nil, errors.New("no such key")
	}
	return io.NopCloser(bytes.NewReader([]byte(v))), nil
}

func bi(status, end, begin, endX string) string {
	s := "backup_id=x\nstatus=" + status + "\n"
	if begin != "" {
		s += "begin_time=" + begin + "\n"
	}
	if end != "" {
		s += "end_time=" + end + "\n"
	}
	if endX != "" {
		s += "end_xlog=" + endX + "\n"
	}
	return s
}

func fixture() *mem {
	m := newMem()
	m.objs["pfx/base/20261201T000000/backup.info"] = bi("DONE", "2026-12-01 00:00:09.5+00:00", "2026-12-01 00:00:00.25+00:00", "0/20000A0")
	m.objs["pfx/base/20261201T000000/data.tar"] = "d"
	m.objs["pfx/base/20261218T020000/backup.info"] = bi("DONE", "2026-12-18 02:00:30.123456+00:00", "2026-12-18 02:00:10+00:00", "0/30110B8")
	m.objs["pfx/base/20261219T020000/backup.info"] = bi("STARTED", "", "2026-12-19 02:00:10+00:00", "")
	m.objs["pfx/base/20261219T030000/backup.info"] = bi("FAILED", "", "", "")
	m.objs["pfx/base/20261220T020000/data.tar"] = "no backup.info yet"
	m.objs["pfx/wals/0000000100000000/000000010000000000000003.gz"] = "w"
	m.objs["pfx/wals/0000000100000000/000000010000000000000005.gz"] = "w"
	m.objs["pfx/wals/0000000100000000/000000010000000000000004.gz"] = "w"
	m.objs["pfx/wals/0000000100000000/000000010000000000000005.partial"] = "w"
	m.objs["pfx/wals/0000000100000000/00000002.history"] = "h"
	m.objs["pfx/wals/0000000100000000/000000010000000000000003.00000028.backup"] = "b"
	return m
}

func TestNewestDoneBackupAndWAL(t *testing.T) {
	r := Run(context.Background(), fixture(), Config{Prefix: "pfx"})
	if r.Result != "ok" || r.Reason != ReasonNone {
		t.Fatalf("%+v", r)
	}
	if r.BackupID != "20261218T020000" || r.EndXlog != "0/30110B8" || r.EndTime != "2026-12-18T02:00:30Z" || r.BeginTime != "2026-12-18T02:00:10Z" {
		t.Fatalf("newest DONE backup wrong: %+v", r)
	}
	if r.OldestBeginTime != "2026-12-01T00:00:00Z" {
		t.Fatalf("oldest begin: %+v", r)
	}
	if r.NewestWAL != "000000010000000000000005" || r.Timeline != 1 || r.WALs != 3 || r.Backups != 2 {
		t.Fatalf("wal/count wrong: %+v", r)
	}
}

func TestTheHigherTimelineWinsAtTheSameSegment(t *testing.T) {
	m := fixture()
	m.objs["pfx/wals/0000000200000000/000000020000000000000005.gz"] = "w"
	r := Run(context.Background(), m, Config{Prefix: "pfx/"})
	if r.NewestWAL != "000000020000000000000005" || r.Timeline != 2 {
		t.Fatalf("%+v", r)
	}
}

func TestSegmentOrderIsLogThenSegmentNotTimeline(t *testing.T) {
	m := fixture()
	m.objs["pfx/wals/0000000200000000/000000020000000000000004.gz"] = "w" // timeline 2, older segment
	r := Run(context.Background(), m, Config{Prefix: "pfx"})
	if r.NewestWAL != "000000010000000000000005" {
		t.Fatalf("an older segment of a later timeline must not win: %+v", r)
	}
}

func TestEmptyIsAFailure(t *testing.T) {
	m := newMem()
	r := Run(context.Background(), m, Config{Prefix: "pfx"})
	if r.Result != "failed" || r.Reason != ReasonEmpty || r.BackupID != "" {
		t.Fatalf("%+v", r)
	}
	m.objs["pfx/base/1/backup.info"] = bi("DONE", "2026-12-01 00:00:09+00:00", "2026-12-01 00:00:00+00:00", "0/1000000")
	if r := Run(context.Background(), m, Config{Prefix: "pfx"}); r.Reason != ReasonEmpty {
		t.Fatalf("a DONE backup and no WAL is empty: %+v", r)
	}
	m2 := newMem()
	m2.objs["pfx/wals/0000000100000000/000000010000000000000001.gz"] = "w"
	if r := Run(context.Background(), m2, Config{Prefix: "pfx"}); r.Reason != ReasonEmpty || r.BackupID != "" {
		t.Fatalf("WAL and no DONE backup is empty: %+v", r)
	}
}

func TestOnlyUnfinishedBackupsIsEmpty(t *testing.T) {
	m := newMem()
	m.objs["pfx/base/1/backup.info"] = bi("STARTED", "", "2026-12-01 00:00:00+00:00", "")
	m.objs["pfx/wals/0000000100000000/000000010000000000000001.gz"] = "w"
	r := Run(context.Background(), m, Config{Prefix: "pfx"})
	if r.Result != "failed" || r.Reason != ReasonEmpty {
		t.Fatalf("%+v", r)
	}
}

func TestUnparsableIsAParseFailureNotASkip(t *testing.T) {
	for name, body := range map[string]string{
		"bad end_xlog":      bi("DONE", "2026-12-01 00:00:09+00:00", "2026-12-01 00:00:00+00:00", "banana"),
		"bad time":          bi("DONE", "yesterday", "2026-12-01 00:00:00+00:00", "0/1000000"),
		"no status":         "backup_id=x\n",
		"DONE without end":  bi("DONE", "", "2026-12-01 00:00:00+00:00", "0/1000000"),
		"DONE without xlog": bi("DONE", "2026-12-01 00:00:09+00:00", "2026-12-01 00:00:00+00:00", ""),
	} {
		m := fixture()
		m.objs["pfx/base/20261219T010000/backup.info"] = body
		r := Run(context.Background(), m, Config{Prefix: "pfx"})
		if r.Result != "failed" || r.Reason != ReasonParse || r.BackupID != "" {
			t.Errorf("%s: %+v", name, r)
		}
	}
}

func TestSourceErrors(t *testing.T) {
	m := fixture()
	m.listErr["pfx/base/"] = errors.New("403")
	if r := Run(context.Background(), m, Config{Prefix: "pfx"}); r.Reason != ReasonSource || r.Result != "failed" {
		t.Fatalf("%+v", r)
	}
	m = fixture()
	m.listErr["pfx/wals/"] = errors.New("403")
	if r := Run(context.Background(), m, Config{Prefix: "pfx"}); r.Reason != ReasonSource {
		t.Fatalf("%+v", r)
	}
	m = fixture()
	m.getErr["pfx/base/20261218T020000/backup.info"] = errors.New("boom")
	if r := Run(context.Background(), m, Config{Prefix: "pfx"}); r.Reason != ReasonSource {
		t.Fatalf("%+v", r)
	}
}

func TestItOnlyListsAndReads(t *testing.T) {
	m := fixture()
	Run(context.Background(), m, Config{Prefix: "pfx"})
	for _, op := range m.ops {
		if !strings.HasPrefix(op, "list ") && !strings.HasPrefix(op, "get ") {
			t.Errorf("unexpected operation %q", op)
		}
	}
}

func TestMainConfigErrorsNeverPrintACredential(t *testing.T) {
	var out, errb bytes.Buffer
	env := map[string]string{"LAYOUT": "plain", "SRC_ACCESS_KEY_ID": "id", "SRC_SECRET_ACCESS_KEY": "s3cr3t-value"}
	rc := Main(func(k string) string { return env[k] }, &out, &errb)
	if rc != 2 || out.Len() != 0 {
		t.Fatalf("rc=%d out=%q", rc, out.String())
	}
	for _, want := range []string{"LAYOUT must be barman", "SRC_ENDPOINT is not set", "SRC_BUCKET is not set"} {
		if !strings.Contains(errb.String(), want) {
			t.Errorf("missing %q in %q", want, errb.String())
		}
	}
	if strings.Contains(errb.String(), "s3cr3t-value") {
		t.Fatal("a secret is in the error")
	}
}

func TestMainNamesTheSecretWhenTheKeyIsEmpty(t *testing.T) {
	base := map[string]string{"LAYOUT": "barman", "SRC_ENDPOINT": "http://s.ns:9000", "SRC_BUCKET": "b", "SRC_CREDENTIAL_SECRET": "restore-check-s3-reader",
		"SRC_CREDENTIAL_NAMESPACE": "krateo-system", "SRC_CREDENTIAL_ID_KEY": "ACCESS_KEY_ID", "SRC_CREDENTIAL_SECRET_KEY": "ACCESS_SECRET_KEY"}
	cases := []struct {
		name string
		set  map[string]string
		want string
	}{
		{"both empty (the Secret is not there)", map[string]string{},
			"the read-only key is empty: the Secret restore-check-s3-reader is not in the namespace krateo-system, or it has neither of the keys ACCESS_KEY_ID and ACCESS_SECRET_KEY\n"},
		{"the id key is missing from a Secret that is there", map[string]string{"SRC_SECRET_ACCESS_KEY": "s3cr3t-value"},
			"the read-only key is incomplete: the Secret restore-check-s3-reader in the namespace krateo-system has no key ACCESS_KEY_ID\n"},
		{"the secret key is missing from a Secret that is there", map[string]string{"SRC_ACCESS_KEY_ID": "id"},
			"the read-only key is incomplete: the Secret restore-check-s3-reader in the namespace krateo-system has no key ACCESS_SECRET_KEY\n"},
	}
	for _, c := range cases {
		var out, errb bytes.Buffer
		env := map[string]string{}
		for k, v := range base {
			env[k] = v
		}
		for k, v := range c.set {
			env[k] = v
		}
		rc := Main(func(k string) string { return env[k] }, &out, &errb)
		if rc != 2 || out.Len() != 0 || errb.String() != c.want {
			t.Errorf("%s: rc=%d out=%q err=%q", c.name, rc, out.String(), errb.String())
		}
	}
	// without the names (any other caller) the old message stays
	var out, errb bytes.Buffer
	rc := Main(func(k string) string { return map[string]string{"LAYOUT": "barman"}[k] }, &out, &errb)
	if rc != 2 || !strings.Contains(errb.String(), "SRC_ACCESS_KEY_ID is not set") {
		t.Errorf("rc=%d err=%q", rc, errb.String())
	}
}
