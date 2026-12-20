// Package inventory is the read-only view of a barman-cloud server directory: which backups are complete, and how far the WAL goes.
// It is what a restore test needs to know about a (write-once) copy before it restores from it.
//
// It can only read. Run takes a store.Source, which has List and Get; this package does not import the copier, does not name
// store.Destination and calls no Put, Delete or Remove (inventory_guard_test.go fails the build of the tests if it ever does).
package inventory

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/store"
)

// Event is the value of Result.Event.
const Event = "krateo.backup.inventory"

const maxBackupInfo = 1 << 20

// Reason is the closed set of reasons of a failed inventory.
type Reason string

const (
	ReasonNone   Reason = "none"
	ReasonSource Reason = "source" // a listing or a read failed
	ReasonEmpty  Reason = "empty"  // no complete backup (a backup.info with status DONE) or no WAL
	ReasonParse  Reason = "parse"  // a backup.info or a WAL name that cannot be understood
)

// Result is the one JSON line of an inventory. Fields that are not known are omitted. The key order is the struct order.
type Result struct {
	Event           string `json:"event"`
	Layout          string `json:"layout"`
	Result          string `json:"result"`
	Reason          Reason `json:"reason"`
	BackupID        string `json:"backup_id,omitempty"`         // the newest DONE backup: its backup.info exists
	EndXlog         string `json:"end_xlog,omitempty"`          // its end_xlog, e.g. 0/30110B8
	BeginTime       string `json:"begin_time,omitempty"`        // its begin_time, RFC 3339 UTC
	EndTime         string `json:"end_time,omitempty"`          // its end_time, RFC 3339 UTC
	OldestBeginTime string `json:"oldest_begin_time,omitempty"` // the begin_time of the oldest DONE backup: where recovery can start
	NewestWAL       string `json:"newest_wal,omitempty"`        // the newest WAL segment name (24 hex digits)
	Timeline        int32  `json:"timeline,omitempty"`          // its timeline
	Backups         int    `json:"backups"`                     // DONE backups
	WALs            int    `json:"wals"`                        // WAL segment files
}

// Config is what is inventoried: the barman server directory, as a key prefix ("" or "a/b/").
type Config struct {
	Prefix string
}

var (
	walName   = regexp.MustCompile(`^([0-9A-F]{8})([0-9A-F]{16})(?:[.][A-Za-z0-9._-]*)?$`)
	lsnFormat = regexp.MustCompile(`^[0-9A-F]+/[0-9A-F]+$`)
)

func normPrefix(p string) string {
	p = strings.Trim(p, "/")
	if p == "" {
		return ""
	}
	return p + "/"
}

type info struct {
	id                  string
	status, endXlog     string
	begin, end          time.Time
	hasBegin, hasEnd    bool
	hasEndXlog, present bool
}

