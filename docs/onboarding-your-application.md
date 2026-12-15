# Onboarding your application (EC2): run your service on a NitroTPM instance and read secrets

Prerequisite: `lp/10-deploy.sh` has finished and the `smoke` step passed (the ASG `<PREFIX>-<s>-asg` has one InService instance and the demo applications got their secrets). The text uses the default prefix `nitrotpmec2`; if you changed it, use yours. `<s>` is the scheme name: scheme A (default) is `a`, scheme B (`SCHEME=b`) is `b`.

Evidence tags: [measured] observed in a test run, [public docs] from AWS documentation, [inferred] reasoning or not tested.

## First: your application does not touch the TPM

The TPM device and the KMS permissions belong only to the system services of the instance; an application process cannot use them:

- **keyd**: the service on the instance that hands out secrets. It is baked into the read-only AMI and **needs no deployment**.
- **launcher** (scheme B only): at boot it downloads the signed release package from your own S3 bucket, verifies the signature and starts the application with systemd.

Your application process:

- **needs no IAM permission** and cannot get the instance role credentials (a firewall rule on the instance drops traffic of non-root processes to IMDS);
- **needs no AWS SDK**;
- does one thing: at run time it asks keyd for a secret through the Unix socket `/run/keyd/sock/keyd.sock` on the instance.

When keyd receives a request it:

1. Finds out which systemd service sent it: only `app-<app>.service` is accepted (`SO_PEERCRED` gives the process id, then keyd looks up its cgroup).
2. Decides which application `<app>` this service belongs to: in scheme B from the registry of the launcher (the launcher registers only release packages whose signature verified), in scheme A from a static table in the AMI.
3. Calls KMS to decrypt with `app=<app>` and the NitroTPM attestation. KMS also checks the PCRs of the instance, the instance role and the VPC.

So a plaintext is returned only when all three are true: it is the service of this application, (scheme B) the code is a signed package, and the instance booted from an approved AMI. Difference to the EKS sample in this series: the EKS sample identifies the application by the signature of the container image; this sample identifies it by the systemd unit, and in scheme B the signature is checked by the launcher at deployment.

## How data is encrypted and decrypted

Business data (for example a database password) is plaintext at only two moments: **before you encrypt it on the ops machine**, and **after keyd has handed it to the application process**. Everything stored and transported in between is ciphertext.

```mermaid
---
title: Encryption and decryption of application data (EC2)
---
sequenceDiagram
    participant Ops as ops machine
    participant KMS as KMS
    participant SM as Secrets Manager
    participant KD as keyd
    participant App as app-trade-svc.service
    Ops->>KMS: Encrypt(plaintext, app=trade-svc)
    KMS-->>Ops: ciphertext (bound to app)
    Ops->>SM: write the ciphertext only
    App->>KD: GET /v1/secrets/datasource.credential
    KD->>KD: identify the unit, get the app
    KD->>SM: read the ciphertext
    KD->>KMS: Decrypt(ciphertext, app, TPM attestation)
    KMS->>KMS: check PCR4/12/13, role, VPC, app
    KMS-->>KD: a result only this instance can open
    KD->>KD: open it with the ephemeral private key
    KD-->>App: 200 + plaintext
```

### Encryption: which key, and where you can see it

| Part | Where | Explanation |
|---|---|---|
| Which key encrypts | `lp/biz/seal.sh` (calls `ci/seal-secret.sh`): `aws kms encrypt --key-id <release key> --encryption-context app=<app>` | The release key is a KMS **symmetric** key created at deployment, alias `alias/nitrotpmec2-<s>-release`; its ARN is in `<S>_RELEASE_KEY_ARN` in `.state/state.env` on the ops machine (`<S>` is `A` or `B` in capitals) |
| Which application the ciphertext is bound to | The encryption context `app=<app>` | Decryption must carry exactly the same context, otherwise KMS refuses (`InvalidCiphertextException`) |
| Where it is stored | Secrets Manager `nitrotpmec2/<s>-<name>`, binary | Ciphertext only; whoever can read this secret cannot open it either |
| Who can encrypt | The statement `AllowEncryptByKeyAdmin` in the key policy of the release key | Granted to the ops role that deployed it. The key policy also gives the account root `kms:*` (so that the key cannot be locked out), so any identity of the account that has `kms:Encrypt` from IAM can encrypt as well; tighten this for production, see [docs/security-and-hardening.md](security-and-hardening.md) |

### Decryption: why only this application, only on an approved instance

| Part | Where | Explanation |
|---|---|---|
| Find the `app` | keyd: `SO_PEERCRED`, then the cgroup of the process, then `app-<app>.service`, then `<app>` | `app` comes from the systemd service name and the registration by the launcher / the AMI, **not from the request**, so the application process cannot change it. Other services, an SSM shell or the `nobody` user are refused [measured] |
| Decrypt with `app` | keyd: `kms.decrypt(..., EncryptionContext={"app": app}, Recipient=<TPM attestation>)` | When the service of web reads the ciphertext of trade-svc, the context does not match and KMS refuses |
| Checks of KMS | The key policy of the release key: `DenyDecryptWithoutApprovedPCR4/12/13`, `DenyDecryptWithoutAppContext`, `DenyDecryptExceptInstanceRole`, `DenyDecryptOutsideVpc` | A changed image (PCR mismatch), a role other than the deployed instance role, credentials used outside this VPC, or a missing app context are all refused |
| The plaintext does not leave in the KMS response | KMS returns `CiphertextForRecipient` | Only the ephemeral private key that belongs to the public key in the attestation can open it; that key lives only in the memory of keyd, is generated for each request and discarded afterwards |

