# Design: releasing a secret only to attested code on EC2

> This is sample code for non-production use. It shows a pattern. It is not a hardened product.
> The document describes the whole repository: the core (image, `keyd`, launcher, KMS policies, `infra/` scripts) and the least-privilege deployment layer in `lp/` (see "Least-privilege deployment (lp layer)"). Resource names use the prefix `<PREFIX>`; the default is `nitrotpmec2`.
> Evidence tags: **[measured]** = observed in a test run, **[public docs]** = taken from AWS or upstream documentation, **[inferred]** = reasoning that was not tested.
> The measurements come from test runs in one account and one Region: `ap-northeast-1`, instance type `m8a.large`, plus smoke tests on `c8a.large` and `m8i.large`. See [test-results.md](test-results.md).
> Test case numbers (case 6, case 9A and so on) refer to `tests/e2e.sh`, `tests/tamper.sh` (case 7), `infra/80-release-update.sh` (case 9A), `tests/matrix.sh` (case 12) and `tests/final-policy.sh`. Terms are explained in [glossary.md](glossary.md). The diagrams are also in [diagrams-mermaid.md](diagrams-mermaid.md).
> This document relies only on public AWS documentation and on the measurements of this sample.

## Goals and non-goals

**Goal**: two runnable schemes on Amazon EC2 that release a secret only to code that has been attested, with code, documents and tests you can reproduce in your own account.

| Scheme | In one sentence | PCR4 at release time |
|---|---|---|
| A | The application is baked into the Attestable AMI. | Changes. You update the approved list (note 1). |
| B | The AMI holds only the OS, an agent and a verification public key. The application is delivered as a signed release package. | Does not change. CI only signs (note 2). |

Notes:
1. Scripted in `infra/80-release-update.sh`. [measured] case 9A.
2. [measured] case 9B: after a new version is released, PCR4 and the key policy are both unchanged.

Both schemes have the same application interface. An application calls `GET /v1/secrets/<name>` on the local Unix socket `/run/keyd/sock/keyd.sock`. A 200 response has the plaintext as its body. An error is JSON `{"reason","detail"}`. Any language that can talk to a Unix socket can call it (see the README).

**Who does what**:
- **AWS** decides which image an instance boots from. The Nitro system signs the NitroTPM attestation document, and AWS KMS checks the PCR values in it ([public docs] EC2 NitroTPM and Attestable AMI documentation).
- **You** run the build pipeline (who can build, which image is approved). In scheme B you also decide who can sign release packages. The security of the application code itself is yours too.

**Non-goals** (written down, not tested):
1. A persistent encrypted data volume (a LUKS volume protected by KMS attestation). Only an extension direction is given (see "Known limitations and extension directions").
2. Secure Boot with your own PK / KEK / db and a policy on PCR7. This was not tested here (see "PCR semantics").
3. Bit-for-bit reproducible builds (for example a Nix-based flow).
4. `.metal` instance types (they have no NitroTPM), multiple Regions, high availability and any production SLA.

## Architecture

### Parts common to both schemes

1. **Attestable AMI**: based on the official Amazon Linux 2023 attestable-image-example (KIWI). It uses a UKI (unified kernel image), an erofs read-only root protected by dm-verity, and an in-memory overlay. The prod image has no SSH, no SSM agent and no cloud-init ([measured] case P). Each scheme is built with two profiles: `prod` (no operator channel) and `lab` (the same description plus the SSM agent, used only for tests).
2. **Data disk**: a second EBS volume. At every boot it is set up with dm-crypt (plain mode) using a random key and formatted again with `mkfs.xfs`. It is mounted at `/var/lib/<PREFIX>`. Data written in an earlier boot is gone after a reboot ([measured] case 10).
3. **`keyd`**: the local secret service. It runs as root with CapEff 0, NoNewPrivs 1 and Seccomp 2 ([measured] case P), and is allowed to open only `/dev/tpmrm0`. The flow is in Figure 3.
4. **Caller identification**: `SO_PEERCRED` gives the PID, then `/proc/<pid>/cgroup` gives the unit. `keyd` accepts only a process whose cgroup v2 path is exactly `/system.slice/app-<app>.service`. Everything else gets `403 unknown-caller`: other services, `app-*` units that are not configured, an SSM shell, and processes of the `nobody` user ([measured] case 2, on an instance). User units, sub-cgroups and cgroup v1 paths are covered by the unit test `keyd/tests/test_identify.py` and were not tested on an instance. There is also a PID reuse check.
5. **KMS release key**: one per scheme. The key policy is explained statement by statement in "Key policy of the release key".
6. **IMDS** (instance metadata service): IMDSv2 with hop limit 1. nftables allows only uid 0 to reach `169.254.169.254`, so non-root processes cannot get the instance role credentials ([measured] case 11: `nobody` times out when it asks for a token, root works). [inferred] The application units use `DynamicUser`, so their uid is not 0 and their packets are dropped the same way. This was not tested separately inside an application unit.
7. **Boot evidence**: `<PREFIX>-evidence.service` writes the PCRs, mounts, device-mapper table, unit states, hashes of `keyd` and the application files, and the process privileges of `keyd` to the serial console. Read it with `aws ec2 get-console-output --latest`. The prod image has no operator channel, so this is the only way to observe it.
8. **Deployment shape**: one launch template and one Auto Scaling group (ASG) per image variant (min = desired = max = 1), in private subnets with NAT for outbound traffic.

### Scheme A: code in the AMI

- Image content: OS, `keyd`, the applications from `lp/apps/<app>/` (installed to `/opt/apps/<app>/`; the demo applications are `wallet` and `web`) and the `keyd` configuration. All of it is in the read-only root and is covered by PCR4. At build time `infra/20-build.sh` generates `app-<app>.service` from `image/a/app.service.tpl` and the `app.env` of each application.
- Each application runs as the systemd service `app-<app>.service` with `DynamicUser=yes` and no capabilities.
- In `keyd`, the source of `app` is a **static configuration** baked into the image: the table `units` (for example `app-wallet.service` to `wallet`, generated from `APPS`) and, for the demo applications, explicit `secrets: {wallet: {secret_id, app}}`; every other secret name is mapped by `secret_prefix` (see "Least-privilege deployment (lp layer)"). The app of the calling unit must equal the app of the secret. Otherwise the answer is `403 not-allowed` ([measured] case 3).

