#!/usr/bin/env bash
#
# Upgrade the pinned upstream images to their latest stable release.
#
#   scripts/upstream-upgrade.sh [hermes] [tailscale]      # default: both
#
# For each component:
#   1. Latest stable version = the GitHub release marked "Latest" upstream
#      (pre-releases such as Hermes rc.* / canary.* never are, and it avoids
#      Tailscale's lagging Docker `stable` tag).
#   2. Digest = the registry's index digest for that exact tag; skipped if the
#      tag is not on Docker Hub yet.
#   3. If newer than the Dockerfile pin: branch upgrade/<component> from
#      origin/main, bump the ARGs, add a CHANGELOG line, push, open or update
#      the PR. Patch and minor upgrades get auto-merge (merged once CI passes);
#      major upgrades get the `major-upgrade` label and wait for a human.
#
# Environment:
#   GH_TOKEN   token allowed to push branches and open/merge PRs (required unless DRY_RUN=1)
#   DRY_RUN=1  only report what would change
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

log() { echo "[upgrade] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

# component -> "upstream GitHub repo|Docker Hub image|Dockerfile dir|version ARG|digest ARG|display name"
spec() {
    case "$1" in
        hermes)    echo "NousResearch/hermes-agent|nousresearch/hermes-agent|hermes|HERMES_VERSION|HERMES_DIGEST|Hermes Agent" ;;
        tailscale) echo "tailscale/tailscale|tailscale/tailscale|tailscale|TS_VERSION|TS_DIGEST|Tailscale" ;;
        *) die "unknown component '$1' (expected: hermes, tailscale)" ;;
    esac
}

dockerfile_arg() { sed -n "s/^ARG $2=//p" "$1" | head -n1; }

# Index (multi-arch) digest of image:tag from Docker Hub, or empty.
registry_digest() {
    local image="$1" tag="$2" token
    token="$(curl -fsS "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${image}:pull" | jq -r .token)" || return 0
    curl -fsSI -H "Authorization: Bearer ${token}" \
        -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json' \
        "https://registry-1.docker.io/v2/${image}/manifests/${tag}" 2>/dev/null \
        | tr -d '\r' | awk -F': ' 'tolower($1)=="docker-content-digest"{print $2}' || true
}