### Encrypt your own data

In one sentence: encrypt on the ops machine with the script, and **do not call KMS yourself and write to Secrets Manager by hand** (one mistake in context, name prefix or binary format and keyd cannot open it).

```bash
# recommended: type the password twice on the terminal (not echoed)
lp/biz/seal.sh --app trade-svc --secret datasource.credential
# read from a file (good for scripts; the content is encrypted as it is, including a trailing newline)
lp/biz/seal.sh --app trade-svc --secret datasource.credential=./pw.txt && shred -u ./pw.txt
```

- One value is at most 4096 bytes (the limit of KMS `Encrypt` [public docs]). For larger data such as certificates or configuration files, encrypt the file with a data key (AES) and encrypt only the data key.
- **Secret names are global per scheme.** The name `<name>` in a request maps directly to `nitrotpmec2/<s>-<name>`; the application name is not in it. If several applications need "the database password", name them `<app>.<key>`, for example `trade-svc.datasource.credential`. A name clash does not leak anything (another application cannot open it), it just cannot be read; `seal.sh` stops when a secret of the same name was sealed for another application.
- Name rules: letters, digits, `.`, `_`, `-`; the first character is a letter or digit; at most 128 characters; no `/` and no `..`. In scheme A the names `wallet` and `web` belong to the demo applications; do not use them.

**Can an asymmetric key and a public key be used to encrypt?** Not recommended, for the same reasons as in the EKS sample: you lose the per-application isolation of the encryption context ([public docs] KMS: the encryption context is supported only for symmetric keys); once the public key is known, anyone can create a "fake database password"; and the data per item is smaller. Decrypting an RSA ciphertext with KMS and a NitroTPM attestation was not tested [inferred].

## Scheme A (default): application code baked into the AMI

Scheme A is for the case where the application code itself must be proven by PCR4: PCR4 proves the whole image including the application code. The price is a rebuilt AMI for every release [measured: about 19-20 minutes].

| Step | Where | What |
|---|---|---|
| 1 | ops machine | Put the application under `lp/apps/<app>/`: `app.env` with `EXEC=<start command, relative to the application directory>` (required) and optionally `ENVIRONMENT="K=V K2=V2"`; `files/` has the application files (installed to the read-only `/opt/apps/<app>/`; the files must be world-readable / executable) |
| 2 | ops machine | Add it to `APPS` in `lp/lp.env` |
| 3 | ops machine | `lp/biz/seal.sh --app <app> --secret <name>...` to seal the secrets |
| 4 | ops machine | `lp/10-deploy.sh`: rebuild the AMI, approve old and new PCR4 together, replace the instance, verify the PCRs, drop the old value |

- `app.env` knows only three keys: `EXEC`, `ENVIRONMENT` and `CONSOLE` (optional). `APP` cannot be set (the service sets `APP=<app>` itself). `CONSOLE` is explained below under "Limits of the runtime environment (scheme A)".
- At build time the file `app-<app>.service` (`DynamicUser`, `NoNewPrivileges`, read-only mount of the keyd socket, dependency on the data disk and the IMDS guard) and the keyd table "unit to app" are generated. The demo applications `lp/apps/wallet` and `lp/apps/web` have this structure; copy it.
- **A new version or a changed start option means a change under `lp/apps/<app>/` and a new run of `lp/10-deploy.sh`.** Secrets do not need to be sealed again (as long as the application name does not change).
- [measured] Adding `trade-svc` under `lp/apps/` and running again took 19.3 minutes; during the replacement old and new PCR4 were approved together and the old one was removed afterwards; on the new instance all three applications got 200, and `trade-svc` read the same value that was encrypted. A modified image (different PCR4) started with the same role and subnet got `403 kms-denied` for all three applications.

### Java application (`.jar`)

The AMI has no Java runtime by default. Use `EXTRA_PACKAGES` in `lp/lp.env` to put it into the image (AL2023 package names, space separated; installed from the pinned AL2023 repository and proven by PCR4 together with the other packages of the image; a change rebuilds the AMI):

```bash
# lp/lp.env
EXTRA_PACKAGES="java-17-amazon-corretto-headless"   # Java 17; for 21 write java-21-amazon-corretto-headless
APPS="wallet web trade-svc"
```

The pinned AL2023 repository has Corretto 11, 17, 21 and others (headless builds, only what is needed to run a jar). [measured] The test installed `java-21-amazon-corretto-headless` (the read-only root grew by about 258 MiB, the build took about 10 seconds longer); Java 17 installs the same way, only the package name differs.

Application directory:

```
lp/apps/trade-svc/
|-- app.env            EXEC=bin/start.sh
`-- files/
    |-- app.jar
    `-- bin/start.sh   (executable: chmod 755)
```

`bin/start.sh`:

