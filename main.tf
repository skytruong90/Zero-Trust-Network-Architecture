# ---------------------------------------------------------------------------
# Network segmentation
#
# There is no internet gateway and no NAT gateway anywhere in this VPC. That is
# deliberate: if there is no route to the internet, a compromised workload cannot
# reach a command-and-control server no matter what the security groups say.
# Everything AWS-facing goes through PrivateLink endpoints instead.
# ---------------------------------------------------------------------------

resource "aws_vpc" "main" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "${var.name_prefix}-vpc"
  }
}

# Three tiers, each in its own subnet, so traffic between them crosses a policy boundary.
# Splitting the VPC into 8 blocks leaves room to add tiers later without renumbering.
locals {
  tiers = {
    app  = 0 # workloads
    data = 1 # databases and stateful services
    mgmt = 2 # PrivateLink endpoints and administrative access
  }
}

resource "aws_subnet" "tier" {
  for_each = {
    for pair in setproduct(keys(local.tiers), range(length(var.availability_zones))) :
    "${pair[0]}-${pair[1]}" => {
      tier   = pair[0]
      az_idx = pair[1]
    }
  }

  vpc_id            = aws_vpc.main.id
  availability_zone = var.availability_zones[each.value.az_idx]

  # Carves a /20 per tier per AZ out of the VPC range.
  cidr_block = cidrsubnet(
    var.vpc_cidr,
    4,
    local.tiers[each.value.tier] * length(var.availability_zones) + each.value.az_idx
  )

  # No workload should ever receive a public IP in this architecture.
  map_public_ip_on_launch = false

  tags = {
    Name = "${var.name_prefix}-${each.value.tier}-${var.availability_zones[each.value.az_idx]}"
    Tier = each.value.tier
  }
}

# One route table per tier. None of them contain a default route to the internet.
resource "aws_route_table" "tier" {
  for_each = local.tiers

  vpc_id = aws_vpc.main.id

  tags = {
    Name = "${var.name_prefix}-rt-${each.key}"
    Tier = each.key
  }
}

resource "aws_route_table_association" "tier" {
  for_each = aws_subnet.tier

  subnet_id      = each.value.id
  route_table_id = aws_route_table.tier[each.value.tags["Tier"]].id
}

# ---------------------------------------------------------------------------
# Network ACLs
#
# A second layer of filtering underneath the security groups. Security groups are
# stateful and attached to instances; NACLs are stateless and attached to subnets,
# so a mistake in one is still caught by the other.
# ---------------------------------------------------------------------------

resource "aws_network_acl" "tier" {
  for_each = local.tiers

  vpc_id     = aws_vpc.main.id
  subnet_ids = [for k, s in aws_subnet.tier : s.id if s.tags["Tier"] == each.key]

  tags = {
    Name = "${var.name_prefix}-nacl-${each.key}"
    Tier = each.key
  }
}

# Only traffic from inside the VPC is allowed in.
resource "aws_network_acl_rule" "ingress_vpc" {
  for_each = local.tiers

  network_acl_id = aws_network_acl.tier[each.key].id
  rule_number    = 100
  egress         = false
  protocol       = "-1"
  rule_action    = "allow"
  cidr_block     = var.vpc_cidr
}

# Return traffic uses ephemeral ports, which stateless NACLs must be told to allow.
resource "aws_network_acl_rule" "ingress_ephemeral" {
  for_each = local.tiers

  network_acl_id = aws_network_acl.tier[each.key].id
  rule_number    = 110
  egress         = false
  protocol       = "tcp"
  rule_action    = "allow"
  cidr_block     = var.vpc_cidr
  from_port      = 1024
  to_port        = 65535
}

resource "aws_network_acl_rule" "egress_vpc" {
  for_each = local.tiers

  network_acl_id = aws_network_acl.tier[each.key].id
  rule_number    = 100
  egress         = true
  protocol       = "-1"
  rule_action    = "allow"
  cidr_block     = var.vpc_cidr
}

# ---------------------------------------------------------------------------
# Security groups
#
# Every group starts with no rules at all. Access is then granted one direction at
# a time, by referencing another security group rather than a CIDR range. Group
# references keep the policy correct even when addresses change.
# ---------------------------------------------------------------------------

resource "aws_security_group" "app" {
  name_prefix = "${var.name_prefix}-app-"
  description = "Application tier. Accepts nothing by default."
  vpc_id      = aws_vpc.main.id

  # Terraform destroys before creating without this, which breaks anything attached.
  lifecycle {
    create_before_destroy = true
  }

  tags = {
    Name = "${var.name_prefix}-sg-app"
  }
}

resource "aws_security_group" "data" {
  name_prefix = "${var.name_prefix}-data-"
  description = "Data tier. Reachable only from the application tier."
  vpc_id      = aws_vpc.main.id

  lifecycle {
    create_before_destroy = true
  }

  tags = {
    Name = "${var.name_prefix}-sg-data"
  }
}

resource "aws_security_group" "endpoints" {
  name_prefix = "${var.name_prefix}-vpce-"
  description = "PrivateLink endpoints. Accepts HTTPS from inside the VPC only."
  vpc_id      = aws_vpc.main.id

  lifecycle {
    create_before_destroy = true
  }

  tags = {
    Name = "${var.name_prefix}-sg-endpoints"
  }
}

# The data tier accepts PostgreSQL only, and only from the application tier.
resource "aws_vpc_security_group_ingress_rule" "data_from_app" {
  security_group_id            = aws_security_group.data.id
  referenced_security_group_id = aws_security_group.app.id
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
  description                  = "PostgreSQL from the application tier"
}

