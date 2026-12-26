# CI and GitHub Actions

Detail behind the CI rules in [`AI_INSTRUCTIONS.md`](../../AI_INSTRUCTIONS.md). TRD §8 describes each pipeline in full.

## What runs when

| Workflow | On a pull request | After merge to `main` |
|---|---|---|
| `build.yml` | iOS build and unit tests | The same, then UI tests |
| `build.yml` (`ios-floor`) | Not run | Weekly, or on manual dispatch: tests on iOS 17.0 |
| `functions.yml` | Compile and unit tests | Deploy to the mutable environment, integration tests, then a protected deploy that waits for approval |
| `terraform.yml` | Plan, with a comment only if something changes or fails | Apply to the mutable environment. The protected apply is a manual dispatch |
| `posthog-terraform.yml` | Plan, same comment rule | Apply to the mutable environment. The protected apply is a manual dispatch |
| `scripts.yml` | Script tests | The same |
| `markdownlint.yml` | Markdown lint and the AI instruction checks | The same |
| `ai-loop-submodule.yml` | Tests of the pinned `tools/ai-loop` revision | The same |

All of them filter by path. A change to the `Makefile` or `config/environments/**` starts the deploy and apply workflows too, including the approval request for the protected deploy.

## Writing workflows

- Prefer `paths`, `permissions`, `concurrency` and job `if:` over custom detector scripts, unless the repository really needs one.
- Check the real branch protection before you design around required checks.
- List every local action and every tested file in the workflow's `paths`, for both `push` and `pull_request`. Otherwise a change to one of them skips its own tests (PR #121, PR #168).
- After editing a workflow, parse the YAML locally: `python3 -c 'import yaml,sys; yaml.safe_load(open(sys.argv[1]))' <file>`. A run that fails in about 0 seconds, or a check that never appears, usually means an invalid file, not a pass. When you delete a list entry, match it with its own trailing newline, not the one before it (PR #140).
- `needs:` works only inside one workflow and one event. To order stages, call reusable workflows from one orchestrator, not `workflow_run`, which doesn't fire when the first workflow's `paths` didn't match. A job that needs one from another event is skipped, not gated. For "protected only after the mutable deploy and its tests", keep both in the same `push` pipeline behind an approval gate.
- Share the checkout, config and sign-in steps as a composite action.
- An environment policy with `protected_branches: true` matches nothing when no branch has a protection rule, and blocks every deploy. Use `custom_branch_policies`, as `scripts/configure-github-environment.sh` does.
- In `actions/github-script`, `github` is the API client, not the workflow context. Pass values in explicitly, and pass multi-line ones with `${{ toJSON(…) }}`.
- Step output isn't captured by itself. Write what you need to `$GITHUB_OUTPUT`.
- Dependabot doesn't update `uses:` inside `.github/actions/*` unless that folder is listed under `directories:` (PR #188).
- When the last file of a language leaves the repository, CodeQL's default setup fails with "no source code seen during build". Ask Ivan to update the language list in the repository settings, and consider scanning the code in its new home (PR #140).

## Downloads and caches

- Use `curl --retry-all-errors`. `--retry` alone doesn't retry an HTTP/2 error response, which curl reports as exit 56. Test a retry setting against an endpoint that really fails.
- For a pinned binary, cache the verified file, check its hash again after restoring, and have a second source. Keep the first source's retries short, because an outage can outlast them (PR #188).
- A pull request can restore caches from its own earlier runs and from `main`, but not from a manual run on its head branch.

## Trying a change on CI

- Push a throwaway branch and dispatch an existing workflow: `gh workflow run build.yml --ref <branch>`. A brand-new workflow file can't be dispatched until it is on `main`.
- First check that no `push` trigger matches the branch. Use one branch per variant, and delete them afterwards.
- For a flake that shows only on slow runners, dispatch the unchanged control and the fix together, two runs each, and compare step times too. One green run proves little (PR #198).
- To prove a failure or retry path, make the failure certain. For example, fail only `if #unavailable(iOS 18)`, or while a marker file is missing. Run each changed `run:` script locally under `bash -e` with a fake `make` for every exit path (PR #194).
- Start a diagnostics step that has `if: always()` with `set +e`.

## Reading results

- Watch one run with `gh run watch <id> --exit-status` or `gh run view <id> --json status,conclusion`. `gh pr checks --watch` can lag, so use `gh pr checks` for the final state. `gh run watch` also exits 1 on a single network error, so confirm a failure with `gh run view`, and let a long polling loop tolerate failed calls.
- `gh run view --log` can lag behind a finished job. `gh api --allow-escape-sequences repos/kathelix/catvox/actions/jobs/<job-id>/logs` has the log at once.
- To see whether a `::warning::` fired, read the annotations at `gh api repos/kathelix/catvox/check-runs/<job-id>/annotations`. The log also echoes the script, so a grep matches even when the branch never ran (PR #192).
- A step piped through `tr` shows every line at the step's end time. Print your own `$SECONDS` when timing matters.

## iOS simulators on runners

- **A new simulator runtime is slow to boot.** Build its shared cache first with `xcrun simctl runtime dyld_shared_cache update <runtime identifier>`. It wants an identifier such as `com.apple.CoreSimulator.SimRuntime.iOS-17-0`, not the disk image's UUID. Without it, a boot took 5 to 10 minutes and could end in "Data Migration Failed" (PR #198).
- **`xcrun simctl bootstatus -b` exits 0 even when the boot failed.** Only `Status=4294967295` means finished.
- **Start CoreSimulator with `xcrun simctl list runtimes`** before `xcodebuild -downloadPlatform`, which gives up after about 25 seconds with exit 70. An interrupted download starts again from zero. Downloading an installed runtime fails with `Duplicate of <UUID>`, so check first (PR #195).
- **Allow for slow runners.** Give each suite one retry with a `::warning::`, set generous time limits, and read the log before you call a slow run a regression (PR #186).
- **Move each `.xcresult` out of DerivedData as soon as its run ends.** Later runs can delete earlier bundles. Check a proof run by counting the bundles in its artifact (PR #194).
- **To reproduce a slow CoreSimulator,** pause `CoreSimulatorService` and `simdiskimaged` with `sudo kill -STOP`, and resume them with `-CONT`. To prove a retry without editing the step, put a wrapper that fails its first call earlier on `$GITHUB_PATH`.