```sh
#!/bin/sh
# JVM options go here (a value of ENVIRONMENT in app.env cannot contain spaces)
exec /usr/bin/java -Xms256m -Xmx512m -XX:-UsePerfData -jar /opt/apps/trade-svc/app.jar
```

Note:

- **The root is read-only** (`ProtectSystem=strict`), the application runs as a temporary user (`DynamicUser`), and only the private `/tmp` is writable (`PrivateTmp`). Write logs to stdout / stderr (they go only to the journal) or under `/tmp`; do not rely on a home directory or a fixed uid. See the next section.
- Put JVM options and `-D` system properties in `start.sh`; `ENVIRONMENT` is only for simple values without spaces.
- Start java with `exec` so that the JVM is the main process of the service (keyd identifies the application by the `app-<app>.service` that the process is in; without `exec` it is still in the same service, but when systemd stops the service the signal reaches the shell first).
- Read the secret with the Java example in "Reading a secret from your code" below (Unix sockets of JDK 16+, standard library only).
- The image gets larger. [measured] (scheme A) With `java-21-amazon-corretto-headless` the read-only root (erofs) grew from 1127 MiB to 1385 MiB (+258 MiB, of which `/usr/lib/jvm` 257 MiB); the partition (3072 MiB) and the disk (6 GiB) are unchanged, and about 1.7 GiB stay free; the KIWI build went from 112 s to 122 s, and the whole image change (build, upload, PCR4 rotation) took 20 minutes. The version comes from the pinned repository (21.0.12 in the test) and does not follow the latest AL2023 repository.
- [measured] The `start.sh` of the test application first printed `java -version` (on the serial console: `openjdk version "21.0.12.1" ... Corretto-21.0.12.13.1`), then read the secret with the Java example below (`status 200`, sha256 equal to the one before encryption), then started the demo program; `node-health.sh --console` gave `RESULT: OK`.
- Size and transfer time of application files: at build time the files under `lp/apps/` travel with the build description to the build host in chunks over SSM (an older version failed with `413 Request Entity Too Large` for a 22 MB jar). [measured] A 22 MB jar took 642 chunks and about 3.5 minutes (205 seconds from an ops machine in the same Region), so the `build` step went from about 4 to about 8.5 minutes; it is sent again when you change the application and rebuild. The read-only root partition has 3 GiB; the OS, Java 17 and this jar used 1506 MiB and about 1.5 GiB remained. Applications of tens of MB are fine; applications of GB size are not suitable today (later: send through S3, a larger partition, or scheme B).
- [measured] (Java 17) `EXTRA_PACKAGES="java-17-amazon-corretto-headless"` installed `17.0.20` (`openjdk version "17.0.20.1" 2026-08-18 LTS`, Corretto-17.0.20.13.1); the 22 MB `nitro-demo` jar read its secret at start-up with `status 200` and the sha256 equal to the one before encryption. The checks are in the next sections.

### Limits of the runtime environment (scheme A)

The generated `app-<app>.service` is a hardened systemd service. An application, especially a framework such as Spring Boot that writes files to the current directory by default, has to be configured for these rules:

