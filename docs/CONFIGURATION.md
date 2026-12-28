Configuration
=============

Requirements
------------

* bash 4.4 or newer, `gh`, `jq`, `base64`
* `gh` authenticated as a user with **admin** rights on the target repositories
  (`gh auth login --scopes repo,security_events`). `GH_TOKEN` / `GH_HOST` work as usual for `gh`.
  The script checks this at startup by calling the API, not with `gh auth status`.
* Optional: GNU `timeout` (coreutils). Without it, a hung API call is not cut off.

Options
-------

| Option | Effect |
|---|---|
| *(none)* | Every non-archived repository owned by the authenticated user, baseline only |
| `--owner NAME` | Every non-archived repository of user or organization `NAME`. An empty `NAME` is an error, not "all of mine" |
| `--repo OWNER/NAME` | Only this repository. Repeat it for more than one. Cannot be combined with `--owner` |
| `--skip-forks` | Leave forked repositories alone |
| `--dependabot` | Dependabot alerts, security updates and `.github/dependabot.yml` (see below) |
| `--codeql` | CodeQL default setup with the `extended` query suite (see below) |
| `--actions` | GitHub Actions hardening (see below) |
| `--immutable-releases` | Lock tag and files of future releases (see below) |
| `--all` | `--dependabot --codeql --actions --immutable-releases` |
| `-n`, `--dry-run` | Read the current state and print the writes it would make, without making them |
| `-V`, `--version` | Show the version |
| `-h`, `--help` | Show usage |

Baseline (always applied)
-------------------------

1. **Branch protection** on the default branch: `enforce_admins` on, force pushes off, branch deletion off.
   The current protection is read first. The script keeps everything that is already set (required
   reviews, status checks, push restrictions, linear history, conversation resolution, lock and fork
   sync) and changes only those three settings. If they are already set, it sends no request at all.
   If only `enforce_admins` is missing, it uses that setting's own endpoint and resends nothing else.
   Otherwise it prints the existing rules, writes, and reads the rules back afterwards. If any other rule changed, the repository is
   reported as failed and the rules before and after are printed.
2. **Secret scanning**: `secret_scanning`, then `secret_scanning_push_protection`. Each one is enabled
   in its own request, and the response is checked to confirm it took effect.
   `secret_scanning_validity_checks` and `secret_scanning_non_provider_patterns` are also tried. If
   GitHub does not offer them for a repository, they are reported as an `ℹ` info line. They do not
   count as notices or failures.
3. **Private vulnerability reporting**, on public repositories only.

Opt-in features
---------------

Opt-in features are **never disabled or rewritten**:

* If you leave out the flag, the script makes no Dependabot, CodeQL, Actions or immutable-releases API calls, so
  whatever you have already enabled stays exactly as it is.
* If you pass the flag, any part that is already on is skipped. Only parts that are off get
  turned on.

### `--dependabot`

1. Dependabot alerts (done first, because security updates require alerts).
2. Dependabot security updates. If GitHub has paused them because nobody reacted to Dependabot's
   pull requests for 90 days, that is reported as a notice; merge or close one of them to resume.
3. `.github/dependabot.yml` for the `github-actions` ecosystem, committed directly to the default
   branch. This happens only when **all** of these are true:
   * neither `.github/dependabot.yml` nor `.github/dependabot.yaml` exists. An existing file is
     never modified.
   * the repository has a `.github/workflows` directory, so there is something to update.
   * the lookups for those files returned a definite 404. Any other error, such as a rate limit,
     a 5xx error or a permissions problem, stops the step instead of risking a duplicate commit.

   The file it commits:

       version: 2
       updates:
         - package-ecosystem: "github-actions"
           directory: "/"
           schedule:
             interval: "weekly"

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
message).

| Code | Meaning |
|---|---|
| 0 | Every repository is compliant, or compliant with notices |
| 1 | One or more repositories failed (listed in the summary) or were not processed |
| 2 | Usage error, missing dependency, authentication failure or listing failure |
| 130 | Interrupted |

Plan limits
-----------

On a free personal account, private repositories cannot use branch protection, private
vulnerability reporting, or (without GitHub Advanced Security) secret scanning or CodeQL. These
show up as notices, not failures, so a scheduled run does not fail on every pass.

Development
-----------

    tests/run-tests.sh                                   # offline tests, uses tests/fake-gh
    shellcheck -x harden-github tests/run-tests.sh tests/fake-gh

CI runs both on every pull request and every push to `main`, on Ubuntu 22.04 and 24.04 and in an Ubuntu 26.04 container (Rust
coreutils).
