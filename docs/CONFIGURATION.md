Configuration
=============

Requirements
------------

* bash 4.4 or newer, `gh`, `jq`, `base64`
* `gh` authenticated as a user with **admin** rights on the target repositories
  (`gh auth login --scopes repo,security_events,workflow`). `GH_TOKEN` / `GH_HOST` work as usual for `gh`.
  The script checks this at startup by calling the API, not with `gh auth status`. The `workflow`
  scope is only needed for `--ci`, `--trivy` and `--trivy-weekly`; add it to an existing login with
  `gh auth refresh --scopes workflow`.
* For `--tui`: a terminal and `stty` (coreutils). Nothing else to install.
* Optional: GNU `timeout` (coreutils). Without it, a hung API call is not cut off.

Options
-------

| Option | Effect |
|---|---|
| *(none)* | Every non-archived repository owned by the authenticated user, baseline only |
| `--owner NAME` | Every non-archived repository of user or organization `NAME`. An empty `NAME` is an error, not "all of mine" |
| `--repo OWNER/NAME` | Only this repository. Repeat it for more than one. Cannot be combined with `--owner` |
| `--skip-forks` | Leave forked repositories alone |
| `--tui` | Menus instead of a plain run (see below). Other options given with it are preselected |
| `--no-update-check` | Do not look for a new version at the start (see "Updating") |
| `-o PATH`, `--output PATH` | Also append the output to a text file (see below) |
| `--status` | Only list the current settings of the repositories. Changes nothing |
| `--dependabot` | Dependabot alerts, security updates and `.github/dependabot.yml` (see below) |
| `--codeql` | CodeQL default setup with the `extended` query suite (see below) |
| `--actions` | GitHub Actions hardening (see below) |
| `--immutable-releases` | Lock tag and files of future releases (see below) |
| `--all` | `--dependabot --codeql --actions --immutable-releases` |
| `--ci push`, `release` or `auto` | Add a CI workflow to repositories without one (see below) |
| `--trivy`, `--trivy-weekly` | Add a Trivy vulnerability scan (see below) |
| `--require-pr` | The default branch only changes through pull requests (see below) |
| `--protect-tags` | `v*` tags cannot be moved or deleted (see below) |
| `--pin-actions` | Only actions pinned to a commit SHA may run (see below) |
| `--strict` | `--require-pr --protect-tags --pin-actions` |
| `-y`, `--yes` | Do not ask before making changes (see "Plan and confirmation") |
| `--install [DIR]` | Copy this script to `DIR`, by default `~/.local/bin` (see "Installing") |
| `--uninstall [DIR]` | Delete this script, or the copy in `DIR` (see "Uninstalling") |
| `--update` | Replace this script with its newest release (see "Updating") |
| `-n`, `--dry-run` | Read the current state and print the writes it would make, without making them |
| `-V`, `--version` | Show the version |
| `-h`, `--help` | Show usage |

Menus (`--tui`)
---------------

The login is checked first; without one, you can log in from there. Every highlighted letter is a key, and a
click does the same. Capital letters tick something, small letters do something. `?` shows all of this.

**`1` Harden** has your repositories and the options as checkboxes, and the output below them (beside them from
150 columns). It also shows the command line that does the same.

| Key | |
|---|---|
| `Space`, `Enter` | tick what is selected; arrows and `Tab` move |
| `D` `C` `A` `I` `R` `U` `S` `L` `T` `W` `P` `N` `F` | tick the option with that letter |
| `+` `-` | tick all or none of the listed repositories |
| `/` | filter the repositories by name |
| `w` `t` | another owner; write every run to a text file |
| `d` | dry run |
| `a` | apply, after asking |
| `v` | show the current settings of the ticked repositories |
| `x`, `Ctrl-C` | stop a run |
| `PgUp` `PgDn` `Home` `End` | scroll the output |
| `c` `s` `p` | copy the output, save it to a text file, or show it outside the menus |
| `o` | hide or show the options. A run hides them by itself in terminals of less than 36 lines |
| `F5` `u` `q` | read the repositories again, update the script, quit |