- **Only `/tmp` is writable.** The root is read-only (`ProtectSystem=strict`; the image is a dm-verity checked read-only root), and the application runs as a temporary user that is created for each start (`DynamicUser`). `/tmp` is **private** to this service (`PrivateTmp`: other services and a root shell see another `/tmp`), and its content is **gone** after a restart of the service (including the automatic restart after a crash) and after a reboot of the instance. Writing to `/opt/apps/<app>/logs`, `./logs` and similar fails (in Java: `FileNotFoundException` / `AccessDeniedException`). A `mkdir ./logs` in a root shell does not help: a root shell and the service do not share a mount namespace, and the root is read-only.
- **Spring Boot logs.** For `logging.file.path: ${LOG_PATH:./logs}` set `ENVIRONMENT="LOG_PATH=/tmp/logs"` in `app.env`. Better: write logs only to stdout (no `logging.file.*`); the journal collects them, and you read them with `journalctl -u app-<app> -b`. The Tomcat working directory (`server.tomcat.basedir`) and `java.io.tmpdir` must also be under `/tmp` (`java.io.tmpdir` is `/tmp` by default; without `basedir` Spring Boot creates it under `java.io.tmpdir`).
- **Output goes only to the journal.** stdout / stderr of the application go to the journal by default and not to the serial console. The serial console has the boot evidence (the `<PREFIX in capitals>-EVIDENCE` block, which `verify-pcr` of `lp/10-deploy.sh` and `node-health.sh --console` read), and `get-console-output --latest` keeps only the last about 64 KB. An application that crashes in a loop and prints hundreds of lines of stack trace each time can push the evidence out, and `verify-pcr` then reports "no complete ... EVIDENCE block". For this reason the evidence is printed again every 3 minutes and application output stays off the console. `CONSOLE=true` in `app.env` sends the output of one application to the console too (the demo applications `wallet` and `web` do this, because the smoke test reads their results there); do not turn it on for your own application.
- **The instance has no AWS credentials for the application.** The IMDS guard (nftables) lets only uid 0 (keyd) reach `169.254.169.254`, so the application process cannot get the instance role credentials, and an AWS SDK call (Secrets Manager, S3 and so on) from the application reports missing credentials. The instance role is limited anyway to reading the secrets of this scheme and decrypting with the release key. **Secrets come only through keyd** (see "Reading a secret from your code"); if an application has to reach other AWS services, that needs a separate design (out of scope for this sample).
- **Outbound access** is the same as that of the subnet and security group of the instance (the ASG uses `SUBNETS` of `lp.env`, and the security group has no inbound rule). Whether the application can reach a database depends on your network (routes, the security group on the database side); this sample does not open it.
- **Order: seal first, then deploy.** If the application exits when it cannot read its secret at start-up (keyd returns `500 internal` with `ResourceNotFoundException` in the detail), systemd restarts it every 5 seconds (`Restart=on-failure`). In a deployment from zero the release key does not exist yet: run `lp/10-deploy.sh --only release-key`, then `lp/biz/seal.sh`, then `lp/10-deploy.sh`. `lp/00-env-check.sh` gives a WARN for an application in `APPS` that has no sealed secret yet; the line `own apps` in the summary at the end of `lp/10-deploy.sh` shows the state of each application and, if one does not run, a WARN with the fix (the deployment itself does not fail).
- **The application already restarts all the time** (deployed before sealing): 1. `lp/biz/seal.sh --app <app> --secret <name>`. 2. Make the application read it again: `systemctl restart app-<app>` on the instance (lab image: log in, or use `sh infra/ssm-run.sh <instance-id> <script>` with the ops role), or terminate the instance in the ASG (`aws autoscaling terminate-instance-in-auto-scaling-group --instance-id <instance-id> --no-should-decrement-desired-capacity`) and run `lp/10-deploy.sh` again (it does `verify-pcr` and smoke for the new instance). You can also wait: at the next automatic restart (within 5 seconds) with `Restart=on-failure` it can read it. 3. `lp/biz/node-health.sh --console <instance-id>` (the evidence is printed again every 3 minutes; after the next print the result should be `RESULT: OK`).
- **Read the logs of the application itself** (lab image, as root): `journalctl -u app-<app> -b | grep -m1 -A40 -E 'APPLICATION FAILED TO START|Caused by'` (the reason of the first failure in this boot); `systemctl show -p NRestarts app-<app>` (how many automatic restarts in this boot). The prod image has no login: see the number of automatic restarts of each application and the reason of the last keyd deny in `node-health.sh --console`.

### Test after deployment (scheme A, `ENABLE_SSM=true`)

During testing use the lab image (`ENABLE_SSM=true`) so that you can log in to the instance and read services and logs. The example uses the application `nitro-demo` and the secret `nitro-demo.datasource.credential`; `<P>` is `PREFIX` in `lp.env`.

**Seal the secret first, then deploy (or deploy again)**, so that the application can read it at its first start. In a deployment from zero the release key does not exist yet; create it separately first:

```bash
lp/10-deploy.sh --only release-key                       # only for a deployment from zero: create the release key first (about 10 seconds)
lp/biz/seal.sh --app nitro-demo --secret nitro-demo.datasource.credential=<file>
sha256sum <file>                                          # note the sha256 to compare with the value the application prints on the instance; then delete the file
lp/10-deploy.sh
```

(If you deploy first and seal later, the application reads `500 internal` (`ResourceNotFoundException`) at its first start. An application that exits when it cannot read (such as `nitro-demo` here) is restarted every 5 seconds by the generated service (`Restart=on-failure`) and reads the secret at the first start after sealing, but the log has a series of failures first; an application that does not exit when it cannot read waits until the instance is replaced or the service is restarted.)

1. Find the instance id (ops machine):

   ```bash
   aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names <P>-a-asg \
     --query 'AutoScalingGroups[0].Instances[].[InstanceId,LifecycleState,HealthStatus]' --output text
   ```

   [measured] `<instance-id>	InService	Healthy`

2. Node health check (ops machine, reads the serial console evidence): `lp/biz/node-health.sh --console <instance-id>`; the last line must be `RESULT: OK`. [measured] There was a line `this boot nitro-demo: allow 1 times`; in the first deployment from zero the demo applications `wallet` and `web` also have `deny 1 times` each (their secrets are sealed by the `seal` step of the deployment after the instance has booted, by design), so there is one more line `[WARN] there are denies`, and the result is still `RESULT: OK`.

3. Log in to the instance: `aws ssm start-session --target <instance-id>`, then `sudo -i`. Note: **the ops policy of lp does not have `ssm:StartSession`**, so use an identity that has Session Manager permission (for example an administrator, or the console). With only the ops role, write the commands below into a script and run it as root on the instance with `sh infra/ssm-run.sh <instance-id> <script>` (`SendCommand`, which the ops policy allows for instances tagged `Project=<P>`); the output is the same. [measured] Both ways.

