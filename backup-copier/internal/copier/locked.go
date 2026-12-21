package copier

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sort"
	"strings"
	"time"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/store"
)

// Layout locked-versions: a versioned, Object Lock source whose every VERSION is copied to a write-once destination.
//
//   - Each version is copied once, to a key that encodes the version (CopyKey), so two versions of one key never collide and a re-run
//     finds each by a HEAD: the destination is still never listed.
//   - A version counts as copied only when it was read back from the destination and its SHA-256 matched, and a manifest that passes
//     its integrity check lists it. Metadata written with the object is never taken as proof: an object that is in no valid manifest
//     is read again (both sides) before it is listed, whatever its metadata says.
//   - Each run that has something to record writes ONE manifest, itself write-once and read back. It lists, for each version: key,
//     source version id, sha256, size, order key, lock mode, retain-until, legal hold.
//   - Lock changes at the source (an extension of a retention, a legal hold) are noticed on later runs for versions already copied and
//     recorded as numbered write-once states (_locks/), and in that run's manifest.
//   - Delete markers are not copied: the copy holds content, and a restore makes every copied version present.
const LayoutLockedVersions Layout = "locked-versions"

func (c *Copier) now() time.Time {
	if c.Now != nil {
		return c.Now()
	}
	return time.Now()
}

type verKey struct{ key, ver string }

type lockID struct {
	key, ver string
	n        int
}

// loadedManifest is a manifest that passed its integrity check, indexed.
type loadedManifest struct {
	vers  map[verKey]ManifestVersion // copied / present entries
	locks map[lockID]ManifestVersion // lock-update entries
	index map[indexID]ManifestIndex  // the index states this manifest lists
}

type indexID struct {
	key string
	n   int
}

type runState struct {
	manifestKey string
	started     time.Time
	manifests   map[string]*loadedManifest // manifest key -> nil when it is absent or fails its integrity check
}

// loadManifest reads a manifest of the destination (by HEAD+GET, never a listing) and returns it indexed, nil when it is missing,
// unreadable as JSON or fails its integrity check: such a manifest lists nothing. Cached for the run.
func (c *Copier) loadManifest(ctx context.Context, rs *runState, mkey string) (*loadedManifest, error) {
	if mkey == "" {
		return nil, nil
	}
	if lm, known := rs.manifests[mkey]; known {
		return lm, nil
	}
	var lm *loadedManifest
	body, err := c.readAll(ctx, mkey)
	switch {
	case errors.Is(err, store.ErrNotFound):
	case err != nil:
		return nil, &opError{ReasonDestination, mkey, fmt.Errorf("read manifest: %w", err)}
	default:
		if m, derr := DecodeManifest(body); derr != nil {
			c.Log.Warn("a manifest is not trusted", "key", mkey, "error", derr.Error())
		} else {
			lm = &loadedManifest{vers: map[verKey]ManifestVersion{}, locks: map[lockID]ManifestVersion{}, index: map[indexID]ManifestIndex{}}
			for _, e := range m.Versions {
				if e.Status == StatusLockUpdate {
					lm.locks[lockID{e.Key, e.SourceVersionID, e.LockN}] = e
				} else {
					lm.vers[verKey{e.Key, e.SourceVersionID}] = e
				}
			}
			for _, ix := range m.Indexes {
				lm.index[indexID{ix.Key, ix.N}] = ix
			}
		}
	}
	rs.manifests[mkey] = lm
	return lm, nil
}

var errStopRun = errors.New("stop")

var errLeaseLost = errors.New("the lease of this job was lost (another run took it, or it could not be renewed): this run stopped")

