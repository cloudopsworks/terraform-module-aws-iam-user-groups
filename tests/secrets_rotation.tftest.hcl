##
# (c) 2021-2026
#     Cloud Ops Works LLC - https://cloudops.works/
#     Find us on:
#       GitHub: https://github.com/cloudopsworks
#       WebSite: https://cloudops.works
#     Distributed Under Apache v2.0 License
#

mock_provider "aws" {
  mock_data "aws_region" {
    defaults = { region = "us-east-1" }
  }

  mock_data "aws_lambda_function" {
    defaults = { arn = "arn:aws:lambda:us-east-1:111122223333:function:secrets-rotation-iam_user-byname" }
  }

  mock_resource "aws_secretsmanager_secret" {
    defaults = { arn = "arn:aws:secretsmanager:us-east-1:111122223333:secret:/platform/test/staging/iam-user/svc-AbCdEf" }
  }
}

mock_provider "time" {
  mock_resource "time_rotating" {
    defaults = {
      rfc3339          = "2026-12-03T00:00:00Z"
      rotation_rfc3339 = "2027-03-03T00:00:00Z"
    }
  }
}

variables {
  org = {
    organization_name = "example"
    organization_unit = "platform"
    environment_type  = "staging"
    environment_name  = "test"
  }
  secrets_manager_store = true
}

run "terraform_managed_keys_by_default" {
  command = plan

  variables {
    users = [{ name = "svc", path = "/service/", access_keys = [{ name = "app" }] }]
  }

  assert {
    condition     = length(aws_iam_access_key.this) == 1 && length(aws_secretsmanager_secret_rotation.user_secret) == 0
    error_message = "Without secrets_rotation, keys stay Terraform-managed with no rotation schedule."
  }
  assert {
    condition     = length(aws_secretsmanager_secret_version.user_secret_bootstrap) == 0
    error_message = "Terraform-managed keys must not get a bootstrap secret."
  }
}

run "key_level_rotation_with_predefined_period" {
  command = plan

  variables {
    secrets_rotation = {
      lambda_arn = "arn:aws:lambda:us-east-1:111122223333:function:secrets-rotation-iam_user-test"
    }
    users = [
      { name = "svc", path = "/service/", access_keys = [{ name = "app", rotation = { enabled = true, period = "monthly" } }] },
      { name = "old", access_keys = [{ name = "legacy" }] },
    ]
  }

  assert {
    condition     = keys(aws_iam_access_key.this) == ["old-legacy"]
    error_message = "Only keys without rotation may be created by Terraform."
  }
  assert {
    condition     = keys(aws_secretsmanager_secret_rotation.user_secret) == ["svc-app"]
    error_message = "The rotated key must get a Secrets Manager rotation schedule."
  }
  assert {
    condition     = aws_secretsmanager_secret_rotation.user_secret["svc-app"].rotation_rules[0].schedule_expression == "rate(30 days)"
    error_message = "monthly must map to rate(30 days)."
  }
  assert {
    condition     = aws_secretsmanager_secret_rotation.user_secret["svc-app"].rotation_lambda_arn == "arn:aws:lambda:us-east-1:111122223333:function:secrets-rotation-iam_user-test"
    error_message = "The rotation must invoke the configured Lambda."
  }
  assert {
    condition     = aws_secretsmanager_secret_rotation.user_secret["svc-app"].rotate_immediately == true
    error_message = "Rotation must run immediately so the bootstrap secret receives a key."
  }
  assert {
    condition     = aws_iam_user.this["svc"].force_destroy && !aws_iam_user.this["old"].force_destroy
    error_message = "Only users with Lambda-rotated keys may be force-destroyed."
  }
  assert {
    condition     = jsondecode(aws_secretsmanager_secret_version.user_secret_bootstrap["svc-app"].secret_string).user_name == "svc"
    error_message = "The bootstrap secret must name the IAM user for the Lambda."
  }
  assert {
    condition     = jsondecode(aws_secretsmanager_secret_version.user_secret_bootstrap["svc-app"].secret_string).access_key_id == null
    error_message = "The bootstrap secret must not carry a key."
  }
  assert {
    condition     = output.access_keys["svc-app"].managed_by == "secrets_rotation" && output.access_keys["svc-app"].rotation.period_days == 30
    error_message = "access_keys must report the rotated key and its schedule."
  }
  assert {
    condition     = output.access_keys["old-legacy"].managed_by == "terraform"
    error_message = "access_keys must keep reporting Terraform-managed keys."
  }
}

