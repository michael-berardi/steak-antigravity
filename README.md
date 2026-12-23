# Steak Antigravity

Steak Antigravity adds helpers, automatic checks and safer edits to Google's [Antigravity](https://antigravity.google) command-line agent.

[Website](https://paretocybernetics.com/projects/steak-antigravity/) · [Guide](docs/guide.md) · [Releases](https://github.com/michael-berardi/steak-antigravity/releases) · [Changelog](CHANGELOG.md)

Small mistakes by an agent can cost you hours: a file overwritten without a look, a change nobody tested, a job that stops halfway. Steak Antigravity helps prevent all three.

It is a plugin, so you keep using Antigravity as before. Some features need [Steak Pi](https://github.com/michael-berardi/steak-pi) or the UltraTerm terminal app; they are marked below.

## Install

You need the Antigravity command-line tool, `agy`, and Python 3.9 or newer. On macOS and Linux:

```sh
curl -fsSL https://github.com/michael-berardi/steak-antigravity/releases/latest/download/install.sh | sh
```

Windows is not supported yet.

[Other ways to install and remove it](docs/guide.md#install)

## First use

Start Antigravity the way you always do. The plugin is already active:

```sh
agy
```

If you want helpers, install Node.js 22 or newer and Steak Pi, then check the setup:

```sh
steak-antigravity doctor
```

## What it adds

- **Checks after edits.** Your test command runs after a change, and the agent sees what failed. This happens only in projects you mark as trusted.
- **Safer edits.** The agent has to read or edit a file before its editing tools can overwrite it, and you can limit those tools to certain folders. Shell commands are not covered.
- **Finished work.** If the agent stops with open tasks, it is reminded up to three times.
- **Helpers** (needs Steak Pi). Split a job between agents that work in the background. To wait for one, run `steak-antigravity usap-wait` with the ID you were shown.
- **Resume after a limit** (needs UltraTerm). When you reach your usage limit, the session can continue after the reset. It never tries to get around the limit, and you can turn this off.
- **Live status** (needs UltraTerm). See the conversation, active helpers and remaining usage in the app.

The plugin never chooses a model or a provider for you. [Every feature and setting](docs/guide.md#what-it-adds)

## Privacy

- No telemetry, analytics, crash reports or install IDs.
- One anonymous daily check looks for a new version. Set `STEAK_ANTIGRAVITY_NO_UPDATE_CHECK=1` to turn it off.
- Helpers send your work only to the model provider you set up.
- [PRIVACY.md](PRIVACY.md) lists every file, how long it stays and how to delete it.

## License

[MIT](LICENSE). See [Contributing](CONTRIBUTING.md), [Security](SECURITY.md) and [Updates](docs/updates.md). Steak Antigravity is part of [Pareto Cybernetics](https://paretocybernetics.com/projects/steak-antigravity/).