**`2` Browse** shows one repository at a time, with its settings as checkboxes. `Space` or the letter marks a
change, `a` applies the marked ones after asking, `←` `→` go to the previous and next repository.

An `X` is on, an empty box is off, `-` is not available or not changeable from here, `?` could not be read. With
`--dry-run`, nothing in the menus changes anything.

To select text with the mouse, hold `Shift`, or use `p`. If `c` leaves nothing to paste, your terminal blocks it:
use `p` too.

Browse is the only place where the script turns things off. It works on GitHub's own settings and on the
files the script made itself. Your own workflows, `dependabot.yml`, tag rulesets and CodeQL workflows are
shown, never changed. Turning branch protection settings off keeps the other rules.

The colours are the 16 standard ones of your terminal theme. `NO_COLOR=1` turns them off.

Installing
----------

The script is one file and runs from any directory. `./harden-github --install` copies it to `~/.local/bin`,
`--install DIR` to any other directory, so that it starts as `harden-github`.

* `DIR` is created if it does not exist. Where only root may write, it asks for `sudo`, and only for the copy.
  Do not start the script itself with `sudo`.
* A different file that is already there is kept as `harden-github.bak`.
* It does not change `~/.bashrc`. If `DIR` is not in your `PATH`, it prints the commands that add it.
* It needs no login and no network. `--install --dry-run` only shows what it would do.

**Reloading bash.** A terminal that is already open keeps its old `PATH`:

| When | Run |
|---|---|
| you added a line to `~/.bashrc` | `source ~/.bashrc`, or open a new terminal |
| bash still starts an old copy, or one that you removed | `hash -r` (bash remembers where it found a command) |
| to see which copy is started | `type -a harden-github` |

Other shells have their own startup file, such as `~/.zshrc`.

Uninstalling
------------

`harden-github --uninstall` deletes the copy that is started, `--uninstall DIR` the one in `DIR`. It lists the files
and asks first. Without a terminal it needs `--yes`. `--uninstall --dry-run` only lists them.

* It deletes the script, its `harden-github.bak`, and links to it in your `PATH`. Where only root may write, it
  asks for `sudo`, and only for that.
* A git checkout stays; only links to it are deleted. So does a file named `harden-github`, or a
  `harden-github.bak`, that is not a version of this script.
* **It does not undo any hardening.** Settings and workflows in your repositories stay. To turn something off, use
  Browse in the menus before you uninstall.
* These stay too: text files from `--output`, the login of `gh` (`gh auth logout`), and the `PATH` line in
  `~/.bashrc`, which other programs may need.
* If another copy is left in your `PATH`, it says how to delete that one.

Updating
--------

The menus look for a new release every time they start. If there is one, they install it, start it with the same
options, and say which version it was and is now. Otherwise the top right corner says that you have the newest
version. The check gets one try of 5 seconds, so a slow network does not hold you up.

They only say that there is a new version, and do not install it by themselves:

* where only root may write, because `sudo` would ask for your password. Press `u`.
* in a git checkout, or with `--dry-run`.

`--no-update-check` turns all of this off; for good with `alias harden='harden-github --tui --no-update-check'`.

Runs without the menus check too when they are started in a terminal, also with 5 seconds at most. They say
whether there is a new version before they show the plan, and never install it: use `--update`. The message goes
to standard error, not to the `--output` file. Cron jobs, services and runs with redirected input never check.

> An update runs with your GitHub login, without you having looked at it. If you prefer to read changes first, use
> `--no-update-check` and `--update`.

*Update* in the menus, or `./harden-github --update`, installs the newest **release** of this project (not
what is on `main`). The menus ask first and start the new version afterwards. `--update --dry-run` only looks.
Both list what is new since your version, from [CHANGELOG.md](../CHANGELOG.md).

* The download must match GitHub's checksum, be valid bash and carry the release's version number. Otherwise
  nothing is changed.
