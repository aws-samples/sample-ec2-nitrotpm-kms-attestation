# lp: least-privilege deployment guide (administrator / operator / application owner)

This guide is for the case where you deploy the NitroTPM secret-release solution on EC2 (Attestable AMI + `keyd` + AWS KMS) into your own VPC using one restricted set of permissions instead of administrator rights. Three roles each read one part:

| Role | What they do | Read |
|---|---|---|
| Administrator | One time: creates the permissions boundary and the ops permissions and attaches them to an existing role of the ops machine; can undo it later | Part 1 |
| Operator | On the ops machine (Amazon Linux 2): prepares the tools, fills in `lp/lp.env`, runs `lp/10-deploy.sh`, cleans up | Part 2 |
| Application owner | Scheme A (default): puts the application under `lp/apps/` and runs the deployment again; scheme B (`SCHEME=b`): releases with `lp/biz/release.sh`; both schemes seal secrets with `lp/biz/seal.sh`, and the application process reads them over a Unix socket | Part 3 |

Part 4 lists manual checks (command and expected output); Part 5 lists known limits. Numbers come from one test environment: `ap-northeast-1`, `m8a.large`, an ops machine that was an Amazon Linux 2 instance managed only through SSM and that had only the lp policies plus two pre-existing policies. Anything that was not tested in your Region or setup is marked in the text. Evidence tags: [measured] observed in a test run, [public docs] from AWS documentation, [inferred] reasoning or not tested.

Evidence that a deployment produces in your environment (build, upload, ASG, key policy) is written to `lp/out/run/`. It does not overwrite the evidence of the test scripts under `tests/out/`. Both directories are in `.gitignore`.

Conventions: `<PREFIX>` (also written `<P>`) defaults to `nitrotpmec2`; `<s>` is scheme `a` or `b`, and the default is scheme A (`SCHEME=a`; write `SCHEME=b` for scheme B). Every resource that is created has a name that starts with `<PREFIX>-` (the S3 bucket, scheme B only, is `<PREFIX>-<account>-<region>`; KMS aliases are `alias/<PREFIX>-*`; secrets are `<PREFIX>/<s>-<name>`) and carries the tag `Project=<PREFIX>`.

---

## Part 1: administrator

### 1.1 The permission files

| File (template) | Becomes | Purpose |
|---|---|---|
| `lp/policy/ops-policy.json.tpl` | Customer managed policies `<PREFIX>-ops`, `<PREFIX>-ops-2`, `<PREFIX>-ops-3`, attached to an **existing** role of the ops machine | All AWS permissions that `lp/00-env-check.sh`, `lp/10-deploy.sh`, `lp/90-cleanup.sh` and `lp/biz/*.sh` need on the ops machine. The purpose of each statement is in `lp/policy/README.md` |
| `lp/policy/boundary-policy.json.tpl` | Customer managed policy `<PREFIX>-boundary`, **attached to no role** | The permissions boundary. Every role that ops creates (build host role, instance roles) must carry it; the effective permissions of such a role are its own policy intersected with the boundary |

**Rendered per scheme.** `lp/admin/apply-policies.sh` renders with `SCHEME` from `lp.env`. For scheme A (default) the policies have no `S3Bucket` and `S3Releases` statements, no signing-key alias `alias/<PREFIX>-sign` in `ReadKmsAlias` / `KmsAlias`, and the boundary has no `InstBSecrets`, `InstBDecrypt`, `InstBReleases` (the scheme B instance role). For scheme B the boundary has no `InstASecrets`, `InstADecrypt`. The templates mark the scheme-specific statements (`lp/policy/README.md`, "Scheme-specific statements"). If you change `SCHEME`, the administrator must run `apply-policies.sh` again. [measured] Scheme A: `-ops` 5473, `-ops-2` 5742, `-ops-3` 2344 characters, boundary 4071 characters and 10 statements. Scheme B: `-ops` 5482, `-ops-2` 5706, `-ops-3` 2980 characters, boundary 4345 characters and 11 statements. `validate-policy` reported 0 findings for all four policies.

An IAM managed policy holds at most 6144 characters (white space not counted). The ops policy does not fit into one, so `apply-policies.sh` splits it by statement order into three (explicit Deny statements first). You end up with three ops managed policies attached to the ops role and one boundary policy that is not attached.

**Read permissions are also narrowed as far as the APIs allow.** The former single read statement (`Resource: *`, including `kms:GetKeyPolicy`) is split into `ReadRegional` (only the List / Describe calls that have no resource-level permissions, listed explicitly and limited to this Region), `ReadKmsOwn` (read only keys tagged `Project=<PREFIX>`), `ReadKmsAlias` (DescribeKey by our aliases), `ReadIamOwn` (read only roles, instance profiles and the boundary with our names), `ReadOpsSelf` (the ops role may read and simulate only itself; the role name is an argument of `apply-policies.sh`) and `ReadSecretsOwn` (only `secret:<PREFIX>/*`). Statements that change or delete resources name explicit ARNs. Which statements still have `Resource: *`, and why, is in `lp/policy/README.md`, "Residual risks".

The policies contain these values from the time of rendering, and **the `lp/lp.env` of the administrator and of the operator must be identical in them**: `PREFIX`, `REGION`, `ACCOUNT`, `VPC`, `SUBNETS`, `BUILDER_SUBNET`, `INSTANCE_TYPE`, `BUILDER_TYPE`, `SCHEME`. If any of them changes, the administrator runs `apply-policies.sh` again. The rendered files are in `lp/policy/rendered/` (they contain real ids; do not commit them).

### 1.2 Why a permissions boundary

Ops creates IAM roles (build host role, instance roles), so it needs `iam:CreateRole`, `iam:PutRolePolicy` and `iam:AttachRolePolicy`. Without a boundary that would allow ops to create an administrator role for itself. The boundary prevents that:

1. `iam:CreateRole` is allowed only for fixed role names: `<PREFIX>-builder-role`, `<PREFIX>-<s>-role` (prod instance) and `<PREFIX>-<s>-lab-role` (instance with `ENABLE_SSM=true`), and the request must carry `iam:PermissionsBoundary=<PREFIX>-boundary`.
2. The ops policy has explicit Deny statements: ops cannot change the boundary policy itself (`CreatePolicyVersion`, `DeletePolicy`, `DeletePolicyVersion`, `SetDefaultPolicyVersion`), and cannot remove or replace the boundary of any role (`DeleteRolePermissionsBoundary`, `PutRolePermissionsBoundary`).
3. `iam:AttachRolePolicy` is allowed only for `AmazonSSMManagedInstanceCore`; `iam:PassRole` only passes these roles, and only to `ec2.amazonaws.com`.
4. The boundary allows only what these roles need, narrowed by role with `aws:PrincipalArn`: the build host role gets the SSM managed-instance actions and the actions on `<PREFIX>` volumes, snapshots and AMIs; the scheme B instance role gets only `GetSecretValue` on `<PREFIX>/b-*`, `kms:Decrypt` on `alias/<PREFIX>-b-release` (the real decrypt conditions, PCR4/12/13, VPC and encryption context, are in the key policy) and `GetObject` on `releases/*` of its own bucket; scheme A is the same with `a`. The build host role cannot get the permissions of an instance role, and the instance role of one scheme cannot get those of the other.

### 1.3 How tags and names limit the permissions

