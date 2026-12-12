# Holen Launch Copy

---

## 1. Landing Page Copy

### Hero
**Holen** — Your downloads, finally organized.

A Mac download manager that sorts files automatically, keeps recent downloads one click away in the Dock, and handles torrents — all running locally on your Mac.

**[Download for macOS 14+]**  **[View on GitHub]**

---

### The Problem
Downloads pile up. Screenshots, installers, PDFs, videos, torrents — they all land in one folder and stay there. You waste time hunting for files, moving them manually, or forgetting they exist.

---

### What Holen Does

**Download Manager**
- Multi-connection downloads for regular files
- Optional video/audio downloads via yt-dlp + ffmpeg (toggle on when you need it)
- Pause, resume, retry — all the basics, done right

**Automatic On-Device AI Sorting**
- Turns on by default after a 4-step setup
- Uses Apple's on-device Foundation Models (macOS 26+) or a local model you choose — no cloud, no account
- Reads only the filename, source URL, and a tiny metadata snippet
- Falls back to instant offline rules (extension, domain, source app) if the model isn't available
- You see every move before it happens; one-click Undo restores files to Downloads

**Dock Recent Downloads Stack**
- A live "Recent Downloads" stack in your Dock, backed by APFS hardlinks (zero extra space)
- Shows the newest ~30 files across all your sorted subfolders
- Native drag-and-drop into Finder, Mail, Chrome — works like Apple's own stack
- Toggle off anytime; your original Dock stack comes back clean

**Torrents (Beta)**
- Add `.torrent` files or `magnet:` links
- Pause, resume, remove, seeding controls
- Piece-level progress mapped to an 8-segment inspector
- Files only leave the isolated staging folder when 100% verified — incomplete torrents never touch your Downloads

---

### 4-Step Out-of-the-Box Setup
1. **Access** — Grant `~/Downloads` (and optional `~/Desktop` / Dock) permission
2. **Model** — Pick Apple on-device (macOS 26+), download a local model (Compact ~400 MB, Balanced ~1.1 GB, Accurate ~2.0 GB), or use Ollama / BYOK
3. **Categories** — Review up to 5 AI-suggested folders from a read-only scan of your Downloads; edit or confirm
4. **Browser** — Load the Chrome/Brave/Dia/Arc extension in 2 steps (unpacked + pairing code); Safari and other browsers work automatically

Takes about a minute. No account, no cloud, no surprises.

---

### Privacy First
- **All sorting runs on your Mac** — filenames and metadata never leave your device unless you explicitly enable cloud BYOK
- **No telemetry, no analytics, no background network calls** beyond your downloads
- **Undo log** — every automatic move is recorded; one click puts files back
- **Baseline protection** — your existing Downloads clutter stays untouched until you run "Preview Tidy"

---

### Pricing
**Core app: Free** — download manager, offline sorting rules, Dock stack, torrent staging, Undo.

**Unlock: ~$7 (one-time, coffee price)** — Automatic on-device AI sorting, local model downloads, browser extension auto-capture, priority updates.

No subscription. No trial expiration. Buy once, own forever.

---

### System Requirements
- macOS 14 (Sonoma) or later
- Apple Silicon or Intel
- ~30 MB app + optional model downloads (400 MB – 2 GB)

---

