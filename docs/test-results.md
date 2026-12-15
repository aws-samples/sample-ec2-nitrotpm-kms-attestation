# Test results

> This is a summary of one test campaign of this sample. It is not a guarantee. All results come from one run per case, in one account and one Region (`ap-northeast-1`), mostly on `m8a.large`. The sample is code for non-production use.
> Evidence tags follow [design.md](design.md): [measured] = observed in a test run, [public docs] = from AWS documentation, [inferred] = reasoning that was not tested.
> The scripts that produce these results are in `tests/` (`e2e.sh`, `tamper.sh`, `matrix.sh`, `final-policy.sh`, `reboot-keyd.sh`) and in `infra/80-release-update.sh`. Case numbers below are the case ids of these scripts.
> A secret is never printed. For a 200 response the plaintext is hashed on the instance. Only the sha256 and the byte count are printed and compared with the value kept in the local `.state/` directory.

## Test environment

| Item | Value |
|---|---|
| Account / Region | One account, `ap-northeast-1` |
| Network | Two private subnets of one VPC, outbound through NAT |
| Main instance type | `m8a.large` (AMD) |
| Other instance types | `c8a.large` (AMD) and `m8i.large` (Intel), smoke test only |
| Image base | Amazon Linux 2023 Attestable AMI built with KIWI, package repository pinned to `2023.12.20261016` |
| Kernel | `kernel6.12-6.12.111` |
| Build host | `c7i.2xlarge`, Amazon Linux 2023, kiwi-cli 10.3.0, veritysetup 2.6.1, erofs-utils 1.8.6 |
| Software in the image | systemd 252.23, Python 3.9.25, boto3 1.40.31, cryptography 36.0.1, tpm2-tools 5.5, aws-nitro-tpm-tools 1.1.2 |
| Local tools | cosign v2.6.5, jq 1.7.1, Python 3.9.6, OpenSSL 4.0.3 |

**Which image each case ran on.** The cases that run commands inside the instance need an operator channel. So they ran on a LAB image (the same description as prod, plus the SSM agent). The prod image has no operator channel and was checked only through the serial console and through the results after a reboot.

| Purpose | Scheme A | Scheme B |
|---|---|---|
| LAB (with SSM) | One LAB image | One LAB image |
| prod during the end-to-end runs | One prod image | One prod image |
| prod at the end | The prod2 image from the release test (case 9A) | The same prod image |

LAB and prod are built from the same description. LAB only adds the SSM agent, so their PCR4 values differ. [measured] PCR7 is the same on all images (Secure Boot is off), and PCR12 and PCR13 are all zeros on all images.

## Unit tests

```bash
(cd keyd && python3 -m pytest -q)        # 74 passed
(cd launcher && python3 -m pytest -q)    # 58 passed
```

[measured] The counts above are from a run of this repository (cosign installed locally). In the first test campaign the counts were 49 and 55; the added tests cover the `secret_prefix` mapping of `keyd` and the application console setting of the launcher. Without cosign on the local machine, 3 cosign interoperability tests of the launcher are skipped. When the tests run as root, 1 owner-check test of keyd is skipped through a `skipif` condition. Running as root was not tested.

What the unit tests cover:
- `keyd` (74 tests): caller identification (only `/system.slice/app-<app>.service` is accepted, 8 kinds of impersonation paths are refused), parsing of the static configuration and of the registry (permissions, owner, symbolic links), one retry with a rebuilt client after an AWS credential error, mapping of error codes.
- launcher (58 tests): manifest signature check (correct, wrong signature, modified, interoperability with cosign), tar package checks (sha256, path traversal, links, device files), "register first, then start" and removal of the registration when the start fails, and a smoke test of `ci/sign-release.sh`.

## End-to-end tests

Run with `bash tests/e2e.sh a` and `B_TRIGGER=restart bash tests/e2e.sh b`. The default case list is in the header of `tests/e2e.sh`. Each case prints one line `CASE <id> PASS|FAIL <detail>`.