```mermaid
flowchart LR
  subgraph BUILD["Build and release (your side)"]
    kiwi["Build host, KIWI<br/>infra/20-build.sh"]
    pcr["pcr_measurements.json<br/>(PCR4 computed offline)"]
    approve["infra/70-release-key.sh<br/>writes PCR4 into the approved list"]
    seal["ci/seal-secret.sh<br/>KMS Encrypt, EC app=#lt;app#gt;"]
  end

  subgraph AWS["AWS managed services"]
    relkey["KMS release key (scheme A)<br/>key policy: PCR4 / PCR12 / PCR13 / VPC / role / app"]
    sm[("Secrets Manager<br/>ciphertext only")]
    asg["Auto Scaling group + launch template<br/>IMDSv2, hop limit 1"]
  end

  subgraph INST["EC2 instance (scheme A prod image)"]
    subgraph RO["Read-only root (dm-verity, covered by PCR4)"]
      app1["app-wallet.service<br/>DynamicUser"]
      app2["app-web.service<br/>DynamicUser"]
      keyd["keyd (root, CapEff 0)<br/>static config: unit -> app"]
      guard["#lt;PREFIX#gt;-imds-guard<br/>nftables: only uid 0 reaches IMDS"]
    end
    tpm["NitroTPM<br/>/dev/tpmrm0"]
    disk[("Data disk /var/lib/#lt;PREFIX#gt;<br/>random key at every boot, dm-crypt")]
  end

  kiwi --> pcr --> approve --> relkey
  seal --> relkey
  seal --> sm
  asg -->|launch| INST
  app1 -->|"UDS GET /v1/secrets/wallet"| keyd
  app2 -->|"UDS GET /v1/secrets/web"| keyd
  keyd -->|GetSecretValue| sm
  keyd -->|"attestation document + ephemeral public key"| tpm
  keyd -->|"Decrypt (Recipient, EC app)"| relkey
  app1 -.-> disk
```

Figure 1: Scheme A components. The "Build and release" box holds one-time build and approval steps. Everything in the "Read-only root" box of the instance is covered by PCR4. The "AWS managed services" box holds KMS, Secrets Manager and Auto Scaling.

### Scheme B: code delivered as a signed release package

- Image content: OS, `keyd`, `<PREFIX>-launcher`, the public key of your signing key at `/etc/<PREFIX>/cosign.pub`, and the list of apps to deploy (names only, `/etc/<PREFIX>/apps.json`).
- **Release objects** (S3 `releases/<app>/`):
  - `<app>-<version>.tar.gz`
  - `<app>-<version>.manifest.json`, with the content `{"app","created","exec","sha256","version"}`
  - `<app>-<version>.manifest.json.sig`, made by CI with `cosign sign-blob --tlog-upload=false` and a KMS asymmetric key of type `ECC_NIST_P256`
  - `current.json`, which points to the current manifest and is **not signed** (see E8 in "Threat model").
- **launcher** (root, oneshot, started after `keyd`; it can also be run again with `systemctl restart <PREFIX>-launcher`). For each app it does this:
  1. Fetch `current.json`, then the manifest and its signature.
  2. Verify the ECDSA P-256 signature offline with `cosign.pub`.
  3. Download the tar package and check its sha256.
  4. Unpack it to the data disk at `/var/lib/<PREFIX>/apps/<app>/<version>/`.
  5. **Register** the unit first (`/run/keyd/registry.json`, root, mode 0600), **then start** it (`systemd-run --unit app-<app>`, `DynamicUser=yes`, `keyd` socket mounted read-only). If the start fails, the registration is removed (see the note below).

  If any step fails, the launcher does not start the app, does not register it, and stops the old instance of that app. The reason goes to the serial console and the log ([measured] cases 8a, 8b, 8c). The sequence is in Figure 4.
- In `keyd`, the source of `app` is the **registry**, which only the launcher writes. The secret configuration is only `{name: secret_id}`. The `app` is the app registered for the calling unit, and KMS checks it again through the encryption context ([measured] case 3: when another app asks, KMS returns `InvalidCiphertextException`).

Note: the launcher order is "register, then start (remove the registration if the start fails)". The application runs directly from `/var/lib/<PREFIX>/apps/<app>/<version>/`, without a bind mount. The reason is a race. If the unit is started first and registered afterwards, the first request of the application can arrive before the registration and get `403 unknown-caller`. [measured] In one complete run before the fix, 3 first requests got `unknown-caller`. In the run after the fix, all 15 first requests got 200.

```mermaid
flowchart LR
  subgraph BUILD["Build and release (your side)"]
    kiwi["Build host, KIWI<br/>AMI holds only OS + keyd + launcher + cosign.pub"]
    approve["infra/70-release-key.sh<br/>writes PCR4 into the approved list (unchanged at release)"]
    signrel["ci/sign-release.sh<br/>tar.gz + manifest + cosign sign-blob"]
    seal["ci/seal-secret.sh"]
  end

  subgraph AWS["AWS managed services"]
    signkey["KMS sign key<br/>ECC_NIST_P256"]
    s3[("S3 releases/#lt;app#gt;/<br/>tar.gz, manifest, .sig, current.json")]
    relkey["KMS release key (scheme B)"]
    sm[("Secrets Manager<br/>ciphertext only")]
  end

  subgraph INST["EC2 instance (scheme B prod image)"]
    subgraph RO["Read-only root (dm-verity, covered by PCR4)"]
      launcher["#lt;PREFIX#gt;-launcher (root, oneshot)<br/>offline signature check + sha256"]
      pub["/etc/#lt;PREFIX#gt;/cosign.pub"]
      keyd["keyd (root, CapEff 0)<br/>registry mode"]
    end
    reg["/run/keyd/registry.json<br/>(root 0600, written only by the launcher)"]
    disk[("Data disk /var/lib/#lt;PREFIX#gt;/apps/#lt;app#gt;/#lt;version#gt;/")]
    app["app-#lt;app#gt;.service<br/>transient unit from systemd-run, DynamicUser"]
    tpm["NitroTPM"]
  end

  kiwi --> approve --> relkey
  signrel -->|kms:Sign| signkey
  signrel -->|"upload, current.json last"| s3
  seal --> relkey
  seal --> sm
  launcher -->|"fetch current.json / manifest / .sig / tar.gz"| s3
  launcher -->|"verify signature"| pub
  launcher -->|unpack| disk
  launcher -->|"1. register"| reg
  launcher -->|"2. start"| app
  app -->|"UDS GET /v1/secrets/#lt;app#gt;"| keyd
  keyd -->|read| reg
  keyd -->|GetSecretValue| sm
  keyd -->|attestation| tpm
  keyd -->|"Decrypt (Recipient, EC app = registered app)"| relkey
```

Figure 2: Scheme B components. Compared with Figure 1, the "Read-only root" box holds no application code. It holds `<PREFIX>-launcher` and `cosign.pub` instead. The application is delivered from S3 (in the "AWS managed services" box) and unpacked onto the data disk. `keyd` reads the registry.

### Fetching one secret (same for both schemes)