* The old version is kept next to the script as `harden-github.bak`. To go back: `mv harden-github.bak harden-github`.
* It updates the file it runs from, wherever that is, also when it was started through `PATH` or a symbolic link.
* In a directory that only root may change, such as `/usr/local/bin`, it asks for `sudo` to swap the file, and
  only for that. Do not start the script itself with `sudo`: root does not have your GitHub login.
* A git checkout is not touched; use `git pull` there.

Plan and confirmation
---------------------

Every run starts with its plan: the steps, in order, and the repositories. It goes through the repositories
once and does all steps for one before it moves on to the next.

A run that makes changes then asks `[y/N]`. Anything but `y` or `yes` stops it, with nothing changed and exit
code 1. It only asks when standard input is a terminal, so cron jobs, systemd services and scripts fed by a
pipe run as before. `--yes` skips the question, `--dry-run` and `--status` never ask, and the menus have their
own confirmation.

Text file (`--output`)
----------------------

* A **directory** gets a new file per run, `harden_github_2026_12_30_070900.txt`.
* A **file name** is used as it is, except that spaces become underscores and `.txt` is added if it is
  missing. Existing files are appended to, never overwritten.
* The directory must exist. New files are readable only by you, because they can name private repositories.
* Errors go to the file too. With this option they are printed on standard output, in order with the rest.

Baseline (always applied)
-------------------------

1. **Branch protection** on the default branch: `enforce_admins` on, force pushes off, branch deletion off.
   The current protection is read first. The script keeps everything that is already set (required
   reviews, status checks, push restrictions, linear history, conversation resolution, lock and fork
   sync) and changes only those three settings. If they are already set, it sends no request at all.
   If only `enforce_admins` is missing, it uses that setting's own endpoint and resends nothing else.
   Otherwise it prints the existing rules, writes, and reads the rules back afterwards. If any other rule changed, the repository is
   reported as failed and the rules before and after are printed.

   **Rulesets** (Settings → Rules) count too, those of an organization as well. If they already block
   force pushes and deletion for everyone, no branch protection is added; `--require-pr` works the same
   way. One that somebody can bypass, or that is turned off, is not enough: the classic protection is
   then added to it. The script never changes a ruleset of yours.
2. **Secret scanning**: `secret_scanning`, then `secret_scanning_push_protection`. Each one is enabled
   in its own request, and the response is checked to confirm it took effect.
   `secret_scanning_validity_checks` and `secret_scanning_non_provider_patterns` are also tried. If
   GitHub does not offer them for a repository, they are reported as an `ℹ` info line. They do not
   count as notices or failures.
3. **Private vulnerability reporting**, on public repositories only.

Opt-in features
---------------

On the command line, opt-in features are **never disabled or rewritten**:

* If you leave out the flag, the script makes no API calls for that feature, so whatever you have already
  enabled stays exactly as it is.
* If you pass the flag, any part that is already on is skipped. Only parts that are off get
  turned on.

### `--dependabot`

1. Dependabot alerts (done first, because security updates require alerts).
2. Dependabot security updates. If GitHub has paused them because nobody reacted to Dependabot's
   pull requests for 90 days, that is reported as a notice; merge or close one of them to resume.
3. `.github/dependabot.yml`, committed directly to the default branch, with an entry for **every ecosystem
   found in the repository**: npm, bun, deno, pip, uv, conda, Cargo, Go, Bundler, Composer, Maven, Gradle, sbt,
   NuGet, .NET SDK, Rust toolchain, Swift, Pub, Mix, Elm, Bazel, vcpkg, Nix, Terraform, OpenTofu, Helm,
   containers, Compose files, dev containers, submodules, pre-commit and GitHub Actions. Each is checked weekly, with minor and patch updates
   in one pull request, and new versions wait 7 days (security updates do not). This happens only when **all**
   of these are true:
   * neither `.github/dependabot.yml` nor `.github/dependabot.yaml` exists. An existing file is
     never modified.
   * the repository has something Dependabot can update.
   * the lookups gave a definite answer. Any other error, such as a rate limit, a 5xx error or a
     permissions problem, stops the step instead of risking a duplicate commit.

   `--dry-run` prints the file it would commit.