func (c *Copier) runLocked(ctx context.Context) error {
	vs, ok := c.Src.(store.VersionSource)
	if !ok {
		return &opError{ReasonSource, "", errors.New("the source cannot list versions")}
	}
	if c.Locker != nil {
		// One run of a job at a time, whoever started it (the cron, a manual Job): a second run writes nothing at all.
		lk, err := c.Locker.Acquire(ctx, c.Conf.LeaseName, c.Conf.RunID)
		var held *HeldError
		switch {
		case errors.As(err, &held):
			return &opError{ReasonConcurrent, c.Conf.LeaseName, fmt.Errorf("another run of this job is in progress (holder %q): this run writes nothing", held.Holder)}
		case err != nil:
			return &opError{ReasonLease, c.Conf.LeaseName, fmt.Errorf("acquire the lease: %w", err)}
		}
		var cancel context.CancelCauseFunc
		ctx, cancel = context.WithCancelCause(ctx)
		done := make(chan struct{})
		defer func() {
			close(done)
			rctx, rcancel := c.fresh(ctx)
			defer rcancel()
			if err := lk.Release(rctx); err != nil {
				c.Log.Warn("the lease was not released: it expires on its own", "lease", c.Conf.LeaseName, "error", err.Error())
			}
			cancel(nil)
		}()
		go func() {
			select {
			case <-lk.Lost():
				cancel(errLeaseLost)
			case <-done:
			}
		}()
		defer func() {
			select {
			case <-lk.Lost():
				c.fail(&opError{ReasonConcurrent, c.Conf.LeaseName, errLeaseLost})
				c.firstReason = ReasonConcurrent // the stop it caused (a cancelled context) is not the cause
			default:
			}
		}()
	}
	started := c.now().UTC()
	rs := &runState{manifestKey: c.Conf.DstPrefix + ManifestKey(started, c.Conf.RunID), started: started, manifests: map[string]*loadedManifest{}}
	seenKey := c.Conf.DstPrefix + StateDir + "versions-seen"
	_, serr := c.Dst.Stat(ctx, seenKey)
	if serr != nil && !errors.Is(serr, store.ErrNotFound) {
		return &opError{ReasonDestination, seenKey, fmt.Errorf("stat: %w", serr)}
	}
	hadVersions := serr == nil
	m := Manifest{Format: ManifestFormat, Job: c.Conf.Job, RunID: c.Conf.RunID, Started: started.Format(time.RFC3339), SourcePrefix: c.Conf.SrcPrefix, Versions: []ManifestVersion{}}

	// The source is read as a stream, one key at a time: memory is the versions of ONE key, however large the bucket.
	// The manifest is written in parts (checkpoints). The objects written after a part name the NEXT part in their metadata, so a part
	// is only ever flushed between two groups of versions, and it lists exactly the objects that name it.
	part, lastFlush := 1, c.now()
	carriedV, carriedI := 0, 0 // the leading entries of m that an EARLIER part, which could not be written, held: their objects name that part
	flushPart := func(final bool) error {
		if len(m.Versions) == 0 && len(m.Indexes) == 0 {
			return nil
		}
		// Every flush, mid-run or final, runs on a context of its own: a run that was cancelled must still record what it wrote.
		fctx, cancel := c.fresh(ctx)
		defer cancel()
		werr := c.writeManifest(fctx, m, rs.manifestKey)
		if werr == nil {
			// Entries whose objects name another manifest (a part that failed, or a recovered version) are covered by _covers/ objects:
			// that is how a later run finds the manifest that lists them now.
			for i, e := range m.Versions {
				if e.Status == StatusPresent || i < carriedV {
					if err := c.writeCover(fctx, coverRel(e), rs.manifestKey); err != nil {
						c.fail(err) // the manifest lists the entry: it only lacks its cover, which is not an unrecorded version
					}
				}
			}
			for i, ix := range m.Indexes {
				if i < carriedI {
					if err := c.writeCover(fctx, IndexKey(ix.Key, ix.N), rs.manifestKey); err != nil {
						c.fail(err)
					}
				}
			}
			m.Versions, m.Indexes, carriedV, carriedI = []ManifestVersion{}, nil, 0, 0
		} else {
			// A part that fails keeps its entries: they are written with the next part, which also covers them.
			carriedV, carriedI = len(m.Versions), len(m.Indexes)
			if final {
				for _, e := range m.Versions {
					if e.Status != StatusLockUpdate {
						c.unrecorded++
						// Named, so an operator can recover it even after the source has expired the version.
						c.Log.Warn("a version was written to the destination and no manifest lists it", "key", e.Key, "source_version", e.SourceVersionID, "copy_key", c.Conf.DstPrefix+e.CopyKey, "sha256", e.SHA256)
					}
				}
			}
		}
		lastFlush = c.now()
		if next, err := ManifestPartKey(started, c.Conf.RunID, part+1); err == nil {
			part++
			rs.manifestKey = c.Conf.DstPrefix + next
		}
		return werr
	}
	every, interval := c.Conf.CheckpointEntries, c.Conf.CheckpointInterval
	if every <= 0 {
		every = 500
	}
	if interval <= 0 {
		interval = time.Minute
	}
	var group []store.Version
	total, markers, badGroups := 0, 0, 0
	flush := func() error {
		g := group
		group = nil
		if len(g) == 0 {
			return nil
		}
		ordered, ok := store.OldestFirst(g)
		if !ok {
			badGroups++
			c.fail(&opError{ReasonOrder, g[0].Key, fmt.Errorf("the listing of %d version(s) of this key does not say which is the newest (no single IsLatest at an end of the group): the order of its versions is unknown, so none is copied", len(g))})
			return nil
		}
		vers := ordered[:0:0]
		for _, v := range ordered {
			if v.DeleteMarker {
				markers++
				continue
			}
			vers = append(vers, v)
		}
		if len(vers) == 0 {
			return nil
		}
		if total == 0 && !hadVersions {
			// From now on an empty source is a failure, not a quiet ok. Written before the first copy, so no run can have copied without it.
			if err := c.putVerified(ctx, seenKey, []byte(started.Format(time.RFC3339)+"\n"), nil); err != nil {
				return err
			}
		}
		total += len(vers)
		es, ixs := c.copyGroup(ctx, vs, vers, rs)
		m.Versions = append(m.Versions, es...)
		m.Indexes = append(m.Indexes, ixs...)
		if part < maxManifestParts && (len(m.Versions) >= every || (len(m.Versions)+len(m.Indexes) > 0 && c.now().Sub(lastFlush) >= interval)) {
			if err := flushPart(false); err != nil {
				c.fail(err)
			}
		}
		if ctx.Err() != nil {
			c.fail(&opError{ReasonDestination, g[0].Key, ctx.Err()})
			return errStopRun
		}
		if c.tooMany() {
			c.Log.Error("too many failed objects, the run stops", "max", c.Conf.MaxErrors)
			return errStopRun
		}
		return nil
	}
	var stopped error
	lerr := vs.ListVersions(ctx, c.Conf.SrcPrefix, func(v store.Version) error {
		if len(group) > 0 && group[0].Key != v.Key {
			if err := flush(); err != nil {
				stopped = err
				return err
			}
		}
		group = append(group, v)
		return nil
	})
	if lerr == nil {
		if err := flush(); err != nil {
			stopped = err
		}
	} else if stopped == nil {
		c.fail(&opError{ReasonSource, c.Conf.SrcPrefix, fmt.Errorf("list versions: %w", lerr)})
	}
	if stopped != nil && !errors.Is(stopped, errStopRun) {
		return stopped
	}
	if total == 0 && badGroups == 0 && stopped == nil && lerr == nil {
		if hadVersions {
			return &opError{ReasonSourceEmpty, c.Conf.SrcPrefix, fmt.Errorf("the source has no version under the prefix (%d delete markers) and this job has copied versions from it before: it was emptied or the prefix is wrong", markers)}
		}
		c.Log.Warn("the source has no version under the prefix and this job has copied none yet: nothing to copy", "prefix", c.Conf.SrcPrefix, "delete_markers", markers)
	}
	// Whatever stopped the run (SIGTERM, the deadline, a lost lease), the final part and its covers are written, on a fresh context:
	// they record the versions already written. After a lost lease this is the only write the run makes.
	return flushPart(true)
}

