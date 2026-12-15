# Outbound destinations (listed from known dependencies, [inferred], not measured)

Use case: your outbound traffic goes through a **domain allow-list** (a firewall, Network Firewall or a proxy that allows by domain name). This document lists, for the three kinds of machines, the domains that deployment and operation access.

**How the list was made** [inferred]: from the AWS CLI / SDK services that the scripts and the image really call, and from the package repository address in the KIWI build description. It was **not measured with Route 53 Resolver query logs** (the VPC of the test environment was shared, and query logging was not turned on in it). The EKS sample in this series was measured in the same way (same build host toolchain, same AL2023 package repository); where this document agrees with it, that is noted. When you deploy for the first time, turn on Resolver query logging once in your VPC and tighten the list with the real result.

**Replace the placeholders:** `<region>` is your Region, `<account>` is your account id, `<PREFIX>` is the prefix in `lp.env` (default `nitrotpmec2`).

**VPC endpoints can replace outbound access.** Every AWS service endpoint `*.<region>.amazonaws.com` below can be replaced by an interface VPC endpoint with private DNS (S3: a gateway endpoint or an interface endpoint), and then it does not need to be on the outbound allow-list. Only the AL2023 package repository that the build host uses (`cdn.amazonlinux.com`) must go out through NAT; its packages are actually downloaded from an S3 bucket, and an S3 gateway endpoint can cover that part too [inferred]. For production, create at least an interface VPC endpoint for KMS and consider an `aws:SourceVpce` condition in the key policy (this sample uses `aws:Ec2InstanceSourceVpc` and creates no endpoint).

## 1. Build host (`BUILDER_SUBNET`, outbound through NAT): the only machine that needs addresses outside AWS

**GitHub is not needed.** The build host does two things: install pinned build tools with dnf (`kiwi-cli`, `veritysetup`, `erofs-utils`, `aws-nitro-tpm-tools` and others, `infra/20-build.sh`), and build the image with KIWI from the AL2023 package repository (`image/common/appliance.kiwi`). The build input is sent from the ops machine through SSM Run Command and the result comes back through SSM, **without any S3 hop**.

| Domain | Purpose | Basis |
|---|---|---|
| `cdn.amazonlinux.com` | The mirror list of the AL2023 repository: used by `dnf install` on the build host and by the KIWI image build (the KIWI description has `https://cdn.amazonlinux.com/al2023/core/mirrors/<version>/$basearch/mirror.list`) | [inferred] from the build description; measured in the EKS sample |
| `al2023-repos-<region>-*.s3.dualstack.<region>.amazonaws.com` | The real download address of AL2023 packages (the S3 bucket that the mirror list points to; the bucket name suffix differs by Region) | [inferred]; measured in the EKS sample in `ap-northeast-1`; for other Regions allow it by wildcard, or run `dnf makecache` in your Region first and look at the real address |
| `time.aws.com` | Time synchronization (NTP, UDP 123) fallback; the system prefers the link-local address `169.254.169.123` | [inferred]; measured in the EKS sample |
| `ssm.<region>.amazonaws.com`, `ssmmessages.<region>.amazonaws.com`, `ec2messages.<region>.amazonaws.com` | SSM agent: receives Run Command from the ops machine and returns the output | [public docs] requirements of the SSM agent |
| `ec2.<region>.amazonaws.com` | `image/upload-raw.sh`: create and attach the volume, snapshot, register the AMI, `aws ec2 wait` | [inferred] from the script |

## 2. Instances (`SUBNETS`, NitroTPM instances in the ASG)

Only AWS service endpoints:

