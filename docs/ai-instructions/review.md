# Reviewing a pull request

Detail for the Reviewer role in [`AI_INSTRUCTIONS.md`](../../AI_INSTRUCTIONS.md).

"Before you start" and "Posting it" are for reviews on GitHub. Inside the local loop, follow [ai-loop](../../AI_INSTRUCTIONS.md#ai-loop) for both: its commits aren't on GitHub yet, and its findings go into the loop's log.

## Before you start

- Make sure you are looking at the PR's real head. Run `git fetch origin <branch>` and compare local `HEAD` with the PR's `headRefOid`. If they match and the tree is clean, go on. If not, review `origin/<branch>` or `git show <headRefOid>`. Don't reset a tree that may hold someone's work.
- PR branches are on `origin`, so check out the branch by its name. Use `pull/<N>/head` only for forks.
- Don't skim the diff. Check how the change interacts with files it doesn't touch: configuration, state, validation rules and callers.

## Writing the review

- **Open with one sentence on scope:** is this PR the right size for what it claims to fix? If the scope has shifted, ask whether to change the title, the issue link or the slice.
- **Grade findings** High, Medium, Low or Observation, and mark each as blocking or nice to have. Put small nits under one heading. Drop a Low or Observation that you would hedge ("arguably", "borderline").
- **In a strict review,** which Ivan asks for explicitly, keep those too. Write "Required:" and use imperatives.
- **Check whether formatting matters** before you call it cosmetic. A blank line inside a `\` continuation, YAML indentation, Makefile tabs, Markdown table pipes and `//` in an xcconfig all change behaviour.
- **When two names seem to clash,** trace what each one points to before you ask for one. A `*_HOST_NAME` key and a `*_HOST` override can both be right at different layers.
- **For "fail loudly" advice,** list every failure you expect to be caught: empty, whitespace only, scheme only, wrong scheme and so on.
- **For a safety or access boundary,** ask for the decision as a pure function with explicit inputs, so it can be tested without a live system.
- **For shared code used by one environment today,** ask what would break if the strictest environment used it unchanged. Look at defaults, deletion policies, debug flags and fallbacks.
- **For App Check, Firebase or async findings,** use the failure sources and the Release check in [`product-features.md`](product-features.md).
- **When you suggest tests,** also list what isn't worth testing.
- **State what you read, what you ran and what you took on trust.** See [`verification.md`](verification.md).

## Posting it

- Being asked to review means being asked to post. Put findings, checks and follow-ups on the PR with `gh pr comment`, unless Ivan says not to. In chat, reply with one line that links to the comment.
- If GitHub refuses your approval because the account also wrote the PR, post a "no findings" comment with the reviewed SHA, what you checked and why it isn't a formal approval. That comment is the final record.
- Don't name the implementer from habit. Use the attribution line on the PR body or on their update comments, or the commit authors. If it's unclear, write "the implementer". A review comment tells you who reviewed, not who wrote.

## Between rounds

- After a finding changes an ordered flow or a lifecycle step, check the docs, comments, PR text and tests for the old order. Report stale text as one low item, not one by one.
- If something you said only in chat would help the next person and wasn't acted on, make it a finding in the next round.
- When the implementer's fix is better than your suggestion, say so.
