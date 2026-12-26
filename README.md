# MoeAI iOS 1.9.6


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
3. The script extracts the ZIP, replaces the iOS project files while preserving `.git`, `deploy.sh` and `dist/`, deletes the processed ZIP, commits and pushes changes, waits for the GitHub Actions build, and downloads the `MoeAI-ipa` artifact into `dist/` as `MoeAIV<version>.ipa`. (The workflow also publishes the same IPA as `CutAI-ipa`, so an older `deploy.sh` keeps working and just names the file `CutAIV<version>.ipa`.)

## Installing on iPhone

The GitHub Actions IPA is intentionally unsigned (`CODE_SIGNING_ALLOWED=NO`). Open the newest `dist/MoeAIV<version>.ipa` in Sideloadly, select the connected iPhone, and sideload it using the same Apple account and bundle ID used for the existing installation. The home-screen name is **MoeAI** and the icon is the smirk emoji; the bundle ID is deliberately still `com.cutai.CutAI` so the update replaces the installed app and keeps its saved server and takes. Sideloadly performs the signing and installation step.

`deploy.sh` opens the IPA in Sideloadly and presses **Start** for you using Windows UI Automation. It does not handle Apple ID credentials or 2FA; enter those in Sideloadly if it asks. Enable Sideloadly's automatic refresh option if desired.

## Camera

- **Quality:** the camera picks the exact resolution and frame rate you select (HD 1920×1080 or 4K 3840×2160 at 30/60/120), ranks the formats iOS offers, records HEVC at a high bitrate, and records SDR. After each take the saved file is read back and its real resolution, fps, codec and bitrate are shown on screen and in the review list.
- **Focus (automatic):** continuous autofocus across the whole frame, and every time the camera is reconfigured (HD / 4K, 30 / 60 / 120, flip, lens change, coming back from review) it does one fresh autofocus so each spec comes up sharp without touching anything. A watchdog restarts autofocus if it hunts for more than 1.5 s. A refocus never happens while recording. **Smooth focus** is off by default; the switch is under the format-pill readout. Tap-to-focus works silently (no square on screen).
- **Lens (automatic macro):** since 1.7.5 the camera switches lenses by itself like Apple's Camera app: a close subject moves to the ultra-wide lens (macro, a yellow "Macro" badge appears) and back again. The .5 / 1× / 2 / 5 buttons and pinch still work. After an automatic lens change it refocuses once (not while recording). The format pill shows `auto macro` when the ultra-wide lens is available at the chosen resolution / fps. Tap the pill for a live readout of lens, autofocus type, lens position, ISO and shutter speed.
- **Flip camera:** the round button next to the lens buttons switches between the back and front camera (hidden while recording). Resolution and fps are kept when the other camera supports them. The front preview is mirrored, the saved take is not. The torch button dims on the front camera.
- **Flash and focus when you move close and back (1.8.0):** the flash used to stay at 100%. Close up it blew the highlights out, then when you pulled back the exposure dipped and the colors swung warm. Now:
  - **Flash power follows distance.** Dim up close, full power far away. It dims at once when you come close and brightens slowly when you move away, so a focus search can't make the light pulse. Exposure is also held about 1/3 stop lower while the flash is on, so skin doesn't clip to white.
  - **Steady color (flash)** (switch under the format-pill readout, on by default). While the flash is on, white balance no longer re-converges in the middle of your move. The app remembers the room's white balance from just before the flash came on and slides between it and the flash's own white balance as the distance changes. Turn the flash off and on again to re-measure the room if you walk into different lighting.
  - **Lens hand-over is noticed within 50 ms** (it was up to 250 ms). During a take it only re-aims the continuous autofocus on the new lens (no one-shot scan, which would pulse in the video). Outside a take it still does one fresh focus.
- **Focus after changing spec (1.7.8):** after HD / 4K / 30 / 60 / 120 changes, the focus settings are written again once the new format is committed (writing them in the same step as the format switch let the sensor restart drop them, so the lens stayed parked near and far subjects were blurry). The refocus now waits for the sensor to stream again, waits for the scan to really start, and runs a second time about 3.5 s later. The green "Saved · ..." line describes the last recorded take, not a setting; it is now cleared as soon as you change resolution or fps. The flip-camera button is pinned to the screen edge again instead of sitting on the lens buttons.
- **Confirm your takes (1.7.7):** the two buttons now follow the two buttons of the CutAI web app's "Confirm your takes", and both tie every take under one parent video on the server (the app creates the parent with `/api/take-group`, attaches each take to it with `/attach` as it arrives, and `/api/combine` then joins them in the order shown):
  - **Submit takes · Auto-Cut + Export** = the web app's **Submit & Cut**. The takes are uploaded, stitched take 1, take 2, take 3, ... under the parent video, then Auto-Cut and export run on the server. The camera closes and the app does not wait for the server.
  - **Submit takes · Stitch & Save to Phone** = the web app's **Stitch & save to phone**. The takes are uploaded and stitched under the parent video with **no** Auto-Cut and no export, then the joined video is downloaded and saved to **Photos** (the first time iOS asks for permission to add to Photos). The joined video also stays in CutAI under its parent video, ready for Auto-Cut later. With only one take this button reads **Save take to Phone**: like the web app it saves that take to Photos without sending it, and the take stays in your takes.
  - The former "Auto-Cut only" (no export) button is gone; it had no counterpart in the web app.
