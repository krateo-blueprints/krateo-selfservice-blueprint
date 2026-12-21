package restore

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os/signal"
	"strings"
	"syscall"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/store"
)

// Main is `backup-copier restore`. SRC_* names the copy (the copier's destination: endpoint, bucket, SRC_PREFIX = the copy's prefix, and
// a credential that can LIST and read it) and DST_* the fresh Object Lock bucket (DST_PREFIX is prepended to every restored key; its
// credential must be able to write with Object Lock headers and read versions). Both credentials arrive as variables the kubelet fills
// from a Secret reference.
//
// Exit codes: 0 restored, 1 the restore failed (the line says why; a refused target is a failure with reason refused), 2 the
// configuration is invalid (no line: nothing ran).
func Main(getenv func(string) string, stdout, stderr io.Writer) int {
	var errs []error
	req := func(name string) string {
		v := getenv(name)
		if v == "" {
			errs = append(errs, fmt.Errorf("%s is not set", name))
		}
		return v
	}
	end := func(p string) store.Endpoint {
		return store.Endpoint{
			URL: req(p + "_ENDPOINT"), Bucket: req(p + "_BUCKET"), Region: getenv(p + "_REGION"),
			PathStyle: strings.EqualFold(getenv(p+"_PATH_STYLE"), "true"),
			AccessKey: req(p + "_ACCESS_KEY_ID"), SecretKey: req(p + "_SECRET_ACCESS_KEY"),
		}
	}
	from, to := end("SRC"), end("DST")
	if from.URL == to.URL && from.Bucket == to.Bucket {
		errs = append(errs, errors.New("SRC and DST are the same bucket: a restore reads the copy and writes a different, fresh bucket"))
	}
	switch u := getenv("RESTORE_UNCOVERED"); u {
	case "", UncoveredRefuse, UncoveredSkip:
	default:
		errs = append(errs, fmt.Errorf("RESTORE_UNCOVERED must be %s or %s, not %q", UncoveredRefuse, UncoveredSkip, u))
	}
	if err := errors.Join(errs...); err != nil {
		fmt.Fprintf(stderr, "invalid configuration:\n%v\n", err)
		return 2
	}
	cp, err := store.NewS3(from)
	if err != nil {
		fmt.Fprintf(stderr, "copy: %v\n", err)
		return 2
	}
	tg, err := store.NewS3(to)
	if err != nil {
		fmt.Fprintf(stderr, "target: %v\n", err)
		return 2
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	r := &Restorer{Copy: cp, Target: tg, Log: slog.New(slog.NewTextHandler(stderr, nil)),
		Conf: Config{SrcPrefix: getenv("SRC_PREFIX"), DstPrefix: getenv("DST_PREFIX"), Uncovered: getenv("RESTORE_UNCOVERED"),
			Resume: strings.EqualFold(getenv("RESTORE_RESUME"), "true")}}
	res := r.Run(ctx)
	line, _ := json.Marshal(res)
	fmt.Fprintln(stdout, string(line))
	if res.Result != "ok" {
		return 1
	}
	return 0
}
