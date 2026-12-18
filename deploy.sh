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

# Required tools
command -v git >/dev/null 2>&1 || fail "Git is required."
command -v gh >/dev/null 2>&1 || fail "GitHub CLI is required."
command -v powershell.exe >/dev/null 2>&1 || fail "Windows PowerShell is required."
command -v cygpath >/dev/null 2>&1 || fail "Git for Windows cygpath is required."

gh auth status >/dev/null 2>&1 || fail "Run: gh auth login"

TMP=""
DOWNLOAD_TMP=""

KEEP_TEMP=""

cleanup() {
  # Sideloadly keeps working in these folders after this script ends, so never delete them then.
  [[ -z "$KEEP_TEMP" ]] || return 0
  [[ -z "$TMP" ]] || rm -rf "$TMP"
  [[ -z "$DOWNLOAD_TMP" ]] || rm -rf "$DOWNLOAD_TMP"
}
trap cleanup EXIT

# Remove leftovers from earlier deploys (older than one day).
find "${TMPDIR:-/tmp}" -maxdepth 1 -type d \( -name 'moeai-deploy.*' -o -name 'moeai-ipa.*' \) -mmin +1440 \
  -exec rm -rf {} + 2>/dev/null || true

if [[ "$MODE" == "normal" ]]; then

  shopt -s nullglob
  zips=( "$REPO"/*.zip "$REPO"/*.ZIP )

  ((${#zips[@]} > 0)) || fail "No iOS ZIP found in repository root."
  ((${#zips[@]} == 1)) || fail "Leave only one ZIP in the repository root."

  ZIP="${zips[0]}"
  ZIP_NAME="$(basename "$ZIP")"

  TMP="$(mktemp -d "${TMPDIR:-/tmp}/moeai-deploy.XXXXXX")"
  mkdir -p "$TMP/extracted"

  info "Extracting $ZIP_NAME using Windows PowerShell..."

  # Create a temporary PowerShell extraction script.
  PS_SCRIPT="$TMP/extract-zip.ps1"

  cat > "$PS_SCRIPT" <<'POWERSHELL'
param(
    [Parameter(Mandatory=$true)]
    [string]$ZipPath,

    [Parameter(Mandatory=$true)]
    [string]$DestinationPath
)

$ErrorActionPreference = "Stop"

try {
    Expand-Archive -LiteralPath $ZipPath `
                   -DestinationPath $DestinationPath `
                   -Force
    exit 0
}
catch {
    Write-Error $_
    exit 1
}
POWERSHELL

  powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass \
    -File "$(cygpath -w "$PS_SCRIPT")" \
    -ZipPath "$(cygpath -w "$ZIP")" \
    -DestinationPath "$(cygpath -w "$TMP/extracted")" \
    || fail "ZIP extraction failed."

  info "ZIP extraction completed."

  # Locate the XcodeGen project.
  PROJECT_FILE="$(find "$TMP/extracted" -type f -name project.yml -print -quit)"
  [[ -n "$PROJECT_FILE" ]] || fail "ZIP does not contain project.yml."

  SOURCE_ROOT="$(dirname "$PROJECT_FILE")"

  # Validate required project files.
  [[ -f "$SOURCE_ROOT/Sources/App.swift" ]] || fail "Missing Sources/App.swift."
  [[ -f "$SOURCE_ROOT/Sources/Recorder.swift" ]] || fail "Missing Sources/Recorder.swift."
  [[ -f "$SOURCE_ROOT/.github/workflows/build.yml" ]] || fail "Missing GitHub build workflow."

  info "Project validation successful."

  # Remove the ZIP after validation.
  rm -f -- "$ZIP"
  info "ZIP extracted and deleted."

  # Replace project contents while preserving Git, deploy.sh and dist.
  shopt -s dotglob nullglob

  for item in "$REPO"/*; do
    base="$(basename "$item")"

    case "$base" in
      .git|deploy.sh|dist)
        ;;
      *)
        rm -rf -- "$item"
        ;;
    esac
  done

  cp -R "$SOURCE_ROOT"/. "$REPO"/

  [[ -f "$REPO/.github/workflows/build.yml" ]] || fail "Build workflow missing after copying."

  info "New iOS project installed."

else
  info "Force mode: skipping ZIP search and extraction."
fi

# Read MARKETING_VERSION from project.yml.
[[ -f "$REPO/project.yml" ]] || fail "project.yml not found."

VERSION_LINE="$(grep -m1 -E '^[[:space:]]*MARKETING_VERSION[[:space:]]*:' "$REPO/project.yml" || true)"

VERSION="${VERSION_LINE#*:}"
VERSION="$(printf '%s' "$VERSION" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/^["'\'']//; s/["'\'']$//')"

[[ -n "$VERSION" ]] || fail "MARKETING_VERSION not found in project.yml."
[[ "$VERSION" =~ ^[0-9]+([.][0-9]+)*$ ]] || fail "Invalid MARKETING_VERSION: $VERSION"

IPA_NAME="CutAIV${VERSION}.ipa"

info "Detected app version: $VERSION"
info "Expected IPA filename: $IPA_NAME"

# Verify Git repository.
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || fail "Not a Git repository."

BRANCH="$(git branch --show-current)"
[[ -n "$BRANCH" ]] || fail "Detached HEAD is not supported."

REPO_SLUG="$(gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null)" \
  || fail "Could not identify GitHub repository."

WORKFLOW="build.yml"

# Remember the latest run so we can identify the new one.
OLD_RUN="$(gh run list \
  --repo "$REPO_SLUG" \
  --workflow "$WORKFLOW" \
  --branch "$BRANCH" \
  --limit 1 \
  --json databaseId \
  --jq '.[0].databaseId // empty' 2>/dev/null || true)"

# Stage project changes.
if [[ "$MODE" == "force" ]]; then
  git add -A -- . ':(top,glob,exclude)*.zip' ':(top,glob,exclude)*.ZIP'
  COMMIT_MSG="Deploy current MoeAI sources (--force)"
else
  git add -A
  COMMIT_MSG="Deploy iOS update from $ZIP_NAME"
fi

# Commit and push, or manually trigger a fresh build.
if ! git diff --cached --quiet; then

  git commit -m "$COMMIT_MSG"

  SHA="$(git rev-parse HEAD)"

  info "Pushing commit to origin/$BRANCH"

  git push -u origin "$BRANCH"

else

  SHA="$(git rev-parse HEAD)"

  info "No source changes; starting a fresh build."

  gh workflow run "$WORKFLOW" \
    --repo "$REPO_SLUG" \
    --ref "$BRANCH" \
    || fail "Could not manually start GitHub Actions workflow."

fi

# Wait for GitHub Actions to register the new run.
info "Waiting for GitHub Actions..."

RUN_ID=""

for attempt in $(seq 1 60); do

  RUN_ID="$(gh run list \
    --repo "$REPO_SLUG" \
    --workflow "$WORKFLOW" \
    --branch "$BRANCH" \
    --limit 10 \
    --json databaseId,headSha \
    --jq ".[] | select(.headSha == \"$SHA\") | .databaseId" \
    2>/dev/null | head -n 1 || true)"

  if [[ -z "$RUN_ID" && -n "$OLD_RUN" ]]; then

    candidate="$(gh run list \
      --repo "$REPO_SLUG" \
      --workflow "$WORKFLOW" \
      --branch "$BRANCH" \
      --limit 1 \
      --json databaseId \
      --jq '.[0].databaseId // empty' \
      2>/dev/null || true)"

    [[ "$candidate" != "$OLD_RUN" ]] && RUN_ID="$candidate"

  fi

  [[ -n "$RUN_ID" ]] && break

  sleep 5
done

[[ -n "$RUN_ID" ]] || fail "Could not find the new workflow run."

# Watch build.
info "Watching GitHub Actions build run $RUN_ID"

gh run watch "$RUN_ID" \
  --repo "$REPO_SLUG" \
  --exit-status \
  || {
    info "Build failed. Compiler errors from the log:"
    gh run view "$RUN_ID" --repo "$REPO_SLUG" --log-failed 2>/dev/null \
      | tr -d '\r' | grep -E 'error:|\.swift:[0-9]+' | sed -E 's/^[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+[0-9T:.-]+Z //' | sort -u | head -30 || true
    fail "GitHub Actions build failed."
  }

# Download artifact without deleting previous IPA versions.
DIST="$REPO/dist"
mkdir -p "$DIST"

DOWNLOAD_TMP="$(mktemp -d "${TMPDIR:-/tmp}/moeai-ipa.XXXXXX")"
mkdir -p "$DOWNLOAD_TMP/gh-out" "$DOWNLOAD_TMP/gh-tmp" "$DOWNLOAD_TMP/api-out"
WIN_OUT="$(cygpath -w "$DOWNLOAD_TMP/gh-out")"
WIN_TMP="$(cygpath -w "$DOWNLOAD_TMP/gh-tmp")"

# Method 1: gh run download.
# gh first saves a temporary .zip, then unpacks it. Under Git Bash its temp folder can resolve to
# the drive root ("\"), and Windows answers "Access is denied". Point TEMP/TMP at a folder we own.
download_with_gh() {
  TEMP="$WIN_TMP" TMP="$WIN_TMP" TMPDIR="$WIN_TMP" \
    gh run download "$RUN_ID" \
      --repo "$REPO_SLUG" \
      --name CutAI-ipa \
      --dir "$WIN_OUT"
}

# Method 2 (fallback): fetch the artifact ZIP through the API and unpack it with PowerShell.
# This never touches gh's temp-file logic.
download_with_api() {
  local artifact_id zip_file
  artifact_id="$(gh api "repos/$REPO_SLUG/actions/runs/$RUN_ID/artifacts" \
    --jq '[.artifacts[] | select(.name == "CutAI-ipa" and (.expired | not))][0].id // empty')" || return 1
  [[ -n "$artifact_id" ]] || return 1

  zip_file="$DOWNLOAD_TMP/artifact.zip"
  gh api "repos/$REPO_SLUG/actions/artifacts/$artifact_id/zip" > "$zip_file" || return 1

  powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command \
    "Expand-Archive -LiteralPath '$(cygpath -w "$zip_file")' -DestinationPath '$(cygpath -w "$DOWNLOAD_TMP/api-out")' -Force" \
    || return 1
}

info "Downloading IPA artifact..."

if ! download_with_gh; then
  info "gh run download failed; trying the GitHub API instead..."
  download_with_api || fail "Could not download IPA artifact."
fi

IPA="$(find "$DOWNLOAD_TMP" -type f -name '*.ipa' -print -quit)"

[[ -n "$IPA" ]] || fail "Downloaded artifact did not contain an IPA."

FINAL_IPA="$DIST/$IPA_NAME"

mv -f "$IPA" "$FINAL_IPA"

info "IPA ready: $FINAL_IPA"

printf '\nThe IPA is unsigned. Sideloadly signs it and installs it on your iPhone.\n'

# Open the new IPA in Sideloadly, then press its Start button automatically.
SIDELOADLY=""
for candidate in \
  "${LOCALAPPDATA:+$(cygpath -u "$LOCALAPPDATA")/Sideloadly/sideloadly.exe}" \
  "${PROGRAMFILES:+$(cygpath -u "$PROGRAMFILES")/Sideloadly/sideloadly.exe}"; do
  if [[ -n "$candidate" && -x "$candidate" ]]; then
    SIDELOADLY="$candidate"
    break
  fi
done

if [[ -n "$SIDELOADLY" ]]; then
  info "Opening $IPA_NAME in Sideloadly..."
  # Sideloadly copies the IPA into its temp folder and installs from there. Give it a folder that
  # stays alive after this script exits (deleting it mid-install gives "os error 3, path not found").
  KEEP_TEMP=1
  SL_TMP="$(cygpath -w "$DOWNLOAD_TMP")"
  TEMP="$SL_TMP" TMP="$SL_TMP" "$SIDELOADLY" "$(cygpath -w "$FINAL_IPA")" >/dev/null 2>&1 &
  disown || true

  # PowerShell UI Automation script: waits for the Sideloadly window, waits for the iPhone to appear
  # in the iDevice box with "@Wi-Fi" at the end, then invokes "Start".
  START_PS1="$DOWNLOAD_TMP/sideloadly-start.ps1"
  cat > "$START_PS1" <<'POWERSHELL'
param(
    [int]$DeviceTimeoutSeconds = 300,
    [int]$ButtonTimeoutSeconds = 30,
    [int]$SettleSeconds = 3
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

function Get-SideloadlyWindow {
    $process = Get-Process sideloadly -ErrorAction SilentlyContinue |
        Where-Object { $_.MainWindowHandle -ne 0 } |
        Select-Object -First 1

    if (-not $process) { return $null }

    return [System.Windows.Automation.AutomationElement]::FromHandle(
        $process.MainWindowHandle
    )
}

# Returns the iDevice text (for example "Moe (18.7.8) 0000... @Wi-Fi") once it ends with @Wi-Fi.
function Find-WifiDevice($window) {
    $all = $window.FindAll(
        [System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.Condition]::TrueCondition
    )

    foreach ($element in $all) {
        $texts = @()
        try { $texts += $element.Current.Name } catch { }

        try {
            $type = $element.Current.ControlType
            if ($type -eq [System.Windows.Automation.ControlType]::ComboBox -or
                $type -eq [System.Windows.Automation.ControlType]::Edit) {
                $valuePattern = $null
                if ($element.TryGetCurrentPattern(
                        [System.Windows.Automation.ValuePattern]::Pattern,
                        [ref]$valuePattern)) {
                    $texts += $valuePattern.Current.Value
                }
            }
        } catch { }

        foreach ($text in $texts) {
            if ($text -and $text -match '@\s*Wi-?Fi\s*$') { return $text }
        }
    }
    return $null
}

function Find-StartButton($window) {
    $condition = New-Object System.Windows.Automation.AndCondition(
        (New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Button
        )),
        (New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::NameProperty,
            "Start"
        ))
    )

    return $window.FindFirst(
        [System.Windows.Automation.TreeScope]::Descendants,
        $condition
    )
}

# 1. Wait for the iPhone to show up over Wi-Fi (can take a while; give up after 5 minutes).
$started = Get-Date
$deadline = $started.AddSeconds($DeviceTimeoutSeconds)
$device = $null
$lastNote = $started

while ((Get-Date) -lt $deadline) {
    try {
        $window = Get-SideloadlyWindow
        if ($window) { $device = Find-WifiDevice $window }
    } catch { $device = $null }

    if ($device) { break }

    if (((Get-Date) - $lastNote).TotalSeconds -ge 15) {
        $waited = [int]((Get-Date) - $started).TotalSeconds
        Write-Host "Waiting for your iPhone to appear over Wi-Fi in Sideloadly... ${waited}s"
        $lastNote = Get-Date
    }
    Start-Sleep -Seconds 2
}

if (-not $device) {
    Write-Host "Your iPhone did not appear as '@Wi-Fi' in Sideloadly within $DeviceTimeoutSeconds seconds."
    exit 2
}

Write-Host "Device ready: $device"
Start-Sleep -Seconds $SettleSeconds

# 2. Wait for an enabled Start button, then press it.
$buttonDeadline = (Get-Date).AddSeconds($ButtonTimeoutSeconds)
$button = $null

while ((Get-Date) -lt $buttonDeadline) {
    try {
        $window = Get-SideloadlyWindow
        if ($window) { $button = Find-StartButton $window }
    } catch { $button = $null }
    if ($button -and $button.Current.IsEnabled) { break }
    $button = $null
    Start-Sleep -Milliseconds 500
}

if (-not $button) {
    Write-Host "Start button not found."
    exit 1
}

$pattern = $null

if ($button.TryGetCurrentPattern(
    [System.Windows.Automation.InvokePattern]::Pattern,
    [ref]$pattern
)) {
    $pattern.Invoke()
    Write-Host "SUCCESS: Sideloadly Start button invoked!"
    exit 0
} else {
    Write-Host "Start found, but InvokePattern is unavailable."
    exit 1
}
POWERSHELL

  info "Waiting for Sideloadly to see your iPhone over Wi-Fi (up to 5 minutes), then pressing Start..."
  if powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass \
       -File "$(cygpath -w "$START_PS1")"; then
    info "Sideloadly is installing. Enter your Apple ID password or 2FA code there if it asks."
  else
    PS_RC=$?
    if [[ "$PS_RC" -eq 2 ]]; then
      fail "Sideloadly never showed your iPhone as @Wi-Fi within 5 minutes. Check the phone is unlocked and on the same Wi-Fi, then press Start yourself."
    fi
    info "Could not press Start automatically. Press Start in Sideloadly yourself."
  fi
else
  info "Sideloadly not found, open $IPA_NAME manually from dist."
fi

# Open the output folder in Windows Explorer.
if command -v explorer.exe >/dev/null 2>&1; then
  explorer.exe "$(cygpath -w "$DIST")" >/dev/null 2>&1 || true
fi

info "Deployment completed successfully."