# Infrastructure and environments

Detail behind the infrastructure rules in [`AI_INSTRUCTIONS.md`](../../AI_INSTRUCTIONS.md).

| For | Read |
|---|---|
| The environment model and the list of environments | `docs/TRD.md` §7 (roster in §7.3) |
| Creating or destroying an environment | `docs/CREATE_NEW_ENVIRONMENT.md` |
| One-time GitHub setup, environment secrets, CI sign-in trust | `docs/CI_BOOTSTRAP.md` |
| Going live and rolling back | `docs/CUTOVER_AND_ROLLBACK.md` |
| Terraform layout | `terraform/README.md` |
| Writing scripts, guards and teardown steps | [`scripts-and-guards.md`](scripts-and-guards.md) |

## Environments are data

- Behaviour differs between environments only through `config/environments/<env>.xcconfig`, including the `CATVOX_ENVIRONMENT_PROTECTED` tier flag. Never add environment-specific code, script names or "golden value" maps. Shared scripts take the environment as input. See ADR-0017, ADR-0021 and ADR-0026.
- Say **mutable** or **protected**, not `dev` or `prod`. The literal names belong only in the TRD §7.3 roster, the promotion pipeline (TRD §8 and the workflows) and real CI job names such as `deploy-prod`.
- The promotion order is the exception: keep it as explicit jobs in the pipeline, not behind a runtime environment chooser.
- Select the environment per command, for example `CATVOX_ENVIRONMENT=<env> make terraform-plan`. Its project, state bucket and region come from its xcconfig. Most targets refuse any other project or bucket (TRD §7.3). `functions-deploy` also refuses another region, but the Terraform targets don't yet (#214).
- Non-secret values belong in the xcconfig, which the Makefile passes on as `TF_VAR_*`. The git-ignored `terraform/core/env/<env>.tfvars` holds only `app_check_debug_token` and `alert_email`; copy it from the matching `.example` file. Terraform targets reject a tfvars file named after another environment.
- xcconfig keys that end in `_HOST` or `_HOST_NAME` hold a bare hostname: no scheme, path or trailing slash. XcodeGen and the Makefile add `https://`. Keep the xcconfig reader tests covering this.

## Terraform

- Put as much as possible in Terraform. Use a script, a CLI command or a console step only for what Terraform can't do.
- `terraform/core` (prefix `catvox/state`) and `terraform/posthog` (prefix `posthog/state`) share a bucket per environment and the CI identity, but never their state (ADR-0020).
- The project, its billing link and the state bucket belong to a third root, `terraform/project`, which only an operator runs (ADR-0034). Until it is built (#239), `make environment-create` creates them.
- Run `make terraform-plan` and check the remote state before any local apply. `make terraform-apply` needs `CONFIRM=apply`.
- Defaults in shared modules must be safe for a protected environment. A mutable environment opts in to anything disposable, such as app deletion, debug tokens or relaxed gates.
- When you draw a boundary between roots, workflows, state or secrets, ask which artifacts ship together for one user-visible change. Splitting by tool can cause more drift than it saves in blast radius (ADR-0020).
- Before importing existing resources, skip each one that is already in state or absent from the project, so a re-run changes nothing. Find it by a stable key, such as the bundle ID, not by a placeholder. See `scripts/import-preexisting-resources.sh`.
- `kathelix-491213` is an unrelated project. Ignore it.

## Service accounts and CI sign-in

- `catvox-backend-sa` runs the functions, and `catvox-ci-sa` runs CI (TRD §6.3, ADR-0006). Never give the backend account CI roles: a compromised function would then control the project.
- CI signs in through Workload Identity Federation, with no stored keys. Trust requires the repository `kathelix/catvox` and a GitHub Environment with the same name as the CatVox environment. A protected environment also requires `refs/heads/main` (ADR-0024).
- Every CI job that signs in must declare the matching `environment:`, or the token exchange is denied. A protected environment therefore has no automatic plan on PRs.
- `catvox-ci-sa` can't change the identity pool, provider or its binding. Apply those changes from an operator's machine **before** merging. Through CI, the apply destroys the binding, fails on the provider and locks CI out of the environment (PR #101).
- Before merging any change to a resource that CI manages, confirm that the CI identity may make that exact change. Signing in successfully doesn't prove it. "Safe by construction" has to cover permission for every resource in the diff.

## Setting up an environment

- The first `terraform apply` and the first Functions deploy run from an operator's machine (ADR-0030). For a protected environment, everything after that goes through the protected CI path.
- Ship the backward-compatible parts first and let them run on an existing environment: new variables, tighter conditions, enforcement in monitor-only mode. Leave the irreversible step for a separate later slice (PR #101).
- A first deploy uses permissions that a redeploy never needs. Creating an HTTPS function sets its invoker IAM, which `roles/editor` can't do, so the deployer needs `roles/cloudfunctions.admin`.
- A first `firebase deploy` in a new project also ends in an error about the cleanup policy, because `gcf-artifacts` doesn't exist until that deploy. Run `firebase functions:artifacts:setpolicy` once afterwards; `make environment-doctor` prints the command (PR #187). Never pass `--force` to `firebase deploy`: it deletes functions that are missing from the source.
- `make posthog-environment-provision` checks the GitHub Environment, stores `POSTHOG_API_KEY`, applies the PostHog root and writes the public project ID and token into the xcconfig.
- When an operator copies a value from a command into config, make the output end with a newline. `terraform output -raw` doesn't, so zsh adds a `%` that is easy to paste. Append `; echo`, or pipe the value to the clipboard.

## Changing infrastructure or configuration

- Do a small negative-test pass before review: missing config, malformed config, unsafe environment names, a Release build that should refuse, and rejected changes to a protected environment. Automate the safety checks; live checks only add to them.
- Extract each safety or access decision into a pure function with explicit inputs, and unit-test it.
- Confirm live state from the source (metrics, console, API) before you build on it. An assumption, even Ivan's, is a starting point, not a fact.