4. On the instance (root):

   ```bash
   systemctl status app-nitro-demo --no-pager
   journalctl -u app-nitro-demo --no-pager
   journalctl -u keyd --no-pager | grep nitro-demo
   curl -s -w ' HTTP %{http_code}\n' --unix-socket /run/keyd/sock/keyd.sock http://localhost/v1/secrets/nitro-demo.datasource.credential
   ```

   [measured] Output (shortened):

   ```
   * app-nitro-demo.service - nitrotpmec2a scheme A app nitro-demo
        Active: active (running) since <time>; 5min ago
      Main PID: 3195 (java)
   nitro-demo java-version: openjdk version "17.0.20.1" 2026-08-18 LTS
   {"event": "nitro-demo", "secret": "nitro-demo.datasource.credential", "status": 200, "len": 32, "sha256": "<sha256>", "java": "17.0.20.1", "pad_bytes": 23068672}
   {"pid": 3195, "secret": "nitro-demo.datasource.credential", "unit": "app-nitro-demo.service", "app": "nitro-demo", "result": "allow", "ts": "<time>", "ms": 780}
   {"reason": "unknown-caller", "detail": "pid 19975 is not in a systemd service"} HTTP 403
   ```

   What to look for:
   - `systemctl status`: `active (running)`, and the main process is `java` (`start.sh` uses `exec`).
   - Application log: `java -version` is the expected version; reading the secret gives `status 200`.
   - keyd log: a line with `"unit": "app-nitro-demo.service", "app": "nitro-demo", "result": "allow"`.
   - A direct `curl` as root: **it must fail** with `403 unknown-caller` (keyd gives secrets only to processes in `app-nitro-demo.service`); the keyd log also gets a line with `"result": "deny", "reason": "unknown-caller"`.

5. Check the value that was read. We suggest that the application prints only the **length and the sha256** of a secret at start-up and never the plaintext (above: `"len": 32, "sha256": "<sha256>"`), and that you compare it with the sha256 you noted on the ops machine before encryption; if they are equal, what was read is the value that was encrypted. [measured] Equal.

After you change the application (for example another jar) and deploy again, check the new instance with the same steps 1-5.

## Scheme B (`SCHEME=b`): release with one command, `lp/biz/release.sh`

The AMI of scheme B has only the OS, keyd, the launcher, the verification public key and the **application list**; the application code is a signed release package in your own S3 bucket `nitrotpmec2-<account>-<region>` under `releases/<app>/`. A new version needs no AMI rebuild, and PCR4 does not change.

### Onboard a new application for the first time (one time)

The application list is in the read-only root and protected by PCR4, and the launcher deploys only applications in the list. So a new application needs one AMI rebuild:

```bash
# ops machine: APPS="wallet web trade-svc" in lp/lp.env
lp/10-deploy.sh            # rebuilds the AMI, approves old and new PCR4 together, replaces the instance, drops the old value; [measured] 20 minutes
```

### Release

On the **ops machine, in the repository root**:

```bash
lp/biz/release.sh --app trade-svc --version 1.0.0 --dir ./build/trade-svc --exec bin/trade-svc \
    --secret datasource.credential --secret redis.credential --check
```

| Option | Meaning |
|---|---|
| `--app <app>` | Application name: lowercase letters, digits, `-`, at most 63; must be in the application list of the AMI |
| `--version <v>` | Version: letters, digits, `.`, `+`, `-`, at most 64. **One version number cannot have two different packages** |
| `--dir <dir>` | Directory with the application files (the build output of your CI). Packing is deterministic: the same files give the same sha256 |
| `--exec <relpath>` | The executable inside the directory that `app-<app>.service` runs |
| `--secret <name>` / `--secret <name>=<file>` | Also seals the secrets of this application (the same as `lp/biz/seal.sh`); repeatable |
| `--reseal` | Seals existing secrets again (use it when you change a password) |
| `--rollout refresh` (default) | Replaces the instance in the ASG: the launcher deploys the new version when the new instance boots. For the prod image without SSM |
| `--rollout restart` | Restarts the launcher on the instance over SSM (only for the lab image with `ENABLE_SSM=true`); faster |
| `--rollout none` | Only publishes; it takes effect the next time an instance starts |
| `--check` | Confirms the result after the rollout (see below) |
| `--rollback <old-version>` | Rollback |

What it does and what a second run does:

| Step | What it does | On a second run |
|---|---|---|
| Application list | Checks that the application is in the application list of the AMI | If not, it stops and tells you to change `APPS` and run `lp/10-deploy.sh` |
| Pack and sign | Packs a tar.gz locally on the ops machine, writes the manifest (application name, version, start command, sha256 of the tarball), signs with `cosign sign-blob` and the KMS signing key, **verifies with the same public key that the instance has first**, then uploads the tarball, the `.sig` and the manifest | Same version, same package: skipped; different package: stops |
| Switch the version | Writes `releases/<app>/current.json` to the new version **last** | Already points to it: skipped |
| Seal secrets | Writes every `--secret` to `nitrotpmec2/b-<name>` | Exists: skipped (`--reseal` overwrites) |
| Roll out | Triggers according to `--rollout` | - |
| Check | See below | - |

### What `--check` confirms

`--check` **does not look at what the application prints itself**; it looks only at the records of the system services:

1. The launcher deployed exactly this version (the registry and the deployment log of the launcher; signature and sha256 verified).
2. `app-<app>.service` is running.
3. In the keyd log, the result of the secret request of this application is `allow` (in this boot, or since this restart).

With refresh it reads the boot evidence on the serial console of the new instance (the prod image has no login; the serial console is the only channel); with restart it reads the journal over SSM. Item 3 requires that **the application reads at least one secret at start-up**.

The last lines of a normal output:

