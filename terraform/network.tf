resource "aws_security_group" "app" {
  name        = "${local.name}-app"
  description = "Application traffic only. No SSH: management goes through SSM Session/Run Command."
  vpc_id      = data.aws_vpc.default.id

  tags = { Name = "${local.name}-app" }

  # Replace-before-destroy avoids a window where the instance has no group.
  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "http" {
  for_each = toset(var.allowed_http_cidrs)

  security_group_id = aws_security_group.app.id
  description       = "Application HTTP"
  ip_protocol       = "tcp"
  from_port         = var.http_port
  to_port           = var.http_port
  cidr_ipv4         = each.value
}

# Outbound is limited to HTTPS: ECR, CloudWatch Logs, SSM and package repos all
# use 443. (DNS and the instance metadata service use link-local addresses that
# security groups do not filter.)
#trivy:ignore:AWS-0104 -- the host must reach ECR, CloudWatch Logs, SSM and package mirrors. Their IPs change, so egress cannot be pinned to CIDRs without VPC interface endpoints (~$7/month each). Restricted to TCP/443 only; the production design in the README uses endpoints in private subnets.
resource "aws_vpc_security_group_egress_rule" "https" {
  security_group_id = aws_security_group.app.id
  description       = "HTTPS to AWS APIs and package repositories"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}