```mermaid
sequenceDiagram
  autonumber
  participant P as app-wallet.service
  participant K as keyd
  participant S as Secrets Manager
  participant T as NitroTPM
  participant M as KMS release key
  P->>K: GET /v1/secrets/wallet (Unix socket)
  K->>K: SO_PEERCRED -> PID -> /proc/PID/cgroup<br/>accept only 0::/system.slice/app-#lt;app#gt;.service
  K->>K: decide app (A: static config, B: registry)
  alt caller is not a configured or registered app unit, or the app does not match the secret (A)
    K-->>P: 403 unknown-caller / not-allowed
  end
  K->>S: GetSecretValue (#lt;PREFIX#gt;/#lt;s#gt;-wallet)
  S-->>K: ciphertext (encryption context app=wallet)
  K->>T: file lock + clean up stale handles -> attestation document (with ephemeral RSA public key)
  T-->>K: attestation document (signed by Nitro, includes PCRs)
  K->>M: Decrypt (Recipient = attestation document, EncryptionContext app=#lt;app#gt;)
  M->>M: key policy: role, VPC, PCR4 in the list, PCR12 / PCR13 = 0, app context present
  alt any condition fails
    M-->>K: AccessDeniedException or InvalidCiphertextException
    K-->>P: 403 kms-denied
  end
  M-->>K: CiphertextForRecipient (encrypted to the ephemeral public key)
  K->>K: local CMS decrypt (the ephemeral private key is written as a 0600 file to /dev/shm (tmpfs) for openssl and deleted right after use)
  K-->>P: 200, body = plaintext
```

Figure 3: Fetching one secret. The two `alt` branches are two gates. `keyd` refuses a wrong caller. KMS refuses a wrong image, role, VPC or app.

**Error codes**: `unknown-secret` 404, `unknown-caller` 403, `not-allowed` 403, `kms-denied` 403, `tpm-error` 500, `internal` 500. The `detail` of `kms-denied` keeps the original KMS error name (`AccessDeniedException` or `InvalidCiphertextException`).

**Tolerance for AWS credentials**: when `keyd` gets `NoCredentialsError`, `CredentialRetrievalError` or `EndpointConnectionError`, it rebuilds the AWS client and retries once. Before `keyd.service` starts, it waits up to 60 seconds until IMDS returns instance role credentials. Before an application unit starts, it waits up to 60 seconds until the `keyd` socket exists. This fixes a boot race that the tests found ([measured] after the fix, 3 reboots all returned 200). See "Problems found during testing" in [test-results.md](test-results.md).

### Scheme B deployment sequence

```mermaid
sequenceDiagram
  autonumber
  participant CI as CI (ci/sign-release.sh)
  participant SK as KMS sign key
  participant S3 as S3 releases/wallet/
  participant L as #lt;PREFIX#gt;-launcher
  participant R as registry.json
  participant U as app-wallet.service
  participant K as keyd
  CI->>CI: pack wallet-1.1.0.tar.gz, compute sha256, write manifest
  CI->>SK: cosign sign-blob (--tlog-upload=false)
  CI->>S3: upload tar.gz, manifest, .sig
  CI->>S3: last, set current.json -> wallet-1.1.0.manifest.json
  Note over L: trigger: instance boot, or systemctl restart #lt;PREFIX#gt;-launcher
  L->>S3: fetch current.json -> manifest -> .sig
  L->>L: verify ECDSA P-256 offline with the cosign.pub baked into the image
  alt no signature / wrong signature / invalid manifest
    L->>U: stop the old instance, remove it from the registry
    Note over L: deny bad-signature / bad-manifest
  end
  L->>S3: fetch tar.gz
  L->>L: check sha256 = value in the manifest, check member paths, unpack to /var/lib/#lt;PREFIX#gt;/apps/wallet/1.1.0/
  alt sha256 mismatch or invalid package content
    Note over L: deny bad-artifact (not started, not registered)
  end
  L->>R: register app-wallet.service -> wallet 1.1.0
  L->>U: systemd-run --unit app-wallet (DynamicUser, keyd socket mounted read-only)
  alt systemd-run fails
    L->>R: remove the registration (deny start-failed)
  end
  U->>K: GET /v1/secrets/wallet
  K->>R: look up unit -> app
  K-->>U: 200 (through the KMS flow of Figure 3)
```

Figure 4: Scheme B deployment sequence. The participants are CI (`ci/sign-release.sh`), the KMS sign key, S3, the launcher (`<PREFIX>-launcher`), the registry, the application unit and `keyd`. The three `alt` branches are the three kinds of refusal by the launcher.

### Scheme A deployment sequence

```mermaid
sequenceDiagram
  autonumber
  participant OPS as ops machine (lp/10-deploy.sh)
  participant B as build host
  participant K as KMS release key
  participant I as instance
  participant U as app-wallet.service
  participant KD as keyd
  OPS->>B: send lp/apps/#lt;app#gt;/ through SSM
  B->>B: build the UKI and the dm-verity read-only root (application and keyd configuration are inside)
  B-->>OPS: raw image + PCR4 computed offline
  OPS->>OPS: upload, register the AMI
  OPS->>K: key policy approves this PCR4
  Note over OPS,K: approve first, then start the instance
  OPS->>I: the ASG starts the instance from the pinned launch template version
  I->>I: verity checks the root, the TPM records PCR4
  alt the image was changed
    Note over I,K: PCR4 is not in the approved list, KMS refuses the later Decrypt
  end
  I->>KD: start keyd (static configuration)
  I->>U: start app-wallet.service
  U->>KD: GET /v1/secrets/wallet
  KD->>KD: cgroup identifies app-wallet to wallet
  KD-->>U: 200 (through the flow of Figure 3)
```

Figure 5: Scheme A deployment sequence. The participants are the ops machine (`lp/10-deploy.sh`), the build host, the KMS release key, the instance (started by the Auto Scaling group from the pinned launch template version), the application unit and `keyd`. Compared with Figure 4, the application code goes into the read-only root at build time, so PCR4 proves the code version directly and a release means a rebuilt AMI and a new approved PCR4 (Figure 6 and Figure 7). The instance has no launcher, no registry and no S3 download; the `app` of `keyd` comes from the static configuration baked into the image. The `alt` branch is the case of a modified image ([measured] all three applications got `403 kms-denied` on a modified image).

## Chain of trust

From the bottom up, each layer trusts only the conclusion of the layer below it:

1. The **Nitro system** signs the NitroTPM attestation document. KMS verifies this signature ([public docs] KMS Recipient and NitroTPM attestation documentation).
2. **PCR4** covers the UKI: the kernel, the initrd, the kernel command line, and the dm-verity root hash (`verityroot` in the command line). The root hash in turn covers every file in the read-only root, including `keyd`, its configuration, the scheme A application, and the scheme B launcher and `cosign.pub`. [inferred] This follows from how an Attestable AMI is built. [measured] An image with one changed file has a PCR4 that is not in the approved list, and KMS refuses it (case 7).
3. **PCR12 = 0 and PCR13 = 0**: nothing was added to the command line, and no credentials or sysext were loaded beyond the UKI (see "PCR semantics").
4. The **KMS key policy** releases only for "an approved PCR4, this VPC, the named instance role, and an `app` context" (see "Key policy of the release key").
5. **`keyd`** (covered by PCR4) identifies the caller by cgroup and decides `app`. KMS checks `app` again through the encryption context.
6. **Scheme B**: `cosign.pub` (covered by PCR4) decides which release packages may start. The content of a package is bound by the sha256 in the manifest.

