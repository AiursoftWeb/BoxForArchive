# AnduinOS offline update publisher

One worker builds cumulative Resolute and Stonking bundles for AMD64 and ARM64
every 48 hours and publishes them to the dedicated R2 bucket. It has no HTTP endpoint or website dependency.
Each release group keeps three published batches; retired objects have a 24-hour
deletion grace. See the [publisher documentation](https://github.com/AiursoftWeb/anduinosofflinebundles/blob/master/docs/automation.md).

## First deployment

Prepare these directories under `/swarm-vol/anduinos-offline-bundles`:

- `data`: writable by UID/GID 10001, for schedules, archives and build evidence.
- `inputs`: read-only to the worker, containing the authenticated Ubuntu and
  AnduinOS public archive keyrings, original baseline metadata for each enabled group, and
  `keys/bundle-signing.gpg` (the binary public key exported from ESRP Sign).
- `config`: read-only to the worker, containing `automation.json`.

No private signing key volume exists on this host or inside the container. All OpenPGP
signing requests are sent over HTTPS to [Aiursoft ESRP Sign](https://esrp-sign.aiursoft.com)
using key `anduinos-offline-updates` (`fbf98d09-7062-486d-bbb0-19f4aae2c20e`), and
local signature verification uses `gpgv` against `/inputs/keys/bundle-signing.gpg`.

The baseline paths relative to `inputs` are `baselines/2.0.0.status` and
`baselines/2.0.0.os-release` for AMD64, and
`baselines/resolute-arm64/2.0.1.status` and `baselines/resolute-arm64/2.0.1.os-release` for ARM64. ARM64 first shipped in
2.0.1; do not substitute AMD64 metadata or a newer installation.

Stonking requires the original 2.1.0 installation metadata for each architecture:
`baselines/stonking-amd64/2.1.0.status` and `2.1.0.os-release` in that directory,
and the matching files under `baselines/stonking-arm64/`. Prepare these inputs
and qualify installation and reboot before applying the four-job configuration.
All four groups retain up to twelve visible archives. Adding a job makes its
first run due immediately without resetting another group's persisted schedule.

The public signing key is available at
<https://offline-update-packages.anduinos.com/sign-cert.gpg> and from ESRP Sign at
<https://esrp-sign.aiursoft.com/SigningKeys/PublicKey/fbf98d09-7062-486d-bbb0-19f4aae2c20e>.
Its SHA-256 is `a9722cf829803652c923a2fc5ecabc9212bab40b397d4698a31411ee9ce82ba6`,
and its OpenPGP fingerprint is `1F6F41153EF0641A3E99201B84400FEB79DEFDDC`.
The updater package checks the same SHA-256 when building. At startup, the worker
verifies that `/inputs/keys/bundle-signing.gpg` matches both `trusted_keyring_sha256`
and the public key returned by ESRP Sign for `signing.key_id`.

Set these four secrets in private `.env.prod` (never commit real values):

- `OFFLINE_BUNDLES_R2_ACCESS_KEY` and `OFFLINE_BUNDLES_R2_SECRET_KEY`: restricted to `anduinos-offline-updates`.
- `OFFLINE_BUNDLES_ESRPSIGN_API_KEY` and `OFFLINE_BUNDLES_ESRPSIGN_KEY_PASSPHRASE`: dedicated ESRP Sign API key and Argon2id key passphrase for `fbf98d09-7062-486d-bbb0-19f4aae2c20e`.

The endpoint, bucket, schedule and public key identity are reviewed in
[automation.json](automation.json). From the Box checkout, create the runtime
directory and copy the configuration before the first deployment:

```bash
sudo mkdir -p /swarm-vol/anduinos-offline-bundles/config
sudo cp stage4/stacks/offline-bundles/automation.json /swarm-vol/anduinos-offline-bundles/config/automation.json
```

Only this runtime directory is mounted read-only at `/config`; the container
never mounts the Box checkout. `deploy.sh` does not copy or manage this file.
When changing the configuration, repeat the copy and restart the worker to load it.

The image starts its default CLI command directly. Zero-private-key ESRP Sign
requires OfflineBundles 10.0.18 or later. Synchronize the published image and
prepare the baseline inputs before enabling the jobs. Keep credentials out of this file.

Before enabling the stack, use the published image to run `automate --once`
with the same settings, mounts and resource limits. Verify the uploaded bundle
and catalog, and measure disk, memory and build duration. `--once` respects the
persisted schedule: the long-running worker then waits until the next due run.
Do not publish test-signed archives or enable other release groups without their
real baselines and installation/reboot acceptance.

The image is pulled directly from PubHub, so no Puller synchronization is
needed. Deploy through the normal Box stage 4 flow with filter `offline-bundles`.
The stage 4 preamble also checks registry login; the filter only selects
business stacks. Shepherd updates the image normally.
A single replica, local state lock, stop-first updates and a 120-second stop grace
preserve pending work during restarts. The worker uses up to 1 CPU and 2 GiB RAM.

## Signing key lifecycle

The production OpenPGP private key is generated and stored exclusively inside
Aiursoft ESRP Sign (`fbf98d09-7062-486d-bbb0-19f4aae2c20e`), encrypted by
Argon2id + AES-256-GCM and server Data Protection. Private key material never
leaves ESRP Sign and is never written to this host. Only the exported binary
public key is distributed in `/inputs/keys/bundle-signing.gpg` and R2
`sign-cert.gpg`. A deliberate key rotation requires coordinated source review,
new updater trust and old-client compatibility planning. Never silently replace
`sign-cert.gpg`.

Stop only this stack when pausing publication. Preserve the data volume; a later
restart resumes the same schedule and unfinished archive.
