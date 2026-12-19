package copier

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"regexp"
	"sort"
	"strings"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/store"
)

const maxBackupInfo = 1 << 20

var walSegment = regexp.MustCompile(`^[0-9A-F]{24}(\.[A-Za-z0-9]+)?$`)

// isWALSegment is a WAL segment file (24 hex digits, optionally compressed) under wals/: not a .history, .backup or .partial file.
func isWALSegment(key string) bool {
	name := key[strings.LastIndex(key, "/")+1:]
	if strings.HasSuffix(name, ".partial") || strings.HasSuffix(name, ".backup") || strings.HasSuffix(name, ".history") {
		return false
	}
	return walSegment.MatchString(name)
}

// isPartial is a WAL file that is still being written (or was abandoned) at the source: its content is not final, so it is never copied.
func isPartial(key string) bool {
	return strings.HasSuffix(key, ".partial") || strings.Contains(key, ".partial.")
}

// backupStatus returns the value of the status= line of a barman backup.info ("" if there is none).
func backupStatus(info []byte) string {
	sc := bufio.NewScanner(bytes.NewReader(info))
	sc.Buffer(make([]byte, 0, 64*1024), maxBackupInfo)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if k, v, ok := strings.Cut(line, "="); ok && strings.TrimSpace(k) == "status" {
			return strings.TrimSpace(v)
		}
	}
	return ""
}

type backup struct {
	id       string
	info     store.Object
	infoSHA  string
	data     []store.Object
	dataFine bool // every data object is at the destination, verified
}

// runBarman copies a barman-cloud server directory (<prefix>base/<id>/..., <prefix>wals/...) in an order that makes a backup.info at
// the destination mean a complete, restorable backup:
//
//  1. read every backup.info at the source and keep the backups whose status is DONE (STARTED, FAILED and the unreadable are left);
//  2. copy the data files of each DONE backup;
//  3. copy every object under wals/ except .partial files (history files included; listed AFTER step 1, so the WAL a backup that was DONE in step 1 needs is in the listing);
//  4. copy each backup.info last, and only of a backup whose data files and the WAL all succeeded.
func (c *Copier) runBarman(ctx context.Context) error {
	// For a barman set, `newest` is the newest WAL segment copied or already present: the copy's recovery point.
	c.newestFilter = isWALSegment
	baseObjs, err := c.listSource(ctx, "base/")
	if err != nil {
		return err
	}
	byID := map[string]*backup{}
	for _, o := range baseObjs {
		rel := strings.TrimPrefix(o.Key, c.Conf.SrcPrefix+"base/")
		id, name, ok := strings.Cut(rel, "/")
		if !ok || id == "" {
			continue // a file directly under base/: not part of a backup
		}
		b := byID[id]
		if b == nil {
			b = &backup{id: id}
			byID[id] = b
		}
		if name == "backup.info" {
			b.info = o
		} else {
			b.data = append(b.data, o)
		}
	}
	ids := make([]string, 0, len(byID))
	for id := range byID {
		ids = append(ids, id)
	}
	sort.Strings(ids)

	var done []*backup
	for _, id := range ids {
		b := byID[id]
		if b.info.Key == "" {
			c.Log.Info("backup has no backup.info at the source, not copied", "backup", id)
			continue
		}
		raw, sum, err := c.readSmall(ctx, b.info)
		if err != nil {
			c.fail(err)
			continue
		}
		if st := backupStatus(raw); st != "DONE" {
			c.Log.Info("backup is not DONE at the source, not copied", "backup", id, "status", st)
			continue
		}
		b.infoSHA = sum
		done = append(done, b)
	}

	for _, b := range done {
		b.dataFine = c.copyAll(ctx, b.data)
	}

	walObjs, err := c.listSource(ctx, "wals/")
	if err != nil {
		return err
	}
	var wal []store.Object
	for _, o := range walObjs {
		if isPartial(o.Key) {
			c.Log.Info("partial WAL file at the source, not copied", "key", o.Key)
			continue
		}
		wal = append(wal, o)
	}
	walsFine := c.copyAll(ctx, wal)

	for _, b := range done {
		switch {
		case !b.dataFine:
			c.Log.Error("backup.info withheld: a data file of the backup is not at the destination", "backup", b.id)
		case !walsFine:
			c.Log.Error("backup.info withheld: the WAL is not completely at the destination", "backup", b.id)
		default:
			sha := b.infoSHA
			if err := c.copyOne(ctx, b.info, &sha); err != nil {
				c.fail(err)
			}
		}
	}
	return nil
}

// readSmall reads a small source object (backup.info) fully and returns it with its SHA-256.
func (c *Copier) readSmall(ctx context.Context, o store.Object) ([]byte, string, error) {
	if o.Size > maxBackupInfo {
		return nil, "", &opError{ReasonSource, o.Key, fmt.Errorf("backup.info is %d bytes, more than %d", o.Size, maxBackupInfo)}
	}
	rc, err := c.Src.Get(ctx, o.Key)
	if err != nil {
		return nil, "", &opError{ReasonSource, o.Key, err}
	}
	defer rc.Close()
	raw, err := io.ReadAll(io.LimitReader(rc, maxBackupInfo+1))
	if err != nil {
		return nil, "", &opError{ReasonSource, o.Key, err}
	}
	h := sha256.Sum256(raw)
	return raw, hex.EncodeToString(h[:]), nil
}