// coverRel is the name a _covers/ object of an entry is kept under: its copy key, or its lock state's key for a lock update.
func coverRel(e ManifestVersion) string {
	if e.Status == StatusLockUpdate {
		return LockKey(e.CopyKey, e.LockN)
	}
	return e.CopyKey
}

// manifestsFor loads the manifests that may list an object: the one its metadata names and the one a _covers/ object names.
func (c *Copier) manifestsFor(ctx context.Context, rs *runState, meta, coverRel string) ([]*loadedManifest, error) {
	var out []*loadedManifest
	lm, err := c.loadManifest(ctx, rs, meta)
	if err != nil {
		return nil, err
	}
	if lm != nil {
		out = append(out, lm)
	}
	body, err := c.readAll(ctx, c.Conf.DstPrefix+CoversDir+coverRel)
	switch {
	case errors.Is(err, store.ErrNotFound):
		return out, nil
	case err != nil:
		return nil, &opError{ReasonDestination, CoversDir + coverRel, err}
	}
	if mk := strings.TrimSpace(string(body)); mk != meta {
		if lm, err := c.loadManifest(ctx, rs, mk); err != nil {
			return nil, err
		} else if lm != nil {
			out = append(out, lm)
		}
	}
	return out, nil
}

// fresh is a bounded context that outlives ctx's cancellation, for the writes that record what a run has already done.
func (c *Copier) fresh(ctx context.Context) (context.Context, context.CancelFunc) {
	return context.WithTimeout(context.WithoutCancel(ctx), 30*time.Second)
}

// probe is what one HEAD (and, for an existing object, the manifest that covers it) says about a version.
type probe struct {
	rel, ck, dkey string
	info          store.Info
	exists        bool
	e             ManifestVersion // the covering entry
	covered       bool
	mkey          string // the manifest that covers it
	err           error
}