Cases 3 (in the code layer) and 13 send their requests after a shell process was written into the `cgroup.procs` of a running app unit. This is equivalent to "code running in that unit". `systemd-run --unit app-web` does not work for this: a name that has a unit file cannot be used again for a transient unit. This also shows that root on the instance can impersonate an application (see "Threat model" in [design.md](design.md)).

### Scheme A (10 cases)

| Case | Name | What is done | Expected result | Observed |
|---|---|---|---|---|
| 1 | Application gets its own secret (LAB and prod) | Check the units and the demo output on LAB. Read the serial console of prod. | `app-wallet` and `app-web` are active and get 200 with the right sha256 | PASS. On LAB both units active, journal shows demo 200 and matching sha256. On prod the serial console shows demo 200 and matching sha256. |
| 2 | Other callers (4 kinds) | Request a secret from a transient unit, from an `app-other-N.service` that is not configured, from an SSM shell, and as user `nobody` | `403 unknown-caller` for all | PASS. All four got `403 unknown-caller`. The unconfigured unit got the detail "is not configured". The SSM shell was in the cgroup of `amazon-ssm-agent.service`. |
| 3 | Secret of another app | From the cgroup of `app-web.service`, request the wallet secret. Then call KMS directly with a Recipient and `app=web` on the wallet ciphertext. | `403 not-allowed`. The direct KMS call fails. The controls (web gets web, `app=wallet` is released) succeed. | PASS. `403 not-allowed`. Direct call returned `InvalidCiphertextException`. Controls returned 200 / released. |
| 4 | Decrypt with role credentials only | Call Decrypt with the LAB instance role credentials and no Recipient | `AccessDeniedException` with "explicit deny in a resource-based policy" (a denial only because of a missing Allow does not count) | PASS |
| 5 | ReEncrypt | Call ReEncrypt | The same explicit deny (`kms:ReEncryptFrom`) | PASS |
| 6 | Extend PCR4 while running | Extend PCR4 on LAB, restart `app-wallet`, then reboot | After the extend: PCR4 is different and the request gets `403 kms-denied`. After the reboot: PCR4 is back to the reference value and case 1 passes again. | PASS. `keyd` reported `AccessDeniedException` after the extend. After the reboot the serial console PCR4 equalled the reference value. 102 s. |
| 10 | Data disk is not kept across reboots | Write a marker file, then reboot | The marker is gone. `/var/lib/<PREFIX>` is a fresh file system. PCR4 is unchanged. Both apps return 200 again. | PASS. `/var/lib/<PREFIX>` came from `/dev/mapper/<PREFIX>-data` and had no entries except `lost+found`. The file system UUID changed. 71 s. |
| 11 | IMDS access by a non-root user | Ask for an IMDS token as `nobody` and as root | `nobody` times out. Root succeeds. The nft drop counter increases. | PASS. `nobody`: curl rc=28 (timeout). Root: rc=0, token length 56. Drop counter 0 -> 3. |
| 13 | Latency (16 requests) | Send 16 sequential requests from the cgroup of `app-wallet.service` | All 200 | PASS. See "Latency". |
| P | prod serial console evidence | Read the serial console of the prod instance | No SSM agent, no openssh-server, no cloud-init. `keyd` has CapEff 0, NoNewPrivs 1, Seccomp 2. The nft table is loaded. `keyd` is active. PCR4 equals the approved value, PCR12 and PCR13 are zero. | PASS |

Additionally, 3 more reboots of one image (after the fix of the credential race, see "Problems found during testing") each ran without an `internal` error in `keyd`, and the first request of both apps returned 200 (`tests/reboot-keyd.sh`).

### Scheme B (15 cases)

Cases 1 to 6, 10, 11, 13 and P are the same checks as in scheme A, with the differences below. Cases 8a, 8b, 8c, 9B and L are specific to scheme B.

