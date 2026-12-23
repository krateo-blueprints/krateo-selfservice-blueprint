package events

import "k8s.io/apimachinery/pkg/types"

func uidOf(s string) types.UID { return types.UID(s) }
