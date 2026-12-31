Repo Hardener
=============

One script (`harden-github`) that applies a security baseline to every non-archived repository you own, using the GitHub CLI: default-branch protection, secret scanning with push protection, and private vulnerability reporting. Dependabot, CodeQL, a CI workflow, Trivy scans, GitHub Actions hardening and more are opt-in.

Use it from the command line, or with menus (`--tui`): tick repositories and options, dry run, apply, or go through your repositories one by one and turn single settings on or off. Every choice shows its key, and `?` explains them.

![harden-github --tui](docs/screenshot.svg)

It is safe to re-run: every setting is read before it is written, existing branch-protection rules are kept, and the command line never turns a security feature off. Only the menus can, for one repository at a time and after asking. (Force pushes to the default branch, and deleting it, are blocked.)

> **AI notice:** this project was written with heavy help from Claude (Anthropic). Review the script before running it against your account, and try `--dry-run` first.

Quick start
-----------

    sudo apt install gh jq curl
    gh auth login --scopes repo,security_events,workflow
    curl -fsSLo harden-github https://raw.githubusercontent.com/upmcplanetracker/github-repo-hardening-scripts/main/harden-github
    chmod +x harden-github
    ./harden-github --tui

`--tui` opens the menus. Without menus, every run shows its plan first and asks before it changes anything (`--yes` skips the question, cron jobs are not asked):

| Command | What it does |
|---|---|
| `./harden-github --status` | lists the current settings, changes nothing |
| `./harden-github --dry-run` | shows what would change, changes nothing |
| `./harden-github` | **applies** the baseline to **all** your repositories |
| `./harden-github --dependabot --codeql` | **applies** the baseline, Dependabot and CodeQL to all of them |

Add `--repo OWNER/NAME` to work on one repository, and `--output ~/logs/` to keep the output in a text file.

Install it on your PATH
-----------------------

It runs from any directory as it is. To start it as plain `harden-github`, without `./`:

    ./harden-github --install                    # copies it to ~/.local/bin
    ./harden-github --install /usr/local/bin     # or to any other directory; asks for sudo if needed

It says whether that directory is in your `PATH`. If it is not, add it and reload bash:

    echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.bashrc
    source ~/.bashrc

Only terminals that are already open need the `source`. If bash still starts an old copy, run `hash -r`.

The menus look for a new release when they start, install it by themselves and list [what is new](CHANGELOG.md). If you have the newest one, the top right corner says that. `--no-update-check` turns this off. Without the menus, a run in a terminal only says that there is a new version; install it with `harden-github --update`. Cron jobs do not check.

To remove it: `harden-github --uninstall`. It shows what it deletes and asks first. Your repositories keep their settings.

Dependabot and CodeQL
---------------------

* **Without** `--dependabot` / `--codeql`, the script never touches them. Anything you already turned on stays on.
* **With** the flag, anything already on is skipped. Your existing `dependabot.yml` and CodeQL setup (query suite, languages, or your own CodeQL workflow) are left as they are. Only features that are off get turned on.

Options, the full list of what each step does, exit codes and troubleshooting: [docs/CONFIGURATION.md](docs/CONFIGURATION.md).

## Hobby project

I'm a hobbyist. This isn't meant for sale, and I never intend to make money from this repository. No thanks needed: I'm not doing this for attention.
