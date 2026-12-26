# ADR-0034: Create the Project and State Bucket in an Operator-Only Terraform Root

- Status: Accepted
- Date: 2026-12-26
- Owners: Kathelix / CatVox
- Related docs: `docs/HLD.md` (§6), `docs/TRD.md` (§6.1, §6.3, §7, §8.2),
  `docs/CREATE_NEW_ENVIRONMENT.md`
- Related ADRs: ADR-0004 (Store Terraform Remote State in GCS), ADR-0026
  (Classify Environments by Security Tier), ADR-0027 (One Subdirectory per
  Terraform Root), ADR-0029 (Kathelix Organization Folder), ADR-0030 (Deploy a
  New Environment Operator-Locally First)
- Related issues: #239, #102
- Updates: ADR-0004. Remote state stays in a versioned bucket per environment.
  The part that says the bucket is created by hand, and never managed by
  Terraform, no longer applies.

## Context

`scripts/create-environment.sh` creates the Google Cloud project, links billing,
adds Firebase and creates two buckets with `gcloud` and `firebase`. Terraform
manages none of the project, the billing link or the state bucket, so it can
neither show drift in them nor protect them. The protected environment is about
to be rebuilt (#102), and as much as possible should be in Terraform.

Three things make this harder than moving resources into `terraform/core`:

- **Bootstrap.** A bucket can't hold state before it exists.
- **Permissions.** Creating a project and linking billing need rights on the
  folder and the billing account. The CI identity must not have them.
- **Hidden dependencies.** Google enables a default set of APIs only for projects
  created in the console or with `gcloud` ([list][defaults]). The mutable
  environment's audit log shows that `gcloud` enabled that set, and that adding
  Firebase from the script enabled the Resource Manager API. `terraform/core`
  needs that API and doesn't enable it.

## Decision

1. **A third root, `terraform/project`**, with state prefix `project/state` in the
   environment's own state bucket. It manages:
   - the project: ID, display name, folder and billing account;
   - the state bucket;
   - the APIs that must work before `terraform/core` can run:
     `serviceusage`, `cloudresourcemanager` and `storage`.

   `terraform/core` keeps everything else inside the project, including Firebase
   and all other APIs. Each API belongs to exactly one root.

2. **Bootstrap with throwaway state, then import.** Whether the state bucket
   exists decides what a run does:
   - **No bucket yet:** Terraform applies the root with local state in a temporary
     folder, which is deleted afterwards. This creates the project and the bucket.
   - **The bucket exists:** Terraform uses the real state in the bucket, and
     imports whatever exists but isn't in that state yet.

   Each run first looks up the project and the bucket. The answer is "exists",
   "absent" or "unknown", and "unknown" stops the run. Google gives the same
   answer for a project that doesn't exist and one the operator can't see, so a
   project is created only when the operator also passes `CREATE_PROJECT=1`.

   So the way to recover from a half-finished run, or from lost state, is to run
   the same command again. Adopting an environment that already exists is that
   same command too.

3. **Terraform refuses to delete the project or the state bucket.**
   - The project has `deletion_policy = "PREVENT"`, which is kept in the state and
     so still works when the resource block is removed from the code.
   - The bucket has `force_destroy = false`, and it is never empty.
   - Both have `prevent_destroy`, which already fails the plan.
   - The root has no destroy target.

4. **Only an operator runs it.** No workflow plans or applies this root. CI only
   checks its format, validates it and runs its tests with mocked providers,
   without signing in to Google Cloud. The operator needs:
   - `roles/resourcemanager.projectCreator` on the CatVox folder;
   - `roles/billing.user` on the billing account;
   - `roles/owner` on the project, which its creator gets automatically.

5. **Creating a project is its own command.** `make project-terraform-apply`
   shows the plan and asks before it creates a permanent, billable project.
   `make environment-create` then builds inside a project that exists, and
   creates neither projects nor state buckets.

6. **`make environment-destroy` keeps the state bucket**, as it already keeps the
   project. Both belong to this root.

7. **Cloud Functions owns its source bucket**, `gcf-v2-sources-<number>-<region>`.
   Nothing creates it in advance. `terraform/core` grants the build account access
   with a project-level role and an IAM condition on the bucket's name, as
   [Google documents][build].

8. **The folder ID and the billing account ID stay out of the repository**, in the
   git-ignored `terraform/project/env/<env>.tfvars`. They aren't secrets, but the
   repository is public and nothing in it needs them.

## Alternatives considered

- **Create the protected project with the script and import it later.** Quicker
  now, and importing two environments is little more work than importing one.
  Rejected because the Terraform path that creates a project would then have no
  planned use, so the `gcloud` path would stay. It remains the way out if this
  work holds up the launch, because the script keeps working until the last step.
- **Move the first state with `terraform init -migrate-state`**, as
  [Google's guide][state] does. The import is needed anyway, for the mutable
  environment and for lost state, so this would be a second mechanism with its own
  half-finished cases. It would also keep a bad result: when billing fails after
  the project is created, the provider marks the project for replacement, and
  `prevent_destroy` then blocks the next run until someone untaints it.
- **Let `terraform/core` own the Functions source bucket**, as #239 proposed.
  Cloud Functions changes the bucket's CORS, lifecycle, versioning and labels after
  the first deploy, so Terraform would keep trying to undo that.
- **One shared state project for all environments.** It would need the same
  bootstrap one level higher, and one project would hold every environment's
  state.
- **Commit the folder ID and billing account ID to the xcconfig.** Changes would
  get a review, but both would be public for good.

## Consequences

- Drift in the project, its folder, its billing link and its state bucket shows up
  in a plan.
- The protected environment waits until this is built. Its project is also the
  first one that this path creates for real. A failure there costs a re-run; the
  one thing that can't be undone is the project ID.
- Creating an environment takes two plans to approve instead of one.
- The first plan after an import is not empty: the provider records
  `deletion_policy` as `DELETE`, and one apply corrects that in the state only. The
  plan after it must show no changes.
- A wrong folder ID or billing account ID would move the project or its billing.
  The plan shows it before anything happens.
- This root must not use the environment's own project as its quota project, as
  the `terraform/core` targets do. Google refuses every call while that project
  doesn't exist.
- After a teardown, old state versions stay in the bucket until the project is
  deleted.
- CI can still read and write this root's state, because its access covers the
  whole bucket. That gives it no rights on the folder or the billing account, and
  the operator sees every plan before it is applied.
- Google still changes the Functions source bucket as it likes, without showing up
  as drift.

## How this was checked

On 2026-12-26, with the locked `google` provider 5.45.2 and Terraform 1.17.3:

- A read-only `terraform plan` with import blocks against the mutable project and
  its real state bucket: 5 to import, 0 to add, 1 to change, 0 to destroy. The
  change is `deletion_policy`. Nothing was imported or applied.
- The same plan with a quota project that doesn't exist failed with
  `USER_PROJECT_DENIED`.
- Offline, with stand-in resources: a failed create plus `prevent_destroy` blocks
  the next plan, a run that starts from empty state imports instead, and an import
  block for something already in the state does nothing.
- Creating a project, and a first Functions deploy without a source bucket, have
  not been tried.

[defaults]: https://docs.cloud.google.com/service-usage/docs/enabled-service
[build]: https://docs.cloud.google.com/functions/docs/building
[state]: https://docs.cloud.google.com/docs/terraform/resource-management/store-state
