# Steak Antigravity

Stop Antigravity from overwriting unread files. Run tests after edits in trusted projects. Remind it to finish what it started.

**Steak Antigravity is a plugin for Google's [Antigravity](https://antigravity.google) command-line agent.**

[Website](https://paretocybernetics.com/projects/steak-antigravity/) · [Guide](docs/guide.md) · [Releases](https://github.com/michael-berardi/steak-antigravity/releases) · [Changelog](CHANGELOG.md)

## Why Steak Antigravity

Small mistakes by an agent cost hours: a file overwritten without a look, a change nobody tested, a job that stops halfway.

| The problem | What happens with the plugin |
|---|---|
| An existing file is replaced unread | The editing tools refuse until the agent reads or edits it |
| A change breaks the tests | Your test command runs and the agent sees the failure |
| The agent stops with open tasks | It is reminded to finish, up to three times |

It is a plugin, so you keep using `agy` exactly as before. It never chooses a model or a provider for you.

## Install

You need the Antigravity command-line tool, `agy`, and Python 3.9 or newer. On macOS and Linux:

```sh
curl -fsSL https://github.com/michael-berardi/steak-antigravity/releases/latest/download/install.sh | sh
```

[Other ways to install and remove it](docs/guide.md#install)

## First use

Start Antigravity the way you always do. The plugin is already active:

```sh
agy
```

If you want helpers, install Node.js 22 or newer and [Steak Pi](https://github.com/michael-berardi/steak-pi), then check the setup:

```sh
steak-antigravity doctor
```

The check reports what is ready for this plugin.

## What you can do

- **Test after every change.** This runs only in projects you mark as trusted.
- **Fence in edits.** Limit the editing tools to folders you name.
- **Send helpers to work** (needs Steak Pi). Split a job between agents in the background, and wait for one with `steak-antigravity usap-wait` and the ID you were shown.
- **Resume after a usage limit** (needs the UltraTerm terminal app). The session continues after the reset. It stays within the limit, and you can turn this off.
- **See live status** (needs UltraTerm). Follow the conversation, active helpers and remaining usage in the app.

[Every feature and setting](docs/guide.md#what-it-adds)

## Compatibility and limitations

- Runs on macOS and Linux. Windows is not supported yet.
- The edit guards cover editing tools, not shell commands.
- Helpers need Node.js 22 or newer and Steak Pi.
- Limit resume and live status need UltraTerm.

## Privacy

- No telemetry, analytics, crash reports or install IDs.
- One anonymous daily check looks for a new version. Set `STEAK_ANTIGRAVITY_NO_UPDATE_CHECK=1` to turn it off.
- Helpers send your work only to the model provider you set up.
- [PRIVACY.md](PRIVACY.md) lists every file, how long it stays and how to delete it.

## License

[MIT](LICENSE). See [Contributing](CONTRIBUTING.md), [Security](SECURITY.md) and [Updates](docs/updates.md). Steak Antigravity is part of [Pareto Cybernetics](https://paretocybernetics.com/projects/steak-antigravity/).
