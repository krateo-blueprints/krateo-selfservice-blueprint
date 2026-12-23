// Copied by tests/kind/delete-policy.sh into a checkout of authn (package config), where it runs next to authn's own guard tests and uses
// their helpers (userAs, namesLookup, exact). It is not part of authn and not compiled in this repository.
//
// It reads the session Secret that the trial reaper's teardown left behind (a file of the Secret as JSON: TRIAL_STRIPPED_SECRET) and asks authn's
// name guard what a person's next sign-in gets: the same identity is admitted although a RoleBinding names the person, another identity is
// refused as name_claimed, and, for contrast, with the Secret gone (what the old teardown did) the same person is refused as name_bound.
package config

import (
	"context"
	"encoding/json"
	"os"
	"testing"

	"github.com/krateo-platformops/authn/internal/helpers/kube/config/storage"
	"github.com/rs/zerolog"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	corev1 "k8s.io/api/core/v1"
)

func TestTrialReaperStrippedSecretReturn(t *testing.T) {
	path := os.Getenv("TRIAL_STRIPPED_SECRET")
	require.NotEmpty(t, path, "TRIAL_STRIPPED_SECRET names the Secret the teardown left behind; without it nothing is proven")
	raw, err := os.ReadFile(path)
	require.NoError(t, err, "the teardown left no session Secret: the person's claim is gone")
	var sec corev1.Secret
	require.NoError(t, json.Unmarshal(raw, &sec))

	ctx := context.Background()
	mine := userAs("alice", "https://idp.example", "sub-alice")
	other := userAs("alice", "https://idp.example", "sub-mallory")
	claim := storage.EncodeClaim(storage.StrategyOIDC, "https://idp.example", "sub-alice")

	require.Equal(t, claim, sec.Annotations[storage.ClaimAnnotation], "the claim is the one authn encodes for this identity, and the teardown left it alone")
	require.Equal(t, "alice", sec.Annotations[storage.UsernameAnnotation])
	require.NotEmpty(t, sec.Annotations[storage.CredentialStrippedAtAnnotation], "the credential-stripped-at marker authn itself writes")
	require.NotContains(t, sec.Data, storage.ClientCertLabel, "no certificate")
	require.NotContains(t, sec.Data, storage.ClientKeyLabel, "no key")

	t.Run("the same identity gets back in, a RoleBinding names the person", func(t *testing.T) {
		g := &nameGuard{lookup: &namesLookup{secrets: map[string]*corev1.Secret{sec.Name: &sec}, bound: true}, log: zerolog.Nop(), naming: exact}
		got, err := g.admit(ctx, storage.StrategyOIDC, mine)
		require.NoError(t, err)
		assert.Equal(t, claim, got)
	})
	t.Run("another identity with the same name is refused", func(t *testing.T) {
		g := &nameGuard{lookup: &namesLookup{secrets: map[string]*corev1.Secret{sec.Name: &sec}, bound: true}, log: zerolog.Nop(), naming: exact}
		_, err := g.admit(ctx, storage.StrategyOIDC, other)
		require.Error(t, err)
		assert.Equal(t, RefusalClaimed, RefusalOf(err))
	})
	t.Run("contrast, the old teardown: the Secret deleted, the binding stays, and the person's own sign-in is refused", func(t *testing.T) {
		g := &nameGuard{lookup: &namesLookup{secrets: map[string]*corev1.Secret{}, bound: true}, log: zerolog.Nop(), naming: exact}
		_, err := g.admit(ctx, storage.StrategyOIDC, mine)
		require.Error(t, err)
		assert.Equal(t, RefusalBound, RefusalOf(err))
	})
}