**Malware alerts** are a separate Dependabot switch that GitHub's API cannot read or set (as of December
2026). The script prints the link to the settings page of each repository, where you can turn them on.

### `--codeql`

* If default setup is already `configured`, it is left alone, whatever its query suite and languages.
* If CodeQL has already uploaded analyses, or `.github/workflows` has a CodeQL workflow (advanced
  setup), it is left alone. If either lookup fails or is incomplete (more than 100 workflows),
  default setup is not enabled, because GitHub would switch the workflow off.
* Otherwise the script enables default setup with the `extended` suite. The first analysis runs
  asynchronously, so check the repository's Security tab.
* Repositories with no supported languages are reported as `ℹ skipped`, not as failures.

### `--actions`

* The default `GITHUB_TOKEN` permission is set to **read**, and Actions is not allowed to approve
  pull requests. Workflows that need write access must declare a `permissions:` block. Check your
  release and publish workflows before you turn this on.
* On public repositories, fork pull request workflows need approval for **all external
  contributors**.
* If an organization policy locks these settings, the script reports a notice.

### `--immutable-releases`

* From then on, the tag and the attached files of a release can't be changed once it is published.
  Releases that already exist stay as they are.
* **Check your release workflow first.** One that publishes a release and then uploads files to it
  fails: it must create a draft, upload, then publish. Releases without files are not affected.
* A version number can't be reused, even after its release is deleted.

CI workflows
------------

Not part of `--all`, because they commit files. The actions in them are pinned to a commit SHA, tokens are
read-only unless a job needs more, and jobs have time limits.

If the default branch only accepts pull requests, the script opens one instead of committing, from a branch
named `harden-github/FILE`. If that branch is still there from an earlier pull request, its file is updated first.

**Repositories that restrict actions** (Settings > Actions > General): GitHub does not start a workflow that uses
an action the repository does not allow. The script reads that setting first. Unless all actions are allowed, it
writes the workflows without any: plain `git` for the checkout, and the Trivy release itself, pinned by version
and checksum. Differences:

* Dependabot cannot update that Trivy version. The script can: newer releases of it carry a newer Trivy, and
  running `--trivy` or `--ci` again updates version and checksum together.
* No provenance attestation and no dependency review in the CI workflow, because both need an action.
* If the setting was tightened later, or the file is from a version before 1.6.0, `--status` shows `CANNOT RUN`.
  `--trivy` or `--ci` then replaces the script's own file. Files you repaired by hand and your own workflows
  stay as they are.

### `--ci`

