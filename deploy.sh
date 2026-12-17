```bash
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
    exit 0
    ;;
  *) fail "Unknown option: $1 (use --force or --help)." ;;
esac
[[ "$#" -le 1 ]] || fail "Use at most one option."

command -v git >/dev/null 2>&1 || fail "Git is required."
command -v gh >/dev/null 2>&1 || fail "GitHub CLI is required."
gh auth status >/dev/null 2>&1 || fail "Run: gh auth login"

TMP=""
DOWNLOAD_TMP=""

cleanup() {
  [[ -z "$TMP" ]] || rm -rf "$TMP"
  [[ -z "$DOWNLOAD_TMP" ]] || rm -rf "$DOWNLOAD_TMP"
}
trap cleanup EXIT

if [[ "$MODE" == "normal" ]]; then
  command -v unzip >/dev/null 2>&1 || fail "unzip is required."

  shopt -s nullglob
  zips=( "$REPO"/*.zip "$REPO"/*.ZIP )

  ((${#zips[@]} > 0)) || fail "No iOS ZIP found."
  ((${#zips[@]} == 1)) || fail "Leave only one ZIP in the repository root."

  ZIP="${zips[0]}"
  ZIP_NAME="$(basename "$ZIP")"

  TMP="$(mktemp -d "${TMPDIR:-/tmp}/moeai-deploy.XXXXXX")"

  info "Extracting $ZIP_NAME"
  unzip -q "$ZIP" -d "$TMP/extracted" || fail "ZIP extraction failed."

  PROJECT_FILE="$(find "$TMP/extracted" -type f -name project.yml -print -quit)"
  [[ -n "$PROJECT_FILE" ]] || fail "ZIP does not contain project.yml."

  SOURCE_ROOT="$(dirname "$PROJECT_FILE")"

  [[ -f "$SOURCE_ROOT/Sources/App.swift" ]] || fail "Missing Sources/App.swift."
  [[ -f "$SOURCE_ROOT/Sources/Recorder.swift" ]] || fail "Missing Sources/Recorder.swift."
  [[ -d "$SOURCE_ROOT/.github/workflows" ]] || fail "Missing GitHub workflow."

  rm -f -- "$ZIP"
  info "ZIP extracted and deleted."

  shopt -s dotglob nullglob
  for item in "$REPO"/*; do
    base="$(basename "$item")"
    case "$base" in
      .git|deploy.sh|dist) ;;
      *) rm -rf -- "$item" ;;
    esac
  done

  cp -R "$SOURCE_ROOT"/. "$REPO"/

  [[ -f "$REPO/.github/workflows/build.yml" ]] || fail "Build workflow missing."
else
  info "Force mode: skipping ZIP search and extraction."
fi

# Read the app's marketing version from project.yml.
[[ -f "$REPO/project.yml" ]] || fail "project.yml not found."

VERSION_LINE="$(grep -m1 -E '^[[:space:]]*MARKETING_VERSION[[:space:]]*:' "$REPO/project.yml" || true)"
VERSION="${VERSION_LINE#*:}"
VERSION="$(printf '%s' "$VERSION" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/^["'\'']//; s/["'\'']$//')"

[[ -n "$VERSION" ]] || fail "MARKETING_VERSION not found in project.yml."
[[ "$VERSION" =~ ^[0-9]+([.][0-9]+)*$ ]] || fail "Invalid MARKETING_VERSION: $VERSION"

IPA_NAME="CutAIV${VERSION}.ipa"
info "Detected app version: $VERSION"

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || fail "Not a Git repository."

BRANCH="$(git branch --show-current)"
[[ -n "$BRANCH" ]] || fail "Detached HEAD is not supported."

REPO_SLUG="$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null)" \
  || fail "Could not identify GitHub repository."

WORKFLOW="build.yml"

OLD_RUN="$(gh run list --repo "$REPO_SLUG" --workflow "$WORKFLOW" --branch "$BRANCH" --limit 1 \
  --json databaseId --jq '.[0].databaseId // empty' 2>/dev/null || true)"

if [[ "$MODE" == "force" ]]; then
  git add -A -- . ':(top,glob,exclude)*.zip' ':(top,glob,exclude)*.ZIP'
  COMMIT_MSG="Deploy current MoeAI sources (--force)"
else
  git add -A
  COMMIT_MSG="Deploy iOS update from $ZIP_NAME"
fi

if ! git diff --cached --quiet; then
  git commit -m "$COMMIT_MSG"
  SHA="$(git rev-parse HEAD)"
  info "Pushing commit to origin/$BRANCH"
  git push -u origin "$BRANCH"
else
  SHA="$(git rev-parse HEAD)"
  info "No source changes; starting a fresh build."
  gh workflow run "$WORKFLOW" --repo "$REPO_SLUG" --ref "$BRANCH"
fi

info "Waiting for GitHub Actions..."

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

[[ -n "$RUN_ID" ]] || fail "Could not find the new workflow run."

info "Watching build run $RUN_ID"
gh run watch "$RUN_ID" --repo "$REPO_SLUG" --exit-status \
  || fail "GitHub Actions build failed."

# Download into a temporary folder so previous IPA versions are preserved.
DIST="$REPO/dist"
mkdir -p "$DIST"

DOWNLOAD_TMP="$(mktemp -d "${TMPDIR:-/tmp}/moeai-ipa.XXXXXX")"

info "Downloading IPA artifact"
gh run download "$RUN_ID" --repo "$REPO_SLUG" --name CutAI-ipa --dir "$DOWNLOAD_TMP" \
  || fail "Could not download IPA artifact."

IPA="$(find "$DOWNLOAD_TMP" -type f -name '*.ipa' -print -quit)"
[[ -n "$IPA" ]] || fail "Downloaded artifact did not contain an IPA."

FINAL_IPA="$DIST/$IPA_NAME"
mv -f "$IPA" "$FINAL_IPA"

info "IPA ready: $FINAL_IPA"

printf '\nThe IPA is unsigned. Open it in Sideloadly, select your iPhone, and install.\n'

if command -v explorer.exe >/dev/null 2>&1; then
  explorer.exe "$(cygpath -w "$DIST" 2>/dev/null || printf '%s' "$DIST")" >/dev/null 2>&1 || true
fi
```