# Zero-Trust-Network-Architecture

[![Terraform](https://img.shields.io/badge/Terraform-%235835CC?style=flat-square&logo=terraform&logoColor=white)](https://github.com/skytruong90/Zero-Trust-Network-Architecture)
[![AWS](https://img.shields.io/badge/AWS-%23FF9900?style=flat-square&logo=amazon-aws&logoColor=white)](https://github.com/skytruong90/Zero-Trust-Network-Architecture)
[![Domain](https://img.shields.io/badge/Domain-Defense_Security-red?style=flat-square)](https://github.com/skytruong90/Zero-Trust-Network-Architecture)
[![Status](https://img.shields.io/badge/Status-Active-00FF88?style=flat-square)](https://github.com/skytruong90/Zero-Trust-Network-Architecture)

# Project Overview
## Zero Trust Network Architecture on AWS

Terraform implementation of a zero trust architecture, mapped to
[NIST SP 800-207](https://csrc.nist.gov/publications/detail/sp/800-207/final) and the DoD
Zero Trust Reference Architecture.

The organising idea is that there is no trusted network. A request from inside the VPC is
checked exactly as hard as one from outside, and access is granted per session, per
resource, only after identity and device posture are verified.

**88 resources across 6 modules, 2,800 lines of Terraform.**

---

## The decision that shapes everything else

**There is no internet gateway and no NAT gateway in this VPC.**

Most AWS reference architectures put workloads in private subnets with NAT egress. That is
a reasonable default and it is not what this does.

A compromised workload's first move is almost always to reach something outbound — a
command-and-control host, somewhere to send data. Egress rules try to stop that, and egress
rules can be misconfigured. A missing route cannot be misconfigured. If there is no path,
there is no path.

Everything the workload needs arrives over PrivateLink instead. Adding a new dependency
means adding an endpoint and writing down why, which is exactly the friction that should
exist.

---

## Layout

```
VPC 10.20.0.0/16   —  no internet gateway, no NAT gateway
│
├── app tier      workloads. May reach the data tier on 5432 and endpoints on 443.
├── data tier     stateful services. Reachable only from the app tier.
└── mgmt tier     PrivateLink endpoints. Reachable on 443 from app and data.
```

Each tier gets its own route table, network ACL, and security group. Traffic between tiers
crosses two independent filters — the stateless NACL at the subnet edge and the stateful
security group at the interface — so a mistake in one is still caught by the other.

Security group rules reference **other security groups**, never CIDR ranges. "The data tier
accepts 5432 from the app tier" stays true when addresses change. "Accepts 5432 from
10.20.16.0/20" quietly becomes wrong the first time somebody renumbers a subnet.

---

## What a single request has to pass

A workload reading an object from S3:

| # | Check | Enforced by |
|---|---|---|
| 1 | Egress allowed to the endpoint group only | Security group |
| 2 | Destination inside the VPC | Network ACL |
| 3 | Principal belongs to this account | VPC endpoint policy |
| 4 | Request over TLS, correct KMS key, right account | Bucket policy |
| 5 | Role permits this action on this bucket | IAM |
| 6 | Principal may use this key | KMS key policy |

Six independent denials. No single misconfiguration grants access on its own.

---

## Pillars

| Pillar | Implementation | Module |
|---|---|---|
| **Identity** | MFA-gated roles, one-hour sessions, permissions boundary blocking privilege escalation, optional Identity Center | `identity` |
| **Device** | SSM inventory and daily patch scans, 15 Config rules covering patching, encryption, IMDSv2, public exposure | `device_trust` |
| **Network** | Tiered subnets, no internet route, 9 PrivateLink endpoints, NACLs, flow logs at one-minute granularity | `network` |
| **Application** | Private API Gateway, SigV4 on every call, optional mutual TLS, WAF with managed rules and rate limiting | `application` |
| **Data** | Per-purpose CMKs with rotation, deny-by-default bucket policies, versioning, access logging | `data_protection` |
| **Visibility** | CloudTrail with log file validation and object-level events, GuardDuty, Security Hub against three benchmarks, Config, SNS alerting | `visibility` |

Full tenet-by-tenet mapping with file references: [`docs/nist-800-207-mapping.md`](docs/nist-800-207-mapping.md).

---

## Getting started

```bash
git clone <your-repo-url>
cd zero-trust-aws/terraform

terraform init
terraform plan  -var-file=environments/dev.tfvars
terraform apply -var-file=environments/dev.tfvars
```

Deploy into a **dedicated account**. This turns on CloudTrail, Config, GuardDuty and
Security Hub at the account level and will collide with an existing setup.

Full instructions, costs, and teardown notes: [`docs/deployment.md`](docs/deployment.md).

---

## Verification

```bash
./scripts/validate.sh
```

That runs formatting, `terraform validate` on the root module and on each module
independently, and a cross-reference checker.

The cross-reference checker (`scripts/validate_references.py`) exists because
`terraform validate` needs providers downloaded from the registry, so it cannot run in a
locked-down environment. The checker needs only a parser and catches the mistakes that
actually happen when refactoring modules:

- a module call passing an input the module does not declare
- a required module input nobody passes
- `var.X` referenced where `X` is never declared
- `module.Y.Z` referenced where `Y` or `Z` does not exist
- duplicate resource addresses
- variables declared and never used

It found five dead variables during development. It is a complement to
`terraform validate`, not a replacement — it knows nothing about provider schemas, so it
cannot tell you an argument name is wrong. CI runs both.

---

## Two footguns this avoids

Both are the kind of thing that looks correct in review and fails silently after deployment.

**The encryption-header deny.** A very common bucket policy denies `s3:PutObject` when
`s3:x-amz-server-side-encryption` is not `aws:kms`, using `StringNotEquals`. That looks
strict and is subtly broken: `StringNotEquals` also denies requests that omit the header
entirely — which is exactly what CloudTrail and Config send. The result is a bucket that
appears correctly hardened and quietly receives no audit logs at all. This uses
`StringNotEqualsIfExists`, so only an explicitly wrong value is rejected, and bucket-level
default encryption covers the rest.

**The cross-account deny.** Denying every principal outside the account is right, but AWS
service principals act on the account's behalf and do not present a matching account ID. A
naive version of that statement blocks CloudTrail from writing to its own bucket. The
statement here pairs the account check with a `Null` test on `aws:PrincipalIsAWSService`.

There is also a structural note worth mentioning: the audit bucket's policy lives in
`data_protection`, not `visibility`, even though CloudTrail and Config are what need those
permissions. A bucket has exactly one policy, so the module owning the bucket must own its
policy — putting the CloudTrail statements in `visibility` would create a dependency cycle,
since `visibility` already depends on `data_protection` for the bucket name.

---

## Limitations

Stated plainly, because each one is a real gap rather than an oversight.

- **Not deployed against a live AWS account.** The code is format-checked, cross-reference
  checked, and CI runs `terraform validate` against the real provider schema. It has not
  been applied to an account, so runtime behaviour — service enablement ordering, IAM
  propagation delays — is unverified. Read the plan before you apply.
- **Policy is dynamic at request time, not posture-gated.** IAM conditions evaluate MFA,
  TLS, source endpoint, and account on every request, which is the IAM-native form of NIST
  Tenet 4. A full 800-207 policy engine would also consult live device posture at the moment
  of the request. Config reports posture continuously here but does not gate individual
  requests on it.
- **No automated response.** Findings are detected and alerted. Nothing quarantines an
  instance or revokes a session automatically. This is the DoD "Automation & Orchestration"
  pillar and it is the largest missing piece.
- **Single account.** A production deployment would use AWS Organizations with SCPs, a
  separate log archive account, and delegated administration for the security services.
- **The API is a mock endpoint.** `/health` returns a fixed response. This project is the
  security architecture around an application, not the application.
- **No data classification.** Config records what exists; nothing classifies sensitivity.
  Macie or an enforced tagging standard would be the next addition.

---

## Layout

```
terraform/
  main.tf                  module wiring
  variables.tf             all inputs, with validation blocks
  outputs.tf               including a zero_trust_summary for a quick posture check
  locals.tf                naming and common tags
  versions.tf              version pins and a commented remote-state backend
  environments/            dev.tfvars, prod.tfvars
  modules/
    identity/              roles, MFA conditions, permissions boundary
    network/               VPC, tiers, NACLs, security groups, PrivateLink, flow logs
    device_trust/          SSM associations, 15 Config posture rules
    application/           API Gateway, mTLS, WAF
    data_protection/       KMS keys, buckets, bucket policies
    visibility/            CloudTrail, GuardDuty, Security Hub, Config, alerting
docs/
  architecture.md          design decisions and request paths
  nist-800-207-mapping.md  tenet-by-tenet mapping with file references
  deployment.md            deploying, costs, teardown, troubleshooting
scripts/
  validate.sh              everything CI runs, locally
  validate_references.py   offline cross-reference checker
.github/workflows/
  terraform.yml            fmt, validate, per-module validate, Checkov, Trivy
```

**Stack:** Terraform 1.5+, AWS provider 5.x, GitHub Actions, Checkov, Trivy, Python 3.

---

## Notes

All values are synthetic. No account IDs, domains, or CIDR ranges here correspond to any
real environment.

CI runs with no AWS credentials configured. Every check is static analysis against the code,
so a fork or pull request cannot reach an AWS account.

---

<div align="center">

[![View Repository](https://img.shields.io/badge/View_Repository-%E2%86%97-00C8FF?style=for-the-badge&labelColor=050A0F)](https://github.com/skytruong90/Zero-Trust-Network-Architecture)

</div>
