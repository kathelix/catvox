# Verifying claims and upgrades

Detail behind the verification rules in [`AI_INSTRUCTIONS.md`](../../AI_INSTRUCTIONS.md). They apply to design, implementation and review alike.

## How to verify

- **Tools and libraries:** read the pinned source or the installed package, not your memory or the public docs. Look in `.build/ios-device/SourcePackages/checkouts/<sdk>/` for Swift packages and `node_modules/<pkg>/lib/` for npm. This covers option names, error domains, flags, action inputs and version limits. Do it while designing too, because a plan built on a guess costs several rounds.
- **"It doesn't exist":** this claim needs more proof than "it exists", because the next step is usually to delete something. List the rules or flags from the installed package, or run the tool with the option switched on, and show the check with the finding.
- **"It is no longer stored" or "it no longer happens":** a check that finds nothing also passes when the cause was never active. Show that it was. For the location check, PostHog's GeoIP step had to be enabled in the same project, which had no older events to compare with (PR #250).
- **"This pattern misses a case":** build a small file with the variants, run the real pattern on it and post the result. After the fix, run it again with neighbouring variants.
- **Live state:** confirm traffic, quotas, deploys and active resources from metrics, the console or an API read. A project assumed to be idle had made 157 model calls in 90 days (issue #43).
- **"Blocked by upstream":** test the reason again, not only the version. One fix waited a week on a false claim that a package was ESM-only (PR #132). When you park an issue, record a check that can be run again, not a verdict.

## Reporting what you verified

- Name the machine: "macOS local" or "Linux runner". Local green isn't CI green when a script uses tools that differ between the two. See [Shell](scripts-and-guards.md#shell).
- Say what you read, what you ran and what you took on trust. A table without that looks more complete than it is.

## Upgrading a model or dependency

- Judge an upgrade by CatVox's own work: one short clip with sound in, structured JSON with a persona out. Vendor benchmarks measure other things.
- For a model, run real clips through both versions. Compare persona tone, schema adherence, safety blocks on play-fighting, speed and cost. Include a clip with no cat. Test on a mutable environment first, and move on only if nothing gets worse. ADR-0032 is the worked example, and #244 holds the method and scripts.
- Measure tuned values again. A token limit set for one model cut off another, whose thinking tokens count towards it. Check the serving location too.
- Use the vendor's documentation, and confirm the release stage and this project's access. `-flash` and `-flash-preview` are different products.

## Dependabot pull requests

Review them as changes, not as version numbers.

- **Check the environment first.** Merges rely on the deploy, integration and approval steps that follow. After a quiet period, run `CATVOX_ENVIRONMENT=<env> make smoke` and confirm that a plan can still reach the environment.
- **A red check may only be a missing secret.** Dependabot runs can't read environment secrets, so the PostHog plan fails with `Missing API key`. The earlier steps still count. Only a run triggered by a maintainer can fix it, and whether to push the bot's commit again is Ivan's call (PR #149).
- **Old PRs carry old evidence.** Logs expire after about 90 days, and runs older than 30 days can't be repeated. Reproduce the failure locally. A tag such as `v7` may point to a newer release than the one that was tested.
- **Dependabot pauses after about 90 days without activity** (`gh api repos/<owner>/<repo>/automated-security-fixes`). Expect a wave of new PRs after the first merge.
- **Compare the lockfile by package.** A minor release can bring in a major one underneath. Trace where each changed package loads at runtime.
- **Know what each merge starts** (see [What runs when](ci.md#what-runs-when)). Merge the ones that deploy nothing first. Test-merge the set in a scratch worktree and run `npm ci` before you propose an order.
