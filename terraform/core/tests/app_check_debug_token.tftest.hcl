mock_provider "google" {}
mock_provider "google-beta" {}

variables {
  environment_name                 = "test"
  environment_protected            = "false"
  project_id                       = "test-project"
  region                           = "us-central1"
  firestore_location               = "nam5"
  tf_state_bucket                  = "test-bucket"
  firebase_ios_bundle_id           = "com.test.app"
  firebase_ios_app_display_name    = "Test App"
  firebase_ios_app_deletion_policy = "DELETE"
  firebase_apple_team_id           = "TEAMID"
  alert_email                      = "test@test.com"
  manage_gcf_sources_bucket_iam    = "false"
  firestore_app_check_enforcement  = "UNENFORCED"
}

run "null_token" {
  command = plan

  variables {
    app_check_debug_token = null
  }

  assert {
    condition     = length(google_firebase_app_check_debug_token.ios_dev) == 0
    error_message = "App Check debug token should not be registered when token is null."
  }

  assert {
    condition     = length(google_secret_manager_secret.app_check_debug_token) == 0
    error_message = "Secret Manager secret should not be registered when token is null."
  }

  assert {
    condition     = length(google_secret_manager_secret_version.app_check_debug_token) == 0
    error_message = "Secret Manager secret version should not be registered when token is null."
  }
}

run "empty_token" {
  command = plan

  variables {
    app_check_debug_token = ""
  }

  assert {
    condition     = length(google_firebase_app_check_debug_token.ios_dev) == 0
    error_message = "App Check debug token should not be registered when token is empty."
  }

  assert {
    condition     = length(google_secret_manager_secret.app_check_debug_token) == 0
    error_message = "Secret Manager secret should not be registered when token is empty."
  }

  assert {
    condition     = length(google_secret_manager_secret_version.app_check_debug_token) == 0
    error_message = "Secret Manager secret version should not be registered when token is empty."
  }
}

run "whitespace_token" {
  command = plan

  variables {
    app_check_debug_token = "   "
  }

  assert {
    condition     = length(google_firebase_app_check_debug_token.ios_dev) == 0
    error_message = "App Check debug token should not be registered when token is only whitespace."
  }

  assert {
    condition     = length(google_secret_manager_secret.app_check_debug_token) == 0
    error_message = "Secret Manager secret should not be registered when token is only whitespace."
  }

  assert {
    condition     = length(google_secret_manager_secret_version.app_check_debug_token) == 0
    error_message = "Secret Manager secret version should not be registered when token is only whitespace."
  }
}

run "valid_token" {
  command = plan

  variables {
    app_check_debug_token = "00000000-0000-0000-0000-000000000001"
  }

  assert {
    condition     = length(google_firebase_app_check_debug_token.ios_dev) == 1
    error_message = "App Check debug token should be registered when token is valid."
  }

  assert {
    condition     = length(google_secret_manager_secret.app_check_debug_token) == 1
    error_message = "Secret Manager secret should be registered when token is valid."
  }

  assert {
    condition     = length(google_secret_manager_secret_version.app_check_debug_token) == 1
    error_message = "Secret Manager secret version should be registered when token is valid."
  }

  assert {
    condition     = google_firebase_app_check_debug_token.ios_dev[0].display_name == "CatVox test App Check debug token"
    error_message = "App Check debug token display name does not match expected format."
  }
}

# The tier guard: a protected environment refuses a token, whatever supplied it.
run "protected_refuses_token" {
  command = plan

  variables {
    environment_protected = "true"
    app_check_debug_token = "00000000-0000-0000-0000-000000000001"
  }

  expect_failures = [google_firebase_app_check_debug_token.ios_dev]
}

# Control: the same protected environment plans normally without a token. An
# unset GitHub secret reaches Terraform as an empty string, not as null.
run "protected_without_token" {
  command = plan

  variables {
    environment_protected = "true"
    app_check_debug_token = ""
  }

  assert {
    condition     = length(google_firebase_app_check_debug_token.ios_dev) == 0
    error_message = "A protected environment without a token should register none."
  }
}

# An undeclared tier reaches Terraform from the Makefile as an empty string. It
# must be refused, not read as mutable.
run "undeclared_tier_is_refused" {
  command = plan

  variables {
    environment_protected = ""
    app_check_debug_token = null
  }

  expect_failures = [var.environment_protected]
}

run "non_canonical_tier_is_refused" {
  command = plan

  variables {
    environment_protected = "TRUE"
    app_check_debug_token = null
  }

  expect_failures = [var.environment_protected]
}
