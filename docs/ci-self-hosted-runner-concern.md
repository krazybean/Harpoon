# Recorded concern: self-hosted runner on a public repository

Observed, not changed (outside the CI performance scope, and runner infrastructure is not modified in Phase 1).

* `codeql.yml` runs the JavaScript/TypeScript and Rust analyses on `[self-hosted, Linux, X64, build]` for every pull request. The repository is public.
  One online runner (`vps-b284e85b-harpoon`) was seen busy.
* GitHub's guidance is that self-hosted runners on public repositories can execute code from pull requests. Whether fork pull requests may run workflows
  and require approval depends on repository settings, which were not inspected or changed.
* `build-mode: none` limits what CodeQL runs, but the runner still checks out the pull request ref.

Suggested follow-up: review "Fork pull request workflows" approval settings, run these two analyses on GitHub-hosted runners (they were about 2.5 minutes combined),
or confine the runner to ephemeral, unprivileged use.
