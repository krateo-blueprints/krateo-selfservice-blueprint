// Package gatewriter turns the approved critical actions of a blueprint record into the content of fixed admission-policy slots. It reads only
// approved.* (never chart.*), checks the declaration again (a second wall behind the record guard), and never creates or deletes anything: the
// chart creates the slots, this package only fills and empties them.
package gatewriter

import (
	"encoding/json"
	"fmt"
	"regexp"
	"sort"
	"strings"
)

// Level is one step-up level of the platform: the acr name the portal is told, and the group a caller must carry.
type Level struct {
	ACR   string `json:"acr"`
	Group string `json:"group"`
	// Exempt are the groups whose members the gate lets through without the level group (besides every "system:" user). Nil means DefaultExempt; an
	// empty, non-nil list means no group. It is not part of the levels map: the program sets it from its own setting (Levels.WithExempt).
	Exempt []string `json:"-"`
}

// Levels maps the acr key of a declaration (for example "urn:krateo:loa:2") to its Level. It is the platform's gatedActions.levels map.
type Levels map[string]Level

// ParseLevels reads the JSON form of Levels.
func ParseLevels(s string) (Levels, error) {
	var l Levels
	if err := json.Unmarshal([]byte(s), &l); err != nil {
		return nil, fmt.Errorf("levels: %w", err)
	}
	if len(l) == 0 {
		return nil, fmt.Errorf("levels: empty")
	}
	for k, v := range l {
		if k == "" || v.ACR == "" || v.Group == "" || strings.ContainsAny(v.ACR+v.Group, "'\"\\;\n ") {
			return nil, fmt.Errorf("levels: entry %q is not usable", k)
		}
	}
	return l, nil
}

// DefaultExempt is the group the gate exempts when nothing else is set.
var DefaultExempt = []string{"system:masters"}

const maxExemptGroups = 50

// ParseExempt reads the JSON array of the groups the gate exempts. Empty text (the setting is missing) is the default (system:masters); "[]" is an explicit empty list: no group is exempt. Every entry must be a non-empty name
// of at most 253 characters without quote, backslash, space, control character or "*"; a "/" is fine (a group may be a path such as /admins). The
// list is sorted and without repeats, so the same setting always builds the same rule.
func ParseExempt(s string) ([]string, error) {
	if strings.TrimSpace(s) == "" {
		return append([]string(nil), DefaultExempt...), nil
	}
	var in []string
	if err := json.Unmarshal([]byte(s), &in); err != nil {
		return nil, fmt.Errorf("exempt groups: %w", err)
	}
	if len(in) > maxExemptGroups {
		return nil, fmt.Errorf("exempt groups: at most %d entries", maxExemptGroups)
	}
	seen := map[string]bool{}
	out := []string{}
	for _, g := range in {
		if g == "" || len(g) > 253 || strings.ContainsAny(g, "'\"\\* \t") || hasControl(g) {
			return nil, fmt.Errorf("exempt groups: entry %q is not usable (no quote, backslash, space or *)", g)
		}
		if !seen[g] {
			seen[g] = true
			out = append(out, g)
		}
	}
	sort.Strings(out)
	return out, nil
}

// WithExempt returns a copy of the levels in which every level carries the exempt groups.
func (l Levels) WithExempt(groups []string) Levels {
	out := Levels{}
	for k, v := range l {
		v.Exempt = append([]string{}, groups...)
		out[k] = v
	}
	return out
}

// Operation is one resource and the verbs gated on it.
type Operation struct {
	Group    string   `json:"group"`
	Resource string   `json:"resource"`
	Verbs    []string `json:"verbs"`
}

// Capability is one critical action of a blueprint.
type Capability struct {
	Capability string      `json:"capability"`
	ACR        string      `json:"acr"`
	Label      string      `json:"label"`
	Operations []Operation `json:"operations"`
	Covers     []struct {
		Groups    []string `json:"groups"`
		Resources []string `json:"resources"`
		Verbs     []string `json:"verbs"`
	} `json:"covers"`
}

