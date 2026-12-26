# Security Policy

## Scope

`steak-antigravity` bridges Antigravity CLI (`agy`) with local UltraTerm 
tooling:

- **USAP MCP server** (`src/mcp_usap.cl`): starts only the worker programs named
  by the operator's routes and stops their process groups when it closes. Workers
  never inherit the parent's UI Mode transcript.
- **UI Mode transcript publisher** (`src/transcript.cl`): follows
  the `ultraterm.transcript/1` contract strictly — exclusive create (`0600`),
  symlink refusal, parent directory ownership/permission validation, atomic
  temp-file rename on conversation rotation, and zero tmux mutation.
- **Verify-after-edit** (`src/verify.cl`): runs only the
  project's declared `.steak-pi/config.json` `verify.command` in an owned
  process group that is always reaped on timeout or exit.
- **Owned-paths guard** (`src/guards.cl`): resolves real paths
  and blocks writes outside `STEAK_ANTIGRAVITY_OWNED_PATHS` when configured.
- **Provider neutrality**: contains no hardcoded model names, API keys,
  provider preferences, or personal paths.

## Reporting a Vulnerability

Please report security issues privately via GitHub Security Advisories on the
repository rather than opening a public issue.