// copyGroup copies the versions of ONE key, oldest first. Each is probed first so that the versions already recorded keep their order
// key and the others are given one between their recorded neighbours.
func (c *Copier) copyGroup(ctx context.Context, vs store.VersionSource, vers []store.Version, rs *runState) ([]ManifestVersion, []ManifestIndex) {
	probes := make([]probe, len(vers))
	for i, v := range vers {
		probes[i] = c.probe(ctx, v, rs)
	}
	rel := probes[0].rel
	// Every version of this key a valid manifest has recorded, whether the source still lists it or not: the key's index, found by name.
	base, hi, err := c.loadIndex(ctx, rs, rel)
	if err != nil {
		c.fail(err) // without the key's history a late version could be placed wrongly: nothing of this key is copied
		return nil, nil
	}
	known := map[string]IndexVersion{}
	inBase := map[string]bool{}
	for _, iv := range base {
		if ValidOrder(iv.Order) {
			known[iv.SourceVersionID] = iv
			inBase[iv.SourceVersionID] = true
		}
	}
	for i, p := range probes {
		if _, ok := known[vers[i].VersionID]; p.covered && !ok && ValidOrder(p.e.Order) {
			known[vers[i].VersionID] = IndexVersion{p.e.SourceVersionID, p.e.Order, p.e.LastModified}
		}
	}
	orders := assignOrders(vers, probes, known)
	var out []ManifestVersion
	for i, v := range vers {
		if ctx.Err() != nil || c.tooMany() {
			break
		}
		es, err := c.copyVersion(ctx, vs, v, probes[i], orders[i], rs)
		if err != nil {
			c.fail(err)
			continue
		}
		out = append(out, es...)
	}
	for _, e := range out {
		if e.Status != StatusLockUpdate {
			known[e.SourceVersionID] = IndexVersion{e.SourceVersionID, e.Order, e.LastModified}
		}
	}
	if errors.Is(context.Cause(ctx), errLeaseLost) {
		// After the lease is lost the ONLY writes this run makes are the final manifest part and its covers (below, on a fresh
		// context): they record what is already at the destination, and every object is write-once. No new state is started.
		return out, nil
	}
	grew := false
	for id := range known {
		if !inBase[id] {
			grew = true
		}
	}
	if !grew {
		return out, nil
	}
	ix, err := c.writeIndex(ctx, rs, rel, hi+1, known)
	if err != nil {
		if errors.Is(err, store.ErrExists) {
			// Runs of one job are serialised by the lease, so the number was taken by a writer outside this cluster.
			err = &opError{ReasonIndex, IndexKey(rel, hi+1), fmt.Errorf("index state %d of %q exists already: a second writer is using this destination outside this job's lease; not retried: %w", hi+1, rel, err)}
		}
		c.fail(err) // the versions are in this run's manifest; the next run finds them covered and writes the index then, if the source still lists them
		return out, nil
	}
	return out, []ManifestIndex{ix}
}

// writeIndex writes index state n of a key: every version in known, oldest first by order key.
func (c *Copier) writeIndex(ctx context.Context, rs *runState, rel string, n int, known map[string]IndexVersion) (ManifestIndex, error) {
	d := IndexDoc{Key: rel, N: n}
	for _, iv := range known {
		d.Versions = append(d.Versions, iv)
	}
	sort.Slice(d.Versions, func(i, j int) bool {
		if d.Versions[i].Order != d.Versions[j].Order {
			return d.Versions[i].Order < d.Versions[j].Order
		}
		return d.Versions[i].SourceVersionID < d.Versions[j].SourceVersionID
	})
	body, err := EncodeIndex(d)
	if err != nil {
		return ManifestIndex{}, &opError{ReasonDestination, rel, err}
	}
	ictx, cancel := c.fresh(ctx)
	defer cancel()
	key := c.Conf.DstPrefix + IndexKey(rel, n)
	if err := c.putVerified(ictx, key, body, map[string]string{MetaManifest: rs.manifestKey}); err != nil {
		return ManifestIndex{}, err
	}
	sum := sha256.Sum256(body)
	return ManifestIndex{Key: rel, N: n, SHA256: hex.EncodeToString(sum[:])}, nil
}

// loadIndex finds the newest index state of a key BY NAME (the destination is never listed): the states are numbered without gaps from
// 1, so the highest is found by probing 1, 2, 4, ... and then bisecting. It returns the versions of the newest TRUSTED state (one a
// valid manifest lists with the SHA-256 of what is stored; a state whose run died before its manifest, or that is corrupt, is
// ignored) and the highest number that exists, trusted or not: the next state is written at the number after it.
func (c *Copier) loadIndex(ctx context.Context, rs *runState, rel string) ([]IndexVersion, int, error) {
	stat := func(n int) (store.Info, bool, error) {
		key := c.Conf.DstPrefix + IndexKey(rel, n)
		info, err := c.Dst.Stat(ctx, key)
		if errors.Is(err, store.ErrNotFound) {
			return info, false, nil
		}
		if err != nil {
			return info, false, &opError{ReasonDestination, key, fmt.Errorf("stat: %w", err)}
		}
		return info, true, nil
	}
	if _, ok, err := stat(1); err != nil || !ok {
		return nil, 0, err
	}
	lo, up := 1, 0
	for step := 2; ; step *= 2 {
		if step > maxManifestParts {
			return nil, 0, &opError{ReasonDestination, rel, errors.New("the index of this key has too many states")}
		}
		_, ok, err := stat(step)
		if err != nil {
			return nil, 0, err
		}
		if !ok {
			up = step
			break
		}
		lo = step
	}
	for up-lo > 1 {
		mid := (lo + up) / 2
		_, ok, err := stat(mid)
		if err != nil {
			return nil, 0, err
		}
		if ok {
			lo = mid
		} else {
			up = mid
		}
	}
	for n := lo; n >= 1; n-- {
		info, ok, err := stat(n)
		if err != nil {
			return nil, 0, err
		}
		if !ok {
			continue
		}
		d, trusted, err := c.trustedIndex(ctx, rs, rel, n, info)
		if err != nil {
			return nil, 0, err
		}
		if trusted {
			return d.Versions, lo, nil
		}
		c.Log.Warn("an index state is not listed by any valid manifest, or is corrupt: ignored", "key", IndexKey(rel, n))
	}
	return nil, lo, nil
}