const (
	ownGroup     = "composition.krateo.io"
	maxCaps      = 50
	maxOps       = 50
	maxLabel     = 160
	maxNameBytes = 63
)

var (
	capRe      = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`)
	forbidden  = map[string]bool{"": true, "rbac.authorization.k8s.io": true, "admissionregistration.k8s.io": true, "apiextensions.k8s.io": true}
	gateVerbs  = map[string]bool{"create": true, "update": true, "patch": true, "delete": true, "deletecollection": true, "connect": true}
	resourceRe = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]*[a-z0-9])?(/[a-z0-9]([-a-z0-9]*[a-z0-9])?)?$`)
	groupRe    = regexp.MustCompile(`^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$`)
)

// Parse reads approved.gate, checks it against approved.resource (the plural of the blueprint's own kind) and approved.groups (a JSON array of
// "group/plural" of the CRDs the chart ships), and returns the capabilities. An empty gate is no capability and no error. Any problem is an error
// and then NOTHING of that record is used.
func Parse(gate, groups, resource string, levels Levels) ([]Capability, error) {
	if strings.TrimSpace(gate) == "" {
		return nil, nil
	}
	var caps []Capability
	if err := json.Unmarshal([]byte(gate), &caps); err != nil {
		return nil, fmt.Errorf("approved.gate is not a valid declaration: %w", err)
	}
	var shipped []string
	if strings.TrimSpace(groups) != "" {
		if err := json.Unmarshal([]byte(groups), &shipped); err != nil {
			return nil, fmt.Errorf("approved.groups is not a valid list: %w", err)
		}
	}
	shippedSet := map[string]bool{}
	for _, s := range shipped {
		shippedSet[s] = true
	}
	if len(caps) > maxCaps {
		return nil, fmt.Errorf("more than %d capabilities", maxCaps)
	}
	seen := map[string]bool{}
	for i := range caps {
		c := &caps[i]
		if !capRe.MatchString(c.Capability) || len(c.Capability) > maxNameBytes || seen[c.Capability] {
			return nil, fmt.Errorf("capability %q is not a usable name, or repeated", c.Capability)
		}
		seen[c.Capability] = true
		if _, ok := levels[c.ACR]; !ok {
			return nil, fmt.Errorf("capability %q: level %q is not a platform level", c.Capability, c.ACR)
		}
		if c.Label == "" || len(c.Label) > maxLabel || strings.ContainsAny(c.Label, ";\x7f\u2028\u2029") || hasControl(c.Label) {
			return nil, fmt.Errorf("capability %q: the label is empty, too long or holds a forbidden character", c.Capability)
		}
		if len(c.Operations) == 0 || len(c.Operations) > maxOps {
			return nil, fmt.Errorf("capability %q: 1 to %d operations", c.Capability, maxOps)
		}
		for _, o := range c.Operations {
			if forbidden[o.Group] || strings.Contains(o.Group, "*") || strings.Contains(o.Resource, "*") ||
				!groupRe.MatchString(o.Group) || !resourceRe.MatchString(o.Resource) {
				return nil, fmt.Errorf("capability %q: operation %q/%q is not allowed", c.Capability, o.Group, o.Resource)
			}
			if len(o.Verbs) == 0 {
				return nil, fmt.Errorf("capability %q: an operation has no verbs", c.Capability)
			}
			for _, v := range o.Verbs {
				if !gateVerbs[v] {
					return nil, fmt.Errorf("capability %q: verb %q cannot be gated by admission", c.Capability, v)
				}
			}
			base := strings.SplitN(o.Resource, "/", 2)[0]
			own := o.Group == ownGroup && resource != "" && (o.Resource == resource || strings.HasPrefix(o.Resource, resource+"/"))
			shipd := o.Group != ownGroup && shippedSet[o.Group+"/"+base]
			if !own && !shipd {
				return nil, fmt.Errorf("capability %q: %q/%q is neither the blueprint's own kind nor a CRD it ships", c.Capability, o.Group, o.Resource)
			}
		}
	}
	return caps, nil
}

func hasControl(s string) bool {
	for _, r := range s {
		if r < 0x20 {
			return true
		}
	}
	return false
}
