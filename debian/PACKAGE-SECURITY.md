# Debian package release security

Production releases require the administrator setup below. Missing credentials,
trust configuration or verification evidence block release; no unsigned fallback
is provided. This implementation does not create production keys or change settings.

## Architecture

The distribution remains a signed APT repository on GitHub Pages. APT authenticates
repository downloads; embedded `debsigs` origin signatures additionally authenticate
copied packages and support offline verification. Neither replaces the other.

```text
reviewed trixie push -> ownership -> build/test (no production keys or OIDC)
  -> unsigned install/APT tests + security tests + SPDX inventory
  -> separate runner attests unsigned packages and SBOM using GitHub OIDC
  -> package-signing: verify provenance -> origin sign -> debsig verify
     -> attest final packages, SBOM, checksums and unsigned/signed digest mapping
  -> apt-signing: verify final provenance/origin -> sign APT repository
  -> key-free gate: verify repository provenance and complete file inventory
     -> verify package signatures -> install exact bytes through authenticated APT
  -> upload Pages artifact -> protected github-pages deployment
```

Only `adamcik/sbctl-debian` pushes to `refs/heads/trixie` may release. The reusable
signing workflow also checks its exact caller, `debian-apt-repo.yml`. The caller
explicitly maps only `PACKAGE_GPG_PRIVATE_KEY`; the protected environment supplies
its value. No policy inputs or broad secret inheritance are accepted. PRs,
dispatches, forks and alternate callers cannot sign.
Signing runners parse archives but never install them or execute their scripts.
Installation runs on disposable, key-free runners/containers. Artifacts are selected
from the current run; no cross-run inputs or build caches enter the signing path.

`verify-provenance.sh` enforces the artifact digest, repository, workflow, source
ref, source commit, signer commit, GitHub OIDC issuer and hosted runner identity.
The local reusable workflow's signer commit equals the source commit. Attestations
prove origin, not source safety or reproducibility; no SLSA level is claimed.

`release-manifest.json` binds unsigned/signed SHA-256 digests, source commit and
origin fingerprint. Pages publishes packages under `pool/main/`, and checksums,
the SPDX SBOM, public key and attestation bundles under `evidence/`. Copy evidence
beside the packages before checking `SHA256SUMS`. The SBOM describes unchanged
package content, not vulnerabilities or guaranteed complete dependency detection.
Unsigned artifacts are retained in Actions for 90 days; archive them separately
if long-term reconstruction is required.

Syft inventories the built packages, rather than only the Go source dependency
graph. SPDX 2.3 JSON is an interoperable output supported by GitHub attestations;
CycloneDX would also work. A Go-specific generator is narrower, while Trivy is
worth considering if vulnerability scanning is also required. No format or
scanner guarantees complete coverage; review the inventory from the first build.

## Administrator setup

1. Keep the branch/review/check requirements in `BUILDING.md`. Require review of
   signing/workflow changes and restrict bypasses, workflow editors and settings
   administrators. Preserve merge commits for upstream sync.
2. Protect **package-signing**, **apt-signing**, and **github-pages**. Select only
   the `trixie` branch, without environment reviewer gates: merging the reviewed PR
   authorizes automated signing and deployment. Configure Pages to use GitHub Actions.
   Environment protection is an external prerequisite, not enforced by YAML.
3. Put the dedicated ASCII-armored `PACKAGE_GPG_PRIVATE_KEY` **only** in
   **package-signing** environment secrets. It must be batch-usable without an
   interactive passphrase, with a signing-capable primary key. Never reuse the APT
   or a personal key. Do not place private keys in repository/organization secrets.
4. Manage repository variables through `nix-config/infra/github` Terraform:
   `PACKAGE_GPG_PUBLIC_KEY` (one armored public key) and
   `PACKAGE_SIGNING_FINGERPRINT` (full uppercase 40-character primary fingerprint).
   Restrict variable editors and avoid environment overrides. Independently
   distribute the same key/fingerprint through your trusted administrator channel.
5. Keep only `APT_GPG_PRIVATE_KEY` in **apt-signing** secrets. Terraform manages
   `APT_GPG_PUBLIC_KEY` and `APT_GPG_KEY_ID` as repository variables; the ID must be
   the full uppercase signing fingerprint, not a short ID. Provision the APT public
   key independently too. After the variables are applied and this workflow is
   merged, remove the former public-key/ID secrets from the environment.
6. Enable artifact attestations and the required plan for private repositories.
   Allow the pinned actions, job-scoped OIDC/attestation permissions, and ephemeral
   GitHub-hosted runners. Keep default tokens read-only, require maintainer MFA,
   and retain audit logs/attestations while consumers depend on them.

No compatible external OpenPGP signing service is configured. Environment secrets
are an **interim exportable-key solution**. Prefer a managed OpenPGP/HSM signer
with non-exportable keys and OIDC authorization scoped to repository, workflow, ref
and environment when available. Generic cosign signatures cannot replace debsig's
OpenPGP format. No custom cryptography or speculative service adapter is included.

## Consumer commands

Use trusted copies of `.github/scripts/debian/package.sh` and
`verify-provenance.sh`. Verification needs Bash, coreutils, GnuPG, `debsig-verify`,
and a current GitHub CLI for provenance. Signing/tests additionally need `debsigs`,
binutils and jq. Obtain the key **and fingerprint independently**, not solely from
the package's Pages site. Keep the generated trust directory administrator-owned:

