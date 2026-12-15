# Environment requirements and checklist

> Check each item before you deploy this sample in your own account. The variables in `config.env` are described in `config.env.example`; the variables of the least-privilege flow in `lp/lp.env` are described in `lp/lp.env.example` and in the section "The lp flow: ops machine and `lp/lp.env`" below.
> Evidence tags: [measured] = observed in a test run, [public docs] = from AWS documentation, [inferred] = reasoning, not tested. The tests ran in one account in `ap-northeast-1`.
> This is sample code for non-production use.

## Preflight script

This is the preflight of the scripts in `infra/` (the "low-level" way). The lp flow has its own read-only check, `lp/00-env-check.sh`, described below; it uses `lp/lp.env` and generates `config.env` itself.

```bash
cp config.env.example config.env
bash infra/00-preflight.sh
```

The script makes read-only calls. It prints `OK`, `FAIL` or `INFO` for each item. The last line is `preflight: <n> failure(s)`. The exit code is 1 if there is a FAIL. The output of the test environment [measured]:

| Check | Result in the test environment |
|---|---|
| Account, caller, Region | OK |
| Operator principal (the ARN written into the key policy) | OK, prints the resolved ARN (an IAM user in the tests) |
| Local tools jq, python3, openssl | OK (jq 1.7.1, Python 3.9.6, OpenSSL 4.0.3) |
| cosign | OK (v2.6.5) |
| Both private subnets belong to `VPC` | OK (`ap-northeast-1a`, `ap-northeast-1c`) |
| Default route of the subnets goes through NAT | OK |
| NitroTPM for `INSTANCE_TYPE` and `MATRIX_TYPES` (`m8a.large`, `c8a.large`, `m8i.large`) | `supported 2.0` |
| NitroTPM for `m8a.metal-24xl` | `unsupported` (INFO) |
| Build host instance type | `c7i.2xlarge` (INFO) |

## `config.env`

| Variable | Meaning | Value in the tests |
|---|---|---|
| `PREFIX` | Prefix of resource names and value of the tag `Project` | `nitrotpmec2` |
| `REGION` | Region | `ap-northeast-1` |
| `ACCOUNT` | Account ID | `123456789012` (placeholder) |
| `VPC` | VPC of the instances. It is also written into the key policy. | `vpc-xxxxxxxxxxxxxxxxx` (placeholder, see note 1) |
| `SUBNETS` | Private subnets (space separated) | Two, for example `subnet-xxxxxxxxxxxxxxxxx subnet-yyyyyyyyyyyyyyyyy` (see note 1) |
| `INSTANCE_TYPE` | Main test instance type | `m8a.large` |
| `MATRIX_TYPES` | Optional: more instance types that the preflight checks for NitroTPM (space separated) | Default `c8a.large m8i.large` |
| `BUILDER_TYPE` | Instance type of the build host | `c7i.2xlarge` |
| `COSIGN` | Path of cosign 2.6.x | `cosign` |

Note:
1. `VPC` is written into the condition `aws:Ec2InstanceSourceVpc` of the release key. An instance must be launched in this VPC, or KMS refuses it. The subnets need outbound access through NAT (or VPC endpoints for the services listed in "Network and outbound access"). `BUILDER_SUBNET` is optional and defaults to the first entry of `SUBNETS`.

## Instance types

| Instance type | NitroTPM | Use in the tests |
|---|---|---|
| `m8a.large` (AMD) | Supported | Main test type, all cases |
| `c8a.large` (AMD) | Supported | Smoke test (case 12) |
| `m8i.large` (Intel) | Supported | Smoke test (case 12) |
| `m8a.metal-24xl` | Not supported | Cannot be used |
| `c7i.2xlarge` | - | Build host |

[measured] For one image, PCR4, PCR7, PCR12 and PCR13 are identical on the three instance families, and so is PCR0. One approval covers all three. Larger sizes were not tested. [public docs] NitroTPM requires UEFI boot. `.metal` types have no NitroTPM ([measured] `NitroTpmSupport=unsupported`).

## Network and outbound access

The instances and the build host are in private subnets and have **no inbound rules** (security groups `<PREFIX>-inst-sg` and `<PREFIX>-builder-sg`). Outbound:

| Who | Access | Purpose |
|---|---|---|
| Instance (`keyd`) | Regional endpoints of KMS and Secrets Manager | Fetch ciphertext, Decrypt |
| Instance (scheme B launcher) | S3 | Download release packages |
| Instance (LAB) | SSM (`ssm`, `ssmmessages`, `ec2messages`) | Tests only |
| Instance | IMDS `169.254.169.254` | Role credentials (root only) |
| Build host | Amazon Linux 2023 package repositories | Toolchain, image packages |
| Build host | EC2, SSM | Create volumes and snapshots, register the AMI, accept commands |
| Operator machine | EC2, ASG, IAM, KMS, Secrets Manager, S3, SSM, tagging APIs | Deploy, test, clean up |

