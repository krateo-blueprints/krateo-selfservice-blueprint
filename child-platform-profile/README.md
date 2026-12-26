# child-platform-profile

This chart creates one object, the `ChildPlatformProfile` named `default`: the settings that the selfservice chart reads.
The kind itself comes from the `child-platform-profile-crd` chart.

## The status shows "No signal"

Installed through core-provider, the composition of this chart shows `Ready=Unknown` with reason `ZeroEvidence`, which the
portal shows as a gray "No signal", and it stays so. That is expected: the chart creates only a settings object, and nothing
reports a state on it, so there is nothing to judge the composition by. `Synced=True` says that the release was applied.
Any other reason, or `Synced=False`, is something to look at.
