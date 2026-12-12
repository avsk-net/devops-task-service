resource "aws_instance" "app" {
  ami                    = nonsensitive(data.aws_ssm_parameter.ami.value)
  instance_type          = var.instance_type
  subnet_id              = local.subnet_id
  vpc_security_group_ids = [aws_security_group.app.id]
  iam_instance_profile   = aws_iam_instance_profile.instance.name

  associate_public_ip_address = true

  # IMDSv2 only: blocks the classic SSRF-to-credentials attack path. Hop limit 1
  # keeps containers from reaching the instance credentials.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_size_gb
    encrypted             = true
    delete_on_termination = true
  }

  user_data = templatefile("${path.module}/user_data.sh.tftpl", {
    environment    = var.environment
    region         = var.region
    log_group_name = aws_cloudwatch_log_group.app.name
    log_level      = var.log_level
    http_port      = var.http_port
    initial_image  = var.initial_image
    deploy_script  = base64encode(file("${path.module}/../deploy/ec2/deploy-app.sh"))
  })
  # Changing user-data must not destroy a running host: releases are delivered
  # by the pipeline through SSM, not by re-creating the instance.
  user_data_replace_on_change = false

  lifecycle {
    # A newer AMI must not trigger replacement of a healthy instance; roll AMIs
    # deliberately (taint/replace) instead.
    ignore_changes = [ami]
  }

  tags = { Name = local.name }
}