// trustedIndex reads index state n. It is trusted when a valid manifest lists it with the SHA-256 of what is stored. A state no valid
// manifest lists is the leftover of a run that died before its manifest: ignored. A state a valid manifest DOES list whose body does not
// match is damage: an error, and nothing of the key is copied, because its history can no longer be known.
func (c *Copier) trustedIndex(ctx context.Context, rs *runState, rel string, n int, info store.Info) (IndexDoc, bool, error) {
	lms, err := c.manifestsFor(ctx, rs, info.User[MetaManifest], IndexKey(rel, n))
	if err != nil {
		return IndexDoc{}, false, err
	}
	for _, lm := range lms {
		ix, ok := lm.index[indexID{rel, n}]
		if !ok {
			continue
		}
		key := c.Conf.DstPrefix + IndexKey(rel, n)
		body, err := c.readAll(ctx, key)
		if err != nil {
			return IndexDoc{}, false, &opError{ReasonDestination, key, err}
		}
		sum := sha256.Sum256(body)
		d, derr := DecodeIndex(body)
		if hex.EncodeToString(sum[:]) != ix.SHA256 || derr != nil || d.Key != rel || d.N != n {
			return IndexDoc{}, false, &opError{ReasonIndex, key, fmt.Errorf("state %d of the index of %q is listed by a valid manifest but its body is not what was written: the history of this key cannot be known, so nothing of it is copied", n, rel)}
		}
		return d, true, nil
	}
	return IndexDoc{}, false, nil
}

// assignOrders returns the order key of every listed version of one key (oldest first). A version recorded by a valid manifest keeps the
// key it has; every other gets one strictly between the nearest recorded keys below and above it in the key's FULL history: the listed
// versions in the source's order, with the recorded versions the source no longer lists (known) placed among them by their last-modified
// time and then version id. Nothing here depends on how many versions the source still lists.
func assignOrders(vers []store.Version, ps []probe, known map[string]IndexVersion) []string {
	type item struct {
		id    string
		order string // "" = to assign
		idx   int    // index in vers, -1 for a version the source no longer lists
	}
	listed := map[string]bool{}
	for _, v := range vers {
		listed[v.VersionID] = true
	}
	var gone []IndexVersion
	for id, pr := range known {
		if !listed[id] {
			gone = append(gone, pr)
		}
	}
	sort.Slice(gone, func(i, j int) bool {
		if gone[i].LastModified != gone[j].LastModified {
			return parseTime(gone[i].LastModified).Before(parseTime(gone[j].LastModified))
		}
		return gone[i].SourceVersionID < gone[j].SourceVersionID
	})
	var seq []item
	gi := 0
	for i, v := range vers {
		for gi < len(gone) && before(gone[gi], v) {
			seq = append(seq, item{gone[gi].SourceVersionID, gone[gi].Order, -1})
			gi++
		}
		o := ""
		if ps[i].covered && ValidOrder(ps[i].e.Order) {
			o = ps[i].e.Order
		}
		seq = append(seq, item{v.VersionID, o, i})
	}
	for ; gi < len(gone); gi++ {
		seq = append(seq, item{gone[gi].SourceVersionID, gone[gi].Order, -1})
	}
	out := make([]string, len(vers))
	prev := ""
	for i := range seq {
		cur := seq[i]
		if cur.order != "" && cur.order > prev {
			prev = cur.order
			if cur.idx >= 0 {
				out[cur.idx] = cur.order
			}
			continue
		}
		next := ""
		for j := i + 1; j < len(seq); j++ {
			if seq[j].order > prev {
				next = seq[j].order
				break
			}
		}
		k := OrderBetween(prev, next)
		prev = k
		if cur.idx >= 0 {
			out[cur.idx] = k
		}
	}
	return out
}

func parseTime(s string) time.Time { t, _ := time.Parse(time.RFC3339Nano, s); return t }

// before: a recorded version that the source no longer lists sorts before listed version v by time, then version id.
func before(g IndexVersion, v store.Version) bool {
	gt := parseTime(g.LastModified)
	if !gt.Equal(v.LastModified) {
		return gt.Before(v.LastModified)
	}
	return g.SourceVersionID < v.VersionID
}