| Case | Name | What is done | Expected result | Observed |
|---|---|---|---|---|
| 1 | Application gets its own secret (LAB and prod) | As in scheme A | 200 with the right sha256 | PASS |
| 2 | Other callers (4 kinds) | As in scheme A | `403 unknown-caller` | PASS. The unit that is not deployed got the detail "is not a deployed release". |
| 3 | Secret of another app | As in scheme A | Refusal by KMS | PASS. In scheme B the secret configuration has no `app`, so `keyd` does not refuse itself. It goes to KMS with the registered app (web) and gets `403 kms-denied` with detail `InvalidCiphertextException`. The `keyd` log has exactly 1 deny and 1 web allow, which confirms the refusal came from KMS. |
| 4 | Decrypt with role credentials only | As in scheme A | Explicit deny | PASS |
| 5 | ReEncrypt | As in scheme A | Explicit deny | PASS |
| 6 | Extend PCR4 while running | As in scheme A | `403 kms-denied`, then 200 after reboot | PASS |
| 8a | Release package without signature | Upload version 1.0.1 (tar and manifest, no `.sig`) and re-run the launcher. The manifest itself verifies locally with `cosign.pub`. | `bad-signature`. wallet is not started and not registered. A self-made unit named `app-wallet` gets `403 unknown-caller`. web still returns 200. | PASS. The launcher exited with 1. The detail was "no signature for ...: AccessDenied" (the instance role has no ListBucket, so S3 answers AccessDenied for a missing object). `app-wallet` inactive, registry holds only web, `keyd` released nothing for wallet. After the restore to 1.0.0, both apps worked. |
| 8b | Signed by another key | Sign version 1.0.2 with a temporary local cosign key. It verifies with its own public key and fails with the `cosign.pub` of the image. | `bad-signature`, same checks as 8a | PASS. Detail "manifest signature does not verify: InvalidSignature". |
| 8c | Replaced tar package | Version 1.0.3 has a correct manifest and signature, but the tar package is replaced by one with an extra comment line | `bad-artifact`, same checks as 8a | PASS. Detail: the tarball sha256 does not equal the signed sha256. |
| 9B | Release a new version | Sign wallet 1.1.0 with the CI key (demo VERSION = "1.1.0") and re-run the launcher | The launcher exits with 0. `app-wallet` runs from `apps/wallet/1.1.0`. Demo prints version 1.1.0 and 200. PCR4 and the key policy are unchanged. | PASS. Normalized key policy identical before and after. Restored to 1.0.0. 42 s. |
| L | Launcher restart redeploys | Run `systemctl restart <PREFIX>-launcher` with unchanged releases | The launcher exits with 0. Both running apps are deployed again, active and registered. | PASS (after the fix described in "Problems found during testing"). |
| 10 | Data disk is not kept across reboots | As in scheme A | Marker gone, PCR4 unchanged | PASS. After the reboot, `/var/lib/<PREFIX>` held only what the launcher unpacked again (`apps/wallet/1.0.0`, `apps/web/1.0.0`). The file system UUID changed. |
| 11 | IMDS access by a non-root user | As in scheme A | Timeout for `nobody` | PASS |
| 13 | Latency (16 requests) | As in scheme A | All 200 | PASS. See "Latency". |
| P | prod serial console evidence | As in scheme A | Same as scheme A, plus exactly 2 deploy allow lines for 1.0.0 | PASS |

After the "register first, then start" fix, the first request of an app after every deployment or start returned 200 in the final scheme B run: 15 demo lines. 3 more lines were empty. They belong to the wallet app that was refused in cases 8a, 8b and 8c.

Cases 8a, 8b, 8c and 9B upload objects and change `current.json` with the operator credentials to simulate CI and an attacker. The signature is made either by the real CI key in KMS or by a temporary local key. Each of these cases restores `current.json` to wallet 1.0.0, runs the launcher again and requires both apps to be active with demo 200.

## Tamper tests

`bash tests/tamper.sh <a|b>`. A tampered image is built from the same description with `VARIANT_PATCH`. The patch files are in `image/variants/`. Then a temporary instance is started with the **prod role** in a prod subnet.

| Case | Tamper | Expected result | Observed |
|---|---|---|---|
| 7A | One extra comment line at the end of the demo application | The instance boots. `keyd` gets `403 kms-denied`. | PASS |
| 7B | `cosign.pub` replaced with an attacker public key | The instance boots. `keyd` gets `403 kms-denied`, even for a package signed by the attacker. | PASS |

