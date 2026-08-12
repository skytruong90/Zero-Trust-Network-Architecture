# NIST SP 800-207 Mapping

NIST SP 800-207 defines zero trust through seven tenets rather than a product list.
This document maps each tenet to the code that implements it, so a reviewer can check
the claim against the file instead of taking it on trust.

Every row points at a real resource. Where a tenet is only partly satisfied, that is
stated rather than papered over.

---

### Tenet 1 — All data sources and computing services are considered resources

| Implementation | Location |
|---|---|
| Every resource carries `Project`, `Environment`, `ManagedBy`, `Framework` tags | `locals.tf`, applied via `default_tags` |
| AWS Config records the configuration of all supported resource types | `modules/visibility` — `aws_config_configuration_recorder` |
| Systems Manager inventories software on every managed instance | `modules/device_trust` — `aws_ssm_association.inventory` |

**Partial.** Config records what exists; it does not by itself classify data sensitivity.
A production deployment would add Macie or a tagging standard for data classification.

---

### Tenet 2 — All communication is secured regardless of network location

| Implementation | Location |
|---|---|
| Bucket policies deny any request where `aws:SecureTransport` is false | `modules/data_protection` — `DenyInsecureTransport` |
| The data KMS key denies use over plaintext transport | `modules/data_protection` — `DenyUnencryptedTransport` |
| AWS API traffic stays on the AWS network via PrivateLink, never the internet | `modules/network` — `aws_vpc_endpoint.interface` |
| API Gateway enforces TLS 1.2 as a minimum | `modules/application` — `security_policy = "TLS_1_2"` |
| Mutual TLS available for externally reachable APIs | `modules/application` — `mutual_tls_authentication` |

This tenet is the reason there is no "trusted internal network" here. A request from
inside the VPC is treated exactly like one from outside.

---

### Tenet 3 — Access is granted per session

| Implementation | Location |
|---|---|
| Role sessions capped at one hour by default | `variables.tf` — `max_session_duration_seconds` |
| `aws:MultiFactorAuthAge` rejects sessions whose MFA is older than the cap | `modules/identity` — `human_assume` |
| Identity Center permission sets use `PT1H` sessions | `modules/identity` — `aws_ssoadmin_permission_set` |
| No IAM users or long-lived access keys are created anywhere | absence is the control |

---

### Tenet 4 — Access is determined by dynamic policy

| Implementation | Location |
|---|---|
| Assume-role requires MFA present, recent, and over TLS | `modules/identity` — `human_assume` |
| Endpoint policies restrict use to this account's principals | `modules/network` — `endpoint_same_account` |
| API resource policy allows only one named VPC endpoint | `modules/application` — `api_private` |
| Bucket policies deny principals outside this account | `modules/data_protection` — `DenyOtherAccounts` |

**Partial.** These are attribute-based conditions evaluated at request time, which is the
IAM-native form of dynamic policy. A full 800-207 policy engine would also consult live
device posture at the moment of the request. Config here reports posture continuously but
does not gate individual requests on it — see the limitations section of the README.

---

### Tenet 5 — The enterprise monitors the integrity and posture of all assets

| Implementation | Location |
|---|---|
| 15 Config rules covering patching, encryption, IMDSv2, MFA, public exposure | `modules/device_trust` — `local.device_rules` |
| Daily patch compliance scans | `modules/device_trust` — `aws_ssm_association.patch_scan` |
| Security Hub scored against AWS FSBP, CIS 1.4.0, and NIST 800-53 Rev 5 | `modules/visibility` |
| GuardDuty with S3, EKS audit, and EBS malware scanning | `modules/visibility` — `aws_guardduty_detector` |

---

### Tenet 6 — Authentication and authorization are strictly enforced before access

| Implementation | Location |
|---|---|
| API methods require `AWS_IAM` authorization, so every call is signed | `modules/application` — `aws_api_gateway_method` |
| Explicit deny on any action without MFA | `modules/identity` — `DenyWithoutMfa` |
| Permissions boundary caps privileges even if a broad policy is attached later | `modules/identity` — `aws_iam_policy.boundary` |
| Boundary denies IAM self-escalation paths | `modules/identity` — `DenyPrivilegeEscalation` |
| Security groups deny by default; every allow references another group | `modules/network` |

---

### Tenet 7 — The enterprise collects information about current state and uses it to improve posture

| Implementation | Location |
|---|---|
| CloudTrail, multi-region, log file validation, KMS encrypted | `modules/visibility` — `aws_cloudtrail` |
| S3 object-level data events recorded, not just control plane calls | `modules/visibility` — `event_selector` |
| VPC flow logs capture accepted and rejected traffic at one-minute granularity | `modules/network` — `aws_flow_log` |
| API access logs include caller identity and client certificate subject | `modules/application` — `access_log_settings` |
| High severity findings routed to SNS | `modules/visibility` — `aws_cloudwatch_event_rule` |
| Attempts to disable logging raise their own alert | `modules/visibility` — `security_control_changes` |

---

## DoD Zero Trust Reference Architecture pillars

The DoD reference architecture organises the same ideas into seven pillars. Six are
implemented here; the seventh is deliberately out of scope.

| Pillar | Status | Notes |
|---|---|---|
| User | Implemented | MFA-gated roles, short sessions, optional Identity Center |
| Device | Implemented | SSM inventory and patch scanning, 15 Config posture rules |
| Network / Environment | Implemented | Tiered subnets, no internet route, PrivateLink, flow logs |
| Application & Workload | Implemented | Private API, SigV4 on every call, optional mTLS, WAF |
| Data | Implemented | Per-purpose CMKs with rotation, deny-by-default bucket policies |
| Visibility & Analytics | Implemented | CloudTrail, GuardDuty, Security Hub, Config, alerting |
| Automation & Orchestration | Partial | CI validates and scans on every commit; there is no automated response to findings |

Automated response — quarantining an instance when GuardDuty raises a finding, for
instance — is the honest gap. It is listed in the README rather than claimed here.