So "this instance can get the wallet secret" breaks down like this: Nitro attests that the instance booted from an approved image. The `keyd` in that image hands the wallet secret only to `app-wallet.service`. The code running in `app-wallet.service` is code from the image (A) or code you signed (B).

## Threat model

The table has only the conclusions. The details and the evidence for each row are in the notes with the same number below the table.

| # | Attack | Result | Stopped by |
|---|---|---|---|
| E1 | Boot an AMI whose code, agent or public key was changed | KMS refuses | PCR4 |
| E2 | Extend a PCR while the instance runs | Refused at once. A reboot restores it. | The PCR value no longer matches |
| E3 | Another process on the same instance asks for the secret | `keyd` refuses | cgroup identification |
| E4 | App A asks for the secret of app B | Refused | Configuration + encryption context |
| E5 | Call KMS directly with the instance role credentials | KMS refuses with an explicit deny | Attestation + PCR conditions |
| E6 | Use ReEncrypt to get around attestation | KMS refuses with an explicit deny | DenyReEncrypt |
| E7 | Unsigned, wrongly signed or modified release package (B) | The launcher refuses to start it | Signature + sha256 |
| E8 | Roll back to an older, validly signed version (B) | **Not prevented** | Known limitation |
| E9 | Application reads IMDS to get role credentials | Packets are dropped | nftables |
| E10 | The ops role tries to give itself more permissions (lp layer) | Refused | Permissions boundary, explicit Deny on changing the boundary, pinned launch template version |
| E11 | Two applications use the same secret name | The second application cannot read it | Encryption context `app` (`kms-denied`); `lp/biz/seal.sh` stops |

**Notes**:

1. **E1**: [measured] case 7A (one extra comment line in the application) and 7B (`cosign.pub` replaced with an attacker public key). The tampered image was started with the prod role in the prod subnet. Its PCR7, PCR12 and PCR13 equal those of prod. Only PCR4 is not in the approved list, and `keyd` gets `403 kms-denied` (`AccessDeniedException`). In 7B, a release package signed by the attacker was accepted and started by the launcher of the tampered image, but it still could not get the secret (script: `tests/tamper.sh`). See "KIWI builds are not bit-reproducible": this proves that an unapproved image is refused. It does not prove that the one-line change alone changes PCR4.
2. **E2**: [measured] case 6: after PCR4 is extended, a request on the same instance gets `403 kms-denied` at once. After a reboot, PCR4 is back to the reference value and the request returns 200 (both schemes pass).
3. **E3**: [measured] case 2: another transient unit, an `app-other-N.service` that is not configured or not deployed, an SSM shell, and the `nobody` user all get `403 unknown-caller`. Note that root on the instance is outside the protection of this gate (see the trust assumptions below).
4. **E4**: Scheme A: `keyd` refuses by the static configuration (`403 not-allowed`). Scheme B: `keyd` goes to KMS with the app registered for the caller, and KMS refuses by the encryption context (`InvalidCiphertextException`). For both schemes, a direct call to KMS that bypasses `keyd` and sends `app=web` to decrypt the wallet ciphertext also fails ([measured] case 3).
5. **E5**: [measured] case 4: the instance role credentials call Decrypt without a Recipient and get `AccessDeniedException`. The error message says "with an explicit deny in a resource-based policy".
6. **E6**: [measured] case 5: ReEncrypt gets the same explicit deny (`kms:ReEncryptFrom`). ReEncrypt cannot carry an attestation document, so it is denied without conditions.
7. **E7**: [measured] cases 8a (no `.sig`), 8b (signed by another key) and 8c (correct manifest and signature, but the tar package is replaced). The launcher refuses with `bad-signature`, `bad-signature` and `bad-artifact`. The wallet app is not started and not registered. A self-made unit with the same name gets `403 unknown-caller` when it asks for the secret. The web app in the same deployment still returns 200.
8. **E8**: `current.json` is not signed. Someone with write access to S3 can point it at an **older but validly signed** version, and the launcher deploys it as usual. Extension direction: put a monotonically increasing version in the manifest, and let the launcher remember the lowest acceptable version for each app. This needs persistence, or the minimum version baked into the image or kept in a KMS-protected configuration. [inferred] Not implemented, not tested.
9. **E9**: [measured] case 11: the `nobody` user times out when it calls IMDS (curl rc=28), root works, and the nft drop counter goes from 0 to 3. The rule covers only IPv4 `169.254.169.254`. This sample does not enable the IMDS IPv6 endpoint. [inferred] Even if an application got the role credentials, it could only fetch ciphertext, because without TPM access it cannot produce a valid attestation document.

10. **E10**: see `lp/policy/README.md`. A role that ops creates must carry the boundary `<PREFIX>-boundary`; `PutRolePermissionsBoundary`, `DeleteRolePermissionsBoundary` and every change of the boundary policy are explicitly denied; an ASG can only be created or updated with a numbered launch template version, and `StartInstanceRefresh` is not granted. [measured] `UpdateAutoScalingGroup` with `$Latest`, `$Default` or `$Latest` in an override was refused (AccessDenied) with the ops role.
11. **E11**: a secret name maps to `<PREFIX>/<s>-<name>` and the ciphertext is bound to the `app` of its encryption, so another application gets `kms-denied` and nothing leaks; it is only unavailable to that application.

**Trust assumptions** (what KMS and `keyd` cannot control, so process and permissions must):

| Who / what | What it can do | Control in this sample |
|---|---|---|
| Root on the instance | Impersonate any app unit | The prod image has no shell and no SSM (note 1) |
| The build pipeline and build host | Build any image | Only recorded PCR4 values are approved |
| Holders of `kms:PutKeyPolicy` | Rewrite the approved list | The account root keeps `kms:*` (note 2) |
| The signer in scheme B | Sign any release package | `DenySignExceptSigner` |
| Write access to S3 in scheme B | Roll back (E8) | Not prevented |
| `iam:PassRole` + changing the launch template | Start another image with the prod role | An unapproved image cannot get the secret (note 3); in the lp layer the ASG is pinned to a checked version number |
| The ops role (lp layer) | Approve a new PCR4 with `PutKeyPolicy`, and so approve a backdoored image; in scheme B also sign and write the bucket | Narrow permissions and a boundary (`lp/policy/README.md`); separate duties, alarms and an SCP are left to you |
| Whoever can call `kms:Encrypt` on the release key | Create ciphertext (the key policy trusts the account root) | Not prevented; tighten it as described in [security-and-hardening.md](security-and-hardening.md) |

