# plan.md: menus that look and work like podman-audit-tui (1.11.0)

**Goal:** colors, and a visible key for everything that can be chosen, in the layout of
[podman-audit-tui](https://github.com/upmcplanetracker/podman-audit-tui).

**Stays bash.** Textual would need Python and a package; `harden-github` is one file that installs, updates and
removes itself. Only the drawing and key handling change. What a run does to a repository does not.

| podman-audit-tui | here |
|---|---|
| Top bar, GitHub link | same; login instead of rootless/root |
| A tab per script | `1` Harden, `2` Browse |
| Container and option checkboxes on the page | repositories and flags, instead of dropdowns; every flag has its own letter |
| Run, Stop, status | `d` Dry run, `a` Apply, `v` Show settings, `x` Stop |
| Command line, output on the same page | same; beside the settings from 150 columns |
| Copy, save, plain view, options, refresh, update, instructions | same keys: `c` `s` `p` `o` `F5` `u` `?` |
| Key bar: gray when not possible, flash, lit when on | same |
| Mouse | same |

**Rules**

- Capital letters only tick something, small letters act. Changes still need a separate yes, on another key (`y`)
  than the one that opened the question, so that a held `a` cannot confirm itself.
- The 16 colors of the terminal theme; `NO_COLOR` still means none.

**Rollback:** `mv harden-github.bak harden-github` after an update, or revert the PR.

# Update check without the menus (1.12.0)

**Goal:** a plain run says that there is a new version, as the menus do.

- Only says it. Replacing the script in the middle of a typed command would run code nobody has seen, on all
  repositories. `--update` installs it.
- Only with a terminal on stdin and stderr: cron jobs stay as they are, with no extra call or mail.
- One try of 5 seconds; no answer never stops a run.