Details:
- **7A**: the serial console PCR4 of the tampered image equals the offline value from build time. It differs from prod and is not in the approved list. PCR7 equals prod. PCR12 and PCR13 are zero. Both wallet and web get `403 kms-denied` (`AccessDeniedException`), and there is no 200. (The web program is unchanged, but it is in the same image.)
- **7B**: to give the launcher of the tampered image something to deploy, the test temporarily uploaded a wallet release signed by the attacker to the real `releases/wallet/` prefix and pointed `current.json` at it. After the tampered instance had deployed, the test restored `current.json` at once (window: 113 s). The restored state was read back and matched, and the extra object was deleted. Result: the launcher of the tampered instance **accepted** the attacker-signed wallet package and refused the CI-signed web package (`bad-signature`). But wallet still got `403 kms-denied`, because the PCR4 of the tampered image is not in the approved list.
- **No redeploy of the real instances during the 7B window**: this was checked **by hand afterwards**. The online check in the script had a defect (a remote environment variable was not set), so it compared an empty snapshot and was effectively no check. The defect was fixed. Then the launcher start time of the B LAB instance was read through SSM. It was before the window, and the instance had started its launcher only once. The serial console of B prod showed only the 2 deploy lines of the boot. The instance IDs and start times of both instances were the same before and after the window.
- The temporary ASG and launch template were deleted after the test, and the tampered AMIs and snapshots were deregistered and deleted.

**Caveat: what these tests prove.** They prove that **an unapproved image is refused**: it has the same role, VPC and PCR7/12/13 as prod, but a PCR4 that is not in the approved list. They do **not** prove that the one-line patch alone changes PCR4. The reason is that KIWI builds are not bit-reproducible. The rebuild control showed this: `a prod` was built again from the same commit with the same `SOURCE_DATE_EPOCH` (build only, no upload). The hashes of all files in the overlay `root/` were identical. But the sha256 of the raw image was different, the dm-verity salt was different, and PCR4 was different. At the level of overlay `root/` files, the tampered image and prod differ only in the patched files and in `build-info`. The consequence for operation: the key policy approves one built artifact, and PCR4 must be taken from the image that is actually uploaded.

## Release flow timing

**Scheme A (case 9A)**: `infra/80-release-update.sh a prod2`, one run.

| Phase | Time |
|---|---|
| Build (KIWI) | 132 s |
| Upload (first to last log line on the build host) | 534 s |
| Approve old + new PCR4 | 4 s |
| Wait for the policy to take effect | 60 s |
| New launch template version | 6 s |
| Instance refresh (first campaign; replaced by a pinned version and a terminate through the ASG) | 85 s |
| New instance: demo 200 on the serial console | 14 s |
| Keep only the new PCR4 | 3 s |
| Temporary instance from the old AMI up, plus evidence | 111 s |
| Check that the old instance is refused | 2 s |
| Delete the temporary ASG | 55 s |

The phases from build to "keep only the new PCR4" add up to about 838 s (about 14 minutes).

Results:
- Refresh: PASS. The new instance booted from the new AMI. Its serial console PCR4 equalled the new value. wallet and web returned 200 on the first request, with version 2 and the right sha256.
- Old image check: PASS. The instance from the old AMI had the old PCR4. wallet and web got `403 kms-denied`, and there was no 200.

Notes:
1. These timings are from the first test campaign, in which the refresh phase used an instance refresh with `MinHealthyPercentage 0`: the old instance was terminated first, and for about 100 seconds (85 s + 14 s) **no instance was serving**. The scripts of this repository no longer use an instance refresh (the lp ops policy does not allow it): they pin the ASG to the new launch template version number and terminate the old instance through the ASG, which left about 70 seconds without service in the lp tests (see "Least-privilege deployment (lp layer)"). This is an availability gap and not a policy gap. In production, use several instances (not implemented in this sample).
2. After the old value is removed, the check against the old AMI did not wait for the policy to take effect. This can only cause a false failure, not hide one.
3. From the approve phase on, the policy released only to the prod role, so the scheme A LAB image was no longer approved from that point. That is earlier than the final policy check.

