package runner

import (
	"context"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestEnvTypedIsTheBytesItWasGiven(t *testing.T) {
	d := "k: '$(X) {{ y }}'\n"
	b, found, err := EnvTyped{Doc: d}.Typed(context.Background(), "ns")
	require.NoError(t, err)
	require.True(t, found)
	require.Equal(t, d, string(b))
	_, found, _ = EnvTyped{}.Typed(context.Background(), "ns")
	require.False(t, found, "no bytes is typed-missing for a stamped run, never an empty document")
}
