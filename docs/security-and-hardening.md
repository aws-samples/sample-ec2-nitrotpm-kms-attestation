# NitroTPM on EC2: security mechanism and production hardening

Readers: security teams, platform teams, and the people who approve go-live. How an application is onboarded is in [onboarding-your-application.md](onboarding-your-application.md); how an instance is checked is in [node-health-check.md](node-health-check.md). The text uses the default prefix `nitrotpmec2`; `<s>` is the scheme name (`a` / `b`).

Evidence tags: [measured] observed in a test run, [public docs] from AWS documentation, [inferred] reasoning or not tested. [measured] statements come from test runs of the scripts in this repository (see [test-results.md](test-results.md) and `lp/README-lp.md`) in `ap-northeast-1`.

## 1. What this solution guarantees and what it does not

**It guarantees** that a business secret (for example a database password) is handed only to a process that meets all of these conditions:

1. It runs on an instance that was started from the **approved Attestable AMI**: PCR4/12/13 equal the approved values, the instance role is the deployed one, and the credentials are used inside this VPC.
2. The process belongs to the systemd service `app-<app>.service` of this application.
3. Scheme B also requires that this service runs a release package whose **signature verified** (the signature is verified with the public key that is baked into the AMI, and PCR4 covers the public key).
4. The `app` that the secret was bound to at encryption equals the application name of this service.

Conditions 1 and 4 are enforced by the key policy and the encryption context of KMS, and keyd cannot change them. Conditions 2 and 3 are enforced by keyd and the launcher; keyd and the launcher are themselves part of the read-only root and are measured by PCR4: if they are changed, the instance does not pass the KMS check.

[measured] A modified image started with the prod role in the prod subnet is refused by KMS (all three applications got `403 kms-denied` in scheme A). Other services, an SSM shell and the `nobody` user are refused by keyd when they ask. An application that asks for the secret of another application is refused by keyd (scheme A) or KMS (scheme B). The instance role calling KMS directly without an attestation, or using ReEncrypt, is explicitly refused by KMS. In scheme B an unsigned release package, one signed with another key, or one whose tarball was replaced is not started by the launcher (`bad-artifact`, `bad-signature`). Non-root processes cannot get the instance role credentials.

**It does not guarantee** (each point is detailed below):

- A **root** user on the instance (including an SSM session) cannot get the secrets: root is outside the trust boundary of keyd (2.1).
- Someone who may approve a new PCR4 and change the key policy acts maliciously (2.2).
- Someone who has the signing key or write access to the bucket publishes or rolls back application code (2.3, 2.5).
- Protection after the plaintext has been given to the application process: that is up to the application (2.6).
- An instance that is compromised while it runs. PCRs measure only the state at boot.

### 1.1 What PCRs are and which ones this solution uses

A **PCR** (Platform Configuration Register) is one of a set of registers in a TPM. During boot, each time the firmware or the boot loader loads something, it first computes a hash of it and then "extends" a PCR with it: new value = hash(old value + hash of the new content). A PCR can only be extended, never written, and it is reset at reboot. So the value of a PCR after boot is a fingerprint of "what was loaded in this boot, in this order".

When KMS decrypts, it verifies the attestation document issued by NitroTPM, reads the PCR values in it and compares them with the approved values in the key policy (condition keys `kms:RecipientAttestation:NitroTPMPCR<number>` [public docs]).

The AMI of this solution is an Attestable AMI: the kernel, the initrd and the kernel command line are packed into one UKI file, the root file system is protected with dm-verity, and the root hash is on the kernel command line inside the UKI.

| PCR | What it records | Value in this solution | In the release key policy |
|---|---|---|---|
| PCR0 | Firmware code (Nitro firmware) | The same on all instances ([measured] AMD and Intel equal) | No: it cannot tell images apart |
| **PCR4** | The boot loader code that UEFI loads, i.e. the whole UKI: kernel, initrd, kernel command line, and the dm-verity root hash on that command line | **Different for every build**; computed offline at build time and bit-for-bit equal to the value measured on the instance [measured]. The root hash determines every byte of the read-only root | **Yes**: it binds the instance to "the one build that we approved" |
| PCR7 | Secure Boot policy | The same for all images while Secure Boot is off [measured] | No: it does not distinguish anything today |
| **PCR12** | What systemd-stub records as "content added from outside the image": an overridden kernel command line, credentials | All zeros [measured] | **Yes**: it stops someone from booting the approved UKI with another kernel command line while PCR4 stays the same ([public docs] systemd-stub documentation; this attack was not tested [inferred]) |
| **PCR13** | The system extension (sysext) images that systemd-stub records | All zeros [measured] | **Yes**: it stops another file system layer from being added on top of the image |