Notes:
1. Root can write its own process into the cgroup of an app unit (the file `cgroup.procs` in `app-<app>.service/` under `/sys/fs/cgroup/system.slice/`), and `keyd` then treats it as that app. The tests of cases 3 and 13 do exactly this to simulate application requests on the LAB image. So root on the instance is equivalent to the application. This is why the prod image has no SSH, no SSM agent, no cloud-init and no login path. One more leftover that only root can use: in scheme B, if an application exits after `systemd-run` returned 0, its registration stays in the registry until the next deployment. During that time root can impersonate it with a transient unit of the same name.
2. Alert on `PutKeyPolicy` with CloudTrail (see the README). In production, limit who can change the policy with a service control policy (SCP).
3. An instance started this way has a PCR4 that is not in the approved list, and KMS refuses it ([measured] case 7 used exactly the prod role). But someone who can change the launch template can make the prod service unavailable.

## Key policy of the release key (statement by statement)

The policy in force at the end of the tests. `infra/70-release-key.sh` reads the policy back with get-key-policy after the put and writes its output file only if they match.

| # | Sid | Effect |
|---|---|---|
| 1 | `Admin` | The account root keeps `kms:*`. |
| 2 | `AllowEncryptByKeyAdmin` | The operator can Encrypt. |
| 3 | `AllowAttestedDecryptByInstance` | The instance role can Decrypt, with attestation. |
| 4 | `DenyDecryptWithoutApprovedPCR4` | Deny if PCR4 is not in the list. |
| 5 | `DenyDecryptWithoutApprovedPCR12` | Deny if PCR12 is not all zeros. |
| 6 | `DenyDecryptWithoutApprovedPCR13` | Deny if PCR13 is not all zeros. |
| 7 | `DenyDecryptOutsideVpc` | Deny if the source VPC does not match. |
| 8 | `DenyDecryptWithoutAppContext` | Deny if there is no `app` context. |
| 9 | `DenyReEncryptFrom` | Deny, no condition. |
| 10 | `DenyReEncryptTo` | Deny, no condition. |
| 11 | `DenyDecryptExceptInstanceRole` | Deny for every principal except the instance role. |

**Statement by statement**:

1. `Admin`: if you do not keep it, you can lock the key ([public docs] KMS default key policy and lockout protection). Cost: an administrator who is allowed by IAM can change the policy (see the trust assumptions in "Threat model").
2. `AllowEncryptByKeyAdmin`: used to seal secrets (`ci/seal-secret.sh`). Encrypt needs no attestation. [inferred] In production you can deny `kms:Encrypt` for every principal except the sealing principal, so that nobody can seal a secret of their own choice and swap the ciphertext.
3. `AllowAttestedDecryptByInstance`: the principal is only the prod instance role. The conditions require `kms:RecipientAttestation:NitroTPMPCR4` to be in the list, `NitroTPMPCR12` and `NitroTPMPCR13` to be 96 zeros, and `aws:Ec2InstanceSourceVpc` to be this VPC. The Allow already has conditions. Statements 4 to 8 and 11 repeat them as explicit Deny statements, so that another Allow (for example someone adds `kms:Decrypt` to an IAM principal) cannot get around them.
4. `DenyDecryptWithoutApprovedPCR4`: `Principal: *` with `StringNotEqualsIgnoreCase`. [public docs] When the request has no attestation document, the condition key does not exist and the negated operator is true, so a Decrypt without Recipient is also denied ([measured] case 4). The list can have several values (they are ORed), which lets old and new PCR4 coexist at release time ([measured] case 9A).
5. `DenyDecryptWithoutApprovedPCR12`: PCR12 = 0 means there is no command line overridden through EFI load options and no credentials ([public docs] `systemd-stub(7)`: with Secure Boot off, it takes an overriding command line and measures it into PCR12, not PCR4). [inferred] Without this statement, one could boot an approved UKI with a different command line and the same PCR4. This was not tested, and it is the reason to keep the statement.
6. `DenyDecryptWithoutApprovedPCR13`: PCR13 = 0 means there is no sysext or extra image ([public docs] `systemd-stub(7)`). `nitro-tpm-pcr-compute` does not output PCR13, so the script accepts only the known all-zero constant. The serial console of the instances also showed all zeros ([measured] cases P and 12).
7. `DenyDecryptOutsideVpc`: [public docs] `aws:Ec2InstanceSourceVpc` is the VPC of the EC2 instance to which the role credentials were issued. It constrains where the credentials come from, not the network path of the request. It protects against credentials being taken out of this VPC and used elsewhere.
8. `DenyDecryptWithoutAppContext`: deny if there is no encryption context `app`, so that nobody can use a ciphertext without a context to get around the app check. The policy does not check the value of the context. The ciphertext binds it ([public docs] the encryption context is additional authenticated data, and KMS returns `InvalidCiphertextException` when it does not match; [measured] case 3).
9. `DenyReEncryptFrom`: ReEncrypt cannot carry an attestation document. Without this statement a ciphertext could be moved to a key that has no attestation condition ([measured] case 5).
10. `DenyReEncryptTo`: the same, to stop other ciphertexts from being moved in.
11. `DenyDecryptExceptInstanceRole`: `ArnNotEquals aws:PrincipalArn`. It explicitly denies Decrypt for every principal except the instance role, account administrators included.

**Policy during the tests and at the end**: during the tests the LAB role and the PCR4 of the LAB image were also in the list, because the in-instance cases can only run on the LAB image with SSM. At the end, both keys were set back to release only to prod: the list holds only the PCR4 of the prod image and the only principal is the prod role. After that, a LAB instance gets `403 kms-denied`, and a prod instance still returns 200 after a restart through the EC2 API ([measured] `tests/final-policy.sh`).

**Sign key** (scheme B): the account root has `kms:*`. The signing principal can `Sign`, `GetPublicKey` and `DescribeKey`. `DenySignExceptSigner` explicitly denies `kms:Sign` for every principal except the signer (`infra/policies/sign-key-policy.json.tpl`).

## PCR semantics

### The PCRs in this sample

| PCR | Content | Policy | Measured |
|---|---|---|---|
| 0 | Platform firmware | Not used | Same on all instance types (note 1) |
| 4 | UKI (including the verity root hash) | Approved list | Different at every build (note 2) |
| 7 | Secure Boot configuration | Not used | Same on all images (note 3) |
| 12 | Overridden command line, credentials | Must be all zeros | All zeros |
| 13 | sysext / extra images | Must be all zeros | All zeros |

Notes:
1. [measured] PCR0 is the same on m8a, c8a (AMD) and m8i (Intel). It is recorded and not compared.
2. [measured] The offline value from build time (`pcr_measurements.json`) equals the value measured on the instance serial console, bit for bit. Cases P, 6, 7, 9A and 12 all check this. For one image, PCR4, PCR7, PCR12 and PCR13 are identical on m8a, c8a and m8i, so one approval covers these three instance families.
3. [measured] Secure Boot is off, and PCR7 has the same value on every image. It does not tell images apart, so it is not in the policy.