func (c *Copier) probe(ctx context.Context, v store.Version, rs *runState) probe {
	rel := strings.TrimPrefix(v.Key, c.Conf.SrcPrefix)
	ck := CopyKey(rel, v.VersionID)
	p := probe{rel: rel, ck: ck, dkey: c.Conf.DstPrefix + ck}
	if len(p.dkey) > MaxKeyBytes {
		p.err = &opError{ReasonKey, v.Key, fmt.Errorf("the destination key of version %s would be %d bytes, S3 keys end at %d: the version cannot be copied", v.VersionID, len(p.dkey), MaxKeyBytes)}
		return p
	}
	if lim, ok := c.Dst.(store.PutLimiter); ok && lim.MaxPutBytes() > 0 && v.Size > lim.MaxPutBytes() {
		p.err = &opError{ReasonSize, v.Key, fmt.Errorf("version %s is %d bytes, above the %d this destination's conditional write can send in one PUT (the GCS API takes no precondition on a multipart upload): it cannot be copied", v.VersionID, v.Size, lim.MaxPutBytes())}
		return p
	}
	info, err := c.Dst.Stat(ctx, p.dkey)
	switch {
	case errors.Is(err, store.ErrNotFound):
		return p
	case err != nil:
		p.err = &opError{ReasonDestination, p.dkey, fmt.Errorf("stat: %w", err)}
		return p
	}
	p.info, p.exists = info, true
	if info.Size != v.Size {
		p.err = &opError{ReasonMismatch, p.dkey, fmt.Errorf("exists with %d bytes, the source version has %d", info.Size, v.Size)}
		return p
	}
	e, mk, covered, err := c.covering(ctx, rs, info.User[MetaManifest], ck, verKey{rel, v.VersionID})
	if err != nil {
		p.err = err
		return p
	}
	p.e, p.covered = e, covered && e.SHA256 == info.User[MetaSHA256] && e.Size == v.Size
	p.mkey = mk
	return p
}

func (c *Copier) copyVersion(ctx context.Context, vs store.VersionSource, v store.Version, p probe, order string, rs *runState) ([]ManifestVersion, error) {
	if p.err != nil {
		return nil, p.err
	}
	o := store.Object{Key: v.Key, Size: v.Size, ETag: v.ETag, LastModified: v.LastModified}
	base := ManifestVersion{Key: p.rel, SourceVersionID: v.VersionID, CopyKey: p.ck, Size: v.Size,
		LastModified: v.LastModified.UTC().Format(time.RFC3339Nano), Order: order, IsLatest: v.IsLatest}
	dkey := p.dkey
	switch {
	case p.exists && p.covered:
		// Verified by the run whose valid manifest lists it. Nothing to read; only its lock state is looked at again.
		_ = c.skip(o)
		cur, err := c.currentLock(ctx, vs, v)
		if err != nil {
			return nil, err
		}
		u, err := c.lockUpdate(ctx, p.e, cur, rs)
		if err != nil || u == nil {
			return nil, err
		}
		return []ManifestVersion{*u}, nil
	case p.exists:
		// In no valid manifest: whatever its metadata says, both sides are read before the version is listed.
		srcSHA, err := c.hashVersion(ctx, vs, v)
		if err != nil {
			return nil, err
		}
		dstSHA, err := c.hashDest(ctx, dkey, p.info.Size)
		if err != nil {
			return nil, err
		}
		if dstSHA != srcSHA {
			return nil, &opError{ReasonMismatch, dkey, errors.New("exists with other content than the source version (the object is left as it is, and is in no manifest)")}
		}
		cur, err := c.currentLock(ctx, vs, v)
		if err != nil {
			return nil, err
		}
		base.SHA256, base.Status = srcSHA, StatusPresent
		base.LockMode, base.RetainUntil, base.LegalHold = cur.Mode, cur.RetainUntil, cur.LegalHold
		_ = c.skip(o)
		return []ManifestVersion{base}, nil
	default:
		cur, err := c.currentLock(ctx, vs, v)
		if err != nil {
			return nil, err
		}
		base.LockMode, base.RetainUntil, base.LegalHold = cur.Mode, cur.RetainUntil, cur.LegalHold
		sha, err := c.writeVersion(ctx, vs, v, o, dkey, rs.manifestKey, base)
		if err != nil {
			return nil, err
		}
		base.SHA256, base.Status = sha, StatusCopied
		return []ManifestVersion{base}, nil
	}
}

// covering finds the entry of a version in a valid manifest: the one the object's metadata names, or the one a _covers/ object
// names. A manifest that is missing, unreadable or fails its integrity check lists nothing.
func (c *Copier) covering(ctx context.Context, rs *runState, metaManifest, ck string, id verKey) (ManifestVersion, string, bool, error) {
	try := func(mkey string) (ManifestVersion, string, bool, error) {
		lm, err := c.loadManifest(ctx, rs, mkey)
		if err != nil || lm == nil {
			return ManifestVersion{}, "", false, err
		}
		e, ok := lm.vers[id]
		return e, mkey, ok, nil
	}
	if e, mk, ok, err := try(metaManifest); err != nil || ok {
		return e, mk, ok, err
	}
	body, err := c.readAll(ctx, c.Conf.DstPrefix+CoversDir+ck)
	switch {
	case errors.Is(err, store.ErrNotFound):
		return ManifestVersion{}, "", false, nil
	case err != nil:
		return ManifestVersion{}, "", false, &opError{ReasonDestination, CoversDir + ck, err}
	}
	return try(strings.TrimSpace(string(body)))
}

