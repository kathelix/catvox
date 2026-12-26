# Git, issues and pull requests

Detail behind the workflow rules in [`AI_INSTRUCTIONS.md`](../../AI_INSTRUCTIONS.md).

## Git

- Name branches `feature/…`, `fix/…`, `infra/…` or `docs/…`. Create the branch before the first edit, documentation included.
- Work may go straight to `main` only when Ivan asks for it or agrees that no PR is needed, and only for small mechanical changes to docs or config. Never for product behaviour, infrastructure, workflows or secrets.
- Compare the branch with `origin/main` before you open or finish a PR, and resolve conflicts then.
- One review round, one commit. Don't amend or rebase earlier commits, except for a typo, and say so first. PRs are squash-merged, but separate commits show which change answered which review.
- Commit subjects are short and imperative, with no full stop: `Add GoogleService-Info.plist, persist scheme via project.yml`.
- Check every commit and push before you report it. Read back `git rev-parse HEAD` and `origin/<branch>`, count with `git rev-list --count origin/main..origin/<branch>`, and quote only a SHA you have just read. An empty result code is a failure. After a pipe, use `${PIPESTATUS[0]}`, not `$?` (PR #120).
- An edit, `sed` or `git mv` with the wrong target changes nothing and is easy to miss. Copy the old text from a fresh read, then prove the change with `git grep '<old text>'` and `git diff --name-status`. Write commit messages and PR text from that diff, not from the plan (PR #124).
- If output looks stale or contradicts itself, read it again from the source before you act on it. Don't edit by a line number you aren't sure of. If the text you anchor on doesn't match exactly once, read again.
- Never run `git config` in a scratch worktree: it writes the shared config. Pass the identity per command, with `GIT_AUTHOR_NAME` and the related variables or `git -c user.email=…`. `git config user.email <value> --worktree` also writes the shared config. Before a commit that will be pushed, check `git config --show-origin --get user.email`.
- Prefer flags to `cd`: `git -C`, `npm --prefix`, `terraform -chdir`. Logs and permission rules stay cleaner.

## Issues

- Before you open a PR, look for its issue. If there is no clear parent, ask Ivan. Chores and hotfixes may not need one.
- Write `Closes #N` only on the PR that completes the issue. For a slice, write `Part of #N`.
- GitHub often fails to close issues on a squash merge. After each merge, check with `gh issue view <N> --json state`, and close it by hand if needed, crediting the PR.
- Tick a slice in a parent issue only after its PR has merged and the related `main` CI has passed.
- Ivan manages the Development sidebar himself.

## Pull requests

- Create PRs with the GitHub connector or `gh`. If the connector answers `403 Resource not accessible by integration`, use `gh` and say so.
- The description holds the original request or error text, the root cause, what changed, how it was checked, what was tested by hand, and review follow-ups. Update the title, description and validation table after every round, and when the scope changes.
- After you change an order, a flow or a guarantee, search the docs, ADRs, comments and the PR text for statements that are no longer true, and fix them in the same PR (PR #140).
- A planning PR needs at least one commit. Use a small real documentation edit that points to the coming work, not an empty commit (PR #86).
- Pass a long body with `--body-file`, from a `mktemp` file that a `trap` removes.
- After any change to a PR, read back its draft state, base, title, body and issue links. Tools sometimes change them.
- GitHub turns `#N`, `@name` and bare URLs into links and notifications. Label findings with a letter per round (`F1`, `T1`) so they don't collide. Fix a wrong comment in place with `gh api -X PATCH repos/kathelix/catvox/issues/comments/<id>`.
- Terraform posts a plan comment only when something changes or fails. No comment is fine, but check that the plan job is green.
- Keep temporary reports in PR comments, not as files in the repository.

## Review comments

- Feedback lives in two places. Read both: the conversation (`gh pr view <N> --comments`) and the inline threads (`gh api repos/kathelix/catvox/pulls/<N>/comments`, or `reviewThreads` in GraphQL). Bots usually post inline.
- Treat each finding explicitly: fix it, reject it with a reason, or defer it to an issue. Take bot findings about concurrency, cancellation, state, storage or navigation seriously until disproven.
- Inline threads can be resolved only through GraphQL. List them with `reviewThreads(first:20){nodes{id isResolved comments(first:1){nodes{path body}}}}`, then call `resolveReviewThread(input:{threadId:$id})`. Resolve after the fix is pushed. For a deferred item, first reply with a link to where it is tracked.
- When you fix a finding on an already merged PR, read that whole PR first. The quoted lines are the symptom; decide whether the wider pattern needs its own issue (PR #85, issue #84).
- After a meaningful round, leave a short comment so that the next session can continue without the chat.

## Watching a review loop

When Ivan asks you to watch a PR until its reviews converge:

- Repeat the cycle: read the new review, check each finding, fix or decline it, test, commit, push, reply and resolve. Then wait for the next review.
- Use your tool's own recurring mechanism. In Claude Code, prefer `/loop <interval>`. In Codex, use an automation.
- If you write a watcher yourself, see at least one real event arrive before you trust it (PR #118).
- Check the live state with `gh`. Notifications can be old, repeated or incomplete. Remember the last review you handled, look for a newer one with a reviewer's attribution line, and notice when someone else moved the head.
- Stop watching when the reviewer approves, when a "no findings" comment replaces a blocked approval, or when Ivan ends the loop. Never merge as part of the loop.

## After a merge

1. Check that the linked issues closed. Name any manual step still open, so it isn't lost.
2. Watch the runs on `main`. When they have passed, tick what the PR delivered in the parent issue.
3. Update the local checkout: `git switch main`, `git pull --ff-only`, `git branch -D <branch>`. If the pull fails, stop and tell Ivan. Leave the remote branch unless he asks.