### PCR7 variant (not tested)

[inferred] If you turn on Secure Boot and sign the UKI with your own PK / KEK / db, PCR7 reflects who signed the boot chain. The policy could then release by signer, and PCR7 would not change at release time (similar to scheme B, but for the whole image). This variant was **not tested** in this sample.

### KIWI builds are not bit-reproducible

[measured] The test rebuilt `a prod` once from the same commit and the same `SOURCE_DATE_EPOCH`. The hashes of all files under the overlay `root/` were identical (diff rc=0). But the sha256 of the raw image was different, the dm-verity salt and root hash were different, and so was PCR4. [inferred] The reason: the verity salt is random at every build, so the root hash differs, so the root hash in the command line differs, so PCR4 differs.

Consequences:
1. **The key policy approves one built artifact**, not the build description and not the commit.
2. PCR4 must come from the `pcr_measurements.json` of **the raw image you actually upload**. `infra/20-build.sh` records it in the state directory. You cannot rebuild from the same commit and compute it again.
3. Case 7 proves that an unapproved image (same role, VPC, and PCR7/12/13) is refused. It does **not** prove that the one-line patch alone changed PCR4. At the level of overlay `root/` files, the tampered image and the prod image differ only in the patched files and in `build-info`. Say "overlay root files", not "image files": the image also holds software packages and other content that is not in the overlay.

## Scheme A and scheme B compared

| Aspect | Scheme A | Scheme B |
|---|---|---|
| PCR4 covers the application code | Yes | No. It covers the verification public key (note 1). |
| Release | New AMI + policy change | Sign + change `current.json` |
| Release time ([measured]) | About 14 minutes (note 2) | About 40 seconds (note 3) |
| KMS policy change | At every release | None |
| Rollback | Add the old PCR4 back to the list | Change `current.json` |
| Rollback attack (E8) | Not applicable | Not prevented |
| Source of `app` | Static configuration | Registry written by the launcher |
| Extra trust | Build pipeline | Build pipeline + signer |
| Runtime dependencies | KMS, Secrets Manager | KMS, Secrets Manager, S3 |
| Where the application runs | Read-only root | Data disk (unpacked again at every boot) |

Notes:
1. The PCR4 of scheme B covers the launcher, `cosign.pub` and the app list. The application code is constrained by the signature and the sha256. Anything the signer can sign can start and get the secret of that app.
2. The phases of case 9A add up to about 838 s: build 132 s, upload 534 s, approve 4 s + wait 60 s, launch template 6 s, refresh 85 s, new instance to 200 14 s, drop the old value 3 s. This does not include the check against the old AMI. Single run.
3. Case 9B was triggered on the LAB image by `systemctl restart <PREFIX>-launcher`. The whole case (upload, deploy, checks and restore) took 42 s. Single run.

**How to choose**: if your application is released often, you want the KMS policy to stay the same, and your CI already has signing, choose scheme B. If you want "the image is everything", do not want one more signer and a dependency on S3, and can accept building an AMI for each release, choose scheme A. You can mix both: it is the same `keyd` and the same application interface.

## Release and rollback

### Scheme A ([measured] case 9A)

```mermaid
flowchart TD
  b["build: build the new AMI<br/>pcr_measurements.json gives the new PCR4<br/>(KIWI 132 s)"]
  u["upload: dd -> read back sha256 -> snapshot -> register AMI<br/>(534 s)"]
  a["approve: approved list = old PCR4 + new PCR4<br/>EXTRA_PCR4=#lt;old#gt; 70-release-key.sh (4 s)<br/>wait for the policy to take effect (60 s)"]
  r["refresh: new launch template version (6 s)<br/>pin the ASG to the new version number,<br/>terminate the old instance through the ASG<br/>new instance: demo 200 on the serial console"]
  d["drop: approved list keeps only the new PCR4 (3 s)<br/>the new image becomes the prod image"]
  o["oldcheck: start a temporary instance from the old AMI (111 s)<br/>old PCR4 -> 403 kms-denied (2 s)"]
  rb["Rollback: add the old PCR4 back to the list, wait 60 s,<br/>point the launch template to the old AMI, replace the instance again"]
  b --> u --> a --> r --> d --> o
  d -.->|"if a rollback is needed"| rb
```

Figure 6: Scheme A release flow. The solid arrows are the six phases of `infra/80-release-update.sh`, from "build" to "oldcheck". The dashed arrow points to the "Rollback" box ([inferred] not tested).

Notes:
1. The order must be **add the new value, wait for the policy to take effect, roll the instances, remove the old value**. Then at no moment is a running image missing from the list. The sample waits 60 seconds. A shorter wait was not tested.
2. Warning: with a single-instance ASG the old instance is terminated through the ASG first and then the new one starts, so for about 70 seconds **no instance is serving** [measured in the lp tests, see "Least-privilege deployment"; the first campaign, which used an instance refresh with `MinHealthyPercentage 0`, saw about 100 seconds]. This is an availability gap, not a policy gap. In production, use several instances (this sample does not implement it).
3. After the old value is removed, oldcheck starts an instance from the old AMI without waiting for the policy to take effect again. This can only make the check report a false failure (the old instance gets 200 while the old value is still valid). It cannot hide a problem. [measured] The old instance got `403 kms-denied`.
4. Result of case 9A: the new image (prod2, demo application version 2) went live and the old image was refused. From then on, prod2 is the scheme A prod image.

**Release and rollback in the lp layer (scheme A).** The manual phases above are done by `lp/10-deploy.sh` when the build inputs change (Figure 7). [measured] Adding an application under `lp/apps/` took 19.3 minutes.

```mermaid
flowchart TD
  s{"release or rollback?"}
  n["put the new version into lp/apps/#lt;app#gt;/<br/>(a new application is also added to APPS)"]
  sl["lp/biz/seal.sh when secrets change"]
  d["lp/10-deploy.sh finds that the build inputs changed"]
  bu["build + upload: build the new AMI, get the new PCR4"]
  ap["approve: the key policy approves<br/>new and old PCR4 together"]
  as["asg: new launch template version, the ASG is pinned to it,<br/>instances are replaced one by one"]
  vp["verify-pcr: the PCR of the new instance<br/>equals the build-time value"]
  dr["drop-old: only the new PCR4 stays,<br/>the old AMI is deregistered"]
  rb1["before drop-old: pin the ASG back to the previous<br/>launch template version, replace the instance"]
  rb2["after drop-old: put the old code back into lp/apps/<br/>and run the deployment again (new PCR4)"]
  sm["smoke: the applications on the new instance get their secrets"]
  s -->|release| n --> sl --> d --> bu --> ap --> as --> vp --> dr --> sm
  s -->|rollback| rb1 --> sm
  s -->|rollback| rb2 --> d
```