- **Submit (1.7.6):** "Submit takes" moves the takes into an `Uploading` folder, closes the camera and sends them in the background. Each take goes up in 2 MB pieces (several at a time) using the same `/api/upload/init`, `/chunk`, `/complete` protocol as the CutAI web app, so no single request comes near Cloudflare's 100 MB limit (1.7.5 sent a whole take in one request: `Server error 413`). With several takes the app then starts `/api/combine` as a server job; the app does not wait for it (except for Stitch & Save, which waits for the join so it can bring the video back). A bar on the home screen shows progress, and the same progress shows on the camera screen while you record. If the connection drops the upload retries and resumes the pieces that already arrived; if the app is closed it carries on at the next start; if it stops, **Retry** continues and **Delete takes** discards (when only the save to Photos is left it reads **Skip saving**). The takes are deleted from the iPhone only after the server has them. Batches queue (1.9.6): if you submit the next product while an earlier batch is still sending, it waits its turn and the screen says how many are waiting. iOS may pause an app that is not on screen: keep MoeAI open until the bar says it is done.
- **Review:** the camera stops while you review takes and restarts when you return. Each take plays in its own full-screen player that is created once, so playback no longer restarts or flashes. Pull the video down to close it, as in the Photos app (Done still works).
- **Motion clarity:** the maximum exposure is capped at 1/(3 x fps) (no slower than 1/120 s at 30 fps), subject to the sensor format's limits. Digital stabilization is off because it warps close, moving subjects; the lens's optical stabilization still works.
- **Buttons:** every button, including unselected HD / 4K / 30 / 60 / 120 pills and the lens buttons, is tappable over its whole shape. Before 1.6.0 only the text of an unselected pill counted, so many taps fell through to the camera and showed the yellow focus box. Repeating a tap on the option that is already selected does nothing, and quick changes are merged into one camera reconfiguration.
- **Zoom:** pinch with two fingers, tap the lens buttons (.5 / 1× / 2 / 5), or swipe on them (or tap the active one) to open the Apple-style zoom dial. The range follows what your iPhone and the selected format support.
- Takes, review, reorder and delete work as before.

Device hardware determines which resolution/frame-rate combinations and which lenses are available.

## Important

- The build artifact is an unsigned IPA. Sideloadly signs it for your Apple account when installing.
- Keep the same Apple account and app bundle ID when updating if you want to overwrite the installed app rather than install a separate copy.
- A free Apple account's sideloaded app generally expires after 7 days; Sideloadly's refresh daemon can renew it when the PC and device are available.


## 1.8.5
- Hardened flash activation against unavailable torch states during camera/lens transitions. The UI now reflects the actual torch result, and flash turns off when switching to the front camera.
- Shortened the maximum exposure time to reduce motion blur during fast camera push-ins and pull-backs, while respecting each camera format's supported exposure range.


## 1.9.0
- Removed the Steady Color (flash) control and its custom white-balance gain calculations/locking. The camera now keeps continuous automatic white balance while the torch is active.
- Replaced distance-reactive flash pulsing with a fixed, moderate torch level to avoid repeated hardware changes while focusing or changing lenses.
- Hardened flash state handling and ensure the torch is switched off when preview is paused or the camera is stopped.
- Kept continuous autofocus/exposure tracking and short maximum exposure targets to reduce motion blur during fast camera movement.


## 1.9.1
- Replaced level-based torch activation with AVFoundation's hardware-managed `.on` mode.
- Removed manual torch intensity and exposure-bias writes from flash activation.
- Serialized flash state changes on the camera queue and guarded against inactive sessions, front cameras, and unavailable torch hardware.
- Turns the previous device's torch off before swapping camera inputs.


## 1.9.2
- Record button: the whole circle is now the tap target (before, only the red shape counted, so a normal touch missed and you had to press hard). It shrinks slightly while pressed and morphs between circle and square with a spring, like the native camera.
- Script photo: a camera emoji button sits directly under the X, to the left of HD. It offers **Take Photo** or **Choose from Library**, and the picture stays on screen as the placeholder for your script while you record. It is removed only when you submit the takes (**Submit takes** buttons); **Save take to Phone** does not remove it.


## 1.9.3
- Script photo button (📷): the first tap asks to take or choose a photo. Once a script exists, each tap closes or opens the teleprompter.
- The teleprompter has a **Redo** button at the top left (hidden while recording) to pick a new photo.
- Drag the grip at the bottom to move the teleprompter. Use **−** and **+** at the top right to make it smaller or bigger. Its position and size are remembered.
- The words in the photo are read on the phone (Apple Vision, no upload) and shown in the teleprompter instead of the photo. If no words are found, the photo is shown. Printed text reads well; handwriting is less reliable.
- The teleprompter stays while you record and is removed only when you submit the takes.


## 1.9.4
- A **Lines / Image** button sits to the right of Redo. The teleprompter starts on the photo. **Lines** shows the words read from it, and the button then reads **Image** to switch back. It is greyed out until words are found.
- The smallest teleprompter width is now 60% of the screen so the top-left and top-right buttons never overlap.


## 1.9.5
- Fixed the layout moved by 1.9.3: the top controls (X and flash) sit where they were, and the teleprompter no longer changes the layout.
- The camera emoji (📷) moved to the left of the resolution line (for example 3840 × 2160), and is hidden while recording.
- The Takes button, record button and Review sit higher, clear of the bottom edge.

## 1.9.6
- You can submit the next product while the previous one is still uploading. The new batch waits its turn in a queue, and the home screen says how many are waiting. Before, the camera refused the submit until the earlier batch had finished.
- The upload progress shows on the camera screen too, so you can see the earlier takes going up while you record.
- Pull the video down to close a take's player, as in the Photos app. The review list shows through while you pull, and letting go past the middle (or flicking down) closes it.
- The screen no longer goes to sleep when an upload finishes while the camera screen is still open.
- A take that has the same file name as one still waiting in a batch is saved under a new name, so nothing already queued is replaced.
- Uploads still run while MoeAI is on screen, including while you record. iOS stops an app that is in the background, so keep MoeAI open until the bar says it is done.
