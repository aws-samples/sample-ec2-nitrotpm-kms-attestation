# Start here

This repository shows how to release a secret only to an Amazon EC2 instance that proves, with NitroTPM attestation and AWS KMS, that it booted from an approved image. It also shows a least-privilege way to deploy it. It is sample code for non-production use and learning.

Who reads what:

| You are | Read | Then |
|---|---|---|
| Anyone who wants the idea first | [README.md](README.md) (what it is, safety, requirements) and [docs/glossary.md](docs/glossary.md) | [docs/design.md](docs/design.md) |
| The **administrator** who attaches the permissions | [README.md](README.md), Permissions, and [lp/README-lp.md](lp/README-lp.md) Part 1 | [lp/policy/README.md](lp/policy/README.md) (every policy statement), then run `lp/admin/apply-policies.sh` |
| The **operator** who deploys | [lp/README-lp.md](lp/README-lp.md) Part 2 | `lp/lp.env.example`, `lp/00-env-check.sh`, `lp/10-deploy.sh`, `lp/90-cleanup.sh` |
| The **application owner** | [docs/onboarding-your-application.md](docs/onboarding-your-application.md) and [lp/README-lp.md](lp/README-lp.md) Part 3 | `lp/biz/seal.sh`, `lp/biz/release.sh`, [docs/node-health-check.md](docs/node-health-check.md) |
| A **security reviewer** | [docs/threat-model.txt](docs/threat-model.txt), [docs/security-and-hardening.md](docs/security-and-hardening.md) | [docs/design.md](docs/design.md), [docs/test-results.md](docs/test-results.md) |
| Someone who wants to run the low-level scripts one by one | [README.md](README.md), "Run the low-level scripts one by one", and [docs/environment.md](docs/environment.md) | `infra/`, `ci/`, `tests/` |

The order of work, in short:

1. The operator copies `lp/lp.env.example` to `lp/lp.env` and fills it in.
2. The administrator runs `lp/admin/apply-policies.sh <ops-role-name>` once.
3. The operator runs `lp/00-env-check.sh` (expect 0 failures), then `lp/10-deploy.sh`.
4. The application owner seals secrets with `lp/biz/seal.sh` and puts the application in (scheme A: `lp/apps/<app>/`; scheme B: `lp/biz/release.sh`).
5. Anyone checks health with `lp/biz/node-health.sh --console <instance-id>`.
6. When the deployment is no longer needed, the operator runs `lp/90-cleanup.sh --yes`, then the administrator runs `lp/admin/remove-policies.sh <ops-role-name> --yes`.

Everything creates real AWS resources and costs money; use a dedicated test account and run `--dry-run` first where a script has it. Nothing in this repository was run against your account.
