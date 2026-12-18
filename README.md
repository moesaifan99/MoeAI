# CutAI iOS 1.5.0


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

`deploy.sh` opens the IPA in Sideloadly and presses **Start** for you using Windows UI Automation. It does not handle Apple ID credentials or 2FA; enter those in Sideloadly if it asks. Enable Sideloadly's automatic refresh option if desired.

## Camera

- **Quality:** the camera picks the exact resolution and frame rate you select (HD 1920×1080 or 4K 3840×2160 at 30/60/120), ranks the formats iOS offers, records HEVC at a high bitrate, and records SDR. After each take the saved file is read back and its real resolution, fps, codec and bitrate are shown on screen and in the review list.
- **Focus:** pure continuous autofocus across the whole frame with smooth autofocus off, so the lens reacts immediately. The app no longer forces extra focus scans on zoom, lens or format changes (those caused visible focus pulses). Only a tap on the screen triggers a scan, then continuous autofocus resumes. iOS switches between lenses by itself for close-ups (**Auto macro**). The format pill shows `macro` when the chosen resolution/frame rate keeps the multi-lens camera, or `no macro` when iOS only offers a single lens for it. Tap the pill for a live readout of the lens, autofocus type and lens position.
- **Motion clarity:** the shutter is capped at 1/(2 x fps) (never slower than 1/60 s). Digital stabilization is off because it warps close, moving subjects; the lens's optical stabilization still works.
- **Zoom:** pinch with two fingers, tap the lens buttons (.5 / 1× / 2 / 5), or swipe on them (or tap the active one) to open the Apple-style zoom dial. The range follows what your iPhone and the selected format support.
- Takes, review, reorder, delete and Submit & Cut work as before.

Device hardware determines which resolution/frame-rate combinations and which lenses are available.

## Important

- The build artifact is an unsigned IPA. Sideloadly signs it for your Apple account when installing.
- Keep the same Apple account and app bundle ID when updating if you want to overwrite the installed app rather than install a separate copy.
- A free Apple account's sideloaded app generally expires after 7 days; Sideloadly's refresh daemon can renew it when the PC and device are available.