In one sentence: **PCR4 proves "which image was booted", and PCR12 and PCR13 prove "nothing was added from outside the image at boot".** KMS releases only when all three equal the approved values.

**PCR4 proves different things in scheme A and scheme B:**

| | Scheme A | Scheme B |
|---|---|---|
| Where the application code is | `/opt/apps/<app>/` in the read-only root | Your S3 bucket under `releases/<app>/`; the launcher downloads it to the encrypted data disk at boot |
| What PCR4 proves | OS + keyd + **the application code itself** + the table "unit to application" | OS + keyd + launcher + **the verification public key** + the application list (which applications may be deployed) |
| What proves the application code | PCR4 (KMS checks it directly) | The signature of the release package (the launcher checks it with the public key that PCR4 covers); PCR4 indirectly guarantees that "the program that checks signatures and the public key were not replaced" |
| Release | New AMI, new PCR4, change the key policy (old and new together, replace the instance, drop the old value) | Sign and change `current.json`; AMI, PCR4 and key policy stay the same [measured: 1.0.0 to 1.0.1] |
| Who can let new code through | Whoever can change the key policy (2.2) | Whoever can sign (2.3); whoever can write the bucket can also roll back to an older signed version (2.5) |

Things to know:

- **A change of instance type does not matter**: the same image has identical PCR4/7/12/13 on `m8a`, `c8a` and `m8i` [measured].
- **Rebuilding the image changes PCR4.** KIWI builds are not bit-for-bit reproducible; two builds of the same code give different PCR4 [measured]. What is approved is "the artifact of that one build". The deployment script reuses the raw image on the build host while the build fingerprint is unchanged, so PCR4 returns to its old value when `ENABLE_SSM` is switched back and forth [measured].
- **PCRs reflect only the state at boot.** If someone changes memory, the root (which lives in memory) or the data disk while the instance runs, the PCRs do not change; the state is restored only at reboot. Extending PCR4 on a running instance makes KMS refuse at once, and a reboot restores it [measured].
- **How to look at them**: item 3 of [node-health-check.md](node-health-check.md); the approved values are in `.state/state.env` on the ops machine (`<S>_PROD_PCR4` / `<S>_LAB_PCR4`).

## 2. Risks and hardening, by priority

| # | Risk | Priority | Today | Hardening for production |
|---|---|---|---|---|
| 2.1 | Instance root is the trust boundary; an SSM session is root | **Highest** | The prod image has no login of any kind; with `ENABLE_SSM=true` a session is root | `ENABLE_SSM=false` in production; limit `ssm:StartSession` / `SendCommand`; session logging |
| 2.2 | The ops role and the account administrators are a root of trust | **Highest** | Ops can change the release key policy and approve a new PCR4, and can also sign and write the bucket; the account root has `kms:*` | Separation of duties, two-person approval, SCP, CloudTrail alarms |
| 2.3 | Who can sign release packages (scheme B) | High | Being able to sign = controlling the signing key (only the ops role) + being able to write the bucket | Move signing into a release pipeline; give the signing key policy and bucket write permission only to it |
| 2.4 | Who can encrypt and who can write Secrets Manager | High | Any identity of the account that has `kms:Encrypt` from IAM can create ciphertext; ciphertext is not bound to a version | Deny Encrypt to others; add a resource policy to secrets; alarms |
| 2.5 | Who can write the bucket / `current.json` (scheme B) | High | `current.json` is not signed: whoever can write the bucket can roll back to any validly signed older version | Bucket write permission only for the release pipeline; S3 data event alarms; a minimum-version mechanism if needed |
| 2.6 | Protection of the plaintext inside the application process | High | The application's own responsibility | Do not write it to disk or environment variables; turn off core / heap dumps |
| 2.7 | IMDS guard and instance role credentials | Medium | nftables drops IPv4 traffic of non-root processes to IMDS; the IPv6 endpoint is not enabled | Keep IMDS IPv6 off; IMDSv2 and hop limit 1 are already in the launch template |
| 2.8 | Audit | Medium | keyd and the launcher log every decision; CloudTrail records by default, but there are no alarms | Set up the alarms listed below |
| 2.9 | Availability | Medium | Single-instance ASG, about 70 seconds of interruption at a release; depends on KMS, Secrets Manager, S3 | 2 instances (needs a script change); fetch once at start-up; VPC endpoints |
| 2.10 | Replay | Low | Solved by the one-time ephemeral key | No extra measure needed |

