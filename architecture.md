# Architecture

## The core decision

Most AWS reference architectures put workloads in private subnets and give them internet
access through a NAT gateway. That is a reasonable default, and it is not what this
repository does.

There is no internet gateway and no NAT gateway in this VPC.

The reasoning is that a compromised workload's first move is almost always to reach
something on the internet — a command-and-control host, a place to send data. Security
groups and egress rules try to prevent that, and they can be misconfigured. A missing
route cannot be misconfigured. If there is no path, there is no path.

The cost of that decision is that everything the workload needs must arrive another way,
which is what the PrivateLink endpoints are for. Adding a service means adding an endpoint
and a reason, which is exactly the friction that should exist.

---

## Network layout

```
VPC 10.20.0.0/16   (no internet gateway, no NAT gateway)
│
├── app tier    /20 per availability zone
│     └── workloads. May reach: the data tier on 5432, endpoints on 443. Nothing else.
│
├── data tier   /20 per availability zone
│     └── stateful services. Reachable only from the app tier.
│
└── mgmt tier   /20 per availability zone
      └── PrivateLink endpoints. Reachable on 443 from app and data.
```

Each tier has its own route table, its own network ACL, and its own security group. Traffic
between tiers crosses two independent filters: the stateless NACL at the subnet edge and
the stateful security group at the interface. A mistake in one is still caught by the other.

Security group rules reference other security groups, never CIDR ranges. A rule that says
"the data tier accepts 5432 from the app tier" stays correct when addresses change; a rule
that says "accepts 5432 from 10.20.16.0/20" quietly becomes wrong the first time someone
renumbers a subnet.

---

## Request path

A workload calling S3:

```
workload in app tier
   -> security group egress: 443 to the endpoints group only
   -> NACL: destination inside the VPC
   -> gateway endpoint for S3, via the tier route table
   -> endpoint policy: is this principal in our account?
   -> bucket policy: TLS? correct KMS key? our account?
   -> IAM: does the workload role allow this action on this bucket?
   -> object, decrypted with a KMS key whose policy is also checked
```

Six independent checks, each of which can deny. That is the point of the design: no single
misconfiguration grants access on its own.

---

## Module dependencies

```
data_protection          KMS keys and buckets
   |                     (first, because its keys encrypt everything else)
   +--> network          flow logs encrypted with the logs key
   +--> identity         workload role scoped to the data key and app bucket
   +--> visibility       CloudTrail encrypted, writes to the audit bucket
   |       |
   |       +--> device_trust   Config rules need the recorder to exist first
   |
   +--> application      API logs encrypted with the logs key
```

One dependency is worth explaining because it is not obvious. The audit bucket's policy
lives in `data_protection`, not `visibility`, even though CloudTrail and Config are what
need those permissions. A bucket can only have one policy, so the module that owns the
bucket must own its policy. Putting the CloudTrail statements in `visibility` would create
a cycle: `visibility` already depends on `data_protection` for the bucket name.

---

## Two deliberate footguns avoided

**The encryption-header deny.** A common bucket policy denies `s3:PutObject` when
`s3:x-amz-server-side-encryption` is not `aws:kms`, using `StringNotEquals`. That looks
strict and is subtly broken: it also denies requests that omit the header entirely, which
is what CloudTrail and Config send. The result is a bucket that appears correctly hardened
and silently receives no audit logs. This repository uses `StringNotEqualsIfExists`, so
only an explicitly wrong value is rejected, and bucket-level default encryption handles the
rest. See `modules/data_protection/main.tf`.

**The cross-account deny.** Denying every principal outside the account is right, but AWS
service principals act on the account's behalf and do not carry an account ID that matches.
A naive version of this statement blocks CloudTrail from writing to its own bucket. The
statement here pairs the account check with a `Null` test on `aws:PrincipalIsAWSService`.

Both are the kind of thing that only shows up after deployment, when something quietly
stops logging.

---

## What runs where

| Concern | Service | Why this one |
|---|---|---|
| Identity | IAM roles, optional Identity Center | No long-lived keys; sessions expire |
| Device posture | SSM + Config rules | Managed rules, no Lambda to maintain |
| Segmentation | Subnets, SGs, NACLs | Two independent filters per boundary |
| Private connectivity | PrivateLink | Removes the need for any internet route |
| Application | API Gateway private endpoint | Not resolvable or reachable from outside |
| Data | KMS CMKs, S3 bucket policies | Data defends itself independent of network |
| Audit | CloudTrail with log file validation | Tampering becomes provable |
| Detection | GuardDuty, Security Hub | Managed detection, benchmark scoring |
