# Zero-Trust-Network-Architecture

[![Terraform](https://img.shields.io/badge/Terraform-%235835CC?style=flat-square&logo=terraform&logoColor=white)](https://github.com/skytruong90/Zero-Trust-Network-Architecture)
[![AWS](https://img.shields.io/badge/AWS-%23FF9900?style=flat-square&logo=amazon-aws&logoColor=white)](https://github.com/skytruong90/Zero-Trust-Network-Architecture)
[![Domain](https://img.shields.io/badge/Domain-Defense_Security-red?style=flat-square)](https://github.com/skytruong90/Zero-Trust-Network-Architecture)
[![Status](https://img.shields.io/badge/Status-Active-00FF88?style=flat-square)](https://github.com/skytruong90/Zero-Trust-Network-Architecture)

## Project Overview

Terraform implementation of a Zero Trust Network Architecture (ZTNA) for defense cloud environments. Enforces "never trust, always verify" principles across all network layers — identity, device, application, and data — aligned to NIST SP 800-207 and DoD Zero Trust Reference Architecture.

---

## Zero Trust Pillars

| Pillar | Implementation |
|--------|---------------|
| Identity | AWS IAM Identity Center + MFA enforcement |
| Device | AWS Systems Manager compliance checks |
| Network | VPC micro-segmentation + PrivateLink |
| Application | API Gateway + WAF + mTLS |
| Data | KMS encryption + S3 bucket policies |
| Visibility | CloudTrail + Security Hub + GuardDuty |

---

## Getting Started

```bash
git clone https://github.com/skytruong90/Zero-Trust-Network-Architecture.git
cd Zero-Trust-Network-Architecture/terraform
terraform init
terraform plan -var="environment=dev"
terraform apply -var="environment=dev"
```

---

<div align="center">

[![View Repository](https://img.shields.io/badge/View_Repository-%E2%86%97-00C8FF?style=for-the-badge&labelColor=050A0F)](https://github.com/skytruong90/Zero-Trust-Network-Architecture)

</div>
