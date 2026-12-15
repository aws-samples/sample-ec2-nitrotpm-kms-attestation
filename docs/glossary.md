# Glossary: releasing a secret only to attested code on EC2

> For readers who meet this sample for the first time. Terms are grouped by topic. Inside a group, each term can be understood from the terms above it.
> Each term has three columns: **What it is**, **What it does in this sample** and **Where to read more**. Names in the last column: README = [README.md](../README.md), Design = [design.md](design.md) (section titles are given), Test results = [test-results.md](test-results.md), Environment = [environment.md](environment.md).

## Start here

The goal of the sample: **a secret is released only to code that runs on an approved image and belongs to this application**.

- **The approved image** is shown by NitroTPM attestation. When the instance boots, the UKI (kernel + initrd + command line, where the command line holds the hash of the read-only root) is measured and recorded in PCR4. The AWS Nitro system signs these records.
- **Code that belongs to this application** is decided by the local agent `keyd`. The caller must be a process in the systemd unit `app-<app>.service`. In scheme A the code is in the image. In scheme B the code is signed by you, and the launcher in the image starts it only after it has checked the signature.
- **Whether to release the secret** is decided by AWS KMS. It checks the PCRs, the VPC, the instance role and the encryption context `app` together. If one of them is wrong, it refuses.

## Trusted computing basics

| Term | What it is | What it does in this sample | Where to read more |
|---|---|---|---|
| AWS Nitro system | The hardware and virtualization platform under EC2 | Signs the attestation document. It is the root of trust. | Design: Chain of trust |
| NitroTPM | A virtual TPM 2.0 implemented by the Nitro system | The instance uses it to produce a proof of which image it booted from | Environment: Instance types |
| Measure | Compute the hash of a program before it runs and record it | At boot the UKI is measured into PCR4 | Design: PCR semantics |
| PCR (Platform Configuration Register) | A TPM register that can only be extended, not overwritten | KMS judges the image by the PCR values | Design: PCR semantics |
| extend | The only way to write a PCR: new value = hash(old value + new measurement). Only a reboot resets it. | Case 6 uses it to simulate "changed while running" | Test results: End-to-end tests |
| Attestation | A verifiable statement to a third party of what the current PCR values are | `keyd` does it for every secret request | Design: Fetching one secret |
| Attestation document | A statement produced by NitroTPM and signed by Nitro. It holds the PCRs and an ephemeral public key. | Sent to KMS as the `Recipient` of Decrypt | Design: Fetching one secret |
| PCR0 | Measurement of the platform firmware | Recorded only. The same on the three instance families. | Test results: Instance type smoke test |
| PCR4 | Measurement of the UKI (in this sample it covers the whole read-only root) | The core condition of the approved list | Design: PCR semantics |
| PCR7 | Measurement of the Secure Boot configuration | Secure Boot is off, so it is the same everywhere and is not in the policy | Design: PCR semantics |
| PCR12 | Measurement of the command line and credentials passed in from outside the UKI | Must be all zeros | Design: Key policy of the release key |
| PCR13 | Measurement of sysext / extra images | Must be all zeros | Design: Key policy of the release key |
| UEFI | The modern firmware standard | NitroTPM requires UEFI boot | Environment: Instance types |
| Secure Boot | Run only boot programs signed by trusted keys | Off in this sample. It is the precondition of the PCR7 variant. | Design: PCR semantics |
| PK / KEK / db | The three levels of Secure Boot keys | Managing them yourself would make PCR7 useful for telling images apart (not tested) | Design: PCR semantics |

## Image (Attestable AMI)