# Endpoints accept HTTPS from the application and data tiers.
resource "aws_vpc_security_group_ingress_rule" "endpoints_from_app" {
  security_group_id            = aws_security_group.endpoints.id
  referenced_security_group_id = aws_security_group.app.id
  from_port                    = 443
  to_port                      = 443
  ip_protocol                  = "tcp"
  description                  = "HTTPS from the application tier"
}

resource "aws_vpc_security_group_ingress_rule" "endpoints_from_data" {
  security_group_id            = aws_security_group.endpoints.id
  referenced_security_group_id = aws_security_group.data.id
  from_port                    = 443
  to_port                      = 443
  ip_protocol                  = "tcp"
  description                  = "HTTPS from the data tier"
}

# Outbound is granted per destination, never as a blanket allow-all rule.
resource "aws_vpc_security_group_egress_rule" "app_to_endpoints" {
  security_group_id            = aws_security_group.app.id
  referenced_security_group_id = aws_security_group.endpoints.id
  from_port                    = 443
  to_port                      = 443
  ip_protocol                  = "tcp"
  description                  = "HTTPS to AWS services over PrivateLink"
}

resource "aws_vpc_security_group_egress_rule" "app_to_data" {
  security_group_id            = aws_security_group.app.id
  referenced_security_group_id = aws_security_group.data.id
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
  description                  = "PostgreSQL to the data tier"
}

resource "aws_vpc_security_group_egress_rule" "data_to_endpoints" {
  security_group_id            = aws_security_group.endpoints.id
  referenced_security_group_id = aws_security_group.data.id
  from_port                    = 443
  to_port                      = 443
  ip_protocol                  = "tcp"
  description                  = "HTTPS response path to the data tier"
}

# Any explicitly approved external destination gets its own rule and a reason.
resource "aws_vpc_security_group_egress_rule" "app_approved_external" {
  for_each = toset(var.allow_egress_cidrs)

  security_group_id = aws_security_group.app.id
  cidr_ipv4         = each.value
  from_port         = 443
  to_port           = 443
  ip_protocol       = "tcp"
  description       = "Approved external destination"
}

# ---------------------------------------------------------------------------
# PrivateLink endpoints
#
# These are what make a VPC with no internet route usable. Each one is locked to
# this account, so a stolen credential from another account cannot use them.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "endpoint_same_account" {
  statement {
    sid    = "AllowThisAccountOnly"
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = ["*"]
    }

    actions   = ["*"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:PrincipalAccount"
      values   = [var.account_id]
    }
  }
}

resource "aws_vpc_endpoint" "interface" {
  for_each = toset(var.interface_endpoint_services)

  vpc_id            = aws_vpc.main.id
  service_name      = "com.amazonaws.${data.aws_region.current.name}.${each.value}"
  vpc_endpoint_type = "Interface"

  # Endpoints live in the management tier, which nothing else routes through.
  subnet_ids = [for k, s in aws_subnet.tier : s.id if s.tags["Tier"] == "mgmt"]

  security_group_ids  = [aws_security_group.endpoints.id]
  private_dns_enabled = true
  policy              = data.aws_iam_policy_document.endpoint_same_account.json

  tags = {
    Name = "${var.name_prefix}-vpce-${each.value}"
  }
}

# S3 and DynamoDB use gateway endpoints, which are free and attach to route tables.
resource "aws_vpc_endpoint" "gateway" {
  for_each = toset(["s3", "dynamodb"])

  vpc_id            = aws_vpc.main.id
  service_name      = "com.amazonaws.${data.aws_region.current.name}.${each.value}"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [for rt in aws_route_table.tier : rt.id]
  policy            = data.aws_iam_policy_document.endpoint_same_account.json

  tags = {
    Name = "${var.name_prefix}-vpce-${each.value}"
  }
}

data "aws_region" "current" {}

# ---------------------------------------------------------------------------
# Flow logs
#
# Records every connection attempt, including the rejected ones. Rejects are the
# useful part: they are how lateral movement shows up before it succeeds.
# ---------------------------------------------------------------------------

resource "aws_cloudwatch_log_group" "flow_logs" {
  name              = "/aws/vpc/${var.name_prefix}/flow-logs"
  retention_in_days = var.log_retention_days
  kms_key_id        = var.kms_key_arn

  tags = {
    Name = "${var.name_prefix}-flow-logs"
  }
}

data "aws_iam_policy_document" "flow_logs_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["vpc-flow-logs.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "flow_logs" {
  name_prefix        = "${var.name_prefix}-flowlogs-"
  assume_role_policy = data.aws_iam_policy_document.flow_logs_assume.json
}

data "aws_iam_policy_document" "flow_logs" {
  statement {
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents",
      "logs:DescribeLogStreams",
    ]
    # Scoped to this one log group rather than "*".
    resources = ["${aws_cloudwatch_log_group.flow_logs.arn}:*"]
  }
}

resource "aws_iam_role_policy" "flow_logs" {
  name_prefix = "flowlogs-"
  role        = aws_iam_role.flow_logs.id
  policy      = data.aws_iam_policy_document.flow_logs.json
}

resource "aws_flow_log" "main" {
  vpc_id          = aws_vpc.main.id
  traffic_type    = "ALL"
  iam_role_arn    = aws_iam_role.flow_logs.arn
  log_destination = aws_cloudwatch_log_group.flow_logs.arn

  # One-minute aggregation so an investigation is not stuck waiting ten minutes.
  max_aggregation_interval = 60

  tags = {
    Name = "${var.name_prefix}-flow-log"
  }
}