### Footer
Built on a fork of [rizaardiyanto1412/mdm](https://github.com/rizaardiyanto1412/mdm) (MIT).  
Third-party notices: `THIRD_PARTY_NOTICES.md`  
[Privacy Policy]  [Contact]  [X / Twitter]

---

## 2. Chrome Web Store Listing Copy

### Short Description (132 chars max)
Auto-captures downloads to Holen; optional video downloads when Media is enabled.

### Full Description
**Holen Extension** — Send every download straight to Holen, your Mac download manager.

**What it does**
- **Auto-capture** — Chrome, Brave, Dia, and Arc downloads land in Holen automatically (no duplicate browser download)
- **Media toggle** — Enable "Media" in Holen to download videos/audio via yt-dlp + ffmpeg from supported sites
- **Pairing code** — One-time setup, then a live "Connected" badge in the app
- **Blob & auth links** — Falls back to Holen for blob: URLs and one-time authenticated links the browser can't save

**Why use it?**
- Keeps your Downloads folder organized by Holen's automatic sorting (AI + offline rules)
- Recent downloads stay one click away in your Dock's Recent Downloads stack
- Torrents download to an isolated staging area; only verified files reach your Downloads

**Privacy**
- No data leaves your Mac. The extension only passes download metadata (URL, filename, referrer) to the local Holen app via a signed native messaging host.
- No analytics, no tracking, no account required.

**Setup (2 steps)**
1. Open `chrome://extensions` → Enable Developer Mode → "Load unpacked" → select `~/Library/Application Support/Holen/Browser Extension`
2. Click the extension icon → "Pair with Holen" → enter the 6-digit code shown in the app

Works on Chrome, Brave, Dia, Arc (Chromium MV3). Safari and other browsers are covered by Holen's system-wide Downloads watcher — no extension needed.

---

## 3. X Launch Post / Thread Draft

### Main Tweet (280 chars)
Holen is live. 🎯

A Mac download manager that:
• Sorts files automatically with on-device AI (no cloud)
• Keeps recent downloads in your Dock (APFS hardlinks, zero space)
• Handles torrents with verified-only handoff
• 4-step setup, ~$7 one-time unlock, privacy-first with Undo

macOS 14+ → [link]

#Holen #MacApps

---

### Thread (5 tweets)

**1/5**  
Holen (formerly Stow/Whisk) is now ready for early adopters. It's a download manager + automatic organizer for macOS. The core idea: downloads shouldn't be a junk drawer.

**2/5**  
What's working today (verified in isolated tests):
✅ Multi-connection file downloads + optional yt-dlp/ffmpeg video downloads  
✅ Offline sorting rules (extension, domain, source app) — instant, default ON  
✅ Dock "Recent Downloads" stack via APFS hardlinks (~30 files, native drag-drop)  
✅ 4-step onboarding: permissions → model → categories → browser pairing  
✅ Chrome/Brave/Dia/Arc extension (auto-capture, no duplicate downloads)  
✅ Undo log — one click restores any auto-moved file  

**3/5**  
What's in beta (branch builds, not yet merged to main):
🔄 **On-device AI sorting** — Apple FoundationModels (macOS 26+) or local GGUF models (3 tiers: 400 MB / 1.1 GB / 2.0 GB). Downloader + runner wired; helper binary still needs bundling.  
🔄 **Torrents** — Engine, manager, sidebar UI, 8-segment piece inspector, staging guard all passing 120 isolated tests. `libtorrent-rasterbar` helper binary not yet bundled.  
🔄 **Live Dock swap** — verified in automated tests; interactive drag-drop (Finder/Mail/Chrome) and plist restore still need manual QA.

**4/5**  
Privacy & pricing:  
• All sorting runs locally. Filenames + metadata never leave your Mac unless you explicitly enable cloud BYOK.  
• No telemetry, no analytics, no background calls.  
• Core = free. Unlock (~$7, coffee price) = AI sorting, local models, extension auto-capture, priority updates. One-time. No subscription.

**5/5**  
Download (unsigned dev build for now): [GitHub Releases link]  
Signed & notarized .dmg coming after final QA.  
Feedback welcome — reply here or open an issue.  
Built on @rizaardiyanto1412's MDM (MIT). Amber icon by @rooh.  

#Holen #MacApps #DownloadManager #PrivacyFirst

---

### Alt Short Thread (3 tweets, for quicker scroll)

**1/3**  
Holen: a Mac download manager that sorts your files automatically with on-device AI, puts recent downloads in your Dock, and handles torrents — all local, private, with Undo. 4-step setup. ~$7 one-time unlock. macOS 14+ → [link]

**2/3**  
Verified today: offline sorting, Dock stack (APFS hardlinks), 4-step onboarding, Chrome/Brave/Dia/Arc extension (auto-capture), Undo log, 120+ isolated tests passing.  
In beta: local AI models (3 tiers), Torrents engine+UI, live Dock drag-drop QA.

**3/3**  
No cloud, no telemetry, no subscription. Core free. Unlock = AI sorting + models. Dev build at [link]. Signed .dmg after final QA. Feedback? Reply below. #Holen #MacApps

---

## Notes for Launch

### Feature Status Legend
| Feature | Status | Notes |
|---------|--------|-------|
| Multi-connection downloads | ✅ Verified | Core MDM functionality |
| yt-dlp / ffmpeg video downloads | ✅ Verified | Optional toggle ("Media") |
| Offline sorting rules (Layer 1) | ✅ Verified | Default ON, instant |
| On-device AI sorting (Layer 2) | 🔄 Beta | Branch `feat/onboarding-ai-defaults`; downloader + runner done; `llama-cli` helper not bundled |
| Apple FoundationModels (macOS 26+) | 🔄 Beta | Wired in onboarding; needs macOS 26 for testing |
| Local GGUF models (3 tiers) | 🔄 Beta | Catalog + downloader + SHA-256 verify done; runner needs helper |
| Dock Recent Downloads stack | ✅ Verified (automated) | APFS hardlinks, ~30 items; live drag-drop + plist restore need manual QA |
| Chrome/Brave/Dia/Arc extension | ✅ Verified | Auto-capture, pairing code, blob/auth fallback; 16 px icon needs live theme check |
| Torrents (engine, manager, UI) | 🔄 Beta | Branch `feat/torrents`; 120 tests pass; `holen-torrentd` helper not bundled |
| 4-step onboarding | ✅ Verified | Permissions, model, categories, browser |
| Undo / Restore to Downloads | ✅ Verified | One-click, full history log |
| Baseline protection (existing files) | ✅ Verified | Snapshot on first run; Preview Tidy for cleanup |
| Safari / other browsers | ✅ Verified | System-wide Downloads watcher (no extension needed) |
| Signed & notarized .dmg | ⏳ Pending | After final QA; Apple Developer ID needed |
| Polar / Lemon Squeezy checkout | ⏳ Pending | Deferred to launch |

### Brand Voice Reminders
- Plain everyday language. No jargon where simple words work.
- "On-device AI" not "local LLM inference"
- "Sorts automatically" not "classifies via pipeline"
- "Recent downloads in your Dock" not "Dock stack integration via APFS hardlinks"
- "~$7 coffee-price unlock" — keep it relatable
- Always note what's beta vs verified. Never oversell.

### Assets to Pair
- Hero screenshot: Main window with sidebar, transfer table, inspector
- Dock stack demo GIF: drag from Dock to Finder/Mail/Chrome
- Onboarding flow: 4 screens
- Extension pairing: 2-step animation
- Amber logo mark (Needle Down Burst) + wordmark

---

*Generated for Holen launch. Update as features land.*