### 2.1 Instance root is the trust boundary; an SSM session is root (the most important point)

**Reason.** keyd identifies an application by "which systemd service the requesting process belongs to". Root on the instance can write its own process into the cgroup of an application service (`cgroup.procs`) and so impersonate this application to get its secrets; it can also read the memory of the application process directly. The test cases do exactly this on the lab instance to simulate application requests [measured]. In addition the data disk (where the application code of scheme B is unpacked) is not measured within one boot; root can change it and it is not noticed before the next reboot.

**Today:**

- The prod image (`ENABLE_SSM=false`, the default) has by design **no SSH, no SSM agent, no cloud-init**, no user data, and the security group has no inbound rule, so there is no login of any kind [measured: `amazon-ssm-agent`, `openssh-server`, `cloud-init` are "not installed" in the serial console evidence].
- The lab image (`ENABLE_SSM=true`) has the SSM agent, and the instance role gets `AmazonSSMManagedInstanceCore`. **An SSM session and `SendCommand` are root**, PCRs do not see them, and KMS still releases.
- Application services run as `DynamicUser` (not root) with `NoNewPrivileges`, and keyd has no capability at all (`CapEff` all zeros).

**Hardening:**

1. Use `ENABLE_SSM=false` in production. Switch to `true` temporarily when you must troubleshoot and switch back afterwards [measured: one switch takes about 16-21 minutes, and PCR4 returns to the old value after switching back].
2. In an environment with SSM on: limit `ssm:StartSession` and `ssm:SendCommand` by instance tag (the `SendCommand` in the ops policy is needed by the deployment scripts and applies only to instances with `Project=nitrotpmec2`), turn on Session Manager session logging, and audit with CloudTrail.
3. Do not add other policies to the instance role. Note that automation in some accounts attaches `AmazonSSMManagedInstanceCore` to newly created roles (the test account had it). The prod image has no SSM agent, so this does not create a channel, and the next run of the deployment script removes it [measured]; still, it is best to exclude `<PREFIX>-*` roles from such automation at account level.
4. Leave no "execute a command" interface in the application code (debug endpoints, dynamic plugin loading and the like): an application process is not root, but it can read its own secrets.

### 2.2 The ops role and the account administrators are a root of trust

**Reason.** The guarantee "the instance image was not changed" depends on the release key accepting only approved PCR4 values. Approving a new PCR4 is a `PutKeyPolicy` call on the release key by the deployment script. So:

- Whoever controls the ops role can build an AMI with a keyd that has a backdoor and then write its PCR4 into the policy, which opens all secrets.
- In scheme B the ops role is also the only signer of the signing key and can write the bucket (2.3, 2.5). The deployment of scheme A (default) has no signing key and no bucket, and its ops policy and boundary contain no S3 permission and no alias of a signing key (`lp/policy/README.md`, "Scheme-specific statements").
- The statement `Admin` in the key policy gives the account root `kms:*` (so that the key cannot be locked out), so an account administrator who has the permission from IAM can change the policy as well.
- The policies that the administrator attaches to the ops role (`<PREFIX>-ops*`, `<PREFIX>-boundary`) decide what ops can do; the administrator is a root of trust one level above.

The permissions of ops are narrowed as far as possible (details in `lp/policy/README.md`): only resources with the tag `Project=<PREFIX>` can be touched; roles that it creates must carry the permissions boundary; the ASG can only pin a version number and cannot use instance refresh; there is no `kms:Decrypt`, `GetSecretValue` or `StartSession`. But "approving a new image" is itself the duty of ops.

