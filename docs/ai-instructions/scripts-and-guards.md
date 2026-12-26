# Scripts, guards and teardown

Detail behind the script and guard rules in [`AI_INSTRUCTIONS.md`](../../AI_INSTRUCTIONS.md). A guard is any check that can refuse to go on. Most of these rules come from guards that looked right and still let something through.

## Designing a guard

- **List the whole problem first.** Cross every surface the artifact really contains with every kind of wrong value. A guard must reject bad values and also require good ones: a missing or unresolved `$(…)` value is as bad as a leaked one. `scripts/validate-release-safety.mjs` took eight review rounds because it grew one surface at a time (PR #135).
- **Check what is really used.** Resolve entitlements through `CODE_SIGN_ENTITLEMENTS`, scan the generated `Info.plist`, and validate the committed Firebase plist that the build loads.
- **Cover everything the trigger implies.** A check that runs on `.gitmodules` changes must also test the branch it names (PR #140).
- **Prove that it guards.** Break the thing on purpose and watch the check fail before you say it works.
- **Replace coverage that you remove.** When you drop a CI job, a path filter, a guard or a test, add its replacement in the same change (PR #140).
- **Compare identifiers by their structure.** Use an exact match where one value is a prefix of another, as with the two bundle IDs. Use "contains" only where a value is embedded on purpose, such as a project ID in a bucket name.
- **Handle "no match" apart from errors.** `grep` and `git grep` exit 1 for no match and 2 or more for a real failure.

## Making sure it's the right target

- A tier or a "safe" list must be proven to belong to the thing you are about to touch. Read it from its source, then compare the environment name, project ID and state bucket with that same source. Refuse missing and placeholder values. A mutable name with a protected project's ID once passed as mutable (PR #206).
- Look for a second variable that holds the same identifier, and delete it if nothing needs it.
- Put a wrapper's gate on the single steps it calls too. `terraform-destroy` once skipped the check that `environment-destroy` had.
- Check what the tool itself remembers. Terraform acts on the backend from its last `init`, so read that record right before **every** command, from where the tool reads it (`TF_DATA_DIR` moves it). Compare the bucket and the prefix (PR #208).
- List every caller of the tool, reads included, and guard each one or write down why not.
- Check the tool's own inputs as well. The Firebase CLI loads the git-ignored `functions/.env` into deployed functions (PR #212) and keeps variables that are already live (#213). Find them in the installed version's code or with an offline run.
- A name that survives a move proves nothing about what is behind it. Compare the values that change with the move: project, bucket, Firebase app ID (PR #208). For a script that writes what it reads, list every value it writes and what proves each one.

## Refusing at the right time, with the right advice

- Refuse before the first change. When a nested step gains a check, run the same shared script in the preflight of every caller that creates, applies or deletes something. Keep it in the step too (PR #212). The PostHog step of `environment-create` still lacks this (#236).
- Bootstrap scripts fail on missing input instead of inventing defaults. Defaults belong in the committed xcconfig, where they can be reviewed. Switches such as `RUN_TERRAFORM_APPLY` need an explicit value. Check reused local files and the Terraform backend before the first cloud change, and test each refusal against logging mocks (PR #168).
- The advice in a refusal is part of the guard. Ask what happens to someone who does exactly what it says, in every situation that triggers it. Never advise acting on the thing that was just found to be wrong. If two causes look the same, name both, and put the check that tells them apart first (PR #208, PR #216).
- A comparison doesn't say which side is wrong. Tell the operator how to find out from the live resources (PR #215).
- An empty answer can be a symptom, even with exit code 0. `terraform output -raw` prints nothing and exits 0 when the state has no outputs. Treat a blank as unreadable, not as different.

## Teardown and "not found"

- A teardown fails loudly on anything unclear, and tolerates only a positive "this doesn't exist". Never let `|| true` or a failed lookup read as "already gone". The same goes for any step that tolerates absence (PR #118).
- Existence checks have three answers: exists, absent, error. Follow every delete with a check that the thing is gone. Emptying a versioned bucket needs `--all-versions`.
- Delete the Terraform state bucket last, so a late failure can be re-run.
- Look up everything a later step needs before the first change. A name you couldn't work out is unknown, not absent (PR #209).
- Match the provider's real not-found answer in full, including the resource name, never a fragment such as `404`. Capture it from a live read-only call:

| Tool | Real answer | Trap |
|---|---|---|
| gcloud, bucket | `gs://<bucket> not found: 404.` | A project number can contain `404` |
| gcloud, function | `Resource 'projects/<project>/locations/<region>/functions/<name>' was not found` | An unknown region answers `Location <region> is not found or access is unauthorized.` (PR #193) |
| gcloud, project | `[<account>] does not have permission to access projects instance [<id>] (or it may not exist)` | Missing and forbidden look the same: treat it as unclear, and let the operator decide (PR #185) |
| `gh` | `gh: Not Found (HTTP 404)` | A missing repository and a missing environment look the same |

- Listing the parent first rules out one that doesn't exist, but not the wrong one. Only a comparison with the environment's own config does that. Say in a comment which of the two a check proves.

## Shell

- `stat`, `date -r`, `sed -i`, `readlink -f`, `mktemp`, `grep -P`, `awk` extensions and `tar --transform` differ between macOS and Linux. Branch on `uname`. `bsd_form || gnu_form` doesn't help, because both often exit 0 with different output.
- Never pipe into `grep -q`, or anything that stops reading early, under `set -o pipefail`. The writer dies of SIGPIPE and a hit reads as a miss, but only sometimes. Capture the output, check the exit code, then match with a here-string, `[[ … ]]` or `while read`. `printf … | grep -q` has the same flaw (PR #187).
- Before you make a flaky match reliable, check what it accepts. A wrong match becomes reliable too (PR #207).
- zsh doesn't split unquoted variables, so `for x in $list` runs once. Use `while IFS= read -r x`. Don't name a variable `status` in zsh.
- Under `bash -e`, a failing last command in an `EXIT` trap fails the step. Keep the exit code in a variable (`cmd || rc=$?`, then `exit "$rc"`) (PR #194).
- `make` exits 2 for any recipe failure. Capture the tool's own exit code inside the recipe and print it (PR #121).

## Parsing

- Parse YAML, plist, xcconfig and tfvars by structure, never by the first matching line. A small reader must refuse every form it doesn't handle (PR #168). Write down what it accepts, not what it refuses: a list of bad forms is never complete. Then compare it with a real parser on random input. In PR #245 that found five gaps in minutes, after two review rounds had each found others. `parseProjectYaml` in `scripts/validate-release-safety.mjs` is an example. Scripts here use only Node built-ins.
- Read a `project.pbxproj` with `plutil -convert json -o - <file> | jq`, and walk the `XCBuildConfiguration` objects. A grep counts commented settings and misses quoted keys (PR #186).
- When two readers must agree, run the real readers on odd input. Xcode also starts a new line at a carriage return, U+2028 or U+2029, even in a comment, which Make and awk don't (PR #216). `xcodebuild -xcconfig <file> 'PROBE=$(KEY)' -showBuildSettings` shows which value wins.

## Testing scripts

- **Stand-ins must fail closed.** Before running a deploy, apply or destroy target against fake tools, create the fakes in the same script. Put only them and the system folders on `PATH`, point `HOME` at an empty folder, and stop unless `command -v` finds the fake for every cloud CLI. A fake folder in front of the normal `PATH` once disappeared, and the real Firebase CLI ran (PR #212). Two suites still have this gap (#237).
- **To test "tool missing", build a private `PATH`** with links to just the tools the script needs. CI runners have more in `/usr/bin` than a Mac does (PR #118).
- **A mock must reject what the real tool rejects**, including unknown flags and wrong names. It must print the captured real output, on the same stream and with the same line breaks (PR #187, PR #207). gcloud lists `LIST COMMAND FLAGS` only for commands that accept `--filter`; run it with an empty `CLOUDSDK_CONFIG` to see argument errors without a call.
- **Keep stderr** wherever a failed call could read as a negative answer.
- **Compare generated files byte for byte**, and run the real formatter in the test when it's installed (PR #187).
- **Make a race deterministic.** Have the mock print the match first and then about 1 MB more. The old pipeline then fails every time.
- **Test every recovery path you document**, from start to finish. An untested "do X and re-run" is a guess (PR #91).
- **When a flow has local and remote state, compare the two.** "Push ran" and "the remote tip equals local HEAD" are different claims (PR #88).
- **Turn off git maintenance in throwaway repositories** (`gc.auto=0`, `gc.autoDetach=false`, `maintenance.auto=false`, through `GIT_CONFIG_COUNT`). A detached gc can break the cleanup of the temp folder (PR #99).
- **When you move parsing or matching code**, add a small matrix of the common forms and the nearest wrong ones before you say that nothing changed.

## Capturing user state

When something records shell variables, arguments, local files or git config into a file that gets committed or pushed, ask whether anyone could have put a secret there. If so, allow a list of known-safe keys and redact the rest. A deny-list missed an API key inside a custom command (PR #94).