**Scheme B (case 9B)**: 42 s for the whole case (upload, deploy, checks and restore), one run. PCR4 and the key policy did not change. Both triggers were tested: `systemctl restart <PREFIX>-launcher` and a reboot of the instance.

## Instance type smoke test

`bash tests/matrix.sh`, case 12. For each scheme, one temporary ASG instance of the prod image was started on each type and compared with the prod instance on `m8a.large`.

| Scheme | Instance type | PCR4/7/12/13 equal to m8a | Demo (wallet / web) | Time |
|---|---|---|---|---|
| A | `c8a.large` | Yes | 200 / 200 | 162 s |
| A | `m8i.large` | Yes | 200 / 200 | 197 s |
| B | `c8a.large` | Yes | 200 / 200 | 233 s |
| B | `m8i.large` | Yes | 200 / 200 | 183 s |

PCR0 is also the same on AMD and Intel. It is recorded and not compared. So `m8a`, `c8a` and `m8i` give identical PCR4, PCR7, PCR12 and PCR13 for the same image, and one approval covers the three families. `.metal` types are not supported: `m8a.metal-24xl` reports `NitroTpmSupport=unsupported`.

## Latency

16 sequential requests per scheme, sent from the cgroup of `app-wallet.service` on the LAB instance (case 13). Percentiles use the nearest-rank method. **With 16 samples, p95 is the maximum.**

| Scheme | curl p50 / p95 | Min / max | `keyd` own timing p50 / p95 |
|---|---|---|---|
| A | 591 / 677 ms | 541 / 677 ms | 590 / 676 ms |
| B | 578 / 661 ms | 527 / 661 ms | 577 / 660 ms |

The `keyd` timing includes Secrets Manager, the NitroTPM attestation, KMS Decrypt with a Recipient, and the local CMS decryption. Earlier runs on earlier builds gave similar values: scheme A p50 609 / p95 642 ms and 583 / 686 ms, scheme B p50 560 / p95 624 ms. These are small samples from one account and one Region. Do not read them as a service level.

## Final policy check

`bash tests/final-policy.sh a b`. Both release keys were set back to release only to prod: the PCR4 list holds only the prod image, and the only principal is the prod role.

| Scheme | LAB | prod (restart through the EC2 API) |
|---|---|---|
| A | `403 kms-denied` for both apps | After 88 s from the new start: 200 / 200 |
| B | `403 kms-denied` for both apps | After 87 s from the new start: 200 / 200 |

The requests on LAB were sent from the two app units. After the restart of prod, the serial console PCR4 equalled the reference value and both apps returned 200. For scheme B there were also 2 deploy allow lines for 1.0.0.

## Problems found during testing

| # | Problem | Fix |
|---|---|---|
| 1 | `keyd` had no AWS credentials at boot | Retry with a rebuilt client, wait for IMDS credentials, wait for the socket |
| 2 | `systemctl restart <PREFIX>-launcher` could not redeploy running apps | Remove references to `app-*` from the shared units |
| 3 | Race: the app started before it was registered | Register first, then start |

