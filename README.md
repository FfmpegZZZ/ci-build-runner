# ci-build-runner

Stateless external GitHub Actions runner harness.

## Security Model

- Contains **no application source code, project files, or private metadata**.
- Accepts only `repository_dispatch` and `workflow_dispatch` events triggered by the repository owner (`pull_request` / `pull_request_target` are disabled).
- Checks out exact commit SHAs via ephemeral isolated credentials, removes git remotes and strips tokens before running target scripts, and redirects all command stdout/stderr to private log files.
- Never calls `actions/upload-artifact` in this repository. Build outputs and failure logs are uploaded strictly to private Draft Releases on the target private repository, and results are reported back via Commit Statuses.

## Required Secrets (in this repository)

| Secret | Value |
|---|---|
| `PRIVATE_REPO` | Target private repository in `owner/repo` format |
| `PRIVATE_REPO_TOKEN` | Fine-Grained PAT scoped strictly to `PRIVATE_REPO` (`Contents: Read and write`, `Commit statuses: Read and write`) |