Adds `.github/workflows/ci.yml` to repositories that have no workflows. Repositories with workflows of
their own are left alone (CodeQL's and the Trivy one below do not count).

| Mode | Runs |
|---|---|
| `push` | on every pull request and every push to the default branch |
| `release` | only when a release is published |
| `auto` | `release` if there is a `Containerfile` or `Dockerfile` in the top directory, otherwise `push` |

What it does depends on the repository:

* ShellCheck for shell scripts, a syntax check for Python, and lint and tests for Node.js, Rust and Go projects.
* With a container file: builds the image with Podman and stops on high or critical vulnerabilities that have a
  fix (Trivy). In `release` mode it then publishes `ghcr.io/OWNER/NAME` with the version and `latest` (not for
  pre-releases), and a provenance attestation if the repository is public. amd64 only.
* In `push` mode, on public repositories: stops pull requests that add dependencies with known vulnerabilities.

It is a starting point: adapt it to the project. In Browse you can switch it between the two triggers, which
writes a new file.

### `--trivy` and `--trivy-weekly`

Add `.github/workflows/trivy.yml`: a [Trivy](https://trivy.dev) scan for fixable high or critical
vulnerabilities in dependencies, for committed secrets, and for vulnerabilities in the image if there is a
container file. Without dependency files or an image, it only looks for secrets, and the script says so.

* `--trivy` runs it when the repository's CI runs: with releases, or on pull requests and pushes. If a workflow
  already uses Trivy at that point, nothing is added.
* `--trivy-weekly` runs it every Monday. For images it scans the published `ghcr.io/OWNER/NAME:latest`, or a
  fresh build if there is none. If a workflow already runs Trivy on a schedule, nothing is added.

Adding one to the other later only changes the triggers in the file. A scan that finds something fails, and
GitHub notifies you about failed workflows. GitHub pauses scheduled workflows in public repositories after 60
days without activity.

Stricter hardening
------------------

Not part of `--all`, because each of these can block something that works today.

* `--require-pr`: nobody, including you, can push to the default branch directly. No approval is needed, so you
  can merge your own pull requests. Existing review rules are kept.
* `--protect-tags`: a ruleset that stops `v*` tags from being moved or deleted. If you already have an active tag
  ruleset, it is left alone.
* `--pin-actions`: GitHub refuses to run actions that are not pinned to a full commit SHA. The script reads your
  workflows first. If one uses an unpinned action, it names it and does not turn this on.

Reliability
-----------

* **Retries:** transport errors, calls with no complete answer in 60 seconds, cut-off or invalid
  responses, HTTP 429, 5xx and 403 rate-limit responses are retried up to 3 times. Each wait follows
  `Retry-After` or `X-RateLimit-Reset` (measured against GitHub's clock, not yours).
* **Early stop:** if GitHub rejects the credentials mid-run, or asks for a wait over 300 seconds, the
  run stops. The summary shows how many repositories were not completed.
* **Confirmed writes:** settings are read back after they are written. CodeQL is the exception,
  because its setup finishes later.
* **Unclear answers:** data that is malformed or unexpected fails that step. It is never read as
  "not set up yet".
* **Idempotence:** every write is preceded by a read, so a re-run changes nothing on a compliant
  repository. If the response to a file commit was lost, the retry detects the existing file and
  does not commit it twice.
* **Isolation:** each repository runs in its own subshell. Unexpected API data or an internal
  error fails only that repository, and the run continues with the next one.
* **No login:** reported at once, without retries.
* **Interruption:** Ctrl-C, SIGTERM or SIGHUP stops at once, prints the summary, names the
  repository that was in progress, and exits with code 130. Settings applied before the interruption stay applied, and
  re-running is safe.
* **Listing:** if listing your repositories fails, the script stops with exit code 2. It no longer
  reports "0 hardened" as a success. A warning is printed if the 5000-repository listing limit is
  reached.
* Branch names are URL-encoded, so names containing `/`, `#` or `%` work.
* Do not run two copies against the same account at the same time.

Output and exit codes
---------------------

Each step prints `✓` (compliant or changed), `→` (dry run: would change), `ℹ` (not applicable), `⚠` (notice: the feature is not
available for this repository or plan, or needs your attention) or `✗` (failure, followed by the HTTP status and GitHub's
message). A repository that was changed, or would be in a dry run, ends with `↳` and its web address.

With more than one repository, a progress line follows each of them. The estimate is the average time per
repository so far, times the number that are left:

    [1/28] elapsed 14s, est. time left 6m 18s, est. finish 10:44 AM

| Code | Meaning |
|---|---|
| 0 | Every repository is compliant, or compliant with notices |
| 1 | One or more repositories failed (listed in the summary) or were not processed, or you answered no |
| 2 | Usage error, output file that cannot be written, missing dependency, authentication failure or listing failure |
| 130 | Interrupted |

Plan limits
-----------

On a free personal account, private repositories cannot use branch protection, private
vulnerability reporting, or (without GitHub Advanced Security) secret scanning or CodeQL. These
show up as notices, not failures, so a scheduled run does not fail on every pass.

Development
-----------

    tests/run-tests.sh                                   # offline tests, uses tests/fake-gh and script(1)
    shellcheck -x harden-github tests/run-tests.sh tests/fake-gh

CI runs both on every pull request and every push to `main`, on Ubuntu 22.04 and 24.04 and in an Ubuntu 26.04 container (Rust
coreutils).