| Kind of action | Limit |
|---|---|
| Read | Wherever the API supports resource-level permissions, the statement names the ARN: KMS keys only if tagged `Project=<PREFIX>` (by alias only DescribeKey), IAM only our roles / instance profiles / boundary and the ops role itself (including `SimulatePrincipalPolicy`), secrets only `<PREFIX>/*` (IAM and secrets by name only, so that a missing object can be reported as missing). Only the List / Describe calls without resource-level permissions (EC2, Auto Scaling, `kms:ListAliases`, `secretsmanager:ListSecrets`, SSM, `tag:GetResources`) use `Resource: *`; they are listed explicitly and limited with `aws:RequestedRegion=<REGION>` |
| **Create** resources (EC2 instances, security groups, launch templates, ASG, KMS keys, secrets, IAM roles / instance profiles) | The request must carry the tag `Project=<PREFIX>`; `aws:TagKeys` may only be `Project` (EC2 and Auto Scaling also allow `Name`); names are limited to `<PREFIX>-*`. `RunInstances` is also limited by instance type (`INSTANCE_TYPE`, `BUILDER_TYPE`), subnet (`SUBNETS`, `BUILDER_SUBNET`), AMI owner (this account and `amazon`) and `ec2:MetadataHttpTokens=required` |
| **Change / delete** existing resources | The resource must already carry `Project=<PREFIX>`, and `aws:RequestedRegion=<REGION>` |
| ASG | Create and update must name the launch template **version number** (`autoscaling:LaunchTemplateVersionSpecified=true`, not `$Latest` / `$Default`); `StartInstanceRefresh` is **not** granted; launch configurations are explicitly denied. Reason: `lp/policy/README.md`, "Why the ASG pins the version number" |
| Tagging after creation | EC2: only at creation (`ec2:CreateAction`). KMS `TagResource` needs the request tag and the existing key tag to be `Project=<PREFIX>`. Auto Scaling / IAM / Secrets Manager tagging needs the existing `Project` tag (if there is one) to be `<PREFIX>`. Result: a foreign resource cannot be tagged into scope |
| S3, KMS aliases, secrets | By name: bucket `<PREFIX>-<ACCOUNT>-<REGION>` and its `releases/*`, `alias/<PREFIX>-sign`, `alias/<PREFIX>-?-release`, `secret:<PREFIX>/*` |

**Permissions that ops deliberately does not get:** `kms:Decrypt` (only an instance that passes the PCR attestation can decrypt), `secretsmanager:GetSecretValue`, `iam:CreatePolicy*`, `ssm:StartSession`, `ec2:CreateVolume` / `CreateSnapshot` / `RegisterImage` (only the build host can do these), `autoscaling:StartInstanceRefresh`, `autoscaling:SetDesiredCapacity`, `ec2:Authorize*`. `kms:Sign` (signing key) and `kms:Encrypt` (release key) are not in the IAM policy of ops; the key policy grants them directly to the ops role that created the key.

### 1.4 Apply

Prerequisites: `lp/lp.env` exists in the repository directory (**the operator fills it in first, see 2.4, and hands it over**); the administrator credentials can use IAM, Access Analyzer and EC2 (`DescribeSubnets`), and preferably read Service Quotas; AWS CLI v2 and jq are installed. The name of the existing role of the ops machine is written `<ops-role-name>`.

```bash
lp/admin/apply-policies.sh <ops-role-name> --render-only   # only render and validate (IAM is not changed)
lp/admin/apply-policies.sh <ops-role-name>                 # apply after you checked the result
```

What the script does:

1. Checks that `BUILDER_SUBNET` and every subnet in `SUBNETS` belong to `VPC`.
2. Renders both templates and runs `aws accessanalyzer validate-policy --policy-type IDENTITY_POLICY` on each result; ERROR or SECURITY_WARNING findings stop the script.
3. Counts the managed policies already attached to the ops role. If it can read the quota of the account (Service Quotas `L-0DA4ABF3`), it stops when the policies do not fit. If it cannot read it, it stops above 20 and warns above 10 (IAM allows 20 managed policies per role by default, adjustable to 25 [public docs]; older accounts may still have 10).
4. Creates (or updates to a new default version, keeping at most 5 versions per policy) `<PREFIX>-boundary` (**not attached to any role**), `<PREFIX>-ops`, `<PREFIX>-ops-2`, `<PREFIX>-ops-3`, and attaches the three ops policies to `<ops-role-name>`. Other policies and the trust policy of the role are not touched.
5. It can be run again; without changes it prints `unchanged` / `already attached`.

[measured] With the earlier two-policy layout the run printed `2 attached + 2 to add, quota 20`, created the boundary and the ops policies, and the role went from 2 to 4 attached policies. A second prefix (scheme A) on the same role made it 6.

The `--inline` mode (one inline policy) does not fit: IAM allows only 10240 characters for all inline policies of a role together, and this policy is about 14.2K characters. The script stops before writing and says so. Use the default managed-policy mode.

Manual apply (without the script): take the four JSON files from `lp/policy/rendered/`; `aws iam create-policy --policy-name <PREFIX>-boundary --policy-document file://...` (the other three the same way; tag them `Project=<PREFIX>` if you like); then `aws iam attach-role-policy --role-name <ops-role-name> --policy-arn arn:aws:iam::<ACCOUNT>:policy/<PREFIX>-ops` (`-ops-2`, `-ops-3` the same way). **Do not attach the boundary policy.**

### 1.5 Undo

1. The operator runs the cleanup first: `lp/90-cleanup.sh --yes` (see 2.8). It deletes every resource that lp created, including the roles that ops created.
2. Detach and delete the lp policies (without `--yes` it only prints the plan):
   ```bash
   lp/admin/remove-policies.sh <ops-role-name>          # prints what it would do
   lp/admin/remove-policies.sh <ops-role-name> --yes    # detaches the ops policies, deletes the ops policies and the boundary
   ```
   The boundary policy is skipped while a role still uses it (IAM does not allow deleting a policy that is in use). [measured] With two prefixes, after `90-cleanup.sh --yes`: `<P>-ops` and `<P>-ops-2` were detached and deleted, `<P>-boundary` was deleted, and the ops role was back to its original 2 policies. By hand: `aws iam detach-role-policy` for `<PREFIX>-ops`, `-ops-2`, `-ops-3`, then delete the non-default versions and run `delete-policy` for each.
3. In an emergency do only the "detach" part of step 2: the ops machine loses all lp permissions at once. Running ASGs and KMS keys are not affected and still need cleanup.

> The cleanup script does not delete `<PREFIX>-boundary` or `<PREFIX>-ops*` (they belong to the administrator).

### 1.6 Residual risks

The full list with reasons is in `lp/policy/README.md`, "Residual risks"; hardening for production is in [docs/security-and-hardening.md](../docs/security-and-hardening.md). The main points:

- **Ops is administrator of the release key** (`PutKeyPolicy`, only for tagged keys). Approving a new PCR4 is a `PutKeyPolicy` call. Ops has no IAM permission `kms:Decrypt`, but in theory it can change the key policy to release to another image or to itself (the change shows up in CloudTrail). This is a trust assumption of the solution.
- **Whoever can sign a release package is the ops role that controls the signing key.** Whoever can write to the bucket can point `current.json` back to an older, validly signed version (a rollback; the signature does not stop it).
- **The trust policy of `iam:CreateRole` is not restricted.** Ops can create a `<PREFIX>-b-role` that trusts any principal, but its permissions are capped by the boundary.
- **The build host can change every volume tagged `Project=<PREFIX>`** (including the data disk of a running instance), and ops runs commands on the build host over SSM, so in effect ops can too. The data disk is rebuilt with a random key at every boot, so the risk is availability.
- **`s3:PutBucketPolicy` is limited by bucket name only.** Ops can write any bucket policy for its own bucket (Block Public Access stops public access).
- **The read-only List / Describe calls remain `Resource: *`** (AWS has no resource-level permissions for them; they are limited to this Region): the ops role can see launch templates, user data, SSM command output and similar of others in the same account and Region. The full list is in `lp/policy/README.md`.
- **Tag-based authorization is eventually consistent.** Right after a key or role is created, `aws:ResourceTag` may not apply for a few seconds. The calls in `infra/` that follow a create call use `retry_denied` (10 tries x 6 seconds). Cost: **when a permission is really missing, the script needs about 54 seconds before it reports AccessDenied**; it is not hung.

### 1.7 Sharing the ops role with the EKS sample in this series