**Hardening:**

1. **Separate "approve a new PCR4" from "build the AMI".** Ops may build; changing the release key policy needs a second person to approve (for example through a change process, with another role running `infra/70-release-key.sh`). Application releases in scheme B need no key policy change, so this affects only image changes (upgrading keyd / the launcher, a new application, switching SSM).
2. **SCP.** At organization level, allow only designated roles to run `kms:PutKeyPolicy`, `kms:CreateGrant` and `kms:ScheduleKeyDeletion` on keys with `alias/nitrotpmec2-*`.
3. **Build host.** It is on only while it builds (the deployment script stops it after a build); nobody logs in. Put the build inputs (the KIWI description, keyd / launcher code, scheme A applications) under code review. Between the build host and the ops machine only SSM is used, and the build input does not go through any S3 bucket.
4. **Alarms.** See 2.8.

### 2.3 Who can sign release packages (scheme B)

**Reason.** The launcher checks only that "the signature can be verified with the public key in the AMI". So **whoever can sign can let any code read the secrets of an application** (the signed manifest carries the application name, the start command and the sha256 of the tarball).

**Today:**

- The signing key `alias/nitrotpmec2-sign` (KMS, ECC P-256) never leaves KMS; its key policy lets only the ops role that created it sign (`CiSigner`), and `kms:Sign` by any other principal (including account administrators) is explicitly denied (`DenySignExceptSigner`).
- All applications share this one signing key: whoever can sign can sign for any application.
- The signature itself does not expire.
- If the signing key leaks or must be replaced: the public key is baked into the AMI, so the AMI must be rebuilt, a new PCR4 approved, and all release packages signed again.

**Hardening:**

1. Move signing into a release pipeline: write the pipeline role into `CiSigner` of the signing key (change `infra/policies/sign-key-policy.json.tpl`), so that ops no longer signs.
2. Release packages come from reviewed build outputs, and the sha256 is checked before signing.
3. If "each team may sign only its own applications" is needed: the launcher must be changed to match a public key per application (a table application to public key baked into the AMI), with one signing key per team. This is a medium-size change and needs separate planning.

### 2.4 Who can encrypt and who can write Secrets Manager

**Reason.** Encrypting needs no TPM attestation, only the permission `kms:Encrypt`. Whoever can encrypt and can write `nitrotpmec2/<s>-*` can:

- **Replace**: put in a password of their own, or put a fake database address in another secret so that the application is led to a database of the attacker.
- **Roll back**: put an older ciphertext back (for example an old password that has been revoked). The ciphertext is bound only to `app`, not to a version.

**Note.** `AllowEncryptByKeyAdmin` in the key policy is granted only to the ops role, but the `Admin` statement gives the account root `kms:*`. So any identity of the account that has `kms:Encrypt` from IAM (for example an administrator with `kms:*`) can encrypt with this key as well.

**Hardening:**

1. In the key policy of the release key, explicitly Deny `kms:Encrypt` for every principal other than the ops role (and the encryption pipeline role you designate) (change `infra/policies/release-key-policy.json.tpl`).
2. Add a Secrets Manager resource policy to `nitrotpmec2/<s>-*`: only the encryption pipeline may `PutSecretValue`, `UpdateSecret`, `DeleteSecret`.
3. To prevent a rollback you can also put a version in the encryption context (for example `app=trade-svc,ver=3`) and have keyd check the version. This needs code changes and is not implemented.
4. Who encrypts in production: for a small setup, ops encrypts on the ops machine with `lp/biz/seal.sh`; for production we suggest that a release pipeline calls the same script and gets the plaintext from your existing password system. Whichever way you choose, combine it with items 1 and 2 so that the identities that can encrypt and write are limited to one or a few roles.

### 2.5 Who can write the bucket and `current.json` (scheme B)

**Reason.** At every boot the launcher reads `releases/<app>/current.json` and deploys the version it points to. `current.json` itself is **not signed**, so whoever can write the bucket can point it back to **any validly signed older version** (for example an old version with a vulnerability); the launcher deploys it and the old version can read secrets. A signature does not stop this [measured: `--rollback` of this sample works exactly this way]. Packages that are unsigned or changed are refused by the launcher [measured: `bad-signature`, `bad-artifact`], and fail-closed: the application does not start, and other applications are not affected.

