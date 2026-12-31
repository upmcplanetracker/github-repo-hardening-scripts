# Changelog

Newest first. `harden-github` shows the entries since your version when it updates.

## 1.12.2

No breaking changes.

- **Menus: keys were sometimes ignored.** About 1 in 70 did nothing when it was pressed at an unlucky moment, `x` to stop a job and Enter included.

## 1.12.1

- The tests use made-up names and addresses. The script works as before.

## 1.12.0

No breaking changes.

- **Runs without the menus look for a new version too**, when started in a terminal. They only say so; `--update` installs it. Cron jobs and pipes do not check, and `--no-update-check` turns it off.

## 1.11.0

No breaking changes. The command line works as before.

- **New look for the menus**, like [podman-audit-tui](https://github.com/upmcplanetracker/podman-audit-tui): repositories, options and output on one page, more color, and *Harden* and *Browse* as tabs.
- **Every choice shows its key.** `D` ticks `--dependabot`, `d` starts a dry run, `a` applies. Settings in Browse and the answers to questions have letters too. The mouse works as well.
- The output stays on the page: copy it (`c`), save it (`s`) or show it plain (`p`). `x` stops a run, `F5` reads the repositories again, `?` shows instructions.
- The main page shows the command line that does the same.

## 1.10.0

No breaking changes.

- **Branches protected by rulesets are recognized.** Until now only classic branch protection counted, so `--status` said "off" and a run added a second, classic protection. Where rulesets of the repository or its organization already block force pushes and deletion for everyone, nothing is added.
- `--status` and the menus name the ruleset. One that somebody can bypass doesn't count as protection, and is said to be so.
- **An update shows what is new**: `--update`, and the menus after updating themselves, list the changes since your version.

## 1.9.1

- A leftover proposal branch no longer keeps `--ci` and `--trivy` from opening a new pull request.

## 1.9.0

- The menus update the script by themselves when they start, and say so. `--no-update-check` turns that off.
- Colors in the menus.

## 1.8.0

- `--uninstall` removes the script and shows what it deletes first. Your repositories keep their settings.

## 1.7.0

- `--install` copies the script to `~/.local/bin` or any other directory and explains how to put that on the `PATH`.

## 1.6.0

- `--update` also works where only root can write; it asks for `sudo`.
- Generated workflows follow the repository's Actions policy.

## 1.5.0

- `--update`, also in the menus: replaces the script with its newest release.

## 1.4.0

- Every run shows its plan and asks before it changes anything. `--yes` skips the question; cron jobs are not asked.
- Progress line with the estimated time left.

## 1.3.0

- Menus (`--tui`): choose repositories and settings, preview, apply, or change single settings.
- Workflows for CI and Trivy, a `dependabot.yml` for everything a repository uses, and options for Actions, tags and pull requests.

## 1.2.0

- `--immutable-releases` and `--version`.
- Paused Dependabot security updates are reported.

## 1.1.x

- **1.1.1 is a breaking change:** Dependabot and CodeQL are no longer turned on unless you ask for them with `--dependabot` and `--codeql`.
- Existing branch protection rules are kept instead of replaced, and checked after every change.
- Unclear answers from GitHub stop a step instead of being read as "off".

## 1.0.x

- First versions.