The prod image has no SSM agent. A prod instance needs only KMS and Secrets Manager (and S3 in scheme B).

## Permissions of the operator identity

With the lp flow the operator does not need administrator permissions: an administrator attaches the managed policies `<PREFIX>-ops*` to the role of the ops machine once, and roles that ops creates carry the permissions boundary `<PREFIX>-boundary` (see [lp/README-lp.md](../lp/README-lp.md), Part 1, and [lp/policy/README.md](../lp/policy/README.md)). If you run the scripts in `infra/` directly, as in the first test campaign, the tests used an IAM identity with administrator permissions. To narrow it down, deployment and cleanup need:

- **EC2**: `RunInstances`, `CreateLaunchTemplate(Version)`, `ModifyLaunchTemplate`, `CreateSecurityGroup`, `Describe*`, `TerminateInstances`, `RegisterImage` / `DeregisterImage`, `DeleteSnapshot`, `GetConsoleOutput`, `CreateTags`, `RebootInstances`;
- **Auto Scaling**: `Create/Update/DeleteAutoScalingGroup`, `StartInstanceRefresh`, `TerminateInstanceInAutoScalingGroup`, `Describe*`;
- **IAM**: create roles and instance profiles, `PutRolePolicy`, `AttachRolePolicy`, `PassRole` (to give the instance role to EC2);
- **KMS**: `CreateKey`, `CreateAlias`, `PutKeyPolicy`, `GetKeyPolicy`, `Encrypt`, `Sign` / `GetPublicKey` (the signer in scheme B), `ScheduleKeyDeletion`;
- **Secrets Manager**: `CreateSecret`, `PutSecretValue`, `DeleteSecret`;
- **S3** (scheme B): create the bucket, `PutObject`, `DeleteObject`, `PutBucketPolicy`, `PutPublicAccessBlock`;
- **SSM**: `SendCommand`, `GetCommandInvocation` (build host and LAB instances);
- **Tagging API**: `tag:GetResources` (the tag query of the cleanup script).

The identity that runs `infra/50-kms.sh` and `infra/70-release-key.sh` is written into the key policies: as the signer of the sign key, and in `AllowEncryptByKeyAdmin` of the release key. The ARN is resolved by `operator_arn` in `infra/lib.sh`. For an IAM user, the ARN is used as it is. For an assumed role (including IAM Identity Center / SSO), the script calls `aws iam get-role --role-name <role name>` to get the real ARN of the role and **keeps its path**. SSO roles live under `/aws-reserved/sso.amazonaws.com/<Region>/`, so a `role/<role name>` built only from the STS ARN is wrong. For this reason the identity needs `iam:GetRole` on its own role. `infra/00-preflight.sh` prints the result (the `operator-principal` line). [measured] A role with a path was checked in the test account: with the STS answer replaced by a role that has a path, the real `iam get-role` returned an ARN that includes the path. The operator identity of the tests was an IAM user, so an SSO identity itself was not tested.

Warning: automation in your account may change the roles that this sample creates. In the test account, an automation for automatic SSM onboarding attached `AmazonSSMManagedInstanceCore` to the prod instance roles. [measured] The prod image has no SSM agent, so this did not create an operator channel (case P). The cleanup script detaches it as well.

## The lp flow: ops machine and `lp/lp.env`

The lp flow runs from one **ops machine** (an Amazon Linux 2 instance in the tests) that has an instance role with the managed policies `<PREFIX>-ops*`, and it can reach the AWS service endpoints. By design the ops machine does not need Internet access; only the build host goes out through NAT, and only to the AL2023 package repositories. The outbound destinations are in [lp/docs/egress-allowlist.md](../lp/docs/egress-allowlist.md) [inferred: made from known dependencies, not measured].

| Item | Requirement |
|---|---|
| AWS CLI | **v2** on the ops machine (Amazon Linux 2 ships v1 in `/usr/bin/aws`; the scripts refuse v1; put `/usr/local/bin` first in `PATH`) |
| jq | 1.6 or newer recommended; 1.5 (the default of Amazon Linux 2) works, because the one 1.6 function that the scripts use (`walk`) is defined in `infra/70-release-key.sh`; a full deployment was run with jq 1.6 and newer, not with 1.5 [measured] |
| cosign | 2.6.x, scheme B only |
| python3, openssl, base64, sha256sum, curl | Included in Amazon Linux 2 |
| IAM quota "Managed policies per role" | 20 by default (can be raised to 25; older accounts may have 10). The ops role needs 3 slots per prefix; `lp/00-env-check.sh` and `apply-policies.sh` count them [public docs] |
| Instance type | Must report `NitroTpmSupport=supported` and be offered in the Availability Zone of the chosen subnet; `.metal` types cannot be used |
| Build host subnet | A `0.0.0.0/0` route to a NAT gateway |