- The two sets of policies are independent: the EKS sample has `nitrotpmpoc-ops*` / `nitrotpmpoc-boundary`, this sample has `nitrotpmec2-ops*` / `nitrotpmec2-boundary`. Both can be attached to one ops role. Statements are named by function and resources are written as `<PREFIX>-*` or `Project=<PREFIX>`, so they can be merged by Sid later.
- Explicit Deny statements apply to **all** policies of a role. KMS treats the tags in a `create-key --tags` request as the tags of the new key, so an explicit Deny that stops "tagging foreign KMS keys" in one prefix also stopped `CreateKey` of the other prefix [measured: the first scheme A deployment failed with AccessDenied in the `release-key` step]. The policies now use only Allow conditions for this (`KmsTagOnCreate`), and the protection is the same. Use an EKS sample version that has the same change.
- [measured] With the EKS policies and two EC2 prefixes on one role (8 managed policies): `CreateKey` and tagging the new key were allowed for all three prefixes; cross-prefix write actions (EC2 writing the EKS bucket, deleting an EKS ASG, EKS creating a node group with an EC2 tag, creating a role with the other boundary) were all implicitDeny; env-check of both EC2 prefixes reported 0 failures and 0 warnings, with the quota line `8 attached + 0 to add = 8`; the resources of the EKS prefix did not change.
- In one account, do not use two `PREFIX` values where one is the other plus a suffix (for example `nitrotpmec2` and `nitrotpmec2-a`): some resources that are limited by name only would overlap (`lp/policy/README.md`). `nitrotpmec2` and `nitrotpmec2a` do not have this problem.

---

## Part 2: operator

The ops machine is an Amazon Linux 2 instance with the ops policies attached (it has an instance role and can reach the AWS service endpoints). By design the ops machine **does not need Internet access**: everything that needs the Internet (installing KIWI and the other build tools, downloading AL2023 packages) is done on the **build host**, which uses a NAT gateway and reaches only the AL2023 package repositories. **GitHub is not needed.** Between the build host and the ops machine, only SSM Run Command is used (files are sent in encoded chunks); there is no S3 hop. The list of outbound destinations is in [`lp/docs/egress-allowlist.md`](docs/egress-allowlist.md).

> [inferred] "The ops machine has no Internet" was not verified: the ops machine in the test environment could reach the Internet through NAT. The only network access of the ops machine is the AWS CLI (service endpoints) and, in scheme B, `cosign sign-blob`: signing uses `--tlog-upload=false` and a private key in KMS (`awskms://`), so by design it does not contact Sigstore. In the EKS sample in this series, blocking `tuf-repo-cdn.sigstore.dev` did not stop signing (same cosign version); this was not repeated for this sample. Confirm it on your ops machine the first time you release.

### 2.1 Get the code and the location

```bash
git clone <this repository> && cd <this repository>
cp lp/lp.env.example lp/lp.env      # then fill it in as described in 2.4
```

All scripts run from the repository root. The run state is kept in `.state/` (`state.env`, the signing public key `cosign.pub`, the plaintext of the demo secrets and more). **Do not delete it**: a resumed run depends on it. `lp/lp.env`, `config.env` (generated by lp) and `.state/` contain real resource ids; do not commit them and do not send them to others.

### 2.2 Tools on the ops machine (AL2, offline method)

Idea: download on a machine with Internet access, move the files to the ops machine in your own way (internal artifact store, S3 and so on) and install them there. The ops policy has no permission for this step; use an identity other than the ops role.

| Tool | Requirement | Install |
|---|---|---|
| AWS CLI | **v2** (AL2 ships v1 in `/usr/bin/aws`; the scripts refuse to run with v1) | Download `https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip`; on the ops machine: `unzip -q awscliv2.zip && sudo ./aws/install -i /usr/local/aws-cli -b /usr/local/bin` (add `--update` if it is already installed) |
| cosign | **2.6.x** (scheme B; the launcher verifies signatures written by this version, other versions were not tested) | Download `https://github.com/sigstore/cosign/releases/download/v2.6.5/cosign-linux-amd64`; on the ops machine: `sudo install -m 0755 cosign-linux-amd64 /usr/local/bin/cosign`; for another path set `COSIGN=/path/to/cosign` in `lp.env` |
| jq | 1.6 or newer recommended | `sudo yum install -y jq` (if the AL2 repositories are reachable), otherwise download `https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-linux-amd64` and `sudo install -m 0755 jq-linux-amd64 /usr/local/bin/jq` |
| python3, openssl, base64, sha256sum, curl | Included in AL2 | - |

**Mind the PATH.** With many login methods (especially `sudo -u ec2-user`), `/usr/bin` comes first in PATH and the AWS CLI v1 is found first. Before you run the scripts:

```bash
export PATH=/usr/local/bin:$PATH
hash -r; aws --version        # must be aws-cli/2.x
```

### 2.3 `lp/00-env-check.sh` (read-only check)

```bash
lp/00-env-check.sh | tee env-check.log
```

It is read-only (no AWS write), always exits 0, and the last line is `env-check: <n> failure(s), <m> warning(s)`. Each line is `[OK]`, `[WARN]` or `[FAIL]`, and a `FAIL` has a fix hint. It checks:

- **Tools**: aws v2, jq, python3, openssl, cosign 2.6.x for scheme B; if a tool is missing it prints the offline install steps.
- **Configuration**: the format of `lp.env`; the subnets belong to `VPC`; the build host subnet has a default route to a NAT gateway.
- **Instance type**: `NitroTpmSupport=supported`, and offered in the Availability Zones of the chosen subnets.
- **AMI source**: the official AL2023 build host AMI can be found in this Region.
- **Permissions**: the account of the calling identity equals `lp.env`; the boundary and the ops policies are in place; with `iam:SimulatePrincipalPolicy` it simulates a set of key actions for the ops role (what should be allowed is allowed, what should be denied is denied; for example `StartInstanceRefresh` and `CreateRole` without the boundary must be denied).
- **Quota**: the number of managed policies attached to the ops role.
- **Existing resources**: existing `<PREFIX>-*` resources and whether their tags are right.
- **Secrets of your own applications** (scheme A): a WARN for an application that has no sealed secret yet (see 3.1).

To check the ops role of another machine from an administrator machine use `OPS_ROLE=<role-name> lp/00-env-check.sh`. [measured] `env-check: 0 failure(s), 0 warning(s)`. **Deploy only when you see 0 failures.**

### 2.4 Fill in `lp/lp.env`

Only the variables in the table can be set (and `MATRIX_TYPES`, read by `infra/00-preflight.sh`). Any other name (for example the typo `SHEME=b`) stops all lp scripts and lists the allowed names; it is not silently ignored.

| Variable | Meaning | Value in the tests | Notes |
|---|---|---|---|
| `PREFIX` | Prefix of resource names and the tag value; lowercase letters, digits, `-`, starts with a letter, 2-20 characters | `nitrotpmec2` (scheme A also used `nitrotpmec2a`) | Must equal the value the administrator rendered the policies with. For both schemes, deploy two sets with two prefixes |
| `REGION` | Region | `ap-northeast-1` | Other Regions were not tested |
| `ACCOUNT` | 12-digit account id | a test account | The account you deploy into |
| `VPC` | VPC of the instances (written into the release key policy as `aws:Ec2InstanceSourceVpc`) | a VPC of the test account | Your VPC |
| `SUBNETS` | Private subnets for the ASG (space separated) | two subnets | Need outbound access (NAT or VPC endpoints) |
| `BUILDER_SUBNET` | Build host subnet | one of the private subnets | **Must have a `0.0.0.0/0` route to a NAT gateway**; env-check checks it |
| `SCHEME` | `a` (default: application code in the AMI, no S3) or `b` (signed release packages from your S3 bucket) | `a` (`nitrotpmec2a`, `lp.env` without `SCHEME`) and `b` (`nitrotpmec2`) | One deployment runs one scheme; it also decides the content of the ops policy (1.1), so after a change the administrator runs `apply-policies.sh` again |
| `ENABLE_SSM` | `false` (default, prod image: no SSM agent, no login of any kind) or `true` (lab image with the SSM agent; the instance role gets `AmazonSSMManagedInstanceCore`) | both were tested | Read the security impact in 2.6 before you change it |
| `APPS` | Scheme B: the application list written into the AMI. Scheme A: the applications baked into the AMI (`lp/apps/<app>/`) | `wallet web` (demo), later also one more application | A change rebuilds the AMI |
| `EXTRA_PACKAGES` | Optional: more AL2023 packages for the image, space separated, for example `java-21-amazon-corretto-headless` (a Java application in scheme A); names may contain only letters, digits and `._+-` | empty; one run used `java-21-amazon-corretto-headless` | Installed from the pinned AL2023 repository (`image/common/appliance.kiwi`); part of the build fingerprint, so a change rebuilds the AMI (new PCR4) |
| `INSTANCE_TYPE` | Optional: instance type, default `m8a.large` | `m8a.large` | Must support NitroTPM (**`.metal` types do not**) and be offered in the chosen Availability Zone; written into the ops policy |
| `BUILDER_TYPE` | Optional: build host type, default `c7i.2xlarge` | default | Offered in the Availability Zone of the build host subnet; written into the ops policy |
| `COSIGN` | Optional: the cosign binary, default `cosign` | default | 2.6.x |

