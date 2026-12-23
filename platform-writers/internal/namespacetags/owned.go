package namespacetags

import (
	"encoding/json"
	"strings"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// OwnedLabelKeys returns the label keys the given field manager owns through server-side apply, read from
// managedFields. Only entries with operation Apply count: a key set by an Update by the same name is not ours.
func OwnedLabelKeys(mf []metav1.ManagedFieldsEntry, manager string) map[string]bool {
	out := map[string]bool{}
	for _, e := range mf {
		if e.Manager != manager || e.Operation != metav1.ManagedFieldsOperationApply || e.FieldsV1 == nil {
			continue
		}
		var root map[string]json.RawMessage
		if json.Unmarshal(e.FieldsV1.Raw, &root) != nil {
			continue
		}
		var meta map[string]json.RawMessage
		if json.Unmarshal(root["f:metadata"], &meta) != nil {
			continue
		}
		var labels map[string]json.RawMessage
		if json.Unmarshal(meta["f:labels"], &labels) != nil {
			continue
		}
		for k := range labels {
			if strings.HasPrefix(k, "f:") {
				out[strings.TrimPrefix(k, "f:")] = true
			}
		}
	}
	return out
}