func (c *Copier) readAll(ctx context.Context, key string) ([]byte, error) {
	if _, err := c.Dst.Stat(ctx, key); err != nil {
		return nil, err
	}
	rc, err := c.Dst.Get(ctx, key)
	if err != nil {
		return nil, err
	}
	defer rc.Close()
	return io.ReadAll(io.LimitReader(rc, 1<<30))
}

func (c *Copier) writeCover(ctx context.Context, ck, manifestKey string) error {
	key := c.Conf.DstPrefix + CoversDir + ck
	if _, err := c.Dst.Stat(ctx, key); err == nil {
		return nil // an earlier recovery recorded one; the newest valid manifest is read through the object metadata first
	} else if !errors.Is(err, store.ErrNotFound) {
		return &opError{ReasonDestination, key, fmt.Errorf("stat: %w", err)}
	}
	return c.putVerified(ctx, key, []byte(manifestKey), nil)
}

// putVerified writes a small write-once object whose key was found free, and reads it back.
func (c *Copier) putVerified(ctx context.Context, key string, body []byte, extra map[string]string) error {
	sum := sha256.Sum256(body)
	sha := hex.EncodeToString(sum[:])
	meta := map[string]string{MetaSHA256: sha}
	for k, v := range extra {
		meta[k] = v
	}
	if err := c.Dst.Put(ctx, key, bytes.NewReader(body), int64(len(body)), meta); err != nil {
		return putError(key, err)
	}
	return c.verify(ctx, key, int64(len(body)), sha)
}

func (c *Copier) currentLock(ctx context.Context, vs store.VersionSource, v store.Version) (LockState, error) {
	r, err := vs.Retention(ctx, v.Key, v.VersionID)
	if err != nil {
		return LockState{}, &opError{ReasonSource, v.Key, fmt.Errorf("retention of version %s: %w", v.VersionID, err)}
	}
	st := LockState{Mode: r.Mode, LegalHold: r.LegalHold}
	if !r.Until.IsZero() {
		// Whole seconds, rounded UP: the manifest and the restored lock may be a fraction of a second longer than the source's, never shorter.
		u := r.Until.UTC()
		if u.Nanosecond() != 0 {
			u = u.Truncate(time.Second).Add(time.Second)
		}
		st.RetainUntil = u.Format(time.RFC3339)
	}
	return st, nil
}

// lockUpdate compares the source's lock state of an already copied version with the last one recorded and, when it differs, records
// the new state as the next write-once _locks/ state and returns the manifest entry that lists it. The states are found by HEAD one
// after another and a state counts only when a valid manifest lists it (number and SHA-256 of its body): one that is unlisted or
// corrupt (its run died before its manifest) is ignored, and the next number after it is used.
func (c *Copier) lockUpdate(ctx context.Context, e ManifestVersion, cur LockState, rs *runState) (*ManifestVersion, error) {
	latest, last := e.lock(), 1
	for n := 2; ; n++ {
		key := c.Conf.DstPrefix + LockKey(e.CopyKey, n)
		info, err := c.Dst.Stat(ctx, key)
		if errors.Is(err, store.ErrNotFound) {
			break
		} else if err != nil {
			return nil, &opError{ReasonDestination, key, fmt.Errorf("stat: %w", err)}
		}
		last = n
		st, trusted, err := c.trustedLock(ctx, rs, e, key, n, info)
		if err != nil {
			return nil, err
		}
		if trusted {
			latest = st
		} else {
			c.Log.Warn("a lock state is not listed by any valid manifest, or is corrupt: ignored", "key", key)
		}
	}
	if sameLock(cur, latest) {
		return nil, nil
	}
	cur.Seen = rs.started.Format(time.RFC3339)
	body, _ := json.Marshal(cur)
	sum := sha256.Sum256(body)
	n := last + 1
	if err := c.putVerified(ctx, c.Conf.DstPrefix+LockKey(e.CopyKey, n), body, map[string]string{MetaManifest: rs.manifestKey}); err != nil {
		return nil, err
	}
	c.lockUpdates++
	e.LockMode, e.RetainUntil, e.LegalHold, e.Status = cur.Mode, cur.RetainUntil, cur.LegalHold, StatusLockUpdate
	e.LockN, e.LockSHA = n, hex.EncodeToString(sum[:])
	return &e, nil
}

