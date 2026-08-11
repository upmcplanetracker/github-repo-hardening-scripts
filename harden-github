#!/bin/bash
set -euo pipefail

gh auth status >/dev/null 2>&1 || { echo "GitHub CLI not authenticated"; exit 1; }

success_count=0
fail_count=0

DEPENDABOT_YML_CONTENT=$(cat <<'EOF' | base64 -w 0
version: 2
updates:
  - package-ecosystem: "github-actions"
    directory: "/"
    schedule:
      interval: "weekly"
EOF
)

while IFS= read -r repo; do
    [[ -n "$repo" ]] || continue
    
    echo "--- Hardening $repo ---"
    
    # Skip archived repos
    is_archived=$(gh api "repos/$repo" --jq .archived 2>/dev/null || echo false)
    if [[ "$is_archived" == "true" ]]; then
        echo "ℹ SKIPPED: $repo is archived (read-only)."
        continue
    fi

    default_branch=$(gh api "repos/$repo" --jq .default_branch 2>/dev/null || true)
    if [[ -z "$default_branch" ]]; then
        echo "ERROR: Could not determine default branch for $repo, skipping."
        fail_count=$((fail_count + 1))
        continue
    fi

    repo_fail=0

    # 1. Apply Branch Protection Rules
    if ! gh api -X PUT "repos/$repo/branches/$default_branch/protection" \
      --input - <<EOF >/dev/null 2>&1
{
  "required_status_checks": null,
  "enforce_admins": true,
  "required_pull_request_reviews": null,
  "restrictions": null,
  "allow_force_pushes": false,
  "allow_deletions": false,
  "required_linear_history": false
}
EOF
    then
        echo "⚠ WARNING: Failed to apply branch protection."
        repo_fail=1
    fi

    # 2. Enable Security Features
    if ! gh api -X PATCH "repos/$repo" \
      --input - <<EOF >/dev/null 2>&1
{
  "security_and_analysis": {
    "secret_scanning": { "status": "enabled" },
    "secret_scanning_push_protection": { "status": "enabled" },
    "secret_scanning_validity_checks": { "status": "enabled" },
    "dependabot_security_updates": { "status": "enabled" }
  }
}
EOF
    then
        echo "⚠ WARNING: Failed to enable secret scanning / Dependabot updates."
        repo_fail=1
    fi

    # 3. Enable Dependabot Alerts
    if ! gh api -X PUT "repos/$repo/vulnerability-alerts" >/dev/null 2>&1; then
        echo "⚠ WARNING: Failed to enable Dependabot alerts."
        repo_fail=1
    fi

    # 4. Enable Private Vulnerability Reporting
    if ! gh api -X PUT "repos/$repo/private-vulnerability-reporting" >/dev/null 2>&1; then
        echo "⚠ WARNING: Failed to enable private vulnerability reporting."
        repo_fail=1
    fi

    # 5. Enable CodeQL Code Scanning (Default Setup)
    if ! gh api -X PATCH "repos/$repo/code-scanning/default-setup" \
      --input - <<EOF >/dev/null 2>&1
{
  "state": "configured",
  "query_suite": "extended"
}
EOF
    then
        echo "ℹ CodeQL default setup skipped (repo may lack supported languages)."
    fi

    # 6. Commit dependabot.yml if missing (HTTP status check fix)
    has_yml=0
    has_yaml=0

    gh api --silent "repos/$repo/contents/.github/dependabot.yml" >/dev/null 2>&1 && has_yml=1 || true
    gh api --silent "repos/$repo/contents/.github/dependabot.yaml" >/dev/null 2>&1 && has_yaml=1 || true

    if [[ "$has_yml" -eq 0 && "$has_yaml" -eq 0 ]]; then
        echo "  -> .github/dependabot.yml missing. Creating..."
        if ! gh api -X PUT "repos/$repo/contents/.github/dependabot.yml" \
          -f message="ci: add basic dependabot.yml" \
          -f content="$DEPENDABOT_YML_CONTENT" \
          -f branch="$default_branch" >/dev/null 2>&1; then
            echo "⚠ WARNING: Failed to commit .github/dependabot.yml"
            repo_fail=1
        else
            echo "  ✓ Added .github/dependabot.yml"
        fi
    else
        echo "  ℹ dependabot.yml already exists."
    fi

    if [[ "$repo_fail" -eq 0 ]]; then
        echo "✓ Security hardened successfully."
        success_count=$((success_count + 1))
    else
        fail_count=$((fail_count + 1))
    fi

done <<< "$(gh repo list --limit 1000 --no-archived --json nameWithOwner --jq '.[].nameWithOwner')"

echo "=========================================="
echo "Finished Hardening."
echo "Successfully protected: $success_count"
echo "Failed/Skipped: $fail_count"
echo "=========================================="
