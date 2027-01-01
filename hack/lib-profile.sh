# Sourced by the checks that render chart/ with `helm template`. The chart reads its platform-wide settings from a
# ChildPlatformProfile (a lookup, empty without a cluster) and refuses to render without it, so a check renders a COPY of the chart
# with the profile stubbed (hack/profile-shim.sh).
#
#   profile_chart <dest> [helm template args for child-platform-profile ...]   chart/ copied to <dest>, profile stubbed
#   profile_value <path-in-profile-values>                                    one value of the default profile, e.g. childKrateo.installer.version
#
# Run from the repository root, with the CHART_VERSION placeholder stamped (CI does that).
profile_chart() {
  local dest="$1"; shift
  rm -rf "$dest"; cp -R chart "$dest"
  bash hack/profile-shim.sh "$dest" "$@"
}
# INSTALLER_VERSION=<version> in the environment stands in for childKrateo.installer.version, here and in the stubbed profile: the checks
# that read the pinned installer then judge a version that one platform gets through childKrateo.installer.platforms.
profile_value() {
  if [ "$1" = childKrateo.installer.version ] && [ -n "${INSTALLER_VERSION:-}" ]; then echo "$INSTALLER_VERSION"; return; fi
  python3 -I -c '
import sys, yaml
v = yaml.safe_load(open("child-platform-profile/values.yaml"))
for k in sys.argv[1].split("."):
    v = v[k]
print(v)' "$1"
}