| Domain | Purpose | When needed |
|---|---|---|
| `kms.<region>.amazonaws.com` | keyd calls KMS Decrypt with the NitroTPM attestation | Always |
| `secretsmanager.<region>.amazonaws.com` | keyd reads the ciphertext | Always |
| `s3.<region>.amazonaws.com`, `<PREFIX>-<account>-<region>.s3.<region>.amazonaws.com` | The launcher downloads signed release packages (boto3 uses the virtual-host form of the bucket address by default [inferred]) | Scheme B |
| `ssm.<region>.amazonaws.com`, `ssmmessages.<region>.amazonaws.com`, `ec2messages.<region>.amazonaws.com` | SSM agent (`lp/biz/release.sh --rollout restart`, `--check`, login for troubleshooting) | Only with `ENABLE_SSM=true` (lab image); the prod image has no SSM agent |
| `time.aws.com` | Time synchronization fallback (as above) | Optional |

[measured] Only connectivity itself was tested: `lp/biz/node-health.sh` on a lab instance got an HTTP status code from the `kms`, `secretsmanager` and `s3` endpoints. That shows that they are reachable (through NAT) in the test environment; it does not show that the instance accesses only these addresses.

Instances do not need STS: keyd and the launcher use the instance role credentials that IMDS provides (IMDS is the link-local address `169.254.169.254` and does not go out; the nftables rule on the instance lets only root reach it).

## 3. Ops machine

Only AWS service endpoints (the AWS CLI services used by the scripts in `lp/`, `infra/` and `ci/`):

| Domain | Purpose |
|---|---|
| `sts.<region>.amazonaws.com` | Calling identity (at the start of every script) |
| `iam.amazonaws.com` | Roles, instance profiles, `SimulatePrincipalPolicy` (IAM is a global endpoint) |
| `ec2.<region>.amazonaws.com` | Subnets, routes, instance types, AMIs, the build host, launch templates, security groups, serial console output |
| `autoscaling.<region>.amazonaws.com` | Create and update the ASG, terminate an instance in the ASG |
| `kms.<region>.amazonaws.com` | Signing key, release key, `Encrypt` (seal secrets), `Sign` (cosign calls it through `awskms://`) |
| `secretsmanager.<region>.amazonaws.com` | Write ciphertext |
| `s3.<region>.amazonaws.com`, `<PREFIX>-<account>-<region>.s3.<region>.amazonaws.com` | Scheme B: create the bucket, upload release packages and `current.json` |
| `ssm.<region>.amazonaws.com` | `SendCommand` to the build host (and lab instances) and fetching the result; public parameters (AL2023 AMI) |
| `tagging.<region>.amazonaws.com` | Look up resources by tag during cleanup |
| `servicequotas.<region>.amazonaws.com` | env-check reads the managed policy quota (if it cannot, it uses the default; not required) |

If the ops machine itself is managed by SSM, add `ssmmessages.<region>.amazonaws.com` and `ec2messages.<region>.amazonaws.com` (that is the SSM agent of the ops machine itself and has nothing to do with this solution).

The administrator machine also needs `access-analyzer.<region>.amazonaws.com` (`validate-policy` of `apply-policies.sh`) and `servicequotas.<region>.amazonaws.com`.

**Can stay blocked:**

- `tuf-repo-cdn.sigstore.dev` and other Sigstore addresses: `cosign sign-blob` uses `--tlog-upload=false` and a private key in KMS, and verification uses a local public key, so by design it does not contact Sigstore. In the EKS sample, blocking `tuf-repo-cdn.sigstore.dev` did not stop signing (same cosign 2.6.x) [measured there]; it was not repeated for this sample [inferred].
- `github.com`, `*.githubusercontent.com`: no machine needs them.

## 4. Notes on proxies

The lists above are for the **transparent** mode: a firewall allows by domain name or SNI and the machines need no configuration. The scripts are written for this mode.

If you use an **explicit HTTP proxy** (`HTTPS_PROXY` must be set to go out), `dnf` and KIWI and the SSM agent on the build host, and keyd and the launcher (boto3) on the instances, all need the proxy configured, and `NO_PROXY` for the AWS endpoints (if you use VPC endpoints) and for `169.254.169.254`. The root file system of an instance is read-only and measured in PCR4, so the proxy setting has to be written into the image (and a change is a new PCR4). The scripts do **not** handle proxies today [inferred, not tested].
