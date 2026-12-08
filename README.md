# TechShorts Studio (M2 iPad Air — Native 60fps)

A native Swift / Swift Playgrounds app for **M2 iPad Air** designed for filming daily **YouTube Shorts (< 3:00)** with 5 tech news topics, no physical green screen, external mic monitoring, a 2nd-device wireless phone remote, saved Intro Clip stitching, and editable burned-in captions.

## Features
- **True `1080×1920` @ 60fps Native Pipeline:** Uses `AVFoundation`, `Metal`, `CoreImage`, and `AVAssetWriter`.
- **Hardware Green Screen (No Backdrop Needed):** Uses Apple's `Vision` (`VNGeneratePersonSegmentationRequest`) on the M2 Neural Engine.
- **Two Switchable Layouts:**
  - **Floating Cutout:** Segmented face/shoulders overlaid at bottom-left, center, or right over blurred/fit media.
  - **60/40 Split:** Top 60% shows your tech news image or looping B-roll video; bottom 40% keeps your face cleanly framed over a studio backdrop.
- **Intro + 5 Topics Under 3:00:** Saves your Intro Clip once and includes its length in the live `02:45` target timer (amber at `02:30`, red at `02:50`).
- **2nd-Device Phone Remote:** Tap **Phone Remote** to display a QR code. Scan with any phone on the same Wi-Fi to get a wireless **NEXT TOPIC →**, **Layout**, and **REC/STOP** controller.
- **iPad Keyboard & Clicker Support:** `Space`, `Right Arrow`, or `Page Down` advances topics; `Left Arrow` goes back; `R` starts/stops recording; `L` toggles layout.
- **On-Device Captions Review:** Uses Apple `Speech` after recording so you can fix tech jargon (`M4`, `NVIDIA`, `CUDA`) before burning captions into the Shorts-safe lower-middle zone.

---

## Setup: Windows → GitHub → M2 iPad Air (Zero Mac Needed)

### 1. Push this folder to its own GitHub repository
From inside `tech-shorts-studio`:
```powershell
git init
git add .
git commit -m "Initial TechShorts Studio 60fps iPad app"
git branch -M main
git remote add origin https://github.com/<YOUR_USERNAME>/tech-shorts-studio.git
git push -u origin main
```

Once pushed, the included **GitHub Actions (`macos-latest`)** workflow (`.github/workflows/build.yml`) will automatically compile-check `TechShortsStudio.swiftpm` on Apple's cloud Mac runners and show a green check mark under your repo's **Actions** tab.

### 2. Open on your M2 iPad Air in Swift Playgrounds
1. Install Apple's free **Swift Playgrounds** app from the iPad App Store.
2. Get `TechShortsStudio.swiftpm` onto your iPad using either:
   - **Working Copy** (iPad Git client) to clone/pull your GitHub repo and open `TechShortsStudio.swiftpm` in Swift Playgrounds, **or**
   - Download the repo ZIP from GitHub in Safari, extract in the **Files** app, and tap `TechShortsStudio.swiftpm`.
3. Tap **Run** (Play button) in Swift Playgrounds and grant Camera, Microphone, Speech Recognition, Photos, and Local Network permissions when prompted.

---

## Daily Recording Workflow
1. Place your M2 iPad Air in **landscape** with your external mic and keyboard connected.
2. *(One time)* Load your **00. Intro Clip** from Photos or Files.
3. Load your 5 daily images/videos and optional teleprompter cues into **Topics 01–05**.
4. Verify your external mic name and green level meter in the top bar.
5. *(Optional)* Tap **Phone Remote** and scan the QR code with your phone.
6. Hit **START RECORDING**, talk through your 5 stories while advancing with your phone, `Space`, or `NEXT TOPIC →`, and hit **STOP & REVIEW** under `02:45`.
7. Fix any caption typos, tap **Render Final 60fps Short**, and tap **Save to Photos**.