Figure 7: Scheme A release and rollback with `lp/10-deploy.sh`. A release rebuilds the AMI and changes the key policy: first old and new PCR4 are approved together, then the instances are replaced and the PCR of the new instance is checked, and only then the old value is removed. At no moment does a running image fail to be in the approved list. The rollback paths are [inferred] (not tested).

### Scheme B ([measured] case 9B)

A release is `ci/sign-release.sh <app> <new version> ...` (it writes `current.json` last) plus a trigger of the launcher (reboot the instance, or `systemctl restart <PREFIX>-launcher`). PCR4 and the key policy do not change. [measured] Both triggers were tested: restart and reboot. A rollback is a change of `current.json` back to the old manifest plus a trigger of the launcher. [measured] Every case 8x and 9B restores version 1.0.0 this way at its end.

**Release and rollback in the lp layer (scheme B).** `lp/biz/release.sh` does the steps above with one command (Figure 8).

```mermaid
flowchart TD
  s{"release or rollback?"}
  c1["check that the application is in the application list of the AMI<br/>(a new application must be added to APPS and deployed first)"]
  c2["pack locally, sign with KMS, verify the signature locally<br/>(a version number cannot be reused)"]
  c3["upload tar.gz, then .sig, then manifest"]
  r1["the manifest of the old version exists<br/>and its signature verifies"]
  cj["current.json points to this version"]
  se["--secret: seal into Secrets Manager"]
  ro["--rollout: refresh replaces the instances one by one (default),<br/>or restart restarts the launcher over SSM"]
  la["launcher: verify the signature, check the sha256,<br/>register, start the application"]
  ck["--check: version, running state,<br/>keyd has an allow for this application"]
  s -->|"release (--version)"| c1 --> c2 --> c3 --> cj
  s -->|"rollback (--rollback)"| r1 --> cj
  cj --> se --> ro --> la --> ck
```


Figure 8: Scheme B release and rollback with `lp/biz/release.sh`. A release does not touch the AMI or the key policy: PCR4 stays the same and the signature decides which version may run. A new version is verified locally before it is uploaded, and the manifest is uploaded last; a rollback only points `current.json` back to an already verified older version. [measured] Release 136 seconds (refresh), 28 seconds (restart, lab image), rollback 149 seconds. When `--check` fails, `current.json` already points to the new version; use `--rollback`.

Warning: when it deploys again and fetching an S3 object fails (`fetch-failed`, for example a temporary S3 error), the launcher stops the running old instance of that app. It does not keep the old version running. This is intentional fail-closed behavior: the launcher does not leave a registered process in a state that it has not verified. The price is that one S3 failure stops that app until the next successful deployment.

## Least-privilege deployment (lp layer)

The security mechanism of the sections above (Attestable AMI, `keyd`, launcher, key policy of the release key) is used unchanged. The `lp/` layer adds a way to deploy, a permission model and tools for the application owner around it. Scripts: `lp/00-env-check.sh`, `lp/10-deploy.sh`, `lp/90-cleanup.sh`, `lp/admin/`, `lp/biz/`. The step-by-step guide is [lp/README-lp.md](../lp/README-lp.md); every policy statement is explained in [lp/policy/README.md](../lp/policy/README.md). All results below come from one test environment (`ap-northeast-1`, `m8a.large`, an ops machine that was an Amazon Linux 2 instance managed only through SSM, with only the lp policies and two older policies on its role).

### Who does what

| Identity | What it does | Permissions |
|---|---|---|
| Administrator (one time) | `lp/admin/apply-policies.sh <ops-role-name>`: renders the policies, checks them with Access Analyzer, creates them and attaches them to the ops role; `lp/admin/remove-policies.sh` undoes it | The administrator's own IAM permissions |
| Operator (ops machine) | Fills in `lp/lp.env`, runs `lp/00-env-check.sh` (read-only), `lp/10-deploy.sh` (the whole flow; it can be run again and resumed), and `lp/90-cleanup.sh` when the deployment is no longer needed | The three managed policies `<PREFIX>-ops`, `<PREFIX>-ops-2`, `<PREFIX>-ops-3` |
| Application owner | Scheme A (default): `lp/apps/<app>/` and a new run of the deployment; scheme B: `lp/biz/release.sh` releases with one command; both schemes: `lp/biz/seal.sh` seals secrets; `lp/biz/node-health.sh` checks health | The same as the ops machine |
| Roles that ops creates | Build host role, instance roles | Can be created only with the permissions boundary `<PREFIX>-boundary` |

### Switches in `lp/lp.env`

| Variable | Default | Effect |
|---|---|---|
| `SCHEME` | `a` | Scheme A: the application is baked into the AMI (`lp/apps/<app>/`), a release is a rebuilt AMI and a PCR4 rotation, and no S3 bucket is used. `b`: scheme B (the AMI has only the OS, keyd and the launcher; the application is a signed package from your own S3 bucket). It also decides the content of the policies: the ops policy and the boundary of scheme A have no S3 statements, no signing key alias and no scheme B instance role statements |
| `ENABLE_SSM` | `false` | `false`: prod image without the SSM agent; `true`: lab image with SSM, for troubleshooting and `--rollout restart` |
| `APPS` | `wallet web` | Scheme A: `lp/apps/<app>/`; scheme B: the application list that is written into the AMI (the launcher deploys only applications in the list) |

There is also the optional `EXTRA_PACKAGES` (empty by default): extra AL2023 packages for the image (for example `java-17-amazon-corretto-headless` for a Java application), written into `<packages type="image">` of the KIWI description; it is part of the build fingerprint.

When any of them, or any build input, changes, `lp/10-deploy.sh` rebuilds the AMI and goes through "approve new and old PCR4 together, replace the instance, verify the PCR of the new instance, remove the old value and the old AMI".

### Permission model in short

- **All resources** are named `<PREFIX>-...` and tagged `Project=<PREFIX>`. Creating needs this tag in the request; changing or deleting needs the resource to carry this tag. So the ops role cannot touch other resources (including `nitrotpmpoc-*` of the EKS sample on the same role).
- **IAM:** ops can create only roles that carry the boundary `<PREFIX>-boundary`, can pass only `<PREFIX>-*` roles to EC2, can attach only `AmazonSSMManagedInstanceCore`, and cannot change the boundary itself.
- **Auto Scaling:** creating and updating an ASG must name the **version number** of the launch template (not `$Latest` / `$Default`), and launch configurations are refused; `StartInstanceRefresh` is not granted. Reason: Auto Scaling checks the launch template with the permissions of the caller only at create and update time, and later starts instances with a service-linked role. If the ASG followed `$Latest`, ops could first write a new version with any instance profile and then have the ASG replace the instance, which would bypass the `PassRole` limit.
- **KMS:** tagging a new key uses only Allow conditions (the request tag and the tag of the key must both be this prefix) and no per-prefix explicit Deny. An explicit Deny applies to all policies of a role, and two prefixes on one role refused each other's `CreateKey` [measured, fixed].
- **Rendered per scheme:** statements and resources that belong to one scheme carry markers in the templates, and `apply-policies.sh` renders only those of `SCHEME`.
- **Read permissions are narrowed by resource too:** KMS only keys of this prefix with the `Project` tag; IAM only fixed role names, policies and the ops role itself; Secrets Manager only `<PREFIX>/*`; only the List calls that AWS does not support at resource level stay `Resource: *`, limited to the Region of the deployment.
- Between the build host and the ops machine only SSM is used, no S3; the build host does not access GitHub. The build description travels in chunks over SSM (`infra/ssm-ship.sh`: 48 KB chunks, joined on the build host and checked by sha256), so application files of tens of MB do not exceed the request size of `SendCommand` [measured: 22 MB in about 3.5 minutes].