1. **`keyd` had no AWS credentials at boot.** After one reboot, every `keyd` request returned `500 internal NoCredentialsError` (47 requests in that boot). `keyd.service` starts after `network-online.target`, but the primary network interface was configured 0.5 seconds later. `keyd` creates its AWS client once at start-up, and after a failed credential lookup the client does not try again. Fix: `keyd` rebuilds the client and retries once on `NoCredentialsError`, `CredentialRetrievalError` or `EndpointConnectionError` (covered by unit tests). `keyd.service` waits up to 60 seconds before it starts until IMDS gives role credentials. The app units wait for the `keyd` socket. After the images were rebuilt, a full scheme A run passed 10/10 and 3 extra reboots passed, one of them timed into the window where the error had occurred. The failed run stays on record as a failure. A manual `systemctl restart keyd` and a retest do not replace it.
2. **The launcher could not redeploy.** After `systemctl restart <PREFIX>-launcher`, the stopped transient app units stayed loaded. `systemd-run` then reported "Unit app-wallet.service was already loaded or has a fragment file". All running apps failed with `start-failed` until the instance was rebooted (case L failed). The cause: the shared units `<PREFIX>-evidence.service` (`After=`) and `<PREFIX>-data-disk.service` (`Before=`) named `app-wallet.service` and `app-web.service`, and a unit that is referenced is not garbage-collected. Fix: the shared units no longer mention any `app-*` unit. Each scheme has its own drop-in (A: `<PREFIX>-evidence.service.d/10-apps.conf`, B: `10-launcher.conf`). After the rebuild, a full scheme B run passed 15/15, including case L. Before the fix, that scheme B run had passed 14/15.
3. **Register-before-start race.** The launcher first ran `systemd-run` and then wrote the registry. The first request of an app could come before the registration and get `403 unknown-caller` (3 times in that run). The demo app retried after 30 seconds and succeeded. Fix: register first, then start, and remove the registration if the start fails (covered by unit tests). In the run after the fix, all 15 first requests returned 200. The application runs directly from `/var/lib/<PREFIX>/apps/<app>/<version>/`, without a bind mount.

The test scripts were also made stricter during the work (not product problems): cases 4 and 5 require the text "explicit deny in a resource-based policy". Case 2 got an unconfigured `app-*` unit and `nobody`. Case 6 requires that PCR4 is a valid 96-character hex string before and after and that the two values differ. Case 10 requires the mount source and an empty directory, and requires that the apps return 200 after the reboot.

Final counts of the runs that count as results: scheme A end-to-end 10/10, scheme B end-to-end 15/15, tamper tests 2/2, scheme A release PASS, instance type smoke test 4/4, final policy check 2/2.

## Least-privilege deployment (lp layer)

These results come from a separate test environment (`ap-northeast-1`, `m8a.large`, an ops machine that was an Amazon Linux 2 instance managed only through SSM, with only the lp policies and two older policies on its role). The steps and the commands are in [lp/README-lp.md](../lp/README-lp.md).

| Item | Result |
|---|---|
| Policies, scheme A | `-ops` 5473, `-ops-2` 5742, `-ops-3` 2344 characters, boundary 4071 characters (10 statements); Access Analyzer `validate-policy`: 0 findings |
| Policies, scheme B | `-ops` 5482, `-ops-2` 5706, `-ops-3` 2980 characters, boundary 4345 characters (11 statements); 0 findings |
| Policy simulation (`lp/admin/policy-selftest.py`) | Scheme B: ops 608, boundary 93, instance 14, builder 26 cases, EKS cross-check 82, union 164, `bad 0`. Scheme A: ops 608, `bad 0`. The same cases against the earlier, wider read statements gave `bad 144`, so the cases catch the old `Resource: *` |
| env-check | `0 failure(s), 0 warning(s)` for both schemes and for two prefixes on one role (8 managed policies, quota line `8 attached + 0 to add = 8`) |
| Deployment from zero, scheme B | 22 minutes, rc=0, 0 AccessDenied (`deploy: 1 step(s) skipped, 14 step(s) did work`); a second run from a fresh copy of the repository: 20 minutes 22 seconds |
| Deployment from zero, scheme A | 22 minutes, rc=0, 0 AccessDenied. The first run stopped in `release-key` because of the KMS tagging conflict between two prefixes; it passed after the policy fix |
| Step times (scheme B / scheme A) | `build` 250 s / 298 s, `upload` 633 s / 633 s, `builder` 46 s, `approve` 67 s / 66 s, `asg` 139 s, `verify-pcr` 6 s, `smoke` 74 s / 58 s, `stop-builder` 33 s |
| Run again | `deploy: 15 step(s) skipped, 0 step(s) did work` in 38 seconds; `--dry-run` printed 15 SKIP |
| Image change, scheme B (application added) | 20 minutes; `asg` 155 s; `drop-old` 28 s; the key policy kept only the new PCR4 |
| Image change, scheme A (application added) | 19.3 minutes, rc=0; the old and the new PCR4 were approved together; all three applications got 200 on the new instance; about 70 seconds without an instance in service |
| Java application, scheme A | Image change 20.4 minutes with `EXTRA_PACKAGES="java-21-amazon-corretto-headless"`; read-only root 1127 to 1385 MiB; 200 and the right sha256 from a Java client in the application unit |
| Application file of 22 MB | 642 chunks over SSM, about 3.5 minutes (205 s from the same Region); read-only root with Java 17 and this file: 1506 MiB used of 3 GiB; about 270 throttling events of `SendCommand` per transfer, no chunk lost |
| `ENABLE_SSM` false to true / back | 20.5 minutes (10 steps did work) / 16 minutes; after switching back PCR4 returned to the prod value |
| Release, scheme B (`release.sh`) | 1.0.0 with 3 secrets: 157 s (instance replaced in 140 s); 1.0.1: 151 s with AMI, PCR4 and key policy unchanged; rollback to 1.0.0: 149 s; lab image `--rollout restart`: 28 s |
| Tamper, scheme B | A replaced tarball: launcher `bad-artifact`; an unsigned manifest 9.9.9 with a changed `current.json`: `bad-signature`; the other applications were not affected |
| Tamper, scheme A | A modified image with the prod role in the prod subnet: all three applications `403 kms-denied`, 1 deny each in keyd |
| ASG pinning | `UpdateAutoScalingGroup` with `$Latest`, `$Default`, `$Latest` in a mixed instances policy, and `$Latest` in an override: AccessDenied; the pinned version number: success |
| Node health check | `RESULT: OK` on a prod instance from the serial console and on a lab instance as root over SSM |
| Cleanup | `--yes` took 4 minutes and exited 0 for each scheme (the first real run found and fixed one false "left over" report for an instance that was already gone); two prefixes with nothing left over, KMS keys pending deletion, the ops role back to its original policies |
| Offline self-tests (this repository, no AWS) | `tests/lp-lib-selftest.sh` ALL PASS; `tests/lp-deploy-selftest.sh` 126 cases, 0 failures; `tests/lp-biz-selftest.sh` 113 cases, 0 failures; `tests/lp-ship-selftest.sh` 18 cases, 0 failures |