### 2.5 `lp/10-deploy.sh`: steps, timing, resume, idempotence

```bash
export PATH=/usr/local/bin:$PATH
lp/10-deploy.sh --dry-run          # read-only probes; prints SKIP / CREATE / FIX / RESUME per step; changes nothing
lp/10-deploy.sh                    # full deployment (finished steps are SKIPped)
lp/10-deploy.sh --from asg         # start at one step; earlier steps are not looked at
lp/10-deploy.sh --only smoke       # run one step
```

15 steps run in this order. The times are from the summary that each run prints at the end (they include probes and waits):

| # | Step | What it does | Scheme B from zero | Scheme A from zero |
|---|---|---|---|---|
| 1 | `sign-key` | B: KMS signing key `alias/<P>-sign` (ECC P-256), exports `.state/cosign.pub` | 5 s | SKIP (B only) |
| 2 | `bucket` | B: bucket `<P>-<account>-<region>` with Block Public Access, versioning, a bucket policy that denies non-TLS access, and a tag | 9 s | SKIP |
| 3 | `release-demo` | B: signed release 1.0.0 of the demo applications wallet and web; `current.json` is written last | 8 s | SKIP |
| 4 | `release-key` | KMS symmetric key `alias/<P>-<s>-release`; first a bootstrap policy that lets nobody Decrypt | 5 s | 5 s |
| 5 | `builder` | Build host role (with the boundary), security group (no inbound), the build host; waits for SSM Online | 46 s | 46 s |
| 6 | `build` | KIWI build on the build host (`ENABLE_SSM=false` is prod, `true` is lab); collects the raw image and `pcr_measurements.json` | 250 s | 298 s |
| 7 | `upload` | The build host writes the raw image to an EBS volume with dd, reads it back and compares the sha256, takes a snapshot, registers the AMI (TPM v2.0, UEFI) | 633 s (the snapshot is most of it) | 633 s |
| 8 | `instance-role` | The one instance role of the deployment `<P>-<s>-role` (lab: `<P>-<s>-lab-role`, plus the SSM policy) and the instance profile, with the boundary | 31 s | 31 s |
| 9 | `approve` | Writes the new PCR4 (old and new together while an image change is rolled out), PCR12 = PCR13 = 0, the instance role(s) and the VPC into the release key policy; waits 60 s for it to take effect | 67 s | 66 s |
| 10 | `asg` | Launch template (IMDSv2, hop limit 1, encrypted data disk, no user data, security group without inbound) and ASG `<P>-<s>-asg` (1/1/1, version number pinned) | 139 s | 139 s |
| 11 | `verify-pcr` | Reads the boot evidence on the serial console of the new instance: PCR4/12/13 must equal the build-time reference (B: also `cosign.pub`) | 6 s | 6 s |
| 12 | `drop-old` | After an image change: the old PCR4 (and the old role) leave the key policy, the old AMI is deregistered, its snapshot deleted, and the role of the other profile deleted | SKIP | SKIP |
| 13 | `seal` | Encrypts the demo secrets `<P>/<s>-wallet`, `<P>/<s>-web` | 5 s | 4 s |
| 14 | `smoke` | The demo applications got 200 on the serial console and the sha256 equals the one before encryption (with `ENABLE_SSM=true` also checked over SSM). For your own applications: WARN only, see below | 74 s | 58 s |
| 15 | `stop-builder` | Stops the build host (not terminated; it is reused by the next build) | 33 s | 33 s |

[measured] **Scheme B from zero:** 22 minutes, rc=0, 0 AccessDenied, `deploy: 1 step(s) skipped, 14 step(s) did work`. **Scheme A from zero** (another `PREFIX`): 22 minutes, rc=0, 0 AccessDenied (the first run stopped in `release-key` because of the KMS conflict in 1.7; it was run again after the policy fix). In the scheme A smoke test the first reads were 500 `internal` (`ResourceNotFoundException`: the demo secrets are encrypted after the instance has booted, by design), then 200.

**Probe and idempotence.** Each step reads the real state first. There are four results: `SKIP` (already right), `FIX` (exists but is wrong or not recorded: corrected), `CREATE`, and `RESUME` (a long job already runs on the build host: wait for it, do not start it again). Before a resource is reused, the script checks that it carries `Project=<PREFIX>` and stops if it does not; any error other than NotFound stops the script. [measured] After a full run, another run printed `deploy: 15 step(s) skipped, 0 step(s) did work` in 38 seconds, and `--dry-run` printed 15 SKIP. After `lp/biz/release.sh` has replaced an instance, the first re-run does `verify-pcr` and `smoke` again for the new instance (shown as `CREATE`, about 1 minute, no resource is changed); after that everything is SKIP.

**Resume.** When a step fails, the script prints `stopped in step '<step>' ... resume: lp/10-deploy.sh --from <step>`. Fix the cause and run `lp/10-deploy.sh` again. Build and upload run in the background on the build host; the next run shows `RESUME` and does not submit them twice. Each run writes a log `lp/out/deploy-<time>.log`.

**Size of application files** (scheme A, the application is baked into the image). The build description goes to the build host in chunks over SSM; some tens of MB work [measured: 22 MB took about 3.5 minutes, limited by the request rate of SSM `SendCommand`, and about the same from the same Region as from another Region; it is sent again when you change the application and rebuild]. The read-only root partition has a fixed size of 3 GiB. [measured] With the OS, Java 17 (237 MiB under `/usr/lib/jvm`) and a 22 MB jar, 1506 MiB were used and about 1.5 GiB remained. Applications of GB size do not fit today; options for later are sending through S3, a larger partition, or scheme B (the application package comes from S3 and is not part of the image). During the transfer CloudTrail shows many `ThrottlingException` events of `SendCommand` [measured: about 270 per transfer; the script retries, no chunk was lost]. This is normal and not a permission problem.

**Automatic SSM onboarding in an account.** Some accounts have automation (in the test account a Lambda for SSM onboarding) that attaches `AmazonSSMManagedInstanceCore` to newly created roles. [measured] The prod instance role got the policy about 2 minutes after it was created. In the next run `instance-role` showed `FIX` and detached it (`14 step(s) skipped, 1 step(s) did work`), and the run after that was all SKIP. The prod image has no SSM agent, so the attached policy does not create a login path; but if your account has the same automation, you will see this `FIX` in the first re-run after each deployment.

**Common failures:**