### Changes on the instance

- `keyd` supports a `secret_prefix`: the requested `<name>` maps to `<PREFIX>/<s>-<name>` in Secrets Manager, so a new secret needs no AMI rebuild; an invalid name is refused with 404 without calling AWS. When several applications need "the database password", name the secrets `<app>.<key>`.
- The application list of scheme B, `/etc/<PREFIX>/apps.json`, is in the read-only root and protected by PCR4: a new application needs an AMI rebuild (the deployment script does it), a new version does not.
- The boot evidence on the serial console has a count of keyd allow / deny per application, which `--check` and `node-health.sh --console` use when there is no SSM.
- The stdout / stderr of an application go only to the journal by default (`CONSOLE=true` in `app.env` sends them to the serial console too; the demo applications do). The boot evidence is printed again every 3 minutes by `<PREFIX>-evidence.timer` (the begin line has `seq=<n>`; it also lists, per application, the number of automatic restarts in this boot, the last keyd result and the reason of the last deny), and the scripts that read the evidence take the last complete block on the console. Reason: an application that crashed in a loop filled the roughly 64 KB that `get-console-output` keeps, and evidence that was printed only once was pushed out, so `verify-pcr` could not read it.

### Test results of the lp layer

| Item | Result |
|---|---|
| From zero, scheme B | 22 minutes, rc=0, 0 AccessDenied; a second full run from a fresh copy of the repository took 20 minutes 22 seconds |
| From zero, scheme A | 22 minutes, rc=0 |
| Run again | All steps SKIP |
| Release (refresh, replaces the instance) | 136 seconds, check passed |
| Release (restart, lab image) | 28 seconds |
| Rollback | 149 seconds |
| Tamper | Scheme B: a changed package and a forged signature are refused by the launcher; scheme A: KMS refuses a modified image |
| Sharing the ops role with the EKS sample | 8 managed policies attached together, env-check 0 failures, all cross-prefix write actions refused |
| Cleanup | Two prefixes with nothing left over (KMS keys pending deletion), the ops role back as before |

More numbers are in [test-results.md](test-results.md) and [lp/README-lp.md](../lp/README-lp.md).

### Known limitations of the lp layer

1. The ASG has one instance; at a release and at an image change about 70 seconds have no instance in service (the old instance is terminated first, then the new one starts).
2. Automatic SSM onboarding in an account can attach the SSM policy to the instance role; the deployment removes it again, so the second deployment shows FIX for this step, which is normal.
3. `--rollout restart` restarts the launcher on all instances first and then checks one by one.
4. "A version number cannot be reused" is guaranteed only by the script on the client; two people who release the same version number at the same time can collide.
5. The outbound list (`lp/docs/egress-allowlist.md`) is made from known dependencies and was not measured with DNS query logs.

## Known limitations and extension directions

1. **Root on the instance is the trust boundary** (see note 1 under the trust assumptions in "Threat model").
2. **E8 rollback** (see note 8 in "Threat model").
3. **The data disk is not measured within one boot.** The data disk is rebuilt with a new key at every boot, and the content of an earlier boot is not usable ([measured] case 10). But within one boot, root can change the content of the data disk (including the application code that scheme B unpacked), and the PCRs do not notice before the next reboot. Changes to the read-only root while the instance runs go to the in-memory overlay. They are not reflected in PCR4 either, and they are gone after a reboot.
4. **KIWI builds are not bit-reproducible** (see "KIWI builds are not bit-reproducible").
5. **The IMDS guard covers IPv4 only.** The IMDS IPv6 endpoint is not enabled in this sample. If you enable it, add matching rules to nftables.
6. **Persistent encrypted volume** (extension, not implemented): if an application must keep data across reboots, the key of a LUKS volume can also be wrapped with this attested release key and fetched by `keyd` at boot. Then only an approved image can open the volume.
7. **`.metal` instance types have no NitroTPM** ([measured] `m8a.metal-24xl` reports `unsupported`), so this sample cannot be used on them.
8. **Scheme B depends on S3 at boot.** If S3 is unreachable, the launcher deployment fails and the application does not start (fail-closed).
9. **One VPC is approved at a time.** For deployments across VPCs or accounts, create separate keys or extend the conditions.
10. **Account automation can change the instance role.** In the test account, an automation for automatic SSM onboarding attached `AmazonSSMManagedInstanceCore` to the two prod instance roles. The sample scripts did not do this. [measured] The prod image has no SSM agent, so this did not create an operator channel (case P), and it does not affect the KMS conditions. In production, watch `AttachRolePolicy` on the instance roles (see the README).

11. **The ASG has one instance**, so a release or an image change leaves about 70 seconds without an instance in service (see "Least-privilege deployment (lp layer)").
12. **The ops role is a root of trust**: it can approve a new PCR4 with `PutKeyPolicy` (see "Threat model" and `lp/policy/README.md`, "Residual risks").

## Component versions

| Component | Version |
|---|---|
| Region / instance type | `ap-northeast-1`, `m8a.large` (also tested: c8a, m8i) |
| Image package source | Amazon Linux 2023 `2023.12.20261016` (pinned in `image/common/appliance.kiwi`) |
| Kernel | `kernel6.12-6.12.111` |
| systemd | 252.23 |
| Python / boto3 / cryptography | 3.9.25 / 1.40.31 / 36.0.1 |
| tpm2-tools / aws-nitro-tpm-tools | 5.5 / 1.1.2 |
| Build tools | kiwi-cli 10.3.0, veritysetup 2.6.1, erofs-utils 1.8.6 |
| cosign | v2.6.5 (`--tlog-upload=false`) |
| Build host | `c7i.2xlarge`, Amazon Linux 2023 |

**Images at the end of the tests**:

| Image | Approved in the final key policy |
|---|---|
| A prod (prod2) | Yes |
| B prod | Yes |
| A lab | No (approved only during the tests) |
| B lab | No (approved only during the tests) |
