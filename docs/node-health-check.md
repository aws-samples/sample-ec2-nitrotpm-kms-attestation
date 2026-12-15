# NitroTPM instance health check (EC2)

The text uses the default prefix `nitrotpmec2` (the evidence prefix is `NITROTPMEC2-EVIDENCE` in capitals); if you changed the prefix, use yours.

Evidence tags: [measured] observed in a test run, [public docs] from AWS documentation, [inferred] reasoning or not tested.

There are two kinds of instance, and they are checked in different ways:

| Image | `lp.env` | Can you log in? | How to check |
|---|---|---|---|
| **prod** (default) | `ENABLE_SSM=false` | No: no SSH, no SSM, no cloud-init, no login of any kind | On the **ops machine**, read the serial console boot evidence of the instance: `lp/biz/node-health.sh --console <instance-id>` |
| **lab** | `ENABLE_SSM=true` | Yes: SSM (a session is root) | Run `node-health.sh` as root **on the instance**; `--console` works too |

> **Note:** an SSM session is root on the instance. It can read secrets that are decrypted in memory and can impersonate the service of any application to fetch secrets, and neither the PCRs nor KMS see that someone logged in. When you troubleshoot, only look, and leave the session when you are done. For production, set `ENABLE_SSM` back to `false` after troubleshooting and deploy again.

## The conclusion at a glance: the one-command check script

The script `lp/biz/node-health.sh` is read-only. It prints `[OK]`, `[WARN]` and `[FAIL]` lines, and its last line is `RESULT: OK` or `RESULT: FAIL`; the exit code is 0 = OK, 1 = FAIL, 2 = usage error. **Copy it from the repository files and not from a PDF or a web page:** long lines can be wrapped automatically and then the pasted script fails.

Find the expected PCR4 on the ops machine: `grep -E '^[AB]_(PROD|LAB)_PCR4=' .state/state.env` (scheme B prod is `B_PROD_PCR4`, lab is `B_LAB_PCR4`; scheme A uses `A_`).

### Way 1: read the serial console on the ops machine (prod and lab)

```bash
lp/biz/node-health.sh --console <instance-id>                 # the expected PCR4 is taken from .state/ by the AMI of the instance
lp/biz/node-health.sh --console <instance-id> <expected-PCR4>    # or give it yourself
```

Run it in the repository root (it reads `lp/lp.env` and `.state/`). The instance id (the ASG is `<PREFIX>-<s>-asg`, for example `nitrotpmec2-b-asg` for scheme B):

```bash
aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names nitrotpmec2-b-asg \
  --query 'AutoScalingGroups[0].Instances[].InstanceId' --output text
```

The console evidence is printed for the first time about 1-2 minutes after each boot and then **every 3 minutes** (the `seq=<n>` in the begin line grows; the script takes the last complete block, and application output no longer goes to the console, so the evidence is not pushed out). What you see is "the state at the time of the last print": services, PCRs, read-only root, data disk, IMDS guard, the allow / deny statistics of keyd in this boot, the launcher registry; network connectivity at run time is not visible.

[measured] (scheme B prod instance, after a release with `release.sh`, run on the ops machine): `RESULT: OK`; the services, keyd allow (1 each for trade-svc / wallet / web), PCR4 equal to `.state/`, PCR12 / PCR13 all zeros, read-only root, data disk encryption, IMDS guard, and the versions of the three applications in the launcher registry were all `[OK]`.

### Way 2: run as root on a lab instance (`ENABLE_SSM=true`)

The root file system of the instance is read-only, so send the script over SSM and run it in `/tmp` (`/tmp` is in memory and is gone after a reboot). Use the small SSM tool of the repository (the ops policy allows `SendCommand` to instances with `Project=nitrotpmec2`):

```bash
P4=$(sed -n 's/^B_LAB_PCR4=//p' .state/state.env)
{ echo "set -- $P4"; cat lp/biz/node-health.sh; } > /tmp/nh.sh       # the expected PCR4 becomes the first argument
AWS_DEFAULT_REGION=<REGION> sh infra/ssm-run.sh <instance-id> /tmp/nh.sh
```

([inferred] The form "put a line `set --` in front of the script to pass an argument" follows the usage of `infra/ssm-run.sh` and was not tested separately; the test ran the same script as root over SSM.)

Or log in with Session Manager (this needs `ssm:StartSession`, which the ops policy does not have), then `sudo -i`, paste the content of `lp/biz/node-health.sh` as `/tmp/node-health.sh`, and run `bash /tmp/node-health.sh <expected-PCR4>`.

[measured] (scheme B lab instance, run as root over SSM; PCR4 shortened):