Also, when an S3 download fails (`fetch-failed`) the launcher stops the old version of this application that is running (fail-closed on purpose), so whoever can delete objects in the bucket can stop the application (availability).

**Today.** The bucket `nitrotpmec2-<account>-<region>` is created by the deployment script with Block Public Access, versioning, and a bucket policy that denies non-TLS requests. The ops policy lets ops write `releases/*` and change the bucket policy (`lp/policy/README.md`, "Residual risks").

**Hardening:**

1. Give the write permissions of the bucket (`PutObject`, `DeleteObject*`, `PutBucketPolicy`) only to the release pipeline.
2. Turn on S3 data events and alarm on writes to `releases/*/current.json`; versioning is on, so a changed object can be restored.
3. To retire a vulnerable version, delete its manifest and `.sig` (the launcher refuses a version without a signature); with versioning on, delete the object versions.
4. To prevent rollbacks: put a monotonically increasing sequence number in the manifest and let the launcher remember the lowest acceptable version of each application (not implemented).

### 2.6 Protection of the plaintext in the application process

After keyd has handed over the plaintext, this solution cannot protect it any more. The application side must:

- Keep it only in memory: no disk, no logs, **no environment variables** (root on the same instance can read `/proc/<pid>/environ`).
- **Java:** turn off heap dumps that write to disk (do not configure `-XX:+HeapDumpOnOutOfMemoryError`, or point it to a place that is not persisted); do not open a remote JMX port.
- Turn off core dumps.
- Clear a used byte array actively. This helps, but a Java `String` cannot be wiped completely; do not rely on it.

### 2.7 IMDS guard and instance role credentials

- The instance role credentials come from IMDS. The nftables rule in the image (the service `nitrotpmec2-imds-guard`) drops traffic of non-root processes to `169.254.169.254`, so an application process (`DynamicUser`, not root) cannot get the credentials and cannot call KMS or Secrets Manager itself [measured with the `nobody` user].
- The launch template requires IMDSv2 and hop limit 1 (the `RunInstances` condition of the ops policy also requires `ec2:MetadataHttpTokens=required`).
- **IPv4 only.** The IMDS IPv6 endpoint is not enabled; to enable it, first add IPv6 to the nftables rules of the image (a change of the image is a new PCR4).
- Even if the credentials leaked outside the instance: `DenyDecryptOutsideVpc` of the key policy refuses their use outside this VPC, and `Decrypt` without a TPM attestation is refused as well ([measured] the case without an attestation; the case outside the VPC is guaranteed by the Deny statement and was not measured [public docs]).

### 2.8 Audit and alarms

- **CloudTrail, KMS:**
  - A refused (`AccessDenied`) `Decrypt` on the release key: the instance image may have been changed, or someone is probing. Note that events refused by an explicit Deny of the key policy have no PCR field, and the key ARN is only in `errorMessage` [measured in the EKS sample in this series].
  - Alarm on high-risk operations: `PutKeyPolicy`, `CreateGrant`, `ScheduleKeyDeletion`, `DisableKey` (release key and signing key); `Sign` on the signing key (who signed a release package and when).
- **CloudTrail, Secrets Manager:** `PutSecretValue`, `UpdateSecret`, `DeleteSecret`, `PutResourcePolicy` on `nitrotpmec2/<s>-*` (the replacement and rollback of 2.4).
- **CloudTrail, S3 data events** (to be turned on separately): `PutObject`, `DeleteObject` on `releases/*`, especially `current.json`; `PutBucketPolicy` on the bucket.
- **CloudTrail, EC2 / Auto Scaling / IAM:** `CreateLaunchTemplateVersion` / `ModifyLaunchTemplate` of `<PREFIX>-*` launch templates, `UpdateAutoScalingGroup` of the ASG, `RegisterImage`; `AttachRolePolicy` / `PutRolePolicy` / `UpdateAssumeRolePolicy` on the instance role. If an instance gets another image, PCR4 changes and KMS refuses; but such a change usually shows that someone is changing the environment.
- **keyd log:** the number and reasons of denies (`unknown-caller`, `kms-denied`, `not-allowed`). **Launcher log:** `{"event": "deploy", "result": "deny", ...}`. A prod instance has no login; the serial console evidence has the statistics of this boot. For continuous collection a log agent must be added to the image (a change of the image is a new PCR4; not done in this sample [inferred]).
- **SSM:** Session Manager session records and `SendCommand` calls exist only with `ENABLE_SSM=true`. A session is root; turn on session logging.

