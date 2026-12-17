#!/usr/bin/env bash
set -Eeuo pipefail

# MoeAI deployment helper.
# Normal: ./deploy.sh
# Force:  ./deploy.sh --force

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"
REPO="$SCRIPT_DIR"

fail() { printf '\n[deploy] ERROR: %s\n' "$*" >&2; exit 1; }
info() { printf '\n[deploy] %s\n' "$*"; }

MODE="normal"
case "${1:-}" in
  "") ;;
  --force) MODE="force" ;;
  -h|--help)
    printf 'Usage: %s [--force]\n' "$(basename "$0")"
    printf '  No option  Extract the single ZIP in the repository root, then deploy.\n'
    printf '  --force    Skip ZIP handling and deploy current repository contents.\n'
    exit 0
    ;;
  *) fail "Unknown option: $1 (use --force or --help)." ;;
esac
[[ "$#" -le 1 ]] || fail "Use at most one option: --force."

command -v git >/dev/null 2>&1 || fail "Git is required."
command -v gh >/dev/null 2>&1 || fail "GitHub CLI (gh) is required. Install it and run: gh auth login"
gh auth status >/dev/null 2>&1 || fail "GitHub CLI is not authenticated. Run: gh auth login"

if [[ "$MODE" == "normal" ]]; then
  command -v unzip >/dev/null 2>&1 || fail "unzip is required."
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

  # Only delete the ZIP after extraction and validation succeeded.
  rm -f -- "$ZIP"
  info "ZIP extracted and deleted."

  # Replace app sources but preserve Git history, deploy.sh, and downloaded IPA folder.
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
else
  info "Force mode: skipping ZIP search, extraction, and deletion."
fi

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || fail "This folder is not a Git repository."
BRANCH="$(git branch --show-current)"
[[ -n "$BRANCH" ]] || fail "Detached HEAD is not supported; checkout a branch first."
REPO_SLUG="$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null)" \
  || fail "Could not identify the GitHub repository. Check origin and gh auth."
WORKFLOW="build.yml"

OLD_RUN="$(gh run list --repo "$REPO_SLUG" --workflow "$WORKFLOW" --branch "$BRANCH" --limit 1 \
  --json databaseId --jq '.[0].databaseId // empty' 2>/dev/null || true)"

if [[ "$MODE" == "force" ]]; then
  # Stage tracked/untracked project files, but don't add ZIP archives in repo root.
  git add -A -- . ':(top,glob,exclude)*.zip' ':(top,glob,exclude)*.ZIP'
  COMMIT_MSG="Deploy current MoeAI sources (--force)"
else
  git add -A
  COMMIT_MSG="Deploy iOS update from $ZIP_NAME"
fi

if ! git diff --cached --quiet; then
  git commit -m "$COMMIT_MSG"
  SHA="$(git rev-parse HEAD)"
  info "Pushing commit $SHA to origin/$BRANCH"
  git push -u origin "$BRANCH"
else
  SHA="$(git rev-parse HEAD)"
  info "No source changes; starting a fresh GitHub Actions build."
  gh workflow run "$WORKFLOW" --repo "$REPO_SLUG" --ref "$BRANCH"
fi

info "Waiting for GitHub Actions run..."
RUN_ID=""
for attempt in $(seq 1 60); do
  RUN_ID="$(gh run list --repo "$REPO_SLUG" --workflow "$WORKFLOW" --branch "$BRANCH" --limit 10 \
    --json databaseId,headSha --jq ".[] | select(.headSha == \"$SHA\") | .databaseId" 2>/dev/null | head -n 1 || true)"
  if [[ -z "$RUN_ID" && -n "$OLD_RUN" ]]; then
    candidate="$(gh run list --repo "$REPO_SLUG" --workflow "$WORKFLOW" --branch "$BRANCH" --limit 1 \
      --json databaseId --jq '.[0].databaseId // empty' 2>/dev/null || true)"
    [[ "$candidate" != "$OLD_RUN" ]] && RUN_ID="$candidate"
  fi
  [[ -n "$RUN_ID" ]] && break
  sleep 5
done
[[ -n "$RUN_ID" ]] || fail "Could not find the new workflow run. Check GitHub Actions."

info "Watching build run $RUN_ID"
gh run watch "$RUN_ID" --repo "$REPO_SLUG" --exit-status \
  || fail "GitHub Actions build failed. Open the run log on GitHub."

DIST="$REPO/dist"
rm -rf "$DIST"
mkdir -p "$DIST"
info "Downloading IPA artifact"
gh run download "$RUN_ID" --repo "$REPO_SLUG" --name CutAI-ipa --dir "$DIST" \
  || fail "Build succeeded, but the CutAI-ipa artifact could not be downloaded."
IPA="$(find "$DIST" -type f -name '*.ipa' -print -quit)"
[[ -n "$IPA" ]] || fail "Downloaded artifact did not contain an IPA."

info "IPA ready: $IPA"
printf '\nThe IPA is unsigned. Open it in Sideloadly, select your iPhone, and install.\n'
if command -v explorer.exe >/dev/null 2>&1; then
  explorer.exe "$(cygpath -w "$DIST" 2>/dev/null || printf '%s' "$DIST")" >/dev/null 2>&1 || true
fi