```
== 0. node
       PREFIX nitrotpmec2, scheme b; build-info: ... scheme=b profile=lab keyd_tree_sha256=...
== 1. services
[OK]   nitrotpmec2-imds-guard: active
[OK]   nitrotpmec2-data-disk: active
[OK]   keyd: active
[OK]   nitrotpmec2-launcher: active
[OK]   amazon-ssm-agent: active
[OK]   app-trade-svc.service: active/running
[OK]   app-wallet.service: active/running
[OK]   app-web.service: active/running
[OK]   no failed systemd unit
== 2. keyd
[OK]   socket /run/keyd/sock/keyd.sock exists
[OK]   keyd has not restarted in this boot
       last hour: allow 6 times, deny 0 times
       trade-svc: allow 2 times
       wallet: allow 2 times
       web: allow 2 times
== 3. TPM and PCR
[OK]   /dev/tpmrm0 exists
       PCR4  = ecde5d6e1c3d9346...
[OK]   PCR4 matches the expected value
[OK]   PCR12 is all zeros
[OK]   PCR13 is all zeros
== 4. read-only root and data disk
[OK]   verityroot verification state V (no tampering found)
[OK]   root image is mounted read-only on verityroot
[OK]   /var/lib/nitrotpmec2 is on the encrypted data disk
[OK]   nitrotpmec2-data is dm-crypt
[OK]   IMDS guard: access to 169.254.169.254 by non-root is dropped
       data disk used 1% (175M/20G)
       memory available 6997 MiB of 7756 MiB (writes to the root go to memory)
== 5. network and identity
[OK]   instance role: nitrotpmec2-b-lab-role
[OK]   kms.<region>.amazonaws.com reachable (HTTP 404)
[OK]   secretsmanager.<region>.amazonaws.com reachable (HTTP 404)
[OK]   s3.<region>.amazonaws.com reachable (HTTP 307)
== 6. app versions (launcher registry)
[OK]   trade-svc 1.0.2 (app-trade-svc.service, sha256 5ec3bd66273a...)
[OK]   wallet 1.0.0 (app-wallet.service, sha256 ac9d9527a1dc...)
[OK]   web 1.0.0 (app-web.service, sha256 ac9d9527a1dc...)

RESULT: OK
```

Scheme A has no launcher and no item 6. The output of the `--console` way also has lines for "image scheme / profile", "the cosign public key in the image = `.state/cosign.pub`" (scheme B), "no openssh-server / cloud-init" and "the prod image does not run SSM".

## What the serial console boot evidence contains

You can see it without logging in:

```bash
aws ec2 get-console-output --instance-id <instance-id> --latest --query Output --output text | grep NITROTPMEC2-EVIDENCE
```

An evidence block starts with `begin <time> boot_id=...` and ends with `end`. Its content:

| Field | Meaning |
|---|---|
| `build-info:` | Build information: `scheme=a|b`, `profile=prod|lab`, directory hashes of keyd / application code |
| `cmdline:` | The kernel command line (with the dm-verity root hash; covered by PCR4) |
| `tpm2_pcrread sha384:0,4,7,12,13` | The PCR values of this boot |
| `findmnt /`, `findmnt /var/lib/nitrotpmec2` | The root is an overlay (the lower layer is the read-only verity image); the data disk is mounted from `/dev/mapper/nitrotpmec2-data` |
| `dmsetup table` | `verityroot` (verity) and `nitrotpmec2-data` (crypt; the key parameters are not printed) |
| `data disk: ...` | The underlying device of the data disk and the format log of this boot |
| `is-active <service>:` | `nitrotpmec2-imds-guard`, `nitrotpmec2-data-disk`, `keyd`, `nitrotpmec2-launcher` (B), `amazon-ssm-agent`, every `app-*` |
| `systemctl --failed:` | Failed services (empty when normal) |
| `keyd socket:` | The socket file |
| `sha256 baked files:` | sha256 of the keyd configuration, of `cosign.pub` and the application list `apps.json` of scheme B; directory hashes of keyd, the launcher and the scheme A application directory |
| `registry:` | Scheme B: the launcher registry (service name, version and sha256 of every application) |
| `keyd MainPID=... status:` | The capabilities of keyd (must be all zeros), `NoNewPrivs: 1`, `Seccomp: 2` |
| `nft list table inet nitrotpmec2` | The IMDS guard rule: traffic of non-root to `169.254.169.254` is dropped |
| `rpm -q amazon-ssm-agent`, `rpm -q openssh-server cloud-init` | On the prod image they must be "not installed" |
| `keyd journal (last 5):` | The last 5 log lines of keyd |
| `keyd results per app (this boot):` | The number of allow / deny per application in this boot, for example `keyd allow app=trade-svc n=1` |
| `restarts app-<app>.service: <n>` | How often systemd restarted this application automatically in this boot (above 0 usually means a failed start in a loop; a manual `systemctl restart` resets it) |
| `keyd last app=<app> result=...`, `keyd last-deny app=<app> secret=... reason=... detail=...` | The last keyd result of each application in this boot and the reason of the last deny (for example `reason=internal` with `ResourceNotFoundException` in the detail = the secret is not sealed yet); only the secret name and the error, never the value. From this `node-health.sh --console` gives a WARN for your own applications and the fix command with `lp/biz/seal.sh` |

