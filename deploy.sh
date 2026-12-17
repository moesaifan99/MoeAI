#!/usr/bin/env bash
set -Eeuo pipefail

# MoeAI one-command iOS deployment.
# Run from Git Bash in the root of the MoeAI Git repository.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"
REPO="$SCRIPT_DIR"

fail() { printf '\n[deploy] ERROR: %s\n' "$*" >&2; exit 1; }
info() { printf '\n[deploy] %s\n' "$*"; }

command -v git >/dev/null 2>&1 || fail "Git is required."
command -v gh  >/dev/null 2>&1 || fail "GitHub CLI (gh) is required. Install it and run: gh auth login"
command -v unzip >/dev/null 2>&1 || fail "unzip is required (Git for Windows normally includes it)."
gh auth status >/dev/null 2>&1 || fail "GitHub CLI is not authenticated. Run: gh auth login"

# Exactly one ZIP is accepted so the script never deploys the wrong version.
shopt -s nullglob
zips=( "$REPO"/*.zip "$REPO"/*.ZIP )
((${#zips[@]} > 0)) || fail "No .zip file found in the MoeAI root. Copy the new iOS ZIP here first."
((${#zips[@]} == 1)) || fail "Found ${#zips[@]} ZIP files. Leave only the one iOS update ZIP in MoeAI."
ZIP="${zips[0]}"
ZIP_NAME="$(basename "$ZIP")"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/moeai-deploy.XXXXXX")"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

info "Extracting $ZIP_NAME"
unzip -q "$ZIP" -d "$TMP/extracted" || fail "ZIP extraction failed; original ZIP has been kept."

PROJECT_FILE="$(find "$TMP/extracted" -type f -name project.yml -print -quit)"
[[ -n "$PROJECT_FILE" ]] || fail "ZIP does not contain project.yml; original ZIP has been kept."
SOURCE_ROOT="$(dirname "$PROJECT_FILE")"
[[ -f "$SOURCE_ROOT/Sources/App.swift" && -f "$SOURCE_ROOT/Sources/Recorder.swift" ]] \
  || fail "ZIP is missing Sources/App.swift or Sources/Recorder.swift; original ZIP has been kept."
[[ -d "$SOURCE_ROOT/.github/workflows" ]] \
  || fail "ZIP is missing .github/workflows; original ZIP has been kept."

# Extraction and validation succeeded. Remove the processed ZIP as requested.
rm -f -- "$ZIP"
info "ZIP extracted and deleted."

# Replace the repo's iOS project while retaining Git history, this deploy script,
# and the downloaded build output from the previous run.
shopt -s dotglob nullglob
for item in "$REPO"/*; do
  base="$(basename "$item")"
  case "$base" in
    .git|deploy.sh|dist) ;;
    *) rm -rf -- "$item" ;;
  esac
done
cp -R "$SOURCE_ROOT"/. "$REPO"/

[[ -f "$REPO/.github/workflows/build.yml" ]] || fail "Build workflow missing after extraction."
[[ -f "$REPO/Sources/Recorder.swift" ]] || fail "Recorder source missing after extraction."

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || fail "MoeAI is not a Git repository."
BRANCH="$(git branch --show-current)"
[[ -n "$BRANCH" ]] || fail "Checkout a named branch before deploying (detached HEAD is not supported)."
REPO_SLUG="$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null)" \
  || fail "Could not identify the GitHub repository. Check the origin remote and gh auth."
WORKFLOW="build.yml"

# Capture the previous run ID so a manual dispatch can be distinguished from old runs.
OLD_RUN="$(gh run list --repo "$REPO_SLUG" --workflow "$WORKFLOW" --branch "$BRANCH" --limit 1 --json databaseId --jq '.[0].databaseId // empty' 2>/dev/null || true)"

git add -A
if ! git diff --cached --quiet; then
  COMMIT_MSG="Deploy iOS update from $ZIP_NAME"
  git commit -m "$COMMIT_MSG"
  SHA="$(git rev-parse HEAD)"
  info "Pushing commit $SHA to origin/$BRANCH"
  git push -u origin "$BRANCH"
else
  SHA="$(git rev-parse HEAD)"
  info "No source changes detected; starting a fresh build of $SHA."
  gh workflow run "$WORKFLOW" --repo "$REPO_SLUG" --ref "$BRANCH"
fi

info "Waiting for the GitHub Actions build to appear..."
RUN_ID=""
for attempt in $(seq 1 60); do
  if [[ -n "${SHA:-}" ]]; then
    RUN_ID="$(gh run list --repo "$REPO_SLUG" --workflow "$WORKFLOW" --branch "$BRANCH" --limit 10 \
      --json databaseId,headSha --jq ".[] | select(.headSha == \"$SHA\") | .databaseId" 2>/dev/null | head -n 1 || true)"
  fi
  if [[ -z "$RUN_ID" && "$OLD_RUN" != "" ]]; then
    candidate="$(gh run list --repo "$REPO_SLUG" --workflow "$WORKFLOW" --branch "$BRANCH" --limit 1 \
      --json databaseId --jq '.[0].databaseId // empty' 2>/dev/null || true)"
    [[ "$candidate" != "$OLD_RUN" ]] && RUN_ID="$candidate"
  fi
  [[ -n "$RUN_ID" ]] && break
  sleep 5
done
[[ -n "$RUN_ID" ]] || fail "Could not find the new Build IPA workflow run. Check the GitHub Actions tab."

info "Watching GitHub Actions run $RUN_ID"
gh run watch "$RUN_ID" --repo "$REPO_SLUG" --exit-status \
  || fail "GitHub Actions build failed. Open the run in GitHub Actions for its build log."

DIST="$REPO/dist"
rm -rf "$DIST"
mkdir -p "$DIST"
info "Downloading CutAI-ipa artifact"
gh run download "$RUN_ID" --repo "$REPO_SLUG" --name CutAI-ipa --dir "$DIST" \
  || fail "Build succeeded but the CutAI-ipa artifact could not be downloaded."
IPA="$(find "$DIST" -type f -name '*.ipa' -print -quit)"
[[ -n "$IPA" ]] || fail "Downloaded artifact did not contain an .ipa file."

info "IPA ready: $IPA"
printf '\nThe IPA is unsigned. Open it in Sideloadly, select your iPhone, and confirm signing/install.\n'
printf 'Use the same Apple account and bundle ID as the existing installation to update it in place.\n\n'

# Open the output folder on Windows when running under Git Bash.
if command -v explorer.exe >/dev/null 2>&1; then
  explorer.exe "$(cygpath -w "$DIST" 2>/dev/null || printf '%s' "$DIST")" >/dev/null 2>&1 || true
fi
