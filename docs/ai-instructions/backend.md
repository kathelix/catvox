# Backend (Cloud Functions and Gemini)

Detail behind the backend rules in [`AI_INSTRUCTIONS.md`](../../AI_INSTRUCTIONS.md). Requirements live in `docs/TRD.md`; the Functions pipeline is described in TRD §8.3.

## Local work

- The runtime is Node.js 22. Use it for `make functions-install`, `make functions-build` and `make functions-test`, so results match CI. If you only have another version, report the `EBADENGINE` warning as an environment mismatch, not as a failure.
- Run `make functions-integration` locally when a change touches `functions/integration/**` or a live-backend contract. PR checks run only the build and unit tests; deploy and integration run after merge.

## Integration tests

- `make functions-integration` runs against the deployed mutable environment. It checks App Check rejection (`401 app_check_unauthorized`), the quota reservation race, the daily quota and its log, and one full scan of a small real cat clip. That makes one real Gemini call, which costs under one US cent.
- It writes to Firestore, so it needs `CATVOX_INTEGRATION_MUTATIONS_ALLOWED=1` and `CATVOX_ENVIRONMENT` listed in `CATVOX_INTEGRATION_SAFE_ENVIRONMENTS`. Never run it against a protected environment. There, use only `CATVOX_ENVIRONMENT=<env> make smoke` and `docs/SMOKE_CHECKLIST.md`.
- It needs an App Check debug token. It takes `CATVOX_APP_CHECK_DEBUG_TOKEN`, then `TF_VAR_app_check_debug_token`, then `app_check_debug_token` from the git-ignored `terraform/core/env/<environment>.tfvars`. Never commit a debug token.
- Probe Firestore directly with `@google-cloud/firestore`, not with Firebase Admin. Under CI's Workload Identity Federation, Admin can reject the credentials file with `app/invalid-credential`. Deployed functions use Admin normally.
- Don't import production helpers into the integration harness if that starts Firebase Admin. Write a small explicit probe instead.
- When a change affects integration tests, plan to watch the post-merge run, and have a quick follow-up ready in case it fails.

## Gemini call

The parameters live in `functions/src/gemini.ts`. Change them there, and see ADR-0032 for the reasons.

- **Model:** `gemini-3.8-flash` on the `us` multi-region with `LOW` thinking. Temperature isn't set, because this model ignores it.
- **Output:** `application/json` with a response schema, and at most 2048 tokens including thinking. `LOW` peaked at 667 in the evaluation and `HIGH` at 2969, so measure again before you raise the thinking level.
- **Safety:** `BLOCK_ONLY_HIGH`, because the standard violence filters trip on cats hunting and play-fighting.
- **Prompt:** `docs/systemInstruction.md` is the system prompt and is copied into the deployment. Don't change it without updating TRD §4. A prompt-only change redeploys the backend.

To change the model, follow [Upgrading a model or dependency](verification.md#upgrading-a-model-or-dependency).
