#!/usr/bin/env bash
# Test package signatures, verifier policy and workflow release gates.
# No arguments: disposable OpenPGP/package fixtures and workflow checks, using
# GnuPG, dpkg-deb, debsigs, debsig-verify, jq, binutils and Python 3/PyYAML.
# live package commit: real GitHub/Sigstore acceptance and rejection checks;
# requires an already attested build, gh, GH_TOKEN and network access.
# Neither mode installs packages or needs production keys/root. The fixture gh
# double checks policy arguments only; live mode supplies cryptographic coverage.
set -euo pipefail

scripts="$(cd "$(dirname "$0")" && pwd)"
package_tool="$scripts/package.sh"
scratch="$(mktemp -d)"
trap 'rm -r "$scratch"' EXIT

reject() {
  if "$@" >"$scratch/rejection.log" 2>&1; then
    cat "$scratch/rejection.log" >&2
    printf 'Unexpected success: %s\n' "$*" >&2
    exit 1
  fi
}

if [[ "${1:-}" == live ]]; then
  [[ $# -eq 3 ]] || {
    echo 'Usage: test-security.sh live package source-commit' >&2; exit 1
  }
  package="$2"
  source_commit="$3"
  verifier="$scripts/verify-provenance.sh"
  repository=adamcik/sbctl-debian
  workflow="$repository/.github/workflows/debian-apt-repo.yml"
  bash "$verifier" "$package" "$repository" "$workflow" refs/heads/trixie "$source_commit"
  reject bash "$verifier" "$package" "$repository" "$repository/.github/workflows/unauthorized.yml" refs/heads/trixie "$source_commit"
  reject bash "$verifier" "$package" "$repository" "$workflow" refs/heads/unauthorized "$source_commit"
  reject bash "$verifier" "$package" "$repository" "$workflow" refs/heads/trixie 0000000000000000000000000000000000000000
  reject bash "$verifier" "$package" unauthorized/repo unauthorized/repo/.github/workflows/debian-apt-repo.yml refs/heads/trixie "$source_commit"
  reject bash "$verifier" "$package" "$repository" "$workflow" refs/heads/trixie "$source_commit" "$scratch/missing.json"
  printf '{"invalid":"bundle"}\n' >"$scratch/invalid.json"
  reject bash "$verifier" "$package" "$repository" "$workflow" refs/heads/trixie "$source_commit" "$scratch/invalid.json"
  printf 'Live provenance acceptance and rejection tests passed\n'
  exit 0
fi
[[ $# -eq 0 ]] || {
  echo 'Usage: test-security.sh [live package source-commit]' >&2; exit 1
}

export GNUPGHOME="$scratch/gnupg"
mkdir -m 700 "$GNUPGHOME"
trap 'gpgconf --kill all; rm -r "$scratch"' EXIT

# Establish a pinned trust root independently of the packages being checked.
gpg --batch --pinentry-mode loopback --passphrase '' \
  --quick-generate-key 'CI origin <origin@example.invalid>' rsa2048 sign 1d
fingerprint="$(gpg --batch --with-colons --list-secret-keys | awk -F: '$1 == "fpr" {print $10; exit}')"
gpg --armor --export "$fingerprint" >"$scratch/public.asc"
bash "$package_tool" trust "$scratch/public.asc" "$fingerprint" "$scratch/trust"
reject bash "$package_tool" trust "$scratch/public.asc" 0000000000000000000000000000000000000000 "$scratch/wrong-trust"

# Native verification uses the same policy/keyring in Debian's default layout.
key_id="${fingerprint: -16}"
native_root="$scratch/native-root"
install -Dm644 "$scratch/trust/policies/$key_id/origin.pol" "$native_root/etc/debsig/policies/$key_id/sbctl.pol"
install -Dm644 "$scratch/trust/keyrings/$key_id/origin.pgp" "$native_root/usr/share/debsig/keyrings/$key_id/origin.pgp"

# The package pair follows the production shape but contains no executable app.
mkdir "$scratch/unsigned"
for name in sbctl sbctl-bin; do
  if [[ "$name" == sbctl ]]; then
    arch=all
  else
    arch=amd64
  fi
  mkdir -p "$scratch/$name/DEBIAN" "$scratch/$name/usr/share/$name"
  printf 'Package: %s\nVersion: 1.0-1\nArchitecture: %s\nMaintainer: CI <ci@example.invalid>\nDescription: security fixture\n' \
    "$name" "$arch" >"$scratch/$name/DEBIAN/control"
  printf 'payload\n' >"$scratch/$name/usr/share/$name/payload"
  # Signing must not run package-supplied code.
  printf '#!/bin/sh\nexit 99\n' >"$scratch/$name/DEBIAN/preinst"
  chmod 755 "$scratch/$name/DEBIAN/preinst"
  dpkg-deb --build --root-owner-group "$scratch/$name" "$scratch/unsigned/${name}_1.0-1_${arch}.deb"
done

# Successful signing must preserve a verifiable unsigned-to-signed digest map.
export PACKAGE_SIGNING_FINGERPRINT="$fingerprint"
export RELEASE_SOURCE_SHA=0123456789012345678901234567890123456789
bash "$package_tool" sign "$scratch/unsigned" "$scratch/signed" "$scratch/trust"
for package in "$scratch/signed"/*.deb; do
  bash "$package_tool" verify offline "$scratch/trust" "$package"
  debsig-verify --root "$native_root" "$package"
done
(cd "$scratch/signed" && sha256sum --strict --check SHA256SUMS)
jq -e --arg source "$RELEASE_SOURCE_SHA" --arg key "$fingerprint" \
  '.sourceCommit == $source
    and .originFingerprint == $key
    and (.packages | length == 2)
    and all(.packages[]; .unsignedSHA256 != .signedSHA256)' \
  "$scratch/signed/release-manifest.json"

reject bash "$package_tool" verify offline "$scratch/trust" "$scratch/unsigned/sbctl_1.0-1_all.deb"
reject debsig-verify --root "$native_root" "$scratch/unsigned/sbctl_1.0-1_all.deb"
reject debsig-verify --root "$scratch/missing-policy" "$scratch/signed/sbctl_1.0-1_all.deb"
reject bash "$package_tool" sign "$scratch/signed" "$scratch/resign" "$scratch/trust"

# Modify the signed payload rather than merely changing unrelated ar metadata.
cp "$scratch/signed/sbctl_1.0-1_all.deb" "$scratch/tampered.deb"
mkdir "$scratch/members"
(
  cd "$scratch/members"
  ar x "$scratch/tampered.deb"
  printf 'tampered\n' >>data.tar.xz
  ar r "$scratch/tampered.deb" data.tar.xz
)
reject bash "$package_tool" verify offline "$scratch/trust" "$scratch/tampered.deb"
reject debsig-verify --root "$native_root" "$scratch/tampered.deb"

gpg --batch --pinentry-mode loopback --passphrase '' \
  --quick-generate-key 'CI attacker <attacker@example.invalid>' rsa2048 sign 1d
attacker="$(gpg --batch --with-colons --list-secret-keys 'attacker@example.invalid' | awk -F: '$1 == "fpr" {print $10; exit}')"
cp "$scratch/unsigned/sbctl_1.0-1_all.deb" "$scratch/untrusted.deb"
debsigs --sign=origin --default-key "${attacker}!" "$scratch/untrusted.deb"
reject bash "$package_tool" verify offline "$scratch/trust" "$scratch/untrusted.deb"
reject debsig-verify --root "$native_root" "$scratch/untrusted.deb"
PACKAGE_SIGNING_FINGERPRINT=0000000000000000000000000000000000000000 \
  reject bash "$package_tool" sign "$scratch/unsigned" "$scratch/no-key" "$scratch/trust"

# Model gh's identity restrictions to ensure every trust constraint is passed.
mkdir "$scratch/bin"
cat >"$scratch/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1 $2" == 'attestation verify' && -f "$3" ]]
shift 3
expected_args=(
  --repo adamcik/sbctl-debian
  --signer-workflow adamcik/sbctl-debian/.github/workflows/debian-sign-packages.yml
  --source-ref refs/heads/trixie
  --source-digest 0123456789012345678901234567890123456789
  --signer-digest 0123456789012345678901234567890123456789
  --deny-self-hosted-runners
  --cert-oidc-issuer https://token.actions.githubusercontent.com
  --predicate-type https://slsa.dev/provenance/v1
)
[[ $# -eq ${#expected_args[@]} ]]
for expected_arg in "${expected_args[@]}"; do
  [[ "$1" == "$expected_arg" ]]
  shift
done
[[ "${ATTESTATION_AVAILABLE:-true}" == true ]]
EOF
chmod 755 "$scratch/bin/gh"
export PATH="$scratch/bin:$PATH"
policy=(
  adamcik/sbctl-debian
  adamcik/sbctl-debian/.github/workflows/debian-sign-packages.yml
  refs/heads/trixie
  "$RELEASE_SOURCE_SHA"
)
package="$scratch/signed/sbctl_1.0-1_all.deb"
bash "$package_tool" verify online "$scratch/trust" "$package" "${policy[@]}"
ATTESTATION_AVAILABLE=false reject bash "$package_tool" verify online "$scratch/trust" "$package" "${policy[@]}"
reject bash "$scripts/verify-provenance.sh" "$package" attacker/repo attacker/repo/.github/workflows/evil.yml refs/heads/trixie "$RELEASE_SOURCE_SHA"
reject bash "$scripts/verify-provenance.sh" "$package" adamcik/sbctl-debian adamcik/sbctl-debian/.github/workflows/evil.yml refs/heads/trixie "$RELEASE_SOURCE_SHA"
reject bash "$scripts/verify-provenance.sh" "$package" "${policy[@]}" "$scratch/missing-bundle"

# Exercise the actual inline workflow checks, not copies of their shell logic.
python3 - <<'PY'
import os
import pathlib
import re
import subprocess
import tempfile

import yaml

directory = pathlib.Path('.github/workflows')
workflow = yaml.safe_load((directory / 'debian-apt-repo.yml').read_text())
signer = yaml.safe_load((directory / 'debian-sign-packages.yml').read_text())
jobs = workflow['jobs']
signing_job = signer['jobs']['sign']
assert jobs['build']['permissions'] == jobs['verify']['permissions'] == {'contents': 'read'}
assert set(jobs['attest-build']['needs']) == {'build', 'verify'}
for job, dependency in [
    ('sign-packages', 'attest-build'), ('publish', 'sign-packages'),
    ('release-gate', 'publish'), ('deploy', 'release-gate'),
]:
    assert jobs[job]['needs'] == dependency, job
for name in ['attest-build', 'sign-packages', 'publish', 'deploy']:
    for restriction in [
        "github.repository == 'adamcik/sbctl-debian'",
        "github.event_name == 'push'", "github.ref == 'refs/heads/trixie'",
    ]:
        assert restriction in jobs[name]['if'], name
assert jobs['sign-packages']['uses'] == './.github/workflows/debian-sign-packages.yml'
assert jobs['sign-packages'].get('secrets') == {
    'PACKAGE_GPG_PRIVATE_KEY': '${{ secrets.PACKAGE_GPG_PRIVATE_KEY }}',
}, 'The caller must explicitly pass only the package-signing secret'
# PyYAML's YAML 1.1 resolver may interpret the Actions "on" key as True.
signer_trigger = signer.get('on', signer.get(True))
declared_secrets = signer_trigger['workflow_call'].get('secrets', {})
assert set(declared_secrets) == {'PACKAGE_GPG_PRIVATE_KEY'}
assert declared_secrets['PACKAGE_GPG_PRIVATE_KEY']['required'] is True
assert signer['permissions'] == {}
assert signing_job['environment'] == 'package-signing'
assert signing_job['if'] == jobs['sign-packages']['if']
assert signing_job['permissions'] == {'contents': 'read', 'attestations': 'write', 'id-token': 'write'}
assert jobs['publish']['environment']['name'] == 'apt-signing'
assert jobs['deploy']['environment']['name'] == 'github-pages'
for job, private_key in [(jobs['publish'], 'APT_GPG_PRIVATE_KEY'),
                         (signing_job, 'PACKAGE_GPG_PRIVATE_KEY')]:
    secret_values = {value for step in job['steps'] for value in step.get('env', {}).values()
                     if isinstance(value, str) and 'secrets.' in value}
    assert secret_values == {'${{ secrets.' + private_key + ' }}'}
for step in jobs['publish']['steps']:
    for name, value in step.get('env', {}).items():
        if name in {'APT_GPG_PUBLIC_KEY', 'APT_GPG_KEY_ID'}:
            assert value == '${{ vars.' + name + ' }}'
for job in [jobs['publish'], signing_job]:
    commands = '\n'.join(step.get('run', '') for step in job['steps'])
    assert 'docker run' not in commands and 'smoke-test.sh' not in commands
for name in ['build', 'verify', 'attest-build', 'release-gate', 'deploy']:
    assert 'secrets.' not in str(jobs[name])
assert jobs['release-gate']['permissions'] == {'contents': 'read'}
assert workflow['concurrency']['cancel-in-progress'] is False
for path in directory.glob('debian-*.yml'):
    for job in yaml.safe_load(path.read_text())['jobs'].values():
        assert not job.get('continue-on-error', False)
        for step in job.get('steps', []):
            assert not step.get('continue-on-error', False)
            action = step.get('uses', '')
            assert not action or re.fullmatch(r'[^@]+@[0-9a-f]{40}', action), action
            for script in re.findall(r'\.github/scripts/[A-Za-z0-9_./-]+\.sh', step.get('run', '')):
                assert pathlib.Path(script).is_file(), script

authorization = next(step['run'] for step in signing_job['steps'] if step.get('name') == 'Authorize caller')
context = {
    'GITHUB_REPOSITORY': 'adamcik/sbctl-debian', 'GITHUB_EVENT_NAME': 'push',
    'GITHUB_REF': 'refs/heads/trixie', 'GITHUB_SHA': '0123456789012345678901234567890123456789',
    'GITHUB_WORKFLOW_REF': 'adamcik/sbctl-debian/.github/workflows/debian-apt-repo.yml@refs/heads/trixie',
}

def authorized(overrides):
    result = subprocess.run(['bash', '-euo', 'pipefail', '-c', authorization],
                            env={**os.environ, **context, **overrides}, capture_output=True)
    return result.returncode == 0

assert authorized({})
for key, value in [
    ('GITHUB_EVENT_NAME', 'pull_request'), ('GITHUB_EVENT_NAME', 'workflow_dispatch'),
    ('GITHUB_REPOSITORY', 'attacker/repo'), ('GITHUB_REF', 'refs/heads/feature'),
    ('GITHUB_SHA', ''), ('GITHUB_WORKFLOW_REF', 'unauthorized/workflow'),
]:
    assert not authorized({key: value}), (key, value)

signing = next(step['run'] for step in signing_job['steps']
               if step.get('name') == 'Sign and independently verify packages')
missing_key = subprocess.run(['bash', '-euo', 'pipefail', '-c', signing],
                             env={**os.environ, 'PACKAGE_GPG_PRIVATE_KEY': ''}, capture_output=True)
assert missing_key.returncode != 0
assert b'Missing PACKAGE_GPG_PRIVATE_KEY' in missing_key.stderr

inventory = next(step['run'] for step in jobs['release-gate']['steps']
                 if step.get('name') == 'Verify complete repository inventory')
with tempfile.TemporaryDirectory() as scratch:
    root = pathlib.Path(scratch)
    repo = root / 'repo'
    repo.mkdir()
    package = repo / 'package.deb'
    package.write_text('original\n')
    with (repo / 'REPOSITORY-SHA256SUMS').open('w') as manifest:
        subprocess.run(['sha256sum', './package.deb'], cwd=repo, stdout=manifest, check=True)

    def matches():
        result = subprocess.run(['bash', '-euo', 'pipefail', '-c', inventory],
                                cwd=root, capture_output=True)
        return result.returncode == 0

    assert matches()
    extra = repo / 'unlisted.deb'
    extra.write_text('extra\n')
    assert not matches()
    extra.unlink()
    package.write_text('modified\n')
    assert not matches()
    package.unlink()
    assert not matches()
    package.symlink_to('/dev/null')
    assert not matches()
print('Package and workflow security tests passed')
PY