```bash
bash .github/scripts/debian/package.sh trust \
  /trusted/origin.asc "$TRUSTED_FINGERPRINT" /trusted/sbctl-debsig
```

This writes an XML origin policy and OpenPGP keyring without changing global
dpkg/APT configuration. The installer privately stages and verifies **all** packages
before invoking APT; ordinary Debian/Ubuntu dependency authentication stays enabled.

For native `debsig-verify`, Pages provides `debsig/sbctl.pol` and `debsig/origin.pgp`.
Install verified copies under `/etc/debsig/policies/<long-key-id>/sbctl.pol` and
`/usr/share/debsig/keyrings/<long-key-id>/origin.pgp`. The release gate tests these
exact files with native verification. Removing `no-debsig` from dpkg configuration
enables system-wide checks, not sbctl-only checks; ordinary unsigned distribution
packages will then be rejected. Policy installation alone does not enable them.

Select the approved commit independently, not from an unverified manifest:

```bash
sudo --preserve-env=GH_TOKEN bash .github/scripts/debian/package.sh install online \
  /trusted/sbctl-debsig adamcik/sbctl-debian \
  adamcik/sbctl-debian/.github/workflows/debian-sign-packages.yml \
  refs/heads/trixie "$APPROVED_COMMIT" -- ./sbctl-bin_*.deb ./sbctl_*_all.deb
```

`verify offline trust-directory package.deb` checks only the embedded signature.
`install offline trust-directory -- packages...` likewise requires an explicit
signature-only policy decision. No online failure falls back to offline mode.
For offline provenance, obtain bundles and `gh attestation trusted-root` output on
a trusted connected system, then supply both to the provenance-required verifier:

```bash
bash .github/scripts/debian/package.sh verify online /trusted/sbctl-debsig package.deb \
  adamcik/sbctl-debian adamcik/sbctl-debian/.github/workflows/debian-sign-packages.yml \
  refs/heads/trixie "$APPROVED_COMMIT" provenance.sigstore.json /trusted/trusted-root.jsonl
```

Here `online` means provenance is mandatory; supplied bundles/roots permit offline
operation. Direct APT/dpkg calls do not enforce this custom policy. Administrators
requiring mandatory verification must restrict installation to the controlled
command; this repository does not configure host sudo or unattended-upgrade rules.

## Key lifecycle and recovery

Generate dedicated expiring signing keys with GnuPG on a trusted offline machine.
Record fingerprints through authenticated channels; keep encrypted backups and
revocation certificates under separate custody. Never put private material in Git,
logs, shell history, caches or artifacts. Signing imports into a private temporary
`GNUPGHOME`, kills the agent and removes it on exit; ephemeral runner disposal is
the final cleanup boundary after forced cancellation. Approved runner code and
administrators still have access to the interim exportable key.

For rotation, distribute the new public key/policy first, test it, then approve
the matching environment key/fingerprint and release a higher Debian revision.
Provisioning retains existing policies: replace the trust directory or remove old
policies explicitly to withdraw trust. Switching to signing subkeys needs a reviewed
signer-pin/policy change and tests; it is not automatic.

For suspected compromise, disable signing/deployment, cancel pending runs, preserve
logs/digests, and revoke credentials and the OpenPGP key. Distribute revocation and
remove affected policies through the trusted channel, including offline consumers.
Quarantine affected versions, investigate repository/workflow/runner access, and
rebuild reviewed source with a new identity and higher version. Restore a backup
identity only after ruling out compromise; never recover by disabling checks.

## Migration, reuse and validation

- Legacy unsigned packages remain development artifacts and are rejected. Rebuild
  reviewed source with a new Debian revision; do not blindly sign old downloads.
  Existing APT consumers remain compatible. Enroll mandatory-verification consumers
  into the controlled installer before enforcing package signatures.
- Pages is mutable, not an immutable archive. Concurrency serializes publication
  but does not prevent version overwrites or rollback. Enforce unique versions and
  approved minimum versions/commits operationally; use immutable storage if needed.
- The signing workflow and verifier are reusable seams. Another repository must
  review the fixed caller/package allowlist and trust settings. A future central
  workflow must be SHA-pinned with a separately pinned signer digest; it will no
  longer equal the caller commit. Do not add arbitrary signing command inputs.
- `bash .github/scripts/debian/test-security.sh` covers real signature rejection,
  digest mapping, verifier arguments, workflow permissions/dependencies and the
  actual inline authorization/inventory checks. It requires Python 3/PyYAML too.
  `test-security.sh live package commit` exercises real attestation identities and
  invalid/missing evidence before keys are used. Existing build/unit/container/APT
  tests remain enabled. Local fixtures cannot validate production environments or
  mint GitHub OIDC certificates: verify the first live run before relying on releases.
- Upstream-owned workflows retain their mirrored action versions; they are not
  dependencies of the downstream release pipeline. No live settings were changed.

References: [GitHub attestations](https://docs.github.com/en/actions/security-for-github-actions/using-artifact-attestations/using-artifact-attestations-to-establish-provenance-for-builds),
[gh verification policy](https://cli.github.com/manual/gh_attestation_verify),
[Debian debsigs](https://manpages.debian.org/trixie/debsigs/debsigs.1p.en.html),
[debsig-verify](https://manpages.debian.org/trixie/debsig-verify/debsig-verify.1.en.html),
and [Sigstore's trust model](https://docs.sigstore.dev/about/overview/).