| Term | What it is | What it does in this sample | Where to read more |
|---|---|---|---|
| Attestable AMI | An AMI whose PCR reference values can be computed offline: UKI + read-only root | The image of both schemes | Design: Architecture |
| KIWI | An open-source image build tool (`kiwi-ng`) | Builds the raw image on the build host | README |
| attestable-image-example | The official Amazon Linux 2023 example description for KIWI | The starting point of the image description of this sample | `image/common/appliance.kiwi` |
| UKI | Unified kernel image: kernel + initrd + command line packed into one EFI file | The object that PCR4 measures | Design: Chain of trust |
| systemd-stub | The boot stub inside a UKI | Decides what goes into PCR4 and what goes into PCR12 / PCR13 | Design: Key policy of the release key |
| dm-verity | Kernel verification of a read-only block device: the hashes of all blocks are combined into one root hash | The root hash is in the command line, so PCR4 covers it | Design: Chain of trust |
| verity salt | A random salt used when the dm-verity hash tree is computed | Different at every build, so PCR4 is different | Design: KIWI builds are not bit-reproducible |
| erofs | A read-only compressed file system | The format of the read-only root | - |
| overlay (in memory) | A writable layer in memory on top of the read-only root | Changes made while running are gone after a reboot | Design: Known limitations and extension directions |
| overlay `root/` | The file tree that the KIWI description copies into the image | The tamper tests compare the file hashes of this tree | Test results: Tamper tests |
| `pcr_measurements.json` | PCR4 / PCR7 / PCR12 computed by `nitro-tpm-pcr-compute` at build time | The source of the approved list | README |
| `SOURCE_DATE_EPOCH` | A timestamp fixed at build time | Fixes file times, but cannot fix the verity salt | Design: KIWI builds are not bit-reproducible |
| prod / lab | Two profiles of the same description. lab has an extra SSM agent. | prod goes into the production approved list. lab is only for tests. | Test results: Test environment |
| Variant | The name of a build in the state and output files, for example `prod2` or `tamper` | Can carry a committed patch (`VARIANT_PATCH`, files in `image/variants/`) | README |
| build-info | The file `/etc/<PREFIX>/build-info` baked into the image | Git commit and component hashes. The serial console evidence prints it. | README |
| Prod image of record | The AMI that is currently approved for production | The one whose PCR4 is in the approved list | Design: Component versions |

## AWS KMS and IAM

| Term | What it is | What it does in this sample | Where to read more |
|---|---|---|---|
| release key | A symmetric KMS key whose key policy has attestation conditions | One per scheme. It seals the application secrets and "releases" them only to an attested instance. Here "release" means handing out a secret, not shipping software. | Design: Key policy of the release key |
| release (of an application) | A new version of an application | Scheme B: `ci/sign-release.sh` packs and signs a release package; the launcher reads it from the `releases/` prefix of the S3 bucket. Scheme A: `infra/80-release-update.sh` rolls out a new image. Here "release" means shipping software. | Design: Release and rollback |
| sign key | An asymmetric KMS key (`ECC_NIST_P256`) | The CI signing key of scheme B | README |
| Recipient | A parameter of Decrypt: the attestation document (with a one-time public key) | KMS checks the PCRs with it and encrypts the result to the public key | Design: Fetching one secret |
| CiphertextForRecipient | The result that KMS encrypted to the one-time public key (CMS format) | Only the private key in the memory of `keyd` can open it | Design: Fetching one secret |
| Encryption context | Key-value pairs attached at encryption time that must be the same at decryption time | `app=<app name>`: scheme B cannot decrypt a ciphertext sealed for another app | Design: Key policy of the release key |
| `kms:RecipientAttestation:NitroTPMPCR<n>` | A key policy condition key: a PCR in the attestation document | The PCR4 / PCR12 / PCR13 conditions | Design: Key policy of the release key |
| Explicit Deny | A key policy statement with `Effect: Deny`. It wins over any Allow. | One per condition, with `Principal: *` | Design: Key policy of the release key |
| `aws:Ec2InstanceSourceVpc` | The VPC of the instance to which the role credentials were issued | Credentials that leave this VPC cannot Decrypt | Design: Key policy of the release key |
| `aws:PrincipalArn` | The ARN of the calling IAM role | Everything except the instance role is denied | Design: Key policy of the release key |
| ReEncrypt | Move a ciphertext to another key inside KMS | Denied without conditions, because it cannot carry attestation | Design: Key policy of the release key |
| Bootstrap policy | The temporary policy when a key is created: nobody can Decrypt | Replaced by the attestation policy once PCR4 is known | README |
| Waiting period | The 7 to 30 days after a KMS key is scheduled for deletion | Set to 7 days at cleanup. It can be canceled. | README |
| Instance role / instance profile | The IAM role that an EC2 instance gets through IMDS | prod: `<PREFIX>-<s>-role`. LAB: `-lab-role`. | Environment: Resources that the sample creates |

## EC2

