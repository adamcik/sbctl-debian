#!/usr/bin/env bash
# Build and sign a trixie APT repository from the two expected sbctl packages.
# Usage: build-apt-repository.sh artifacts-directory repository-directory
# Requires dpkg-dev, apt-utils, gzip, xz and GnuPG. The caller imports a signing
# key into GNUPGHOME and provides APT_GPG_KEY_ID (full signing fingerprint) and
# APT_GPG_PUBLIC_KEY (armored public key). The output includes both key formats.
# This constructs metadata, not package authorization: the release caller must
# verify package signatures/provenance first and use a fresh output directory.
# CI uses the same builder with a disposable key, never production credentials.
set -euo pipefail

[[ $# -eq 2 ]] || {
  echo 'Usage: build-apt-repository.sh artifacts-directory repository-directory' >&2
  exit 1
}
artifacts="$1"
repo="$2"
: "${APT_GPG_KEY_ID:?Missing signing key ID}"
: "${APT_GPG_PUBLIC_KEY:?Missing public key}"
[[ "$APT_GPG_KEY_ID" =~ ^[A-F0-9]{40}$ ]] || {
  echo 'APT_GPG_KEY_ID must be a full uppercase signing-key fingerprint.' >&2
  exit 1
}

shopt -s nullglob
packages=("$artifacts"/*.deb)
binary=("$artifacts"/sbctl-bin_*_amd64.deb)
automation=("$artifacts"/sbctl_*_all.deb)
[[ ${#packages[@]} -eq 2 && ${#binary[@]} -eq 1 && ${#automation[@]} -eq 1 ]] || {
  echo 'Expected exactly one sbctl all package and one sbctl-bin amd64 package.' >&2
  exit 1
}

mkdir -p "$repo/pool/main" "$repo/dists/trixie/main/binary-amd64"
cp "${packages[@]}" "$repo/pool/main/"
(cd "$repo" && dpkg-scanpackages --arch amd64 pool >dists/trixie/main/binary-amd64/Packages)
gzip -9c "$repo/dists/trixie/main/binary-amd64/Packages" >"$repo/dists/trixie/main/binary-amd64/Packages.gz"
xz -9c "$repo/dists/trixie/main/binary-amd64/Packages" >"$repo/dists/trixie/main/binary-amd64/Packages.xz"

apt-ftparchive \
  -o APT::FTPArchive::Release::Origin="Thomas Adamcik" \
  -o APT::FTPArchive::Release::Label="sbctl-debian" \
  -o APT::FTPArchive::Release::Suite="trixie" \
  -o APT::FTPArchive::Release::Codename="trixie" \
  -o APT::FTPArchive::Release::Architectures="amd64" \
  -o APT::FTPArchive::Release::Components="main" \
  -o APT::FTPArchive::Release::Description="sbctl Debian packages" \
  release "$repo/dists/trixie" >"$repo/dists/trixie/Release"

gpg --batch --yes --pinentry-mode loopback --local-user "${APT_GPG_KEY_ID}!" \
  --clearsign -o "$repo/dists/trixie/InRelease" "$repo/dists/trixie/Release"
gpg --batch --yes --pinentry-mode loopback --local-user "${APT_GPG_KEY_ID}!" \
  -abs -o "$repo/dists/trixie/Release.gpg" "$repo/dists/trixie/Release"
printf '%s' "$APT_GPG_PUBLIC_KEY" | gpg --batch --dearmor -o "$repo/sbctl-archive-keyring.gpg"
printf '%s\n' "$APT_GPG_PUBLIC_KEY" >"$repo/sbctl-archive-keyring.asc"
