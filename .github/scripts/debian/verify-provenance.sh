#!/usr/bin/env bash
# Verify an artifact's GitHub build provenance with the GitHub CLI.
# Usage: verify-provenance.sh artifact repository workflow source-ref source-sha
#        [bundle [trusted-root]]
# Repository/workflow/ref/commit are trusted caller policy, never artifact data.
# A bundle avoids GitHub lookup; a trusted root also permits offline verification.
# Returns nonzero for missing evidence, identity mismatch or verification failure.
set -euo pipefail

die() {
  printf '%s\n' "$1" >&2
  exit 1
}

[[ $# -ge 5 && $# -le 7 ]] ||
  die 'Usage: verify-provenance.sh artifact repository workflow source-ref source-sha [bundle [trusted-root]]'

artifact="$1"
repository="$2"
workflow="$3"
source_ref="$4"
source_commit="$5"

[[ -f "$artifact" && ! -L "$artifact" ]] || die 'Expected a regular artifact file, not a symlink'
[[ "$source_commit" =~ ^[0-9a-f]{40}$ ]] || die 'Expected a full source commit SHA'
[[ "$repository" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die 'Expected owner/repository'
[[ "$workflow" == "$repository/.github/workflows/"*.yml ]] || die 'Workflow must belong to the expected repository'
[[ "$source_ref" == refs/* ]] || die 'Expected a fully qualified source ref'

# Local reusable workflows are resolved from the caller's commit. Pin both
# digests so a workflow with the right name at another revision cannot attest it.
verification_args=(
  --repo "$repository"
  --signer-workflow "$workflow"
  --source-ref "$source_ref"
  --source-digest "$source_commit"
  --signer-digest "$source_commit"
  --deny-self-hosted-runners
  --cert-oidc-issuer https://token.actions.githubusercontent.com
  --predicate-type https://slsa.dev/provenance/v1
)

if [[ $# -ge 6 ]]; then
  [[ -s "$6" ]] || die 'Attestation bundle is missing or empty'
  verification_args+=(--bundle "$6")
fi
if [[ $# -eq 7 ]]; then
  [[ -s "$7" ]] || die 'Trusted root is missing or empty'
  verification_args+=(--custom-trusted-root "$7")
fi

gh attestation verify "$artifact" "${verification_args[@]}"
