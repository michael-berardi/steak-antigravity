# Contributing

Small, focused pull requests are welcome.

## Local checks

```sh
git clone https://github.com/michael-berardi/steak-antigravity.git
cd steak-antigravity
clack verify --strict . && clack test .
```

Checks run locally; this repository does not use GitHub Actions workflows.

## Ground rules

- The plugin is one Clack program; add no runtime dependencies.
- Keep the plugin provider-neutral: no built-in model IDs, provider preferences, fallback chains, API keys, or operator/client names.
- Never pass `ULTRATERM_UI_TRANSCRIPT_*` to child worker processes, and preserve fail-closed behavior on hooks and MCP bridges.
- Update `README.md` and `CHANGELOG.md` in the same change whenever user-facing behavior changes.
- Do not commit credentials, session transcripts, or local state files.