The output of the demo applications (`{"event": "demo", ...}`, with `CONSOLE=true` in `app.env`) and the deployment records of the launcher (`{"event": "deploy", "app": ..., "result": "allow|deny", "reason": ...}`) are printed on the serial console too; the output of your own applications goes only to the journal by default (`journalctl -u app-<app> -b`).

## Item-by-item checks (by hand, as root on a lab instance)

### 1. Service state

```bash
systemctl is-active keyd nitrotpmec2-launcher nitrotpmec2-data-disk nitrotpmec2-imds-guard amazon-ssm-agent
systemctl list-units --all 'app-*'
systemctl --failed
```

| Service | Purpose | When it is not active |
|---|---|---|
| `keyd` | Hands secrets to applications | Applications cannot read secrets (`curl: (7)`). See `journalctl -u keyd -b -n 50` |
| `nitrotpmec2-launcher` (scheme B) | At boot downloads, verifies and deploys release packages, then exits (oneshot, stays active) | Applications are not deployed. See the `{"event": "deploy", ...}` lines of `journalctl -u nitrotpmec2-launcher -b` |
| `nitrotpmec2-data-disk` | Encrypts and formats the data disk with a random key at every boot | keyd, the launcher and applications do not start (they depend on the data disk) |
| `nitrotpmec2-imds-guard` | nftables: non-root cannot reach IMDS | The launcher and applications do not start (they depend on this guard) |
| `app-<app>.service` | The application itself (scheme A: in the image; scheme B: started by the launcher with `systemd-run`) | See `journalctl -u app-<app> -b` |
| `amazon-ssm-agent` | SSM login (only in the lab image) | - |

### 2. keyd log

One JSON line per request: `pid`, `secret`, `unit`, `app`, `result` (allow / deny), `reason`, `detail`, and the time `ms`. Plaintext never appears in the log.

```bash
journalctl -u keyd --since -1h -o cat --no-pager | tail -20
journalctl -u keyd --since -1h -o cat --no-pager | grep '"result": "deny"' | tail -10
journalctl -u keyd --since -1h -o cat --no-pager | grep -o '"ms": [0-9]*' | awk '{s+=$2;n++} END{if(n) print n" requests, average "int(s/n)" ms"}'
```

| `reason` | Meaning |
|---|---|
| `unknown-caller` | The caller is not a registered `app-<app>.service` (common when you run curl directly on the instance) |
| `not-allowed` | Scheme A: this name belongs to another application |
| `kms-denied` | KMS refused: `InvalidCiphertextException` = the application at encryption time is wrong; `AccessDeniedException` = PCR, role or VPC do not match (see item 3) |
| `unknown-secret` | The name is not valid |
| `tpm-error` | The TPM failed to produce an attestation document |
| `internal` | Another server-side error; see `detail` (`ResourceNotFoundException` = the secret is not sealed yet) |

### 3. TPM and PCR

```bash
ls -l /dev/tpmrm0
flock /run/keyd/tpm.lock env TPM2TOOLS_TCTI=device:/dev/tpmrm0 tpm2_pcrread sha384:4,7,12,13
```

- `flock` takes the lock that keyd uses, so that you do not compete with an attestation request in progress for the TPM.
- **PCR4** must equal the expected value in `.state/state.env` on the ops machine; **PCR12 and PCR13** must be all zeros. If one of them differs, KMS refuses to decrypt and the application reads `403 kms-denied`. What PCRs mean is explained in [security-and-hardening.md](security-and-hardening.md), 1.1.
- On the ops machine the deployment script can also compare: `lp/10-deploy.sh --only verify-pcr`.

### 4. Read-only root and data disk

```bash
dmsetup status verityroot                          # the last column V = verification fine; C = tampering found (configured to panic the kernel when found)
findmnt /run/overlay/rootfsbase                    # the root image: /dev/mapper/verityroot, read-only (ro)
findmnt /                                          # overlay: the read-only image above plus a writable layer in memory
findmnt /var/lib/nitrotpmec2                       # must be on /dev/mapper/nitrotpmec2-data (the encrypted data disk)
dmsetup table nitrotpmec2-data | cut -d' ' -f1-3   # only the first 3 columns; do not print the key parameters
nft list table inet nitrotpmec2                    # the IMDS guard
```

