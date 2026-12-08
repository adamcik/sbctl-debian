#!/usr/bin/env bash
# Package-level trust operations; none changes global dpkg/APT security policy.
# Commands: trust public-key fingerprint directory
#           sign artifacts new-output trust-directory
#           verify {offline|online} trust-directory package [provenance arguments]
#           install {offline|online} trust-directory [provenance policy] -- packages...
# offline means origin-signature only; online also requires verify-provenance.sh.
# Trust directories and provenance policy must come from a trusted administrator,
# not from the package download. See debian/PACKAGE-SECURITY.md for prerequisites.
set -euo pipefail

die() {
  printf '%s\n' "$1" >&2
  exit 1
}

# Provision exactly one fingerprint-checked public key without importing into the
# user's keyring. Existing policies are retained; removing revoked trust is an
# explicit administrator action. Requires GnuPG, not a private signing key.
provision_trust() (
  [[ $# -eq 3 ]] || die 'Usage: package.sh trust public-key fingerprint directory'
  public_key="$1"
  fingerprint="$2"
  directory="$3"
  [[ "$fingerprint" =~ ^[A-F0-9]{40}$ ]] || die 'Expected a full uppercase OpenPGP fingerprint'
  temporary_home="$(mktemp -d)"
  trap 'GNUPGHOME="$temporary_home" gpgconf --kill all; rm -r "$temporary_home"' EXIT

  actual_fingerprint="$(
    gpg --homedir "$temporary_home" --batch --with-colons --show-keys "$public_key" |
      awk -F: '
        $1 == "pub" { primary_keys++ }
        $1 == "fpr" && !fingerprint { fingerprint = $10 }
        END { if (primary_keys != 1) exit 1; print fingerprint }
      '
  )"
  [[ "$actual_fingerprint" == "$fingerprint" ]] || die 'Public-key fingerprint mismatch'

  # debsig selects policy directories by the origin signature's long key ID.
  key_id="${fingerprint: -16}"
  mkdir -p "$directory/policies/$key_id" "$directory/keyrings/$key_id"
  gpg --homedir "$temporary_home" --batch --import "$public_key"
  gpg --homedir "$temporary_home" --batch --export "$fingerprint" >"$directory/keyrings/$key_id/origin.pgp"
  cat >"$directory/policies/$key_id/origin.pol" <<EOF
<?xml version="1.0"?>
<!DOCTYPE Policy SYSTEM "https://www.debian.org/debsig/1.0/policy.dtd">
<Policy xmlns="https://www.debian.org/debsig/1.0/">
  <Origin Name="Package release authority" id="$key_id" Description="Pinned origin key"/>
  <Selection><Required Type="origin" File="origin.pgp" id="$key_id"/></Selection>
  <Verification><Required Type="origin" File="origin.pgp" id="$key_id"/></Verification>
</Policy>
EOF
)

# Requires debsig-verify; online also needs gh and a trusted repository, workflow,
# ref and commit, optionally followed by an offline attestation bundle/root.
# Verification never falls back from provenance to signature-only checks.
verify_package() (
  [[ $# -ge 3 ]] || die 'Usage: package.sh verify {offline|online} trust-directory package [repository workflow ref sha [bundle [trusted-root]]]'
  mode="$1"
  directory="$(realpath "$2")"
  package="$3"
  shift 3
  case "$mode" in
    offline) [[ $# -eq 0 ]] || die 'Offline mode accepts no provenance arguments' ;;
    online) [[ $# -ge 4 && $# -le 6 ]] || die 'Online mode requires provenance policy' ;;
    *) die 'Expected offline or online verification mode' ;;
  esac
  [[ -f "$package" && ! -L "$package" ]] || die 'Expected a regular package file, not a symlink'
  debsig-verify --policies-dir "$directory/policies" --keyrings-dir "$directory/keyrings" "$package"
  if [[ "$mode" == online ]]; then
    bash "$(dirname "$0")/verify-provenance.sh" "$package" "$@"
  fi
)

# The release workflow verifies provenance before invoking this command and
# imports the approved key into a temporary GNUPGHOME. Requires debsigs, GnuPG,
# binutils and jq. Never installs or executes package content. Partial output
# after failure is not releasable; a new directory excludes stale release files.
sign_packages() (
  [[ $# -eq 3 ]] || die 'Usage: package.sh sign artifacts new-output trust-directory'
  artifacts="$1"
  output="$2"
  directory="$3"
  : "${PACKAGE_SIGNING_FINGERPRINT:?Missing signing-key fingerprint}"
  : "${RELEASE_SOURCE_SHA:?Missing authorized source commit}"
  [[ "$PACKAGE_SIGNING_FINGERPRINT" =~ ^[A-F0-9]{40}$ ]] || die 'Expected a full uppercase signing-key fingerprint'
  [[ "$RELEASE_SOURCE_SHA" =~ ^[0-9a-f]{40}$ ]] || die 'Expected a full source commit SHA'
  gpg --batch --with-colons --list-secret-keys "$PACKAGE_SIGNING_FINGERPRINT" |
    awk -F: -v expected="$PACKAGE_SIGNING_FINGERPRINT" '
      $1 == "fpr" && $10 == expected { found = 1 }
      END { exit !found }
    '

  shopt -s nullglob
  packages=("$artifacts"/*.deb)
  binary_packages=("$artifacts"/sbctl-bin_*_amd64.deb)
  automation_packages=("$artifacts"/sbctl_*_all.deb)
  [[ ${#packages[@]} -eq 2 && ${#binary_packages[@]} -eq 1 && ${#automation_packages[@]} -eq 1 ]] ||
    die 'Expected exactly one sbctl all package and one sbctl-bin amd64 package'
  mkdir "$output"
  records="$output/package-digests.json"
  printf '[]\n' >"$records"

  for package in "${packages[@]}"; do
    [[ -f "$package" && ! -L "$package" ]] || die 'Expected regular package files, not symlinks'
    filename="$(basename "$package")"
    [[ "$filename" =~ ^[a-z0-9.+_~:-]+\.deb$ ]] || die 'Unexpected package filename'
    if ar t "$package" | grep -q '^_gpg'; then
      die 'Refusing already signed input'
    fi
    unsigned_digest="$(sha256sum "$package" | cut -d' ' -f1)"
    cp "$package" "$output/$filename"

    # --default-key can silently fall back to a different key; --local-user
    # makes an unavailable or unusable signing identity a hard failure.
    signing_options="--batch --pinentry-mode loopback --local-user ${PACKAGE_SIGNING_FINGERPRINT}!"
    debsigs --sign=origin --gpgopts="$signing_options" "$output/$filename"
    verify_package offline "$directory" "$output/$filename"
    signed_digest="$(sha256sum "$output/$filename" | cut -d' ' -f1)"
    jq --arg name "$filename" --arg unsigned "$unsigned_digest" --arg signed "$signed_digest" \
      '. + [{name: $name, unsignedSHA256: $unsigned, signedSHA256: $signed}]' \
      "$records" >"$output/next.json"
    mv "$output/next.json" "$records"
  done
  jq -n --arg source "$RELEASE_SOURCE_SHA" --arg key "$PACKAGE_SIGNING_FINGERPRINT" \
    --slurpfile packages "$records" \
    '{sourceCommit: $source, originFingerprint: $key, packages: $packages[0]}' >"$output/release-manifest.json"
  rm "$records"
  (cd "$output" && sha256sum -- *.deb release-manifest.json >SHA256SUMS)
)

# Run as root with trusted tooling/policy. Private staging makes verification
# and APT consume the same bytes. All packages verify before any installation;
# APT still authenticates distribution repositories used for dependencies.
install_packages() (
  [[ $# -ge 4 ]] || die 'Usage: package.sh install {offline|online} trust-directory [repository workflow ref sha] -- packages...'
  [[ "$EUID" -eq 0 ]] || die 'Run installation as root'
  mode="$1"
  directory="$(realpath "$2")"
  shift 2
  policy=()
  case "$mode" in
    online)
      [[ $# -ge 6 ]] || die 'Online installation requires provenance policy and packages'
      policy=("$1" "$2" "$3" "$4")
      shift 4
      ;;
    offline) ;;
    *) die 'Expected offline or online installation mode' ;;
  esac
  [[ "$1" == -- && $# -ge 2 ]] || die 'Expected -- followed by package paths'
  shift
  staging_directory="$(mktemp -d)"
  trap 'rm -r "$staging_directory"' EXIT
  packages=()
  for package in "$@"; do
    [[ -f "$package" && ! -L "$package" ]] || die 'Expected regular package files, not symlinks'
    destination="$staging_directory/$(basename "$package")"
    [[ ! -e "$destination" ]] || die 'Package basenames must be unique'
    cp -- "$package" "$destination"
    verify_package "$mode" "$directory" "$destination" "${policy[@]}"
    packages+=("$destination")
  done
  apt-get install -- "${packages[@]}"
)

command="${1:-}"
[[ $# -gt 0 ]] && shift
case "$command" in
  trust) provision_trust "$@" ;;
  verify) verify_package "$@" ;;
  sign) sign_packages "$@" ;;
  install) install_packages "$@" ;;
  *) die 'Usage: package.sh {trust|verify|sign|install} ...' ;;
esac