```
OK      check    <instance>: launcher registry: app-trade-svc.service = trade-svc 1.0.1 (launcher console line: allow 1.0.1)
OK      check    <instance>: app-trade-svc.service active/running
OK      check    <instance>: keyd allow for app trade-svc this boot (n=1)
DONE    rollout  refresh: instance(s) <old-instance> replaced by <new-instance> (launch template unchanged) in 141s
release: trade-svc 1.0.1 is current; rollout refresh 141s on <new-instance>; check passed; total 151s
```

[measured] (one `m8a.large`):

| Operation | Result |
|---|---|
| 1.0.0, 3 secrets, refresh, `--check` | 157 s in total (140 s to replace the instance), check passed |
| 1.0.1 (one line changed), refresh, `--check` | 151 s in total, check passed; AMI, PCR4 and key policy unchanged |
| Rollback to 1.0.0, `--check` | 149 s in total, check passed |
| 1.0.2, `--rollout restart --check` (lab image) | 28 s in total (SSM restart 18 s), check passed |
| Someone with write access to the bucket overwrites the tarball | The launcher refuses (`bad-artifact`), the application does not start, other applications are not affected |
| Someone with write access to the bucket uploads an unsigned version and changes `current.json` | The launcher refuses (`bad-signature`), the application does not start |

### Rollback

```bash
lp/biz/release.sh --app trade-svc --rollback 1.0.0 --check
```

It downloads the old version, verifies its signature and sha256, points `current.json` back to it and applies it according to `--rollout`.

### Behaviour to know

- **Refresh has a service gap of about 70 seconds**: the ASG has one instance, and the old instance is terminated before the new one starts [measured; see `lp/README-lp.md`, Part 5]. To avoid the gap the ASG would need 2 instances (not implemented).
- **When `--check` fails, `current.json` already points to the new version**: the script stops and does not replace other instances. Fix the cause and release a new version, or go back with `--rollback`.
- **`--rollout restart` restarts the launcher on all instances first and then checks one by one**; refresh replaces and checks one instance at a time.
- **"A version number cannot be reused" is checked on the ops machine**: if two people release the same new version at the same time, the later upload overwrites the earlier one. Agree who releases which version.

### Conditions where it stops by itself

| Condition | Message of the script (excerpt) |
|---|---|
| The application is not in the application list of the AMI | `app trade-svc is not in the image's app list (...): add it to APPS in lp.env and run lp/10-deploy.sh` |
| The version was released before with another package | `version 1.0.0 of trade-svc is already released with sha256 ... Versions are immutable: use a new version` |
| The new signature does not verify with the public key on the instance | `the new signature ... does not verify with .state/cosign.pub ...: nothing uploaded` |
| `--rollout restart` but the instance has no SSM | `--rollout restart runs systemctl over SSM and needs the lab image (ENABLE_SSM=true ...)` |
| No terminal and no `=<file>` | `secret <name>: no terminal to ask for the value; use --secret <name>=<file>` |
| A secret of the same name was sealed for another application | `secret ... was sealed by lp/biz/seal.sh for app ..., not trade-svc ... Use another name (e.g. trade-svc.<name>)` |
| One `--check` item is wrong | `check FAILED ...`; the `FAIL` line before it says which item |

### Scheme B by hand (this is what the script does inside)

| Step | Where | What |
|---|---|---|
| 1 | Your CI | Build the application and put the output in one directory (executable and dependencies) |
| 2 | ops machine | `bash ci/sign-release.sh trade-svc 1.0.0 ./build/trade-svc bin/trade-svc`: pack, sign, upload, and write `current.json` last |
| 3 | ops machine | `lp/biz/seal.sh --app trade-svc --secret datasource.credential`: seal the secret |
| 4 | ops machine | Make the new version live: `aws autoscaling terminate-instance-in-auto-scaling-group --instance-id <instance> --no-should-decrement-desired-capacity`, then wait until the new instance is InService |
| 5 | ops machine | Check: `lp/biz/node-health.sh --console <new-instance>` (see [node-health-check.md](node-health-check.md)) |

The launcher starts the application with `systemd-run --unit app-<app>`: `DynamicUser=yes` (a new temporary non-root user each time), `NoNewPrivileges=yes`, `ProtectSystem=strict`, `PrivateTmp=yes`, a read-only mount of the keyd socket directory, the environment variable `APP=<app>`, and the unpacked directory as working directory. The files in the package are unpacked with root as owner, with setuid and group / other write permissions removed; absolute paths, `..`, device files and links that point outside the package are not allowed.

## Reading a secret from your code (the same for both schemes)

The request is `GET http://localhost/v1/secrets/<name>` over the Unix socket `/run/keyd/sock/keyd.sock`. With status 200 the body is the plaintext; on failure it is JSON `{"reason": ..., "detail": ...}`.

**The request must come from a process in the application's own service (`app-<app>.service`).** A `curl` from a root shell or from another service on the instance gets `403 unknown-caller`, which is expected. The directory `demo/clients/` has complete examples in curl, Python and Go (they print only the sha256 and the length, not the plaintext). What was tested: the curl way is used by the end-to-end tests all the time [measured]; the Python way is the same as the demo application `demo-app`, used by the smoke test of every deployment [measured]; the Java example below ran on a scheme A instance [measured, see the end of the Java section]; the Go example was not run on an instance [inferred].

