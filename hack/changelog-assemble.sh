#!/usr/bin/env bash
# Moves changelog.d/*.md under a new version heading in CHANGELOG.md. See hack/changelog-assemble.py for the format and options.
set -euo pipefail
exec python3 -I "$(dirname "${BASH_SOURCE[0]}")/changelog-assemble.py" "$@"