| Symptom | Cause and what to do |
|---|---|
| A step stops with `AccessDenied` | The administrator's policy and `lp.env` differ (`SUBNETS`, `BUILDER_SUBNET`, `INSTANCE_TYPE` and others are written into the policy), or the EKS sample sharing the role is an older one (1.7). Send the action and resource from the error message to the administrator and compare with `lp/policy/README.md`. The scripts retry the short AccessDenied after a new key or role by themselves (they give up after about 54 seconds) |
| `verify-pcr` fails (PCR4 differs) | The instance does not run the expected image. **Do not change the release key by hand**; find the cause and run `lp/10-deploy.sh` again (it builds or verifies the new image) |
| `AWS CLI v2 required` | v1 is first in PATH, see 2.2 |
| `build` reports `413 Request Entity Too Large` (`SendCommand`) | Only in older versions of this sample: the build description (with the application files under `lp/apps/`) was sent as one SSM command and exceeded the request size limit for a large file (for example a 22 MB jar). It is fixed: `infra/ssm-ship.sh` sends it in 48 KB chunks over SSM and joins them on the build host after it checked the sha256 [measured: 22 MB in 642 chunks, about 3.5 minutes]. Resume with `lp/10-deploy.sh --from build`; a file that is already on the build host is not sent again |
| `verify-pcr` reports `no complete <PREFIX in capitals>-EVIDENCE block on the console of i-... after 15 min` | The boot evidence is printed at boot and then every 3 minutes, and `get-console-output --latest` keeps only the last about 64 KB of the serial console. An application that crashes in a loop (`Restart=on-failure`, every 5 seconds) can fill the console with stack traces so that the evidence is pushed out; the image is fine. Application output goes only to the journal by default (`CONSOLE` in `app.env`), and the scripts use the last complete block. If it still happens: replace the instance (`aws autoscaling terminate-instance-in-auto-scaling-group --instance-id <id> --no-should-decrement-desired-capacity`), run `lp/10-deploy.sh --from verify-pcr` within 15 minutes, and first fix the reason for the crash |
| Your application restarts all the time; the keyd log has `"result": "deny", "reason": "internal"` with `ResourceNotFoundException` in the detail (the application sees `500`) | The secret that the application reads is not sealed yet (there is no `<P>/<s>-<name>` in Secrets Manager), and the application exits when it cannot read it. The `own apps` line at the end of the deployment and `node-health.sh --console` give a WARN and the fix: `lp/biz/seal.sh --app <app> --secret <name>`, then `systemctl restart app-<app>` on the instance (or replace the instance and run `lp/10-deploy.sh` again). After that `lp/biz/node-health.sh --console <instance-id>` should print `RESULT: OK` (the evidence is repeated every 3 minutes). Seal first, then deploy |
| The application fails to write a log (`FileNotFoundException`, for example `./logs/...`) | The root is read-only; only the private `/tmp` of the service is writable. Use `ENVIRONMENT="LOG_PATH=/tmp/logs"` or write to stdout only; see [docs/onboarding-your-application.md](../docs/onboarding-your-application.md), "Limits of the runtime environment (scheme A)" |
| `upload` waits for an AMI for ever | Fixed: after the previous AMI was deregistered by `drop-old`, the script uploads again (`upload CREATE "... is gone ..."`) and does not wait for an AMI that does not exist |

### 2.6 Turn SSM on or off (`ENABLE_SSM`)

The default prod image has no SSM agent, so there is no way to log in to the instance. When you need to log in for troubleshooting:

1. **Outbound**: add `ssm.<region>.amazonaws.com`, `ssmmessages.<region>.amazonaws.com` and `ec2messages.<region>.amazonaws.com` for the instance subnets, or create VPC endpoints for these three services.
2. **Operator**: set `ENABLE_SSM=true` in `lp/lp.env` and run `lp/10-deploy.sh` again (the administrator does not change the policy).

The script redoes only the steps that depend on this switch: `build`, `upload` (lab image), `instance-role` (lab role `<P>-<s>-lab-role` with the SSM policy), `approve`, `asg` (replaces the instance), `verify-pcr`, `drop-old` (deletes the prod role and the old AMI) and `smoke`; the others are SKIP. Check with `--dry-run` first.

[measured] (scheme B) `false` to `true` took 20.5 minutes (`10 step(s) did work`); the new instance was Online in SSM; `release.sh --rollout restart` and `node-health.sh` on the instance both passed (3.1 and [docs/node-health-check.md](../docs/node-health-check.md)). Switching back to `false` took 16 minutes: **the build host still had the previous prod raw image and reused it without a new build**, uploaded it as a new AMI, and **PCR4 returned to the prod value from before the switch**; the new instance was not in SSM and the image had no `amazon-ssm-agent`. The first switch back found and fixed one script problem (it reused an AMI that `drop-old` had deregistered).

**Unchanged:** the two KMS keys, the encrypted data in Secrets Manager (no need to encrypt it again) and the release packages in S3.

**Security impact (read this).** An SSM session is root on the instance. It can read secrets that `keyd` and the application process hold decrypted in memory, and it can impersonate any application unit to fetch secrets. PCRs measure only the image that was loaded at boot; they do not see that someone logged in, and KMS still releases. So with `ENABLE_SSM=true` "not tampered with" is proven only up to the moment of boot. Turn it on only in a test environment. If you need it in production, limit `ssm:StartSession` by instance tag, turn on session logging, and set it back to `false` after troubleshooting.

### 2.7 Add an application / change the image (old and new PCR4 together, replace the instance, drop the old value)

If you change `APPS`, `ENABLE_SSM`, the content of `lp/apps/<app>/` in scheme A, or any build input of the image, `lp/10-deploy.sh` finds that the build fingerprint has changed and runs the image-change flow by itself: `build` / `upload` the new image, `approve` (the key policy approves old and new PCR4 together, so the old instance can still fetch secrets while it is replaced), `asg` (a new launch template version, the ASG is pinned to it, the old instance is terminated through the ASG), `verify-pcr`, `drop-old` (the key policy keeps only the new PCR4, the old AMI is deregistered).

[measured]

- Scheme B, `trade-svc` added to `APPS`: 20 minutes, rc=0; `asg FIX` 155 s; after `drop-old` (28 s) the key policy had only the new PCR4, and the old AMI and snapshot were deleted.
- Scheme A (policies without any S3 permission): from zero 21.4 minutes, then 0 changes on the next run; with a Java `trade-svc` added under `lp/apps/` and `EXTRA_PACKAGES="java-21-amazon-corretto-headless"`: image change 20.4 minutes, rc=0, 0 AccessDenied, read-only root 1127 to 1385 MiB; the console had `java -version` and the 200 that the Java example read.
- Scheme A, `trade-svc` added under `lp/apps/`: 19.3 minutes, rc=0. The old instance was terminated, the new one was InService about 15 seconds later, printed its boot evidence about 45 seconds after that, and all three applications got 200; the sha256 of `trade-svc` equalled the one before encryption. **About 70 seconds in the middle had no instance in service** (Part 5).

### 2.8 `lp/90-cleanup.sh`: clean up

```bash
lp/90-cleanup.sh --dry-run     # lists what would be deleted (read-only calls only)
lp/90-cleanup.sh --yes         # really deletes (irreversible)
```

It deletes in dependency order: ASG (with its instances), other instances (the build host), launch templates, AMIs and snapshots, leftover volumes, security groups, secrets `<P>/*` (immediately), the bucket (scheme B only; only with the right tag; all object versions first; with `SCHEME=a` it is skipped with one line and S3 is not called), KMS aliases and keys (**deleted after 7 days**; in that time the administrator can restore with `aws kms cancel-key-deletion`; ops has no such permission), IAM roles and instance profiles. Then it checks service by service: the tag index lags and keeps deleted resources for a long time, so it is not trusted; every ARN that is still listed is checked with the describe call of its service and must be NotFound; any other error counts as "unconfirmed = left over". Only when everything is confirmed it exits 0 and removes `.state/` (a KMS key in PendingDeletion is allowed). It does not touch: the policies `<P>-boundary` / `<P>-ops*`, the VPC and other prefixes.

[measured] Two prefixes, after deployment, release and an image change: scheme B `--yes` took 4 minutes and exited 0 (ASG and instance, build host, launch template, AMI and snapshot, 2 security groups, 5 secrets, 27 object versions and the bucket, 2 KMS keys in PendingDeletion, 2 roles); scheme A exited 0 as well. The first real run found and fixed one problem: an instance terminated hours earlier was no longer known to EC2 but was still listed by the tag index, and the final check of `infra/99-cleanup.sh` counted it as left over and exited 1 (all resources were in fact deleted); after the fix it exited 0. Read the `--dry-run` output first; after `--yes` the last line should be `cleanup complete`. If it is not, follow the hint and run `--yes` again (deleted resources show `already gone` / `skip`).