Shell (for debugging, `demo/clients/curl.sh`):

```bash
curl -s --unix-socket /run/keyd/sock/keyd.sock http://localhost/v1/secrets/datasource.credential
```

Python (standard library only, `demo/clients/client.py`):

```python
import http.client, socket

class UnixHTTPConnection(http.client.HTTPConnection):
    def __init__(self, path, timeout=60):
        super().__init__("localhost", timeout=timeout)
        self._path = path
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self._path)

def get_secret(name: str) -> bytes:
    c = UnixHTTPConnection("/run/keyd/sock/keyd.sock")
    c.request("GET", f"/v1/secrets/{name}")
    r = c.getresponse(); body = r.read(); c.close()
    if r.status != 200:
        raise RuntimeError(f"keyd {r.status}: {body.decode(errors='replace')}")
    return body          # keep it in memory only

db_secret = get_secret("datasource.credential").decode()
```

Go (standard library only, `demo/clients/client.go`):

```go
client := &http.Client{
    Timeout: 60 * time.Second,
    Transport: &http.Transport{
        DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
            var d net.Dialer
            return d.DialContext(ctx, "unix", "/run/keyd/sock/keyd.sock")
        },
    },
}
resp, err := client.Get("http://localhost/v1/secrets/datasource.credential")
if err != nil { return err }
defer resp.Body.Close()
body, _ := io.ReadAll(resp.Body)
if resp.StatusCode != http.StatusOK { return fmt.Errorf("keyd %d: %s", resp.StatusCode, body) }
password := string(body)
```

Java (JDK 16 or newer, standard library only):

```java
import java.io.ByteArrayOutputStream;
import java.net.StandardProtocolFamily;
import java.net.UnixDomainSocketAddress;
import java.nio.ByteBuffer;
import java.nio.channels.SocketChannel;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;

public final class Keyd {
    public static byte[] get(String name) throws Exception {
        try (SocketChannel ch = SocketChannel.open(StandardProtocolFamily.UNIX)) {
            ch.connect(UnixDomainSocketAddress.of("/run/keyd/sock/keyd.sock"));
            String req = "GET /v1/secrets/" + name + " HTTP/1.0\r\nHost: localhost\r\n\r\n";
            ch.write(ByteBuffer.wrap(req.getBytes(StandardCharsets.US_ASCII)));
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            ByteBuffer buf = ByteBuffer.allocate(8192);
            while (ch.read(buf) != -1) { out.write(buf.array(), 0, buf.position()); buf.clear(); }
            byte[] all = out.toByteArray();
            int sep = -1;
            for (int i = 0; i + 3 < all.length; i++)
                if (all[i] == '\r' && all[i + 1] == '\n' && all[i + 2] == '\r' && all[i + 3] == '\n') { sep = i; break; }
            if (sep < 12) throw new IllegalStateException("bad response from keyd");
            int status = Integer.parseInt(new String(all, 9, 3, StandardCharsets.US_ASCII));   // "HTTP/1.0 200 OK"
            byte[] body = Arrays.copyOfRange(all, sep + 4, all.length);
            if (status != 200)
                throw new IllegalStateException("keyd " + status + ": " + new String(body, StandardCharsets.UTF_8));
            return body;
        }
    }
}
```

Usage (fetch once at start-up):

```java
String pw = new String(Keyd.get("datasource.credential"), StandardCharsets.UTF_8);
```

With Spring Boot you can fetch it before the DataSource is built and set `spring.datasource.password`.

Another way that works: call the `curl` of the image (`curl-minimal`, part of AL2023) with `ProcessBuilder`. The child process is in the same service (same cgroup) as the JVM, so keyd still identifies it as `app-<app>.service`. All of these options are needed: `--disable` (do not read `.curlrc`), `--noproxy '*'` and `--proxy ''` (no proxy even if variables such as `HTTP_PROXY` are set), `--unix-socket`, `--max-time` (do not wait for ever if keyd hangs), and `--write-out` to append the status code after the body:

```java
List<String> cmd = List.of("/usr/bin/curl", "--disable", "--silent", "--noproxy", "*", "--proxy", "",
    "--unix-socket", "/run/keyd/sock/keyd.sock", "--max-time", "10", "--request", "GET",
    "--write-out", "\n%{http_code}", "http://localhost/v1/secrets/" + name);
Process p = new ProcessBuilder(cmd).start();
byte[] out = p.getInputStream().readAllBytes();   // body + "\n" + status code
p.waitFor();
// after the last '\n' is the status code, before it is the body; when the code is not 200 the body is {"reason": ..., "detail": ...}
```

(The arguments of `ProcessBuilder` do not go through a shell, so `*` and the empty string reach curl as they are, without quotes.) [measured] `nitro-demo` uses this form.

> [measured] (scheme A prod instance, Corretto 21.0.12) `Keyd.get` was put as it is into a `KeydCheck.java` (with a `main` that prints only the sha256 and the length) and run in `app-trade-svc.service` with `java KeydCheck.java trade-svc` (source-file mode, which works with the headless package); it returned 200, the sha256 equalled the one before encryption, and keyd recorded one allow. Before JDK 16 there is no `UnixDomainSocketAddress`.