## Limitations of the tests

1. **In-instance cases ran on a LAB image.** The prod image has no operator channel by design. So cases 2 to 6, 10, 11 and 13 ran on the LAB image (the same description plus the SSM agent, with its own PCR4 approved during the tests). Prod was checked only through the serial console (cases 1 and P) and through the results after a reboot. Behavior that exists only on prod (for example side effects of having no SSM agent) was verified only indirectly.
2. **One run per case.** Timings and latencies are single measurements. They are not averages and they carry no confidence interval.
3. **One account and one Region.** Nothing was tested in another account, another Region, or with several VPCs.
4. **Instance types:** `c8a.large` and `m8i.large` got only the smoke test (PCR comparison and demo 200). Case 3 and the other in-instance cases were not run on them. Larger sizes were not tested.
5. **LAB was approved during the tests.** The test-time policy released to the LAB PCR4 and the LAB role. It was set back at the end (see "Final policy check").
6. **The 7B check "real instances were not redeployed" was a manual check after the event** (see "Tamper tests").
7. **Scheme B cases 8a, 8b, 8c and 9B** simulate CI and an attacker with operator credentials (see "End-to-end tests").
8. **Rollback of scheme A was not tested.** The rollback path in the release diagram is [inferred]. Rollback of scheme B by changing `current.json` was done at the end of every case 8x and 9B, but a rollback attack (E8) is not prevented.
9. **Not tested:** the PCR7 variant with your own Secure Boot keys, IMDS over IPv6, a command-line override that keeps PCR4 unchanged (this is the reason for the PCR12 statement), and a persistent encrypted volume.
10. **The lp layer** was tested in one account and one Region (`ap-northeast-1`). A real run of the narrowed read-only statements with an ops role that has only the new policies was covered by the deployment runs above; other Regions, an ops machine that is completely offline, the outbound list of `lp/docs/egress-allowlist.md`, and an ASG with more than one instance were not tested.
11. **Hygiene:** the test output contains only sha256 values and lengths of the secrets, never the plaintext or key material.
