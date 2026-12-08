#!/usr/bin/env bash
# Check that a commit range changes only downstream-owned packaging/automation.
# Usage: check-ownership.sh base-commit head-commit (run from repository root)
# Requires Git and HTTPS access to the immutable upstream release tag recorded
# in .github/debian-upstream-release. Fetches missing objects/tag refs locally.
# A validated upstream merge may change mirrored paths; surrounding downstream
# commits may not. Legacy script/workflow paths may be deleted, not recreated.
set -euo pipefail

die() {
  printf '%s\n' "$*" >&2
  exit 1
}

is_locally_owned() {
  case "$1" in
    debian/* | BUILDING.md | renovate.json | .github/workflows/debian-*.yml | .github/scripts/debian/* | .github/debian-upstream-release)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

require_local_only() {
  local from="$1" to="$2" path status
  local -a invalid=()

  while IFS=$'\t' read -r status path; do
    # Permit removal of the old downstream names, but not their recreation.
    if [[ "$status" == D ]]; then
      case "$path" in
        .github/workflows/sync-upstream.yml | .github/upstream-release | .github/scripts/check-downstream-ownership.sh | .github/scripts/sync-upstream-release.sh | .github/scripts/build-apt-repository.sh | .github/scripts/verify-debian-install.sh | .github/scripts/debian-*.sh)
          continue
          ;;
      esac
    fi
    is_locally_owned "$path" || invalid+=("$path")
  done < <(git diff --name-status --no-renames "$from" "$to")

  if ((${#invalid[@]})); then
    printf 'Downstream commits modified upstream-owned files:\n' >&2
    printf '  %s\n' "${invalid[@]}" >&2
    die 'Only debian/**, BUILDING.md, renovate.json, Debian workflows, and .github/scripts/debian/** are locally maintained.'
  fi
}

[[ $# -eq 2 ]] || die 'Usage: check-ownership.sh <base> <head>'
base="$1"
head="$2"

git cat-file -e "${base}^{commit}" || git fetch origin "$base"
git cat-file -e "${head}^{commit}"

[[ -f .github/debian-upstream-release ]] || die 'Missing .github/debian-upstream-release'
recorded_tag="$(awk -F= '$1 == "tag" { print $2 }' .github/debian-upstream-release)"
recorded_commit="$(awk -F= '$1 == "commit" { print $2 }' .github/debian-upstream-release)"
[[ -n "$recorded_tag" && -n "$recorded_commit" ]] || die 'Invalid .github/debian-upstream-release'
[[ "$recorded_tag" =~ ^v?[0-9]+([.][0-9]+){1,2}$ ]] ||
  die 'Invalid upstream release tag in .github/debian-upstream-release'

git fetch --no-tags https://github.com/Foxboron/sbctl.git \
  "refs/tags/${recorded_tag}:refs/tags/ownership-check/${recorded_tag}"
expected_commit="$(git rev-parse "refs/tags/ownership-check/${recorded_tag}^{commit}")"
[[ "$recorded_commit" == "$expected_commit" ]] ||
  die 'The recorded upstream release does not match its immutable upstream tag.'

mapfile -t merges < <(git rev-list --merges "${base}..${head}")
upstream_merge=''
for merge in "${merges[@]}"; do
  if [[ "$(git rev-parse "${merge}^2")" == "$recorded_commit" ]]; then
    [[ -z "$upstream_merge" ]] || die 'A sync update may contain only one upstream merge commit.'
    upstream_merge="$merge"
  fi
done

if [[ -z "$upstream_merge" ]]; then
  require_local_only "$base" "$head"
  exit 0
fi

merge="$upstream_merge"
parent_one="$(git rev-parse "${merge}^1")"
git merge-base --is-ancestor "$base" "$parent_one" ||
  die 'The first parent of the upstream merge must descend from the PR base.'

# Only the tagged merge may change upstream-owned files. Both first-parent
# setup and follow-up versioning commits remain within the local boundary.
require_local_only "$base" "$parent_one"
require_local_only "$merge" "$head"