---

## Part 3: application owner

The application process needs no TPM, no IAM permission and no AWS SDK, and it cannot get the instance role credentials (the nftables rule on the instance drops traffic of non-root processes to IMDS). It does one thing: `GET /v1/secrets/<name>` on the Unix socket `/run/keyd/sock/keyd.sock`. `keyd` does this in order: validate the name, find out with `SO_PEERCRED` and the cgroup which `app-<app>.service` the caller is, read the ciphertext `<P>/<s>-<name>` from Secrets Manager, and call KMS to decrypt with the NitroTPM attestation and the encryption context `app=<app>` (KMS checks PCR4/12/13, the instance role, the VPC and `app`).

- **Scheme B:** `<app>` comes from the registry that the launcher writes (the launcher deploys only applications in the AMI's application list, and only release packages whose signature is valid with the public key in the image).
- **Scheme A:** `<app>` comes from a static table "unit to app" in the AMI (generated from `lp/apps/` at build time).

**Secret names are global per scheme.** `<name>` maps directly to `<P>/<s>-<name>`, without the application name. When several applications need "the database password", name the secrets `<app>.<key>` (for example `trade-svc.datasource.credential`). A name clash does not leak anything (the ciphertext is bound to the `app` of its encryption, another application cannot decrypt it and gets `kms-denied`), but the application cannot read it; `lp/biz/seal.sh` stops when a secret of the same name was sealed for another application. In scheme A the names `wallet` and `web` are fixed to the demo applications wallet and web (an explicit configuration in the AMI, kept even if `APPS` does not contain them); do not use these two names.

For scheme A (default) see 3.3; 3.1 is scheme B (`SCHEME=b`).

### 3.1 Scheme B (`SCHEME=b`): `lp/biz/release.sh`, one command

```bash
lp/biz/release.sh --app trade-svc --version 1.0.0 --dir ./build/trade-svc --exec bin/trade-svc \
    --secret datasource.credential --secret redis.credential=./redis.txt --check
```

Prerequisite: `trade-svc` is in the AMI's application list. When you onboard a new application for the first time, add it to `APPS` in `lp/lp.env` and run `lp/10-deploy.sh` again (this rebuilds the AMI, about 20 minutes, see 2.7); later releases do not rebuild.

| Option | Meaning |
|---|---|
| `--app <app>` | Application name: lowercase letters, digits, `-`, at most 63; must be in the AMI's application list (`B_APPS` in `.state/state.env`) |
| `--version <v>` | New version: letters, digits, `.`, `+`, `-`, at most 64. **A version cannot be reused** (see below) |
| `--dir <dir>` | Directory with the application files, packed by fixed rules (same files, same sha256) |
| `--exec <relpath>` | The executable inside the directory that `app-<app>.service` runs |
| `--secret <name>[=<file>]` | Seals the secrets of this application first (the same as `lp/biz/seal.sh`, 3.2); repeatable |
| `--reseal` | Seals secrets again even if they exist |
| `--rollout refresh` (default) | Terminates the instance(s) in the ASG (desired capacity and launch template unchanged), waits until the replacement is InService; at boot the launcher deploys the version that `current.json` points to. Use this for the prod image (no SSM) |
| `--rollout restart` | Runs `systemctl restart <P>-launcher` on the instance over SSM (only for the lab image with `ENABLE_SSM=true`) |
| `--rollout none` | Only publishes; the version goes live the next time an instance starts |
| `--check` | After the rollout, confirms that the launcher deployed this version (registry / launcher log), that `app-<app>.service` runs and that keyd has an `allow` for this application. With `refresh` it reads the serial console evidence of the new instance; with `restart` it reads the journal over SSM. **It does not depend on what the application prints**, but the application must read at least one secret at start-up (otherwise there is no `allow` to see) |
| `--rollback <v>` | Rollback: first verifies the signature and package of the old version, then points `current.json` back to it and applies it according to `--rollout` |

| Step | What it does | On a second run |
|---|---|---|
| `app` | Checks that the application is in the AMI's application list; if not it stops and tells you to add it to `APPS` and run `lp/10-deploy.sh` again | - |
| `release` | Packs locally on the ops machine, writes the manifest, signs with `cosign sign-blob` and the KMS signing key, **verifies sha256 and signature with `.state/cosign.pub` first**, then uploads the tarball, the `.sig` and the manifest | Same version already uploaded with the same sha256 and exec: SKIP; different: stops (a version cannot be reused) |
| `current` | Writes `releases/<app>/current.json` **last** | Already points to this version: SKIP |
| `seal` | Encrypts every `--secret` into `<P>/b-<name>` | Exists: SKIP (`--reseal` overwrites) |
| `rollout` | Triggers according to `--rollout` | Every time |
| `check` | See the table above | - |

Each output line is `<RESULT> <step> <message>` (`OK` / `SKIP` / `DONE` / `FIX`); the last line is a summary, for example `release: trade-svc 1.0.1 is current; rollout refresh 141s on <instance>; check passed; total 151s`.

[measured] (scheme B prod image, one instance):

| Operation | Result |
|---|---|
| `trade-svc` 1.0.0, 3 secrets, refresh, `--check` | 3 secrets sealed; instance replaced in 140 s (the new instance was InService after 22 s, the boot evidence appeared after about 2 minutes); check passed; **157 s in total** |
| 1.0.1 (one line changed), refresh, `--check` | refresh 141 s, check passed, 151 s in total; the AMI is unchanged, so PCR4 is unchanged and the key policy was not touched |
| `--rollback 1.0.0 --check` | refresh 141 s, check passed, 149 s in total |
| 1.0.2, `--rollout restart --check` (lab image) | SSM restart 18 s, check passed (the journal of this restart shows 1.0.2 deployed), **28 s in total** |

Behaviour to know:

- **A version cannot be reused. This is checked on the ops machine** (S3 has no "create only"): two people who release the same new version number at the same time overwrite each other, and the later upload wins. Agree who releases which version.
- **When `--check` fails, `current.json` already points to the new version.** With refresh the script stops and does not replace the remaining instances. After you fix the cause, release a new version, or go back with `--rollback <old-version>`.
- **`--rollout restart` restarts the launcher on all instances first and then checks one by one** (refresh replaces and checks one instance at a time and stops at the first failure).
- **Refresh has a service gap of about 70 seconds**: the ASG has only one instance and it is terminated before the new one starts (Part 5).
- **Rolling back to an older version needs no new signature.** Whoever can write to the bucket can point `current.json` to any older, validly signed version; a signature does not prevent that ([docs/security-and-hardening.md](../docs/security-and-hardening.md)).

**Conditions where it stops by itself** (selection): the application is not in the AMI's application list; `--exec` is not an executable in the directory; the version is already published with a different package; the new signature does not verify with `.state/cosign.pub` (changed signing key or wrong deployment directory: nothing is uploaded); `current.json` has a bad format; the ASG is not in the deployed state (instance with another AMI / type / role); `--rollout restart` but the instance is not in SSM; the replacement instance is not InService or has no complete boot evidence after 15 minutes; any `--check` item is FAIL.

**The same steps by hand** (`release.sh` calls only these scripts; `config.env` is generated by lp at every run):

```bash
# 1. sign and upload (tarball, .sig, manifest, then current.json last)
bash ci/sign-release.sh trade-svc 1.0.0 ./build/trade-svc bin/trade-svc
# 2. seal a secret (the plaintext is in a file with mode 600; delete it afterwards)
bash ci/seal-secret.sh b datasource.credential trade-svc ./pw.txt && shred -u ./pw.txt
# 3. make it live: replace the instance in the ASG (desired capacity unchanged)
aws autoscaling terminate-instance-in-auto-scaling-group --instance-id <instance-id> --no-should-decrement-desired-capacity
# 4. confirm: serial console evidence of the new instance (about 1-2 minutes after boot)
lp/biz/node-health.sh --console <new-instance-id>
# rollback: point current.json to the old version (release.sh --rollback verifies the signature and package of the old version first)
printf '{"manifest":"releases/trade-svc/trade-svc-1.0.0.manifest.json"}' | aws s3 cp - s3://<P>-<account>-<region>/releases/trade-svc/current.json
```

### 3.2 Seal secrets: `lp/biz/seal.sh` (both schemes)

```bash
lp/biz/seal.sh --app trade-svc --secret datasource.credential --secret redis.credential=./redis.txt [--reseal]
```

- Without `=<file>` the value is typed twice on the terminal, not echoed, taken as typed (leading and trailing spaces kept, no newline), 1 to 4096 bytes; the temporary file is under `.state/` (umask 077) and deleted right after sealing. With `=<file>` the content of the file is taken as it is (including a trailing newline).
- It encrypts with the release key of the scheme (`alias/<P>-<s>-release`) and the encryption context `app=<app>`, and writes the ciphertext to `<P>/<s>-<name>`. Only an instance that runs an approved image can decrypt it, and `keyd` hands it only to `app-<app>.service`.
- An existing secret is SKIPped (`--reseal` overwrites); a secret of the same name that was sealed for another application stops the script; a secret without the tag `Project=<P>` is refused.
- One value is at most 4096 bytes (the limit of KMS `Encrypt` [public docs]). For larger data, encrypt it with a data key and seal only the data key.
- To change a password: `--reseal` encrypts it again, then make the application read it again (scheme B: `lp/biz/release.sh --app <app> --rollback <current-version>`, which does not change `current.json` and only replaces the instance; scheme A: replace the instance).

### 3.3 Scheme A (default): application code in the AMI

1. Put the application under `lp/apps/<app>/`:
   - `app.env`: `EXEC=<start command, relative to the application directory>` (required), optional `ENVIRONMENT="K=V K2=V2"`, optional `CONSOLE=true|false` (default `false`: stdout / stderr of the application go only to the journal; `true`: they also go to the serial console. The demo applications wallet and web use `true`, because the smoke test reads their output on the console. Do not turn it on for your own application, so that the output of a crash loop does not push the boot evidence out of the console.) Only these three keys are allowed; `APP` cannot be set, the unit sets `APP=<app>` itself.
   - `files/`: the application files, installed to `/opt/apps/<app>/` (read-only root, run by `DynamicUser`; the files must be world-readable / executable).
   At build time the file `app-<app>.service` (`DynamicUser`, `NoNewPrivileges`, read-only mount of the keyd socket directory, dependency on the data disk and the IMDS guard) and the keyd table "unit to app" are generated. The demo applications `lp/apps/wallet` and `lp/apps/web` have exactly this structure.
2. Add it to `APPS` in `lp/lp.env`.
3. Seal the secrets with `lp/biz/seal.sh --app <app> --secret <name>...` (3.2). **Seal first, then deploy**: an application that cannot read its secret at start-up usually exits, and systemd restarts it every 5 seconds. In a deployment from zero, run `lp/10-deploy.sh --only release-key` first (sealing needs the release key). `lp/00-env-check.sh` gives a WARN for an application that has no sealed secret yet.
4. Run `lp/10-deploy.sh` again: the build inputs changed, so it rebuilds the AMI, approves old and new PCR4 together, replaces the instance, verifies the PCRs and drops the old value (2.7; [measured] 19.3 minutes).

If the application needs a runtime that is not in the image (for example Java): write `EXTRA_PACKAGES="java-17-amazon-corretto-headless"` in `lp/lp.env` (for Java 21 `java-21-amazon-corretto-headless`; 21 was the one tested), put `app.jar` and `bin/start.sh` (`#!/bin/sh`, `exec /usr/bin/java <JVM options> -jar /opt/apps/<app>/app.jar`, executable) in `files/`, and write `EXEC=bin/start.sh` in `app.env`. The root is read-only (`ProtectSystem=strict`, `DynamicUser`, `PrivateTmp`); only the private `/tmp` of the service is writable (it is empty after a restart): write logs to stdout (they go to the journal) or under `/tmp` (Spring Boot: `ENVIRONMENT="LOG_PATH=/tmp/logs"`); put JVM options in `start.sh` (a value of `ENVIRONMENT` cannot contain spaces). The application process has no AWS credentials (IMDS is open only to root); it reads secrets only through keyd. A complete example and all limits are in [docs/onboarding-your-application.md](../docs/onboarding-your-application.md), "Limits of the runtime environment (scheme A)".

The summary at the end of a deployment has a line `own apps`: for every application in `APPS` except the demo applications it reads, from the boot evidence, the service state, the number of automatic restarts in this boot, the last keyd result and the reason of the last deny. If an application does not run, it prints `WARN app <app>: ...` with the fix (for example `lp/biz/seal.sh --app <app> --secret <name>`, then `systemctl restart app-<app>` on the instance, or replace the instance). This does not fail the deployment (the smoke test depends only on the demo applications), but you should act on it.

**In scheme A a release means a rebuilt AMI**, and PCR4 proves the application code itself. In scheme B a release does not touch the AMI; PCR4 proves the OS, keyd, the launcher and the verification public key, and the signature proves the application code. `release.sh` is only for scheme B (with `SCHEME=a` it stops and points here).

### 3.4 Reading a secret

```bash
curl -s --unix-socket /run/keyd/sock/keyd.sock http://localhost/v1/secrets/datasource.credential
```

Success returns `200` and the body is the plaintext. One request takes about 0.6 seconds [measured: p50 578-591 ms]. **Fetch it once at start-up and keep it only in memory**: do not write it to disk, to logs or to environment variables, and do not fetch it for every business request. Ready client examples (they print only the sha256 and the length) are `demo/clients/curl.sh`, `demo/clients/client.py` and `demo/clients/client.go`; a Java example is in [docs/onboarding-your-application.md](../docs/onboarding-your-application.md). The request must come from a process in the application's own `app-<app>.service`: a `curl` as root or from another service on the instance gets `403 unknown-caller`, which is expected.

### 3.5 Error reference

keyd (when an application reads):

| HTTP | `reason` | Meaning | What to do |
|---|---|---|---|
| 404 | `unknown-secret` | The name is not valid (contains `/` or `..`, longer than 128 characters and so on); keyd refuses it without calling AWS | Use a name that follows the rules in Part 3 |
| 403 | `unknown-caller` | The caller is not a registered `app-<app>.service` (for example a root shell on the instance, or another service) | Read from the application's own process |
| 403 | `not-allowed` | Scheme A: in the explicit configuration this name belongs to another application (for example `wallet`, `web`) | Use another name |
| 403 | `kms-denied` | KMS refused: `InvalidCiphertextException` = the `app` at encryption time is wrong; `AccessDeniedException` = the instance did not pass the attestation (PCR4/12/13, role or VPC do not match) | Check `seal.sh --app` first; then `lp/10-deploy.sh --only verify-pcr` |
| 500 | `internal` | Server-side error. The most common one is a **secret that is not sealed yet**: the detail has `ResourceNotFoundException` [measured: the first reads of the scheme A smoke test] | `aws secretsmanager describe-secret --secret-id <P>/<s>-<name>` to confirm it is sealed; otherwise read the keyd log (lab: `journalctl -u keyd`) or the serial console evidence |
| 500 | `tpm-error` | The TPM failed to produce an attestation document | Retry; if it persists, read the keyd log |

launcher (scheme B deployments; written to the serial console evidence and the journal as `{"event": "deploy", "result": "deny", "reason": ...}`):

| `reason` | Meaning |
|---|---|
| `bad-signature` | The manifest has no signature, or the signature does not verify with the public key in the image |
| `bad-artifact` | The sha256 of the tarball differs from the signed manifest (the package was replaced) |
| `bad-manifest` | The manifest format is wrong, the application name does not match or is not in the application list, or the package has a path that is not allowed |
| `fetch-failed` | The download from S3 failed (the launcher stops the old version of this application that is running: fail-closed on purpose) |
| `start-failed` | `systemd-run` failed to start it |

### 3.6 Negative checks (what must fail does fail)

[measured] (as an attacker with write access to the bucket):

| Scenario | Result |
|---|---|
| Overwrite the tarball of 1.0.0 | The launcher refuses with `bad-artifact` (tarball sha256 != signed); `app-trade-svc` does not start |
| Upload an unsigned manifest 9.9.9 and change `current.json` | The launcher refuses with `bad-signature` (no signature); `app-trade-svc` does not start |
| Other applications in both cases | wallet and web are not affected; the launcher service ends as failed (fail-closed) |
| Scheme A: a modified image (another PCR4) started with the prod role in the prod subnet | All three applications get `403 kms-denied` (`AccessDeniedException`); keyd records 1 deny per application |

Recovery: put the objects back, then `release.sh --app trade-svc --rollback 1.0.0 --check`.

---

## Part 4: manual verification steps

On the ops machine, in the repository root, with `export PATH=/usr/local/bin:$PATH`. The expected output is from the test environment; ids and hashes differ in your environment, only the format needs to match. `<S>` is the upper-case scheme name (`A` / `B`).

**V1 Environment check**

```bash
lp/00-env-check.sh | tail -1
```
Expected: `env-check: 0 failure(s), 0 warning(s)`.

**V2 Deployment plan (read-only)**

```bash
lp/10-deploy.sh --dry-run | tail -1
```
Expected on a finished deployment: `dry-run: 15 step(s) would be skipped, 0 step(s) would do work; nothing was changed`.

**V3 The instance runs the image that was built (PCR)**

```bash
lp/10-deploy.sh --only verify-pcr
aws ec2 get-console-output --instance-id <instance-id> --latest --output text | grep NITROTPMEC2-EVIDENCE | grep -E ' (4|12|13) *: '
```
Expected: `verify-pcr` succeeds; PCR4 on the console equals `<S>_PROD_PCR4` in `.state/state.env` (lab: `<S>_LAB_PCR4`), and PCR12 and PCR13 are all zeros. The evidence prefix is `<PREFIX>-EVIDENCE` in capitals.

**V4 Key policy of the release key**

```bash
aws kms get-key-policy --key-id "$(sed -n 's/^B_RELEASE_KEY_ARN=//p' .state/state.env)" --policy-name default \
  --query Policy --output text | jq -r '.Statement[].Sid'
```
Expected: `Admin`, `AllowEncryptByKeyAdmin`, `AllowAttestedDecryptByInstance`, `DenyDecryptWithoutApprovedPCR4`, `DenyDecryptWithoutApprovedPCR12`, `DenyDecryptWithoutApprovedPCR13`, `DenyDecryptOutsideVpc`, `DenyDecryptWithoutAppContext`, `DenyReEncryptFrom`, `DenyReEncryptTo`, `DenyDecryptExceptInstanceRole`. For scheme A replace `B_` with `A_`.

**V5 The permissions boundary is in place**

```bash
for r in nitrotpmec2-builder-role nitrotpmec2-b-role; do
  aws iam get-role --role-name $r --query Role.PermissionsBoundary.PermissionsBoundaryArn --output text; done
```
Expected: both lines are `arn:aws:iam::<ACCOUNT>:policy/nitrotpmec2-boundary` (lab: `nitrotpmec2-b-lab-role`).

**V6 The ASG is pinned to a version number**

```bash
aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names nitrotpmec2-b-asg \
  --query 'AutoScalingGroups[0].[LaunchTemplate.Version,DesiredCapacity]' --output text
```
Expected: a numeric version (not `$Latest` / `$Default`) and `1`. [measured] The ops role was refused (AccessDenied) when it set the ASG to `$Latest`, to `$Default`, and to `$Latest` inside a mixed instances policy (also in the overrides); the update that pinned a version number succeeded.

**V7 The demo applications get their secrets (smoke test)**

```bash
lp/10-deploy.sh --only smoke
```
Expected: wallet and web both get 200, and the sha256 equals the sha256 of the plaintext in `.state/<s>-wallet.txt` and `.state/<s>-web.txt`.

**V8 Scheme B release and rollback:** release a test version as in 3.1 with `--check`, then `--rollback` to the previous version with `--check`. Expected: both end with `check passed`, and the AMI in `aws ec2 describe-images` is unchanged.

**V9 Node health check:** `lp/biz/node-health.sh --console <instance-id>` (prod, reads the serial console); or as root on a lab instance `bash node-health.sh <expected PCR4>`. Expected: the last line is `RESULT: OK` [measured both ways]. See [docs/node-health-check.md](../docs/node-health-check.md).

**V10 A second deployment changes nothing (idempotence)**

```bash
lp/10-deploy.sh | grep '^deploy:'
```
Expected: `deploy: 15 step(s) skipped, 0 step(s) did work`. If your account has automatic SSM onboarding, the first re-run after a deployment can show `instance-role FIX` (2.5).

**V11 Cleanup preview**

```bash
lp/90-cleanup.sh --dry-run | tail -3
```
Expected: it lists the `<P>-*` ASGs, instances, launch templates, AMIs, snapshots, security groups, secrets, bucket, KMS keys and roles, and the last line is `# dry-run: nothing was deleted ...`.

**Offline self-tests** (they do not call AWS; they need python3, pytest and jmespath, which the stand-in for the AWS CLI uses):

```bash
bash tests/lp-lib-selftest.sh      # expected: ALL PASS
bash tests/lp-deploy-selftest.sh   # expected: cases: 126, failures: 0
bash tests/lp-biz-selftest.sh      # expected: lp-biz-selftest: 113 case(s), 0 failure(s)
bash tests/lp-ship-selftest.sh     # expected: cases: 18, failures: 0
(cd keyd && python3 -m pytest -q) ; (cd launcher && python3 -m pytest -q)
```

`lp/admin/policy-selftest.py` simulates the rendered policies with IAM and therefore needs AWS credentials and `boto3` (`pip3 install boto3`); it is not an offline test.

---

## Part 5: known limits

1. **About 70 seconds without an instance in service during a release or an image change.** The ASG is fixed at 1/1/1 and a replacement terminates the old instance first; the ASG then starts a new one (ops has no `StartInstanceRefresh` and no `SetDesiredCapacity`, see `lp/policy/README.md`). [measured] (scheme A image change): the old instance was terminated and the applications on the new instance got 200 about 70 seconds later; the refresh of scheme B uses the same mechanism. To avoid the gap the ASG would need 2 instances: `infra/60-asg.sh` has `--min-size 1 --max-size 1 --desired-capacity 1` written in. With 2 instances `release.sh --rollout refresh` already replaces and checks one instance at a time (the offline self-test covers 2 instances), but the behaviour of the `asg` step in an image change with 2 instances, and whether the ops policy is enough with 2, **is not implemented and was not tested** [inferred]. Another way is `--rollout restart` on the lab image (it restarts only the launcher; 28 seconds measured; the application restarts too).
2. **When `--check` fails, `current.json` stays on the new version**; roll back by hand (3.1).
3. **`--rollout restart` restarts all instances first and then checks**; it is not one by one.
4. **The "version cannot be reused" rule is checked only on the client.** `current.json` is not signed; whoever can write to the bucket can roll back to any validly signed older version.
5. **A new application in scheme B needs one AMI rebuild** (the application list is in the read-only root and protected by PCR4); a new version does not.
6. **Secret names are global per scheme**; use `<app>.<key>` to avoid clashes (Part 3).
7. **When a permission is really missing, the script needs about 54 seconds to report it** (`retry_denied`, 10 x 6 seconds, 1.6).
8. **`.metal` types have no NitroTPM** and cannot be used.
9. **KIWI builds are not bit-for-bit reproducible**: two builds of the same input give different PCR4 values; what is approved is the artifact of one build. When the build fingerprint is unchanged the script reuses the raw image on the build host, which is why PCR4 returns to its old value after `ENABLE_SSM` goes back to `false` (2.6).
10. **Automation in the account can attach policies to the instance role** (2.5); the deployment script corrects the prod role, but only in the next run.
11. **Not tested:** the KMS NitroTPM conditions and instance type availability in Regions other than `ap-northeast-1`; cosign on an ops machine that is completely offline; the list of outbound destinations (`lp/docs/egress-allowlist.md`, [inferred]).