// trustedLock reads lock state n and says whether a valid manifest lists it with the SHA-256 of what is stored.
func (c *Copier) trustedLock(ctx context.Context, rs *runState, e ManifestVersion, key string, n int, info store.Info) (LockState, bool, error) {
	lms, err := c.manifestsFor(ctx, rs, info.User[MetaManifest], LockKey(e.CopyKey, n))
	if err != nil {
		return LockState{}, false, err
	}
	for _, lm := range lms {
		le, ok := lm.locks[lockID{e.Key, e.SourceVersionID, n}]
		if !ok {
			continue
		}
		body, err := c.readAll(ctx, key)
		if err != nil {
			return LockState{}, false, &opError{ReasonDestination, key, err}
		}
		sum := sha256.Sum256(body)
		var st LockState
		if hex.EncodeToString(sum[:]) != le.LockSHA || json.Unmarshal(body, &st) != nil {
			return LockState{}, false, nil
		}
		return st, true, nil
	}
	return LockState{}, false, nil
}

func (c *Copier) hashVersion(ctx context.Context, vs store.VersionSource, v store.Version) (string, error) {
	rc, err := vs.GetVersion(ctx, v.Key, v.VersionID)
	if err != nil {
		return "", &opError{ReasonSource, v.Key, err}
	}
	defer rc.Close()
	h := sha256.New()
	n, err := io.Copy(h, rc)
	if err != nil {
		return "", &opError{ReasonSource, v.Key, err}
	}
	if n != v.Size {
		return "", &opError{ReasonSource, v.Key, fmt.Errorf("version %s: read %d bytes, the listing said %d", v.VersionID, n, v.Size)}
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

func (c *Copier) writeVersion(ctx context.Context, vs store.VersionSource, v store.Version, o store.Object, dkey, manifestKey string, e ManifestVersion) (string, error) {
	srcSHA, err := c.hashVersion(ctx, vs, v)
	if err != nil {
		return "", err
	}
	rc, err := vs.GetVersion(ctx, v.Key, v.VersionID)
	if err != nil {
		return "", &opError{ReasonSource, v.Key, err}
	}
	defer rc.Close()
	hr := &hashingReader{r: rc, h: sha256.New()}
	meta := map[string]string{MetaSHA256: srcSHA, MetaSrcVersion: v.VersionID, MetaManifest: manifestKey}
	if v.ETag != "" {
		meta[MetaSrcETag] = v.ETag
	}
	if err := c.Dst.Put(ctx, dkey, hr, v.Size, meta); err != nil {
		return "", putError(dkey, err)
	}
	if got := hex.EncodeToString(hr.h.Sum(nil)); got != srcSHA || hr.n != v.Size {
		// The upload was not the bytes first read: the object is written and cannot be replaced, the read-back below fails the run, and
		// every later run finds the object in no valid manifest and compares it with the source again.
		c.Log.Error("the source version changed while it was copied", "key", v.Key, "version", v.VersionID)
	}
	if err := c.verify(ctx, dkey, v.Size, srcSHA); err != nil {
		return "", err
	}
	c.copied++
	c.bytes += v.Size
	c.seen(o)
	return srcSHA, nil
}

// verify reads dkey back from the destination and compares size and SHA-256 (reason verify).
func (c *Copier) verify(ctx context.Context, dkey string, size int64, want string) error {
	info, err := c.Dst.Stat(ctx, dkey)
	if err != nil {
		return &opError{ReasonVerify, dkey, fmt.Errorf("stat after write: %w", err)}
	}
	if info.Size != size {
		return &opError{ReasonVerify, dkey, fmt.Errorf("written with %d bytes, expected %d", info.Size, size)}
	}
	got, err := c.hashDest(ctx, dkey, info.Size)
	if err != nil {
		var oe *opError
		if errors.As(err, &oe) && oe.reason == ReasonDestination {
			return &opError{ReasonVerify, dkey, oe.err}
		}
		return err
	}
	if got != want {
		return &opError{ReasonVerify, dkey, errors.New("the object read back from the destination differs from the source")}
	}
	return nil
}

// writeManifest writes the run's manifest under the same rules as an object: its key must be free, it is written once, read back
// and compared. A manifest that does not verify stays where it is (it cannot be replaced) and is not trusted by anything.
func (c *Copier) writeManifest(ctx context.Context, m Manifest, key string) error {
	body, err := EncodeManifest(m)
	if err != nil {
		return &opError{ReasonDestination, key, err}
	}
	if _, err := c.Dst.Stat(ctx, key); err == nil {
		return &opError{ReasonDestination, key, errors.New("the manifest of this run exists already; it is not replaced")}
	} else if !errors.Is(err, store.ErrNotFound) {
		return &opError{ReasonDestination, key, fmt.Errorf("stat: %w", err)}
	}
	return c.putVerified(ctx, key, body, nil)
}

// putError names a refused write. A 412 means the key appeared after the HEAD (another run, a manual Job): the object is untouched, and
// the next run reads it back and compares it with the source like any object it finds.
func putError(key string, err error) error {
	if errors.Is(err, store.ErrExists) {
		return &opError{ReasonDestination, key, fmt.Errorf("the store refused the write: the key exists already (it appeared after the check; it is left as it is and the next run compares it): %w", err)}
	}
	return &opError{ReasonDestination, key, fmt.Errorf("put: %w", err)}
}