| Term | What it is | What it does in this sample | Where to read more |
|---|---|---|---|
| IMDS / IMDSv2 | The instance metadata service. v2 requires a session token first. | The instance role credentials come from here. v2 is enforced. | Design: Architecture |
| Hop limit | The maximum number of IP hops of an IMDS response | 1: containers and forwarded traffic get nothing | Design: Architecture |
| Launch template | The launch configuration of an instance (AMI, role, volumes, metadata options) | One per variant. A release adds a new version. | README |
| Auto Scaling group (ASG) | A group that keeps a set number of instances | One per variant, with 1 instance | README |
| Instance refresh | The ASG replaces instances according to the new launch template | Not used by the current scripts: the lp ops policy does not allow `StartInstanceRefresh`. An instance is replaced by terminating it through the ASG (desired capacity unchanged) | Design: Release and rollback; [lp/policy/README.md](../lp/policy/README.md) |
| Pinned launch template version | An ASG that points to a launch template version **number**, not to `$Latest` / `$Default` | The ops policy allows creating and updating an ASG only with a number. With one instance this leaves about 70 seconds without service at a release | [lp/policy/README.md](../lp/policy/README.md) |
| Serial console output | `aws ec2 get-console-output --latest` | The only way to observe a prod instance | README |
| SSM (Systems Manager) | Run commands on an instance without opening a port | Used only on LAB instances and the build host | Test results: Limitations of the tests |
| `.metal` | Bare metal instance types | No NitroTPM, cannot be used | Environment: Instance types |

## Components of this sample

| Term | What it is | What it does in this sample | Where to read more |
|---|---|---|---|
| `keyd` | The local secret service (Python, root, CapEff 0) | Identifies the caller, attests, calls KMS Decrypt, returns the plaintext | Design: Architecture |
| `app-<app>.service` | The systemd unit of an application | The only name that `keyd` accepts | README |
| DynamicUser | systemd gives a unit a temporary unprivileged user | All applications run as this | README |
| cgroup v2 | Kernel process groups. systemd uses one group per unit. | `keyd` gets the unit name from `/proc/<pid>/cgroup` | Design: Architecture |
| `SO_PEERCRED` | The kernel interface to get the PID of the peer on a Unix socket | The starting point of caller identification | Design: Fetching one secret |
| Static configuration | `/etc/keyd/config.json`, baked into the image | The "unit -> app" mapping of scheme A | README |
| `secret_prefix` | A setting in the `keyd` configuration | The name in a request maps to the secret `<PREFIX>/<s>-<name>`, so a new secret needs no AMI rebuild. An invalid name gets `404 unknown-secret` without a call to AWS | Design: Least-privilege deployment (lp layer) |
| `<PREFIX>-launcher` | The release package launcher of scheme B (root, oneshot) | Verifies the signature, checks, unpacks, registers, starts | Design: Architecture |
| registry | `/run/keyd/registry.json` (root, mode 0600) | The "unit -> app" mapping of scheme B. Only the launcher writes it. | Design: Architecture |
| `systemd-run` / transient unit | Start a unit directly, without a unit file | The application unit of scheme B | README |
| drop-in | `<unit>.d/*.conf`, extra configuration for an existing unit | The start order of each scheme | Test results: Problems found during testing |
| Manifest | `{"app","created","exec","sha256","version"}` | The object that scheme B signs | Design: Architecture |
| `current.json` | `{"manifest": "releases/<app>/<app>-<version>.manifest.json"}` | Points to the current version and is **not signed** (E8) | Design: Threat model |
| `cosign sign-blob` | cosign signs any file | With `--tlog-upload=false`, nothing is uploaded to a transparency log | README |
| `cosign.pub` | The public key of the sign key | Baked into the scheme B image and covered by PCR4 | Design: Architecture |
| Data disk | The second EBS volume, `/var/lib/<PREFIX>` | dm-crypt plain mode with a random key and a new file system at every boot | Design: Architecture |
| IMDS guard | `<PREFIX>-imds-guard.service` + nftables | Every IMDS access by a non-root process is dropped | Design: Architecture |
| Boot evidence | The `<PREFIX>-EVIDENCE` lines that `<PREFIX>-evidence.service` writes to the serial console | Used to check PCRs, mounts, privileges and hashes | README |
| Build host | `<PREFIX>-builder` (`c7i.2xlarge`) | Runs KIWI and uploads the AMI | README |

## Least-privilege deployment (lp layer)

