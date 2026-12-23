// Package kube is what every command of this module shares for talking to the API server: one in-cluster client, and the rule that a read which
// fails or cannot be checked makes the command DO NOTHING and report (Abstain). There is no informer and no cache: every read is a live GET or LIST.
package kube

import (
	"errors"
	"fmt"

	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"
)

// Abstain is returned when something that has to be read could not be read or checked. A command that gets one does nothing for that object (no write,
// no delete, no "default") and reports it. It wraps the cause.
type Abstain struct {
	What string
	Err  error
}

func (a *Abstain) Error() string {
	if a.Err == nil {
		return "abstain: " + a.What
	}
	return fmt.Sprintf("abstain: %s: %v", a.What, a.Err)
}

func (a *Abstain) Unwrap() error { return a.Err }

// Abstained reports whether err is, or wraps, an Abstain.
func Abstained(err error) bool {
	var a *Abstain
	return errors.As(err, &a)
}

// NewAbstain builds an Abstain.
func NewAbstain(what string, err error) error { return &Abstain{What: what, Err: err} }

// InCluster returns a client that uses the pod's own ServiceAccount.
func InCluster() (kubernetes.Interface, error) {
	cfg, err := rest.InClusterConfig()
	if err != nil {
		return nil, fmt.Errorf("in-cluster config: %w", err)
	}
	cfg.QPS, cfg.Burst = 5, 10
	return kubernetes.NewForConfig(cfg)
}