Recommendations:

- One request takes about 0.6 seconds [measured: p50 578-591 ms]. **Fetch it once at start-up and keep it only in memory.** Do not write it to disk, to logs or to environment variables, and do not fetch it for every request.
- **The data disk of the instance is empty at every boot**: it is encrypted with a random key at every boot and formatted again (mounted at `/var/lib/nitrotpmec2`). Writes to the root go to memory and are lost after a reboot. Put data that must persist into a database, S3 or other storage.
- The application runs as `DynamicUser` (a temporary user each time); do not depend on a fixed uid or a home directory.

## Verification (the positive case works, the negative cases must fail)

| Scenario | Expected | How to see it |
|---|---|---|
| The application's own service reads its own secret | `200` | Scheme B: the keyd allow line of `release.sh --check`; both schemes: the keyd allow / deny statistics of `lp/biz/node-health.sh --console <instance>` |
| Another application reads this secret | `403 kms-denied` (`InvalidCiphertextException`) | The log of the application itself |
| A root shell on the instance or another service runs `curl` directly | `403 unknown-caller` | `curl --unix-socket ...` on a lab instance |
| Scheme B: an unsigned or changed package | The launcher refuses, the application does not start | `{"event": "deploy", "result": "deny", "reason": "bad-signature" / "bad-artifact"}` on the serial console / in the journal |
| A modified AMI | `403 kms-denied` (`AccessDeniedException`) | The serial console evidence |

## Common errors

| Symptom | Cause | What to do |
|---|---|---|
| `curl: (7)`, cannot connect to the socket | The process is not in `app-<app>.service` (the socket directory is not mounted), or keyd did not start | Scheme B starts with the launcher; scheme A uses the generated service. See items 1 and 2 of [node-health-check.md](node-health-check.md) |
| `404 unknown-secret` | The name is not valid (`/`, `..`, too long and so on) | Follow the name rules above |
| `500 internal` with `ResourceNotFoundException` in the detail | This name is not sealed yet | `lp/biz/seal.sh --app <app> --secret <name>`; confirm with `aws secretsmanager describe-secret --secret-id nitrotpmec2/<s>-<name>` |
| The application restarts all the time (`activating (auto-restart)`) and `own apps` at the end of the deployment is a WARN | Most likely the secret it reads at start-up is not sealed (see the row above), or it writes to a read-only directory (for example `./logs`) | See "Limits of the runtime environment (scheme A)": after sealing run `systemctl restart app-<app>` or replace the instance; move logs to `/tmp` or stdout |
| An AWS SDK call in the application reports missing credentials | IMDS is open only to root (keyd); the application has no AWS credentials | Read secrets through keyd; see "Limits of the runtime environment (scheme A)" |
| `403 unknown-caller` | The request does not come from a registered `app-<app>.service` | Read from the application's own process |
| `403 not-allowed` | Scheme A: this name belongs to another application (for example `wallet`, `web`) | Use another name |
| `403 kms-denied`, `InvalidCiphertextException` | `--app` at encryption time differs from the application that reads | Seal again with the right `--app` (`--reseal`) |
| `403 kms-denied`, `AccessDeniedException` | The instance did not pass the attestation: PCR mismatch, wrong role or VPC | The operator runs `lp/10-deploy.sh --only verify-pcr` |
| `500 tpm-error` | The TPM failed to produce an attestation document | Retry; if it persists, read the keyd log |
| A scheme B application did not start | The launcher refused the release package, or the application is not in the list | The `{"event": "deploy", ...}` line on the serial console / in the journal; for `reason` see `lp/README-lp.md` 3.5 |

The full error reference is in `lp/README-lp.md` 3.5.

## What to do after a change

| Change | Scheme A (default) | Scheme B |
|---|---|---|
| New version (code changed, application name unchanged) | Change `lp/apps/<app>/` and run `lp/10-deploy.sh` again (rebuilds the AMI) | `release.sh --version <new-version>`; no AMI rebuild, secrets need not be sealed again |
| Change a password | `seal.sh --reseal`, then replace the instance (or run the deployment again) | `seal.sh --reseal` (or `release.sh --secret ... --reseal`), then make the application read it again: `release.sh --app <app> --rollback <current-version>` (does not change `current.json`, only replaces the instance) |
| New application | Put it under `lp/apps/`, add it to `APPS`, run `lp/10-deploy.sh` again | Add it to `APPS`, run `lp/10-deploy.sh` once (rebuilds the AMI), then use `release.sh` |
| Add a runtime (for example Java) | `EXTRA_PACKAGES`, run `lp/10-deploy.sh` again (rebuilds the AMI) | Same |
| Upgrade keyd / the launcher / change the signing key | Rebuild the AMI | Rebuild the AMI (run `lp/10-deploy.sh` again); after a change of the signing key all release packages must be signed again |

## Security mechanism and production hardening

Who can sign release packages, who can write the bucket and `current.json`, the limits of instance root and SSM sessions, the fact that the ops role and the account administrators are a root of trust, who can encrypt, which audit alarms to set up, and a checklist before go-live are in [security-and-hardening.md](security-and-hardening.md). **Have your security team go through the checklist of that document before you go to production.**
