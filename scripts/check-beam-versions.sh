#!/usr/bin/env bash
# Asserts the OTP/Elixir pair pinned in .github/workflows/ci.yml equals the
# pair the Dockerfile builds with.
#
# The Dockerfile's build-stage hexpm/elixir base tag is the single source of
# truth for the toolchain; ci.yml's ELIXIR_VERSION / OTP_VERSION mirror it.
# This script runs as the first CI step so a mismatch fails loudly instead of
# silently testing a different BEAM than the release ships (spec D8).
set -euo pipefail

root="$(git rev-parse --show-toplevel)"
dockerfile="$root/Dockerfile"
workflow="$root/.github/workflows/ci.yml"

# hexpm/elixir:<elixir>-erlang:<otp>-alpine:<alpine>
from_line="$(grep -E '^FROM hexpm/elixir:' "$dockerfile" | head -n1)"
if [ -z "$from_line" ]; then
  echo "error: no hexpm/elixir FROM line found in $dockerfile" >&2
  exit 1
fi
tag="${from_line#*hexpm/elixir:}"
tag="${tag%% *}"
docker_elixir="${tag%%-erlang-*}"
docker_otp="${tag#*-erlang-}"
docker_otp="${docker_otp%%-alpine-*}"

ci_elixir="$(grep -E "^  ELIXIR_VERSION:" "$workflow" | head -n1 | sed "s/^.*ELIXIR_VERSION:[[:space:]]*'\\([^']*\\)'.*/\\1/")"
ci_otp="$(grep -E "^  OTP_VERSION:" "$workflow" | head -n1 | sed "s/^.*OTP_VERSION:[[:space:]]*'\\([^']*\\)'.*/\\1/")"

status=0

if [ -z "$ci_elixir" ] || [ -z "$ci_otp" ]; then
  echo "error: could not read ELIXIR_VERSION/OTP_VERSION from $workflow" >&2
  exit 1
fi

if [ "$ci_elixir" != "$docker_elixir" ]; then
  echo "MISMATCH elixir: ci.yml pins $ci_elixir but the Dockerfile builds $docker_elixir" >&2
  status=1
fi

if [ "$ci_otp" != "$docker_otp" ]; then
  echo "MISMATCH otp: ci.yml pins $ci_otp but the Dockerfile builds $docker_otp" >&2
  status=1
fi

if [ "$status" -ne 0 ]; then
  echo >&2
  echo "CI would test a different BEAM than the release image ships." >&2
  echo "Fix: update ELIXIR_VERSION/OTP_VERSION in ci.yml to mirror the Dockerfile base tag." >&2
  exit 1
fi

echo "CI toolchain matches Dockerfile: elixir $docker_elixir / otp $docker_otp"
