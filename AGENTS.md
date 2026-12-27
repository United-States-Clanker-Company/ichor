This is a Blood workspace. Run commands at the repository root.
Run `blood guide` for syntax and laws, `blood guide std` for typed stdlib signatures and `blood guide list` for all topics.
Run `blood check` and `blood test` after edits. Both auto-sync disk.
Keep `engine/bloodletter` independent of apps, providers and system services.
Run `tools/check.sh` to verify standalone Bloodletter, Ichor rendering and both plugins offline.

## Commit messages

Every commit must follow the [Go commit message guide](https://go.dev/wiki/CommitMessage).
Start with the affected package or directory, as in `apps/desktop: restore the active tab`.
Use `all` for workspace-wide changes. Begin the summary with a lowercase
imperative verb and omit the final period.

Leave a blank line, then explain what changed and why in complete
sentences. Use plain text. Aim for 72 columns, allowing longer URLs or
tables. Omit sign-off, co-author and assistance trailers.

If an issue applies, leave a blank line before the final reference.
Use `Fixes #123` for a resolution or `For #123` for related work.
Qualify cross-repository references with the owner and repository.

Enable the format check in a new clone with
`git config --local core.hooksPath .githooks`. Run
`.githooks/commit-msg --history` to check the current branch.
