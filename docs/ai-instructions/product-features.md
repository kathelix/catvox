# Product features

Detail behind the product rules in [`AI_INSTRUCTIONS.md`](../../AI_INSTRUCTIONS.md).

## Order of work

1. Agree on the user experience first.
2. Update `docs/HLD.md` if behaviour at that level, or the MVP boundary, changes.
3. Update `docs/TRD.md`.
4. Then write code.

A change to a user-facing flow, its validation or its states is never just a code tweak.

## Design (Architect)

- For anything that isn't trivial, write a short decision note before you touch HLD or TRD: the goal, the MVP scope, what is left out, who owns the data and where it is stored, and how the user finishes or goes back.
- Pick the simplest behaviour that keeps the user's trust. Leave recovery, reporting and frameworks out of the TRD unless they are clearly part of the MVP.
- When a feature flag has an on and an off state and an ADR, HLD or TRD names one of them as the MVP form, make that one the default (PR #86).

## Before coding (Implementer)

Settle the data model, who owns files and storage, which screen owns navigation, how things get deleted, and any open product question.

For async or stateful flows, check:

- whether a stale task can overwrite newer state when an input, ID or file changes
- whether cancel and dismiss stop the work, not just the screen
- whether repeated `onAppear`, retries and transitions are safe
- who owns each `Task`, `.task(id:)`, `.onChange` and callback

## Errors

Sort a failure by its source before you choose the message: SDK or platform, network, backend contract, or the user's action. Don't merge different sources into one message unless the recovery is the same. Never show debug-only recovery steps in Release.

## Before merge

Try the ones that apply by hand:

- dismiss or cancel while work is running
- retry after a failure
- move between temporary and saved files or IDs
- reopen from history
- repeat a share, an export or another secondary action

Checking by hand is fine while a flow is still changing. Once it is stable, file an issue for the automated tests you left out.

Leave no developer-only screens, preview shortcuts or debug scaffolding in the user's flow.

**Release check for debug or local-development changes:**

- `#if DEBUG` surrounds debug types, provider factories, startup calls and test helpers.
- User-facing text is safe for Release, above all error recovery.
- No secrets, debug tokens, schemes with tokens or token-printing scripts are committed.
- Release reads no debug-only `UserDefaults`, variables or files.
- Tests and docs tell client App Check failures, backend rejections and network failures apart.