run "module_wide_rotation_with_schedule_and_opt_out" {
  command = plan

  variables {
    secrets_rotation = {
      lambda_arn          = "arn:aws:lambda:us-east-1:111122223333:function:secrets-rotation-iam_user-test"
      enabled             = true
      period              = "annual"
      window              = "3h"
      rotate_immediately  = false
      schedule_expression = ""
    }
    users = [
      { name = "svc", access_keys = [{ name = "app" }] },
      { name = "ops", access_keys = [{ name = "cli", rotation = { schedule_expression = "rate(45 days)" } }] },
      { name = "ci", access_keys = [{ name = "deploy", rotation = { enabled = false } }] },
    ]
  }

  assert {
    condition     = aws_secretsmanager_secret_rotation.user_secret["svc-app"].rotation_rules[0].schedule_expression == "rate(365 days)"
    error_message = "The module-wide period must apply to keys without their own rotation block."
  }
  assert {
    condition     = aws_secretsmanager_secret_rotation.user_secret["svc-app"].rotation_rules[0].duration == "3h"
    error_message = "secrets_rotation.window must set the rotation window."
  }
  assert {
    condition     = aws_secretsmanager_secret_rotation.user_secret["ops-cli"].rotation_rules[0].schedule_expression == "rate(45 days)"
    error_message = "A key schedule_expression must replace the period."
  }
  assert {
    condition     = keys(aws_iam_access_key.this) == ["ci-deploy"]
    error_message = "rotation.enabled = false must keep the key Terraform-managed."
  }
  assert {
    condition     = aws_secretsmanager_secret_rotation.user_secret["svc-app"].rotate_immediately == false
    error_message = "rotate_immediately must be configurable."
  }
}

run "reject_rotation_without_secrets_store" {
  command = plan

  variables {
    secrets_manager_store = false
    secrets_rotation      = { lambda_arn = "arn:aws:lambda:us-east-1:111122223333:function:secrets-rotation-iam_user-test" }
    users                 = [{ name = "svc", access_keys = [{ name = "app", rotation = { enabled = true } }] }]
  }

  expect_failures = [aws_iam_user.this]
}

run "rotation_lambda_by_name" {
  command = plan

  variables {
    secrets_rotation = { lambda_name = "secrets-rotation-iam_user-byname" }
    users            = [{ name = "svc", access_keys = [{ name = "app", rotation = { enabled = true } }] }]
  }

  assert {
    condition     = data.aws_lambda_function.rotation[0].function_name == "secrets-rotation-iam_user-byname"
    error_message = "lambda_name must be looked up."
  }
  assert {
    condition     = aws_secretsmanager_secret_rotation.user_secret["svc-app"].rotation_lambda_arn == "arn:aws:lambda:us-east-1:111122223333:function:secrets-rotation-iam_user-byname"
    error_message = "The rotation must use the ARN resolved from lambda_name."
  }
}

run "reject_lambda_arn_and_name" {
  command = plan

  variables {
    secrets_rotation = {
      lambda_arn  = "arn:aws:lambda:us-east-1:111122223333:function:secrets-rotation-iam_user-test"
      lambda_name = "secrets-rotation-iam_user-test"
    }
  }

  expect_failures = [var.secrets_rotation]
}

run "reject_rotated_user_with_second_key" {
  command = plan

  variables {
    secrets_rotation = { lambda_arn = "arn:aws:lambda:us-east-1:111122223333:function:secrets-rotation-iam_user-test" }
    users = [{
      name        = "svc"
      access_keys = [{ name = "app", rotation = { enabled = true } }, { name = "legacy" }]
    }]
  }

  expect_failures = [aws_iam_user.this]
}

run "reject_rotation_without_lambda" {
  command = plan

  variables {
    users = [{ name = "svc", access_keys = [{ name = "app", rotation = { enabled = true } }] }]
  }

  expect_failures = [aws_iam_user.this]
}

run "reject_rotation_with_user_pgp_key" {
  command = plan

  variables {
    secrets_rotation = { lambda_arn = "arn:aws:lambda:us-east-1:111122223333:function:secrets-rotation-iam_user-test" }
    users            = [{ name = "svc", pgp_key = "armored", access_keys = [{ name = "app", rotation = { enabled = true } }] }]
  }

  expect_failures = [aws_iam_user.this]
}

run "reject_unknown_period" {
  command = plan

  variables {
    secrets_rotation = { lambda_arn = "arn:aws:lambda:us-east-1:111122223333:function:secrets-rotation-iam_user-test", period = "daily" }
  }

  expect_failures = [var.secrets_rotation]
}

run "reject_unknown_key_period" {
  command = plan

  variables {
    users = [{ name = "svc", access_keys = [{ name = "app", rotation = { enabled = true, period = "hourly" } }] }]
  }

  expect_failures = [var.users]
}

run "reject_invalid_lambda_arn" {
  command = plan

  variables {
    secrets_rotation = { lambda_arn = "secrets-rotation-iam_user-test" }
  }

  expect_failures = [var.secrets_rotation]
}
