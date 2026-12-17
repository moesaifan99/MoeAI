# CutAI iOS 1.1.0


This repository builds an unsigned iOS IPA with GitHub Actions. On Windows, use the separate `deploy.sh` script supplied alongside this project.

## First-time setup

1. Put this project at the root of your `MoeAI` GitHub repository. Keep the `.github` directory.
2. Install Git, GitHub CLI (`gh`), and Git Bash on Windows.
3. Run `gh auth login` once, then confirm `gh auth status` succeeds.
4. Commit and push the project once, or run `deploy.sh` with a new project ZIP.
5. In GitHub, open **Actions** and confirm the **Build IPA** workflow succeeds.

## Normal update

1. Copy the next iOS source ZIP into the root of `MoeAI`.
2. Run `bash ./deploy.sh` from Git Bash in the repository.
3. The script extracts the ZIP, replaces the iOS project files while preserving `.git` and `deploy.sh`, deletes the processed ZIP, commits and pushes changes, waits for the GitHub Actions build, and downloads the `CutAI-ipa` artifact into `dist/`.

## Installing on iPhone

The GitHub Actions IPA is intentionally unsigned (`CODE_SIGNING_ALLOWED=NO`). Open `dist/CutAI.ipa` in Sideloadly, select the connected iPhone, and sideload it using the same Apple account and bundle ID used for the existing installation. Sideloadly performs the signing and installation step.

Sideloadly's documented workflow is drag-and-drop plus account confirmation; this script does not automate Apple ID credentials, 2FA, or the final Sideloadly confirmation. Enable Sideloadly's automatic refresh option if desired.

## Camera

The native camera provides resolution and frame-rate choices based on the selected iPhone camera format, a torch toggle, separate takes, and a **Confirm your takes** review step with preview, reordering, deletion, and Submit & Cut. Device hardware determines which resolution/frame-rate combinations are actually available.

The native upload flow retains the existing CutAI take-group endpoints. For multiple takes, the server currently places the takes in a group; run Auto-Cut on that group from the CutAI queue as indicated by the app.

## Important

- The build artifact is an unsigned IPA. Sideloadly signs it for your Apple account when installing.
- Keep the same Apple account and app bundle ID when updating if you want to overwrite the installed app rather than install a separate copy.
- A free Apple account's sideloaded app generally expires after 7 days; Sideloadly's refresh daemon can renew it when the PC and device are available.