### 2.9 Availability

- **Interruption at a release.** The ASG has one instance. At a release (the refresh of scheme B) and at an image change the old instance is terminated before the new one starts, so **about 70 seconds have no instance in service** [measured]. For no interruption the ASG would need 2 instances: the refresh of `release.sh` already replaces and checks one instance at a time, but the deployment script has 1 instance written in; **this is not implemented and was not tested** [inferred].
- **Dependencies.** An application needs KMS and Secrets Manager at start-up, and scheme B needs S3 at boot. If any of them is not reachable, a newly started application cannot get its secrets (or scheme B does not deploy). Applications that already run are not affected, because the plaintext is already in memory. For production, create VPC endpoints for these services.
- **Time.** One request takes about 0.6 seconds at p50 [measured: scheme A 591 ms, scheme B 578 ms]; the first one after boot is slower.
- **Queueing.** Producing the TPM attestation is serial per instance, so many simultaneous requests queue [inferred: about 1-2 requests per second per instance].
- **KMS quota.** Decrypt requests count against the KMS cryptographic operations quota of the account in the Region [public docs].
- **Instance reboot.** The data disk is encrypted again and formatted again at every boot, and the data on it is lost; scheme B downloads the release packages again at every boot.

### 2.10 Replay (solved, listed last)

- For every request keyd creates a new ephemeral RSA key, has NitroTPM produce an attestation document that carries this ephemeral public key, and then asks KMS. The result of KMS (`CiphertextForRecipient`) can be opened only with the private key that belongs to this ephemeral public key; the private key lives only in the memory of keyd and is discarded after use. Capturing the attestation document or the KMS response is of no use (this is how the code works: `keyd/keyd/release.py`, `attest.py`).
- **No nonce is used:** the KMS interface has no step where the verifier chooses a challenge; freshness is guaranteed by the one-time ephemeral key.
- The requests to keyd also carry no token that could be replayed: each time keyd identifies the service and the application again from the requesting process, and it protects against a process id that is reused to impersonate.

## 3. Checklist before go-live

- [ ] Production has `ENABLE_SSM=false`; if it must be on, session logging is on and `ssm:StartSession` / `SendCommand` are limited by instance tag (2.1)
- [ ] Automation of the account that attaches policies to new roles excludes `<PREFIX>-*` roles, or it is confirmed that a re-run after the deployment removes the policy (2.1)
- [ ] Changing the release key policy and approving a new PCR4 need a second person; an SCP limits `PutKeyPolicy` (2.2)
- [ ] The administrator identities that may attach or change `<PREFIX>-ops*` and `<PREFIX>-boundary` are named (2.2)
- [ ] Scheme B: signing is done by the release pipeline, and only it is in `CiSigner` of the signing key (2.3)
- [ ] The release key denies `kms:Encrypt` to principals other than the designated encryption role; the secrets `<PREFIX>/<s>-*` have a resource policy (2.4)
- [ ] Scheme B: bucket write permission only for the release pipeline; S3 data events and the alarm on `current.json` writes are set up; it is known that "whoever can write the bucket can roll back to an older signed version" (2.5)
- [ ] Applications do not put secrets into environment variables, logs or disk; Java has heap dumps to disk turned off (2.6)
- [ ] The IMDS IPv6 endpoint stays off (2.7)
- [ ] The CloudTrail alarms of 2.8 are set up (2.8)
- [ ] The interruption of about 70 seconds at a release with one instance is accepted, or a change to 2 instances is planned (2.9)
- [ ] Application secret names use the form `<app>.<key>` so that applications do not clash ([onboarding-your-application.md](onboarding-your-application.md))
- [ ] KMS quota and queueing at large-scale starts are estimated; VPC endpoints or the outbound allow-list for KMS, Secrets Manager and S3 are ready (2.9, `lp/docs/egress-allowlist.md`)