# 0 if $1 > $2 (versions like v1.2.3)
version_gt() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "${1#v}" "${2#v}" | sort -V | tail -n1)" = "${1#v}" ]; }
major_of() { local v="${1#v}"; echo "${v%%.*}"; }

upgrade() {
    local component="$1" repo image dir varg darg name
    IFS='|' read -r repo image dir varg darg name <<<"$(spec "$component")"
    local dockerfile="$dir/Dockerfile"

    local current current_digest latest digest
    current="$(dockerfile_arg "$dockerfile" "$varg")"
    current_digest="$(dockerfile_arg "$dockerfile" "$darg")"
    latest="$(gh api "repos/${repo}/releases/latest" --jq .tag_name)"
    [[ "$latest" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { log "$name: latest release '$latest' is not vX.Y.Z; skipping"; return 0; }

    if ! version_gt "$latest" "$current"; then
        log "$name: up to date ($current)"
        return 0
    fi
    digest="$(registry_digest "$image" "$latest")"
    if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
        log "$name: $latest released but ${image}:${latest} is not on Docker Hub yet; retry next run"
        return 0
    fi

    local kind="minor/patch"
    [ "$(major_of "$latest")" != "$(major_of "$current")" ] && kind="major"
    log "$name: $current -> $latest ($kind) ${digest}"
    if [ "${DRY_RUN:-0}" = 1 ]; then
        return 0
    fi

    local branch="upgrade/${component}" title="Upgrade ${name} to ${latest}"
    local notes="https://github.com/${repo}/releases/tag/${latest}"

    # An open PR already targeting this exact version and still mergeable: nothing to do.
    local pr_number pr_title pr_mergeable
    pr_number="$(gh pr list --head "$branch" --state open --json number --jq '.[0].number // empty')"
    if [ -n "$pr_number" ]; then
        pr_title="$(gh pr view "$pr_number" --json title --jq .title)"
        pr_mergeable="$(gh pr view "$pr_number" --json mergeable --jq .mergeable)"
        if [ "$pr_title" = "$title" ] && [ "$pr_mergeable" != "CONFLICTING" ]; then
            log "$name: PR #$pr_number already open for $latest"
            return 0
        fi
    fi

    # (Re)build the branch from main so it never conflicts with earlier upgrades.
    git fetch -q origin main
    git checkout -q -B "$branch" origin/main
    sed -i "s|^ARG ${varg}=.*|ARG ${varg}=${latest}|; s|^ARG ${darg}=.*|ARG ${darg}=${digest}|" "$dockerfile"
    [ "$(dockerfile_arg "$dockerfile" "$varg")" = "$latest" ] || die "failed to update $varg in $dockerfile"
    local line
    line="- $(date -u +%Y-%m-%d): ${name} ${current} → ${latest} ([release notes](${notes}))"
    awk -v entry="$line" '{ print } /^<!-- upgrades -->$/ { print entry }' CHANGELOG.md > CHANGELOG.md.tmp
    mv CHANGELOG.md.tmp CHANGELOG.md
    grep -qF -- "${name} ${current} → ${latest}" CHANGELOG.md || die "failed to update CHANGELOG.md"

    git add "$dockerfile" CHANGELOG.md
    git -c user.name="hermes-template-bot" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
        commit -q -m "$title" -m "${image}:${latest}@${digest}" -m "Release notes: ${notes}"
    git push -q --force origin "$branch"

    local body
    body="$(cat <<EOF
Automated upgrade of **${name}** from \`${current}\` to \`${latest}\` (${kind}).

- Release notes: ${notes}
- Image: \`${image}:${latest}@${digest}\`
- Previous: \`${image}:${current}@${current_digest}\`

CI runs the full test suite (\`scripts/test-local.sh\` and \`scripts/test-upgrade.sh\`): Hermes boot, sign-in, Desktop API, an end-to-end Tailscale test, and an upgrade from the previous Hermes version that must keep its data.
$( [ "$kind" = major ] && echo "
**Major version: not auto-merged.** Read the release notes, check for breaking changes, then merge by hand." || echo "
Auto-merge is on: this PR merges once CI passes, and Railway then offers the update to template users." )
EOF
)"
    if [ -n "$pr_number" ]; then
        gh pr edit "$pr_number" --title "$title" --body "$body" >/dev/null
        log "$name: updated PR #$pr_number"
    else
        gh pr create --base main --head "$branch" --title "$title" --body "$body" >/dev/null
        pr_number="$(gh pr list --head "$branch" --state open --json number --jq '.[0].number')"
        log "$name: opened PR #$pr_number"
    fi

    if [ "$kind" = major ]; then
        gh pr edit "$pr_number" --add-label major-upgrade >/dev/null || log "could not add the major-upgrade label"
        gh pr merge "$pr_number" --disable-auto >/dev/null 2>&1 || true
    else
        gh pr merge "$pr_number" --auto --squash >/dev/null
        log "$name: auto-merge enabled on PR #$pr_number"
    fi
    git checkout -q main 2>/dev/null || git checkout -q --detach origin/main
}

command -v gh >/dev/null || die "gh is required"
command -v jq >/dev/null || die "jq is required"
[ "${DRY_RUN:-0}" = 1 ] || [ -n "${GH_TOKEN:-}" ] || die "GH_TOKEN is required (or DRY_RUN=1)"

components=("$@")
[ ${#components[@]} -gt 0 ] || components=(hermes tailscale)
for c in "${components[@]}"; do
    upgrade "$c"
done