// Run lists the barman server directory under cfg.Prefix and returns what is in it. It never returns an error: every problem is in
// the Result (result failed, with a reason), so the caller always has one line to print.
func Run(ctx context.Context, src store.Source, cfg Config) Result {
	res := Result{Event: Event, Layout: "barman", Result: "failed", Reason: ReasonNone}
	pfx := normPrefix(cfg.Prefix)

	base, err := src.List(ctx, pfx+"base/")
	if err != nil {
		res.Reason = ReasonSource
		return res
	}
	infos := map[string]store.Object{}
	for _, o := range base {
		rel := strings.TrimPrefix(o.Key, pfx+"base/")
		id, name, ok := strings.Cut(rel, "/")
		if ok && id != "" && name == "backup.info" {
			infos[id] = o
		}
	}
	ids := make([]string, 0, len(infos))
	for id := range infos {
		ids = append(ids, id)
	}
	sort.Strings(ids)

	var done []info
	for _, id := range ids {
		raw, err := readSmall(ctx, src, infos[id])
		if err != nil {
			res.Reason = ReasonSource
			return res
		}
		in, perr := parseBackupInfo(raw)
		if perr != nil {
			res.Reason = ReasonParse
			return res
		}
		if in.status != "DONE" {
			continue // STARTED, FAILED, EMPTY: not complete
		}
		if !in.hasEnd || !in.hasBegin || !in.hasEndXlog {
			res.Reason = ReasonParse // a DONE backup that does not say where it ends
			return res
		}
		in.id = id
		done = append(done, in)
	}
	res.Backups = len(done)

	wals, err := src.List(ctx, pfx+"wals/")
	if err != nil {
		res.Reason = ReasonSource
		return res
	}
	var newest string
	var tl int32
	for _, o := range wals {
		base := o.Key[strings.LastIndex(o.Key, "/")+1:]
		m := walName.FindStringSubmatch(base)
		if m == nil {
			continue // .history, .backup, .partial or anything that is not a segment
		}
		if strings.Contains(base, ".partial") || strings.HasSuffix(base, ".backup") {
			continue
		}
		res.WALs++
		t64, err := strconv.ParseInt(m[1], 16, 32)
		if err != nil {
			res.Reason = ReasonParse
			return res
		}
		// The newest segment is the one furthest along the WAL (log, then segment), then the highest timeline.
		if newest == "" || m[2] > newest[8:] || (m[2] == newest[8:] && int32(t64) > tl) {
			newest, tl = m[1]+m[2], int32(t64)
		}
	}
	if len(done) == 0 || newest == "" {
		res.Reason = ReasonEmpty
		res.NewestWAL, res.Timeline = newest, tl
		return res
	}
	last := done[len(done)-1] // ids are timestamps: the largest is the newest
	oldest := done[0]
	res.BackupID, res.EndXlog = last.id, last.endXlog
	res.BeginTime, res.EndTime = last.begin.UTC().Format(time.RFC3339), last.end.UTC().Format(time.RFC3339)
	res.OldestBeginTime = oldest.begin.UTC().Format(time.RFC3339)
	res.NewestWAL, res.Timeline = newest, tl
	res.Result, res.Reason = "ok", ReasonNone
	return res
}

func readSmall(ctx context.Context, src store.Source, o store.Object) ([]byte, error) {
	if o.Size > maxBackupInfo {
		return nil, fmt.Errorf("%s is %d bytes", o.Key, o.Size)
	}
	rc, err := src.Get(ctx, o.Key)
	if err != nil {
		return nil, err
	}
	defer rc.Close()
	return io.ReadAll(io.LimitReader(rc, maxBackupInfo+1))
}

// parseBackupInfo reads the key=value lines of a barman backup.info. Only the keys the restore test needs are kept.
func parseBackupInfo(raw []byte) (info, error) {
	var in info
	sc := bufio.NewScanner(bytes.NewReader(raw))
	sc.Buffer(make([]byte, 0, 64*1024), maxBackupInfo)
	for sc.Scan() {
		k, v, ok := strings.Cut(strings.TrimSpace(sc.Text()), "=")
		if !ok {
			continue
		}
		k, v = strings.TrimSpace(k), strings.TrimSpace(v)
		switch k {
		case "status":
			in.status = v
			in.present = true
		case "end_xlog":
			if !lsnFormat.MatchString(v) {
				return in, errors.New("end_xlog is not an LSN")
			}
			in.endXlog, in.hasEndXlog = v, true
		case "begin_time":
			t, err := parseTime(v)
			if err != nil {
				return in, err
			}
			in.begin, in.hasBegin = t, true
		case "end_time":
			t, err := parseTime(v)
			if err != nil {
				return in, err
			}
			in.end, in.hasEnd = t, true
		}
	}
	if err := sc.Err(); err != nil {
		return in, err
	}
	if !in.present {
		return in, errors.New("no status")
	}
	return in, nil
}

// parseTime reads the time formats barman writes: "2026-12-19 19:26:08.123456+00:00", with or without fraction and zone.
func parseTime(v string) (time.Time, error) {
	for _, layout := range []string{
		"2006-01-02 15:04:05.999999-07:00", "2006-01-02 15:04:05.999999-0700", "2006-01-02 15:04:05.999999Z07",
		"2006-01-02 15:04:05.999999999-07:00", time.RFC3339Nano, "2006-01-02 15:04:05.999999",
	} {
		if t, err := time.Parse(layout, v); err == nil {
			return t, nil
		}
	}
	return time.Time{}, fmt.Errorf("unreadable time %q", v)
}
