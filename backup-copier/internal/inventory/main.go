package inventory

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"strings"
	"syscall"

	"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/store"
)

// Main is `backup-copier inventory`: it reads the source endpoint and credential from the environment (the same SRC_* names the copier
// uses; the credential arrives only as variables the kubelet fills from a Secret reference), builds the SOURCE side only, and prints
// one JSON line. If INVENTORY_OUT is set the line is also written to that file (a pod with a read-only root can share it through an
// emptyDir).
//
// Exit codes: 0 an inventory was made (its line says ok or failed), 2 the configuration is invalid (no line: nothing ran).
func Main(getenv func(string) string, stdout, stderr io.Writer) int {
	var errs []error
	req := func(name string) string {
		v := getenv(name)
		if v == "" {
			errs = append(errs, fmt.Errorf("%s is not set", name))
		}
		return v
	}
	if l := getenv("LAYOUT"); l != "barman" {
		errs = append(errs, errors.New("LAYOUT must be barman"))
	}
	ep := store.Endpoint{
		URL: req("SRC_ENDPOINT"), Bucket: req("SRC_BUCKET"), Region: getenv("SRC_REGION"),
		PathStyle: strings.EqualFold(getenv("SRC_PATH_STYLE"), "true"),
		AccessKey: req("SRC_ACCESS_KEY_ID"), SecretKey: req("SRC_SECRET_ACCESS_KEY"),
	}
	// The key reaches the pod through an optional Secret reference (the Secret of the release namespace), so a Secret that is not there
	// leaves both variables empty instead of keeping the pod from starting. Say which Secret, in which namespace, and nothing else: the
	// names come from the chart (SRC_CREDENTIAL_*), never a value.
	if sec := getenv("SRC_CREDENTIAL_SECRET"); sec != "" {
		ns, idKey, secKey := getenv("SRC_CREDENTIAL_NAMESPACE"), getenv("SRC_CREDENTIAL_ID_KEY"), getenv("SRC_CREDENTIAL_SECRET_KEY")
		idEmpty, secEmpty := getenv("SRC_ACCESS_KEY_ID") == "", getenv("SRC_SECRET_ACCESS_KEY") == ""
		switch {
		case idEmpty && secEmpty:
			fmt.Fprintf(stderr, "the read-only key is empty: the Secret %s is not in the namespace %s, or it has neither of the keys %s and %s\n", sec, ns, idKey, secKey)
			return 2
		case idEmpty:
			fmt.Fprintf(stderr, "the read-only key is incomplete: the Secret %s in the namespace %s has no key %s\n", sec, ns, idKey)
			return 2
		case secEmpty:
			fmt.Fprintf(stderr, "the read-only key is incomplete: the Secret %s in the namespace %s has no key %s\n", sec, ns, secKey)
			return 2
		}
	}
	if err := errors.Join(errs...); err != nil {
		fmt.Fprintf(stderr, "invalid configuration:\n%v\n", err)
		return 2
	}
	var src store.Source // the only interface the inventory is ever given
	s3, err := store.NewS3(ep)
	if err != nil {
		fmt.Fprintf(stderr, "source: %v\n", err)
		return 2
	}
	src = s3
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	res := Run(ctx, src, Config{Prefix: getenv("SRC_PREFIX")})
	line, _ := json.Marshal(res)
	fmt.Fprintln(stdout, string(line))
	if out := getenv("INVENTORY_OUT"); out != "" {
		if err := os.WriteFile(out, append(line, '\n'), 0o644); err != nil {
			fmt.Fprintf(stderr, "INVENTORY_OUT: %v\n", err)
			return 2
		}
	}
	return 0
}