| Term | What it is | What it does in this sample | Where to read more |
|---|---|---|---|
| ops machine | The machine (Amazon Linux 2 in the tests) from which the operator runs the `lp/` scripts | It has only the ops role; it needs no Internet access by design | [lp/README-lp.md](../lp/README-lp.md) Part 2 |
| ops role / ops policies | The existing role of the ops machine and the managed policies `<PREFIX>-ops`, `-ops-2`, `-ops-3` (one policy split in three because of the 6144 character limit) | Everything the `lp/` scripts need, limited by name, tag and Region; no `kms:Decrypt`, no `GetSecretValue`, no `StartSession` | [lp/policy/README.md](../lp/policy/README.md) |
| Permissions boundary | The managed policy `<PREFIX>-boundary`, attached to no role; it caps the permissions of the roles that ops creates | Ops can create a role only with this boundary and cannot change or remove it | [lp/README-lp.md](../lp/README-lp.md) 1.2 |
| `apply-policies.sh` | The administrator script that renders, validates and attaches the policies | Run once; `remove-policies.sh` undoes it | [lp/README-lp.md](../lp/README-lp.md) 1.4, 1.5 |
| Tag condition | A policy condition on `aws:RequestTag/Project` or `aws:ResourceTag/Project` | Creating needs the tag `Project=<PREFIX>` in the request; changing or deleting needs the tag on the resource | [lp/policy/README.md](../lp/policy/README.md) |
| `lp/lp.env` | The one settings file of the lp flow | Account, Region, VPC, subnets, `SCHEME`, `ENABLE_SSM`, `APPS`; the administrator and the operator must use the same values | Environment |
| `SCHEME` | `a` (default) or `b` in `lp.env` | Chooses the scheme and the content of the policies | Design: Least-privilege deployment (lp layer) |
| `ENABLE_SSM` | `false` (default) or `true` in `lp.env` | `true` builds the lab image with the SSM agent; a session is root and is not visible in the PCRs | Security and hardening 2.1 |
| `lp/00-env-check.sh` | Read-only check of tools, configuration, permissions (with `iam:SimulatePrincipalPolicy`), quota and existing resources | Run before a deployment; the last line counts failures and warnings | [lp/README-lp.md](../lp/README-lp.md) 2.3 |
| `lp/10-deploy.sh` | The 15-step deployment script | Each step probes first and is SKIP, FIX, CREATE or RESUME; it can be run again and resumed | [lp/README-lp.md](../lp/README-lp.md) 2.5 |
| Build fingerprint | A hash of the build inputs and the settings that affect the image | When it changes, the deployment rebuilds the AMI and rotates PCR4 | [lp/README-lp.md](../lp/README-lp.md) 2.7 |
| seal | Encrypt a secret with the release key and the encryption context `app=<app>` and store the ciphertext in Secrets Manager | `lp/biz/seal.sh` (both schemes) | [onboarding-your-application.md](onboarding-your-application.md) |
| `lp/biz/release.sh` | Releases one application version in scheme B | Pack, sign, upload, switch `current.json`, roll out, check | [lp/README-lp.md](../lp/README-lp.md) 3.1 |
| `lp/biz/node-health.sh` | Read-only health check of an instance | `--console` reads the serial console evidence (prod); on a lab instance it runs as root | [node-health-check.md](node-health-check.md) |
| `retry_denied` | A helper in `infra/lib.sh` that retries an AccessDenied after a create call | Tag-based authorization takes a few seconds to apply; a really missing permission is reported after about 54 seconds | [lp/policy/README.md](../lp/policy/README.md) |
| `own apps` line | A line in the summary of `lp/10-deploy.sh` | State of each application in `APPS` except the demo applications, with a WARN and a fix when one does not run | [lp/README-lp.md](../lp/README-lp.md) 3.3 |
| `CONSOLE` | A key in `lp/apps/<app>/app.env` | `true` sends the output of the application to the serial console as well; default `false` (journal only) | [onboarding-your-application.md](onboarding-your-application.md) |

## Conventions in the documents

| Term | Meaning |
|---|---|
| [measured] / [public docs] / [inferred] | Observed in a test run / taken from public documentation / reasoning that was not tested |
| E1 to E11 | The numbers of the threat model (Design: Threat model) |
| Cases 1 to 13, P, L, 7A/7B, 8a/8b/8c, 9A/9B | Test case ids. They are in `tests/e2e.sh`, `tests/tamper.sh`, `tests/matrix.sh` and `infra/80-release-update.sh`. See Test results. |
| `<PREFIX>` | The prefix of resource names. The default is `nitrotpmec2`. |
| `123456789012` | The placeholder account ID used in the documents |
