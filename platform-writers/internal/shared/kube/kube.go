// Package kube is what every command of this module shares for talking to the API server: one in-cluster client, and the rule that a read which
// fails or cannot be checked makes the command DO NOTHING and report (Abstain). There is no informer and no cache: every read is a live GET or LIST.
package kube

import (
	"errors"
	"fmt"
	"time"

	"k8s.io/client-go/dynamic"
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

// InCluster returns a client that uses the pod's own ServiceAccount: 5 requests a second, no time limit on a call (the commands that were written with it
// never needed one). A command that must not hang on a server that accepts a connection and never answers uses InClusterWith.
func InCluster() (kubernetes.Interface, error) { return InClusterWith(0, 5, 10) }

// InClusterWith is InCluster with the time one call may take (0 = no limit), and the rate: requests a second, and the burst.
func InClusterWith(timeout time.Duration, qps float32, burst int) (kubernetes.Interface, error) {
	cfg, err := inClusterConfig(timeout, qps, burst)
	if err != nil {
		return nil, err
	}
	return kubernetes.NewForConfig(cfg)
}

// InClusterDynamic is InClusterWith for the kinds this module has no types for.
func InClusterDynamic(timeout time.Duration, qps float32, burst int) (dynamic.Interface, error) {
	cfg, err := inClusterConfig(timeout, qps, burst)
	if err != nil {
		return nil, err
	}
	return dynamic.NewForConfig(cfg)
}

func inClusterConfig(timeout time.Duration, qps float32, burst int) (*rest.Config, error) {
	cfg, err := rest.InClusterConfig()
	if err != nil {
		return nil, fmt.Errorf("in-cluster config: %w", err)
	}
	cfg.QPS, cfg.Burst, cfg.Timeout = qps, burst, timeout
	return cfg, nil
}