- `/` shows an overlay; this is normal. The real system files are on the read-only `verityroot`, and every block that is read is verified. What is written to `/` lands in memory, is gone after a reboot, and uses memory.
- The data disk is encrypted again with a random key and formatted again at every boot, so **its data is empty after a reboot**; this is by design.

### 5. Network and identity

```bash
TOKEN=$(curl -s -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' http://169.254.169.254/latest/api/token)
curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/iam/security-credentials/   # nitrotpmec2-b-role (lab: -b-lab-role)
for h in kms secretsmanager s3; do curl -s -o /dev/null -w "$h %{http_code}\n" --connect-timeout 5 https://$h.<REGION>.amazonaws.com/; done
```

Any HTTP status code (for example 404 or 307) means that the network works; `000` means no connection, so check the outbound allow-list or the VPC endpoints (`lp/docs/egress-allowlist.md`). Only root can reach IMDS: if you run the curl above as another user it times out, which is the IMDS guard at work.

### 6. Scheme B: application versions

```bash
python3 -m json.tool /run/keyd/registry.json                 # launcher registry: service name to application, version, sha256
journalctl -u nitrotpmec2-launcher -b -o cat --no-pager | grep '"event": "deploy"'
```

The `reason` when the launcher refuses to deploy: `bad-signature` (no signature, or a wrong one), `bad-artifact` (the tarball was replaced), `bad-manifest` (the manifest is wrong or not in the application list), `fetch-failed` (download failed: the old version of this application is stopped, fail-closed), `start-failed`.

### 7. End to end: can the application read

A direct curl to the socket on the instance **gets `403 unknown-caller`, and that is normal**: keyd accepts only the service of the application itself. For an end-to-end check, read the log of the application itself, or look at the allow of this application in the keyd log (item 2); in scheme B you can also use `lp/biz/release.sh ... --check` on the ops machine (an already published version skips the upload and only does the replacement and the check).

## What you can check from the ops machine without logging in

| What | Command |
|---|---|
| The ASG and its instances | `aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names nitrotpmec2-b-asg --query 'AutoScalingGroups[0].[LaunchTemplate.Version,Instances[].[InstanceId,LifecycleState,HealthStatus]]'` |
| Boot evidence | `lp/biz/node-health.sh --console <instance-id>`, or `aws ec2 get-console-output --instance-id <instance-id> --latest --query Output --output text \| grep NITROTPMEC2-EVIDENCE` |
| Whether PCRs equal the reference values | `lp/10-deploy.sh --only verify-pcr` |
| Whether SSM is online (lab) | `aws ssm describe-instance-information --filters Key=InstanceIds,Values=<instance-id> --query 'InstanceInformationList[0].PingStatus'` |
| KMS denial events | `AccessDenied` of `Decrypt` on the release key in CloudTrail (see [security-and-hardening.md](security-and-hardening.md), 2.8) |

The boot evidence is printed after boot and then every 3 minutes (its content is the service state at that moment, the keyd statistics accumulated in this boot, and the number of automatic restarts of each application). Finer problems at run time are found with the keyd log (lab), the log of the application itself (`journalctl -u app-<app> -b`) and CloudTrail.

## Common problems and what to do

| Symptom | Possible cause | What to do |
|---|---|---|
| `keyd` is not active | It cannot read its configuration at start-up, or the data disk did not come up | `journalctl -u keyd -b --no-pager`, and look at the error at the top. **Do not change files on the instance**: the root is read-only, and a change is gone after a reboot |
| A scheme B application did not start | The launcher refused the release package, or the S3 download failed | The `reason` of item 6; `bad-signature` / `bad-artifact` mean that an object in the bucket is not as it was when it was signed: use `lp/biz/release.sh --rollback` or release again |
| PCR4 differs from the reference value | The instance does not run the approved AMI (the ASG was changed by hand, or the image was rebuilt but the key policy was not updated) | Run `lp/10-deploy.sh` on the ops machine; it aligns the ASG and the release key with the current build |
| Many `kms-denied` in the log | The application at encryption time was wrong for some application, or the PCRs do not match | Compare `app`, `secret` and `detail` in the log, then look at item 3 |
| `--console` says "no complete evidence block on the console yet" | The instance has just booted (the evidence is printed about 1-2 minutes later) | Try again later |
| A single request takes more than 3 seconds | Several applications start at the same time and queue at the TPM step (attestation is serial per instance); or KMS or the network is slow | Look at `ms` in the keyd log; make applications fetch once at start-up and keep it in memory |
| Memory keeps falling | Someone wrote a large file to `/` (it is written to memory) | Find and delete it, or replace the instance in the ASG |