`lp/lp.env` (copy `lp/lp.env.example`) accepts only these names: `PREFIX`, `REGION`, `ACCOUNT`, `VPC`, `SUBNETS`, `BUILDER_SUBNET`, `INSTANCE_TYPE`, `BUILDER_TYPE`, `COSIGN`, `SCHEME`, `ENABLE_SSM`, `APPS`, `EXTRA_PACKAGES`, `MATRIX_TYPES`. Any other name (for example a typo) stops every lp script. The meaning of each variable is in [lp/README-lp.md](../lp/README-lp.md), 2.4. `PREFIX`, `REGION`, `ACCOUNT`, `VPC`, `SUBNETS`, `BUILDER_SUBNET`, `INSTANCE_TYPE`, `BUILDER_TYPE` and `SCHEME` are also written into the policies, so the administrator and the operator must use the same values. [measured] The test environment was `ap-northeast-1` only; other Regions were not tested.

Offline self-tests of the lp scripts (they use a stand-in for the AWS CLI and never call AWS; they need python3, pytest and jmespath):

```bash
bash tests/lp-lib-selftest.sh      # expected: ALL PASS
bash tests/lp-deploy-selftest.sh   # expected: cases: 126, failures: 0
bash tests/lp-biz-selftest.sh      # expected: lp-biz-selftest: 113 case(s), 0 failure(s)
bash tests/lp-ship-selftest.sh     # expected: cases: 18, failures: 0
```

`lp/admin/policy-selftest.py` simulates the rendered policies with IAM (`iam:SimulateCustomPolicy`) and needs AWS credentials and `boto3`.

## Local tools

| Tool | Version in the tests | Use |
|---|---|---|
| AWS CLI | v2 | All scripts |
| bash | The 3.2 that ships with macOS is enough | All scripts |
| jq | 1.7.1 | JSON processing |
| python3 | 3.9.6 | Unit tests, `ci/sign-release.sh` writes the manifest |
| pytest, cryptography | - | Unit tests |
| openssl | 4.0.3 | Generate demo secrets |
| cosign | v2.6.5 | Scheme B signing, and the interoperability check of the launcher unit tests |

Unit tests (they make no AWS calls):

```bash
(cd keyd && python3 -m pytest -q)        # expected: 74 passed
(cd launcher && python3 -m pytest -q)    # expected: 58 passed
```

Note: without cosign on the local machine, 3 cosign interoperability tests of the launcher are skipped ([measured] with the earlier count of 55 tests: `52 passed, 3 skipped`). When the tests run as root, 1 owner-check test of keyd is skipped (a `skipif` condition in the test). [inferred] Running as root was not tested.

## Resources that the sample creates

All names start with `<PREFIX>-` (the secrets with `<PREFIX>/`) and carry the tag `Project=<PREFIX>`.

| Type | Name |
|---|---|
| Build host | `<PREFIX>-builder` (+ role, instance profile, security group) |
| KMS | `alias/<PREFIX>-sign`, `alias/<PREFIX>-a-release`, `alias/<PREFIX>-b-release` |
| IAM roles | `<PREFIX>-{a,b}-role`, `<PREFIX>-{a,b}-lab-role` (instance profiles with the same names) |
| Secrets Manager | `<PREFIX>/{a,b}-{wallet,web}` (ciphertext only) |
| S3 | `<PREFIX>-<account>-<region>` (scheme B) |
| AMI + snapshot | `<PREFIX>-<s>-<variant>-<time>` |
| Security group | `<PREFIX>-inst-sg` |
| Launch template + ASG | `<PREFIX>-<s>-<variant>` with the scripts in `infra/`; `<PREFIX>-<s>-asg` with `lp/10-deploy.sh`; one instance each |
| IAM policies (lp flow, created by the administrator) | `<PREFIX>-ops`, `<PREFIX>-ops-2`, `<PREFIX>-ops-3`, `<PREFIX>-boundary` (customer managed policies; the cleanup script does not delete them) |

At the peak of the tests, these were running at the same time: 1 build host (`c7i.2xlarge`) and 4 `m8a.large` instances (a-lab, a-prod, b-lab, b-prod). During the tests, 1 to 2 more instances ran for a short time (tamper test, old AMI, instance type smoke test) and were deleted afterwards. For how to delete everything, see `infra/99-cleanup.sh` and the README.
