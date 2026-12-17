# CutAI iOS 1.2.0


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

- **Quality:** the camera picks the exact resolution and frame rate you select (HD 1920×1080 or 4K 3840×2160 at 30/60/120), ranks the formats iOS offers, records HEVC at a high bitrate, and records SDR. After each take the saved file is read back and its real resolution, fps, codec and bitrate are shown on screen and in the review list.
- **Focus:** continuous autofocus is on by default across the whole frame, including close range. Tap to focus keeps continuous autofocus at the tapped point and returns to full-frame autofocus when the scene changes. On iPhones with an ultra-wide lens the app uses the multi-lens camera so iOS can switch lenses for close-up focus (shown as **Auto macro**).
- **Zoom:** pinch with two fingers, tap the lens buttons (.5 / 1× / 2 / 5), or swipe on them (or tap the active one) to open the Apple-style zoom dial. The range follows what your iPhone and the selected format support.
- Takes, review, reorder, delete and Submit & Cut work as before.

Device hardware determines which resolution/frame-rate combinations and which lenses are available.

## Important

- The build artifact is an unsigned IPA. Sideloadly signs it for your Apple account when installing.
- Keep the same Apple account and app bundle ID when updating if you want to overwrite the installed app rather than install a separate copy.
- A free Apple account's sideloaded app generally expires after 7 days; Sideloadly's refresh daemon can renew it when the PC and device are available.
