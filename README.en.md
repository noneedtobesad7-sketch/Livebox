# Livebox

[简体中文](README.md) · English

<img src="./screenshots/livebox_icon.png" width="120" alt="Livebox">

**Manage sideloaded apps inside LiveContainer: download, update and back up.**

Livebox is a continuation of [Lolendor/LBox](https://github.com/Lolendor/LBox) (MIT, discontinued), rebuilt around one job: running as a guest inside LiveContainer while managing GitHub repositories, store sources, update checks, ipa downloads, backups and snapshots — all following the way LiveContainer actually installs apps.

> This repository ships **unsigned IPAs** only. Sign them yourself (Sideloadly / AltStore / SideStore, etc.).

---

## Contents

- [Why](#why)
- [Features](#features)
- [Requirements](#requirements)
- [Install and first setup](#install-and-first-setup)
- [Multitask and file-level install](#multitask-and-file-level-install)
- [The full install/update flow](#the-full-installupdate-flow)
- [Folder layout](#folder-layout)
- [Screenshots](#screenshots)
- [FAQ](#faq)
- [Version history](#version-history)
- [Building it yourself](#building-it-yourself)
- [License and credits](#license-and-credits)

---

## Why

LiveContainer can run re-signed apps on a non-jailbroken device, but it only handles *running* them. Finding updates, downloading them, keeping the old build and putting it back is somebody else's job.

Livebox covers that part:

- Browse AltStore / SideStore / any AltStore-compatible source and download ipa files
- Search GitHub repositories directly from the "Repos" tab, browse releases and download ipa files; bind a repository to an installed app later when you want update checks
- Downloads, "latest" copies, backups and snapshots are managed separately; keep a copy of the old build and its data before updating
- Installation: hand the ipa to LiveContainer's installer when multitask is on, or enable the experimental **file-level install/update** when multitask is off to replace the `.app` directly while keeping its data container

Livebox itself is a guest running inside LiveContainer, so the UI and the install hand-off are designed around that.

## Features

**Repos (GitHub repositories)**

- Search GitHub repositories (app name / repo name / author); 10 results per page, "Load more" keeps going; the buttons on the right are Clear (red X) and Search (magnifying glass)
- **Tags**: Emulator / Music / Video / Tools / Games / Sideload — tap to search that topic, tap again for all
- **Only ipa**: keep only repos whose releases contain a `.ipa` asset (checks each repo's releases; a token is recommended)
- Sort: best match / Star / recently updated
- Repository detail: About (with a **Translate** button using on-device translation, iOS 18+), README preview images, releases and assets — up to 3 assets per release with inner scrolling; "Only ipa" decides whether only `.ipa` assets are listed
- ipa asset button: progress ring while downloading; **Install** once downloaded; **Installed / Update / Download** based on the installed version
- Top-right **Add / Remove** puts a repository in "My repos"
- "My repos" rows: swipe right to Bind / Unbind, swipe left to Add / Remove tags, long press to Remove repo; bound repos show "Bound"
- Tags = the 6 fixed tags (matched against repo topics) + your own tags; they filter "My repos" only and do not affect search
- Downloads and installs from Repos/Store do **not** automatically write a binding or "My repos" entry; binding is always a manual action
- **Trending**: when no app list is shown (empty search / empty My repos) a recommendation carousel is shown: one card at a time, swipe left/right to switch, 10 dots below; the card is vertical: app icon (README first image preferred, falling back to the author's avatar), name, author and repo name with "Author:" / "Repo:" prefixes, description, a Translate button at the top right that only translates the description; below that Star / fork / open-issue counts / topics / language / updated date, and at the bottom two same-colour buttons Add repo / Ignore repo; tapping the card opens the repo detail; Add adds it to My repos and Ignore stops recommending it — both permanently remove the repo from the current and all later rounds (ignored repos can be unignored in Settings › Repos › Ignored repositories); switching to another tab and back does not reset the round
- After the 10th recommendation is a "That's the end of this round" stats card (repos viewed / added / ignored): the three numbers are **all-time across both algorithms**, counted only from trending recommendations; Done keeps the repos you did not add and tops up to 10 with new ones; Continue loads a fresh batch of 10; rounds top up to 10 by paging further when needed
- Switch the algorithm with the two capsule buttons GitHub Trending / For You at the top of the Repos tab (synced with Settings › Repos): **GitHub Trending** — Today / This week / This month + programming language (renamed from "All languages") + spoken language (Chinese, English, Japanese, ...), parsed from GitHub's Trending page and cached per day; with "Only ipa" it searches ipa-related repos and keeps only those with an `.ipa` asset in their releases (spoken filter not applied); later batches come from GitHub search pagination; **For You** — uses topics/languages of My repos and added repos as positive signals and of ignored repos as negative signals, falling back to GitHub Trending when there are no signals
- Top-right **Add** sheet defaults to "My repos" and also offers My sources / My bindings / My external links; the four tabs are rounded segmented buttons (the selected tab widens to show its full title). My repos: one repo link or `owner/repo` per line; My sources: one source URL per line; My bindings: binding JSON; My external links: name + URL
- Settings › Manage sources can hide repos/links (show switch), enable/disable source files (source switch) and show/hide bound apps (binding switch); the "My repos" list hides hidden repos

**Store**

- Top: **All** (fixed) + one button per source (horizontal scroll); tap once to show that source, tap again for All
- Search; sort by name / name (Z-A) / version / release date
- Rows: tap to open the detail page (no swipe actions); bound rows show "Bound" as information. **The Store does not bind** — it is just a fallback ipa source: every source app can be downloaded; when a store version is newer than the installed one the detail button says "Update", otherwise "Latest" (compared by version, so the stable and pre-release entries of the same bundle ID are judged separately)
- Version history in the detail page shows every version 
- Same app from different sources is listed separately (bundle ID + name + source + description)
- Detail button follows state: **Get → Update → Latest / Install**; the description has a Translate button

**My Apps**

- Two tabs only: **Bound / Unbound**. Bound means a confirmed GitHub binding; sources and external links no longer decide the category
- Bound rows: swipe right to **Unbind** (works for uninstalled bound apps and repo "bind as new app" pending entries too); bound apps that are not installed are listed too (grey icon + "Not installed", Download → Install)
- The switch in Settings › Manage sources › My bindings hides a bound app: it disappears from "Bound" (and does not move to "Unbound"), the binding is kept, update checks are paused, and it can be shown again from Manage sources; uninstalled repo pending bindings are listed there too with a "Not installed" badge and the same green switch
- Row button: **Download → Install → Latest** with progress; bulk Update All / Install All
- "Refresh sources" only refreshes sources containing these apps; "Check updates" only checks installed apps and pulls GitHub Releases
- Long press an app: search by name / bundle ID in the Repos tab (jumps there and fills the search field); bind an update source manually; re-confirm the update source; roll back to the old ipa / full snapshot; share `LCAppInfo.plist`; file-level install/update (when the switch is on and multitask is off); delete the app

**Download manager**

- **Saved links**: bookmark web pages (with site icons); open them in the in-app browser — downloads on the page hand off to Livebox's own downloader using the page's cookies, so closing the page does not cancel them (progress / completion shown at the bottom); long press a row to delete
- Download history: newest 3 rows, retry for failures, deleted files are marked
- Four segments: **Downloads / Latest / Backups / Snapshots**
- "Import local IPA": keep both or replace on name clashes
- Each segment shows location, item count and recursive size

**Backups**

| Capability | Folder | Copies |
|---|---|---|
| Keep newest downloaded ipa | `ipa_backups/latest/` | newest N versions per app |
| Back up current ipa before updating | `ipa_backups/current/` | N old installers per app |
| Full snapshot before updating | `ipa_fullsnapshots/` | N snapshots per app (`.app` + data container) |

- Oldest copies are removed first; ipa backups and snapshots are pruned separately
- Rollback entries in the long-press sheet: roll back to an old ipa (via LC install) or to a full snapshot (file-level restore with rollback on failure)

**Settings**

- **GitHub Token**: save / verify / delete; no automatic check on entering Settings, verify manually
- **Repos**: recommendation algorithm (GitHub Trending / For You), translation status (with the reason when disabled), ignored repositories (submenu: view the ignored list and unignore)
- **Interest profile**: View profile / Reset profile (placeholder buttons for now)
- **IPA Sources**: manage sources (My repos / My sources / My bindings / My external links; every row has a green switch meaning show/hide, enable/disable source, show/hide bound app respectively), source sort, automatic refresh
- **App**: backup and snapshot settings
- **Livebox status**: multitask status; **Experimental file-level install & update** switch (cannot be enabled while multitask is on)
- **Cache**: shows the current cache size and clears it (icons, translations, web/URL requests, source-scan/release results, trending cache, WebView cache, temp folders; downloads, backups and logs are untouched)
- **Data restore**: export / import my repos, sources, bindings and external links (JSON; my repos / my sources / my external links also accept one repo link or URL per line; legacy external-link JSON is accepted; exports include hidden/ignored states and pending bindings)
- **Logs**: toggle, size, view, export, clear
- **About**: check for self-updates (checked automatically on launch; a new build can be queued as a download task), reset default sources, one-tap reset (clears sources, repos, bindings, token, folders and settings; keeps downloaded ipas, backups and snapshots)

**Other**

- Bilingual UI (follow system / 简体中文 / English), dark mode
- **On-device translation** for Store / Repos descriptions (Apple Translation framework, target follows the app language, results cached; requires iOS 18+)
- Logs: installs, polling, archiving, GitHub calls and rate limits, source fetch failures, icon sources, translation failures, cache clears, trending fetches, self-update checks
- Tapping the current bottom tab again: scrolls to the top / clears filters / returns to the main grid (Repos: top first, then clears "My repos" selection and tags, then the search bar); settings subpages (Manage sources / Recent logs / Licenses) scroll to their own top first, then return to Settings at that section's header, then to the top of Settings
- Settings › Open-source licenses: Livebox (based on LBox, MIT), ZIPFoundation (MIT), LiveContainer

## Requirements

| Item | Requirement |
|---|---|
| OS | iOS / iPadOS **17.6+**, arm64 (on-device translation needs **iOS 18+**) |
| LiveContainer | **3.5.0+** (multitask was introduced in 3.5.0) |
| LC install option | **Keep App Extensions** (keeps the `LiveProcess` extension) |
| Classic mode | must stay **off** (it disables multitask entirely) |
| Signing | sign it yourself; artifacts here are **unsigned** |

## Install and first setup

1. Sign `Livebox-x.y.z-unsigned.ipa` with Sideloadly / AltStore / SideStore and install it (inside LiveContainer is recommended).
2. Open Livebox; the first launch asks to finish setup — tap "Open Settings".
3. Settings › Folders:
   - **LiveContainer folder**: LC's data folder (Livebox hands ipas to it for installation)
   - **Storage root**: a folder you can find
4. Four paths are shown once picked: downloads, latest, backups, snapshots.
5. Check the built-in sources or add your own in Settings › IPA Sources; search and bind GitHub repos from the Repos tab, or bind from My Apps.

## Multitask and file-level install

**Multitask (default, recommended)**: in single-task mode the LC process itself becomes the guest (Livebox), so the host UI is gone and `livecontainer://install` is intercepted by LC's guest hook — the install does nothing or asks you to restart. In multitask mode the guest runs in the `LiveProcess` extension while the host stays alive, so the install request is received and LC shows its dialog. Configure it once (either):

- LiveContainer → Livebox app settings → Multitask → **Yes** (Livebox only)
- or LC **Settings › Multitask** → **Auto Launch in Multitask Mode** (global)

**File-level install & update (experimental)**: Settings › Livebox status → turn on "Experimental file-level install & update" (only available while multitask is **off**). Installs/updates then put the new `.app` directly into LC's `Applications/`:

- Update: copies `LCContainers` / `LCDataUUID` from the old `.app`'s `LCAppInfo.plist` into the new `.app` first, then replaces the folder under the same name — the data container is kept
- New install: no old `.app`; the bundle is placed in `Applications/` and LC creates the container on first launch
- If the old `.app` has no `LCAppInfo.plist`, the update is cancelled with a prompt (avoids creating an empty container)
- The switch is disabled while multitask is on; with the switch off and multitask off you still get the multitask prompt
- Quit the app being updated first, and take a full snapshot first

## The full install/update flow

Multitask (LiveContainer) flow:

```
Store / Apps / Repos "Download" → ipa lands in ipa_downloads, button becomes "Install"
"Install"                       → validate ipa → archive to ipa_backups/latest
                                → back up current build to ipa_backups/current (optional)
                                → full snapshot to ipa_fullsnapshots (optional)
                                → copy to LC hand-off folder
                                → open livecontainer://install?url=…
LC shows "Replace / Install as new" → choose Replace to keep data
LC patches and installs          → back to Livebox
Polling sees the version change  → lists refresh, button settles on "Latest"
```

File-level flow (switch on, multitask off):

```
pick ipa → validate → archive → back up current ipa (optional)
         → unzip → read old LCAppInfo.plist (LCContainers / LCDataUUID)
         → write into new .app → replace under the same folder name (rollback on failure)
         → refresh app list
```

Notes:

- Downloaded files are never deleted; LC only deletes the hand-off copy
- Hand-off copies are cleaned on return to foreground and leftovers older than 10 minutes are cleaned at launch
- The "Replace / Install as new" dialog belongs to LC and **must be tapped by you**
- Batch updates run serially; if no version change is seen within 120 seconds it pauses and asks "next / stop"

## Folder layout

```
<your storage root>
├── ipa_downloads/            downloaded and imported ipas (install source, never auto-deleted)
├── ipa_backups/
│   ├── latest/               "keep newest downloaded ipa"
│   └── current/              "back up current ipa before updating"
└── ipa_fullsnapshots/        "full snapshot before updating" (<App>_<version>_<uuid>/)
```

- All three file areas are managed from the Download tab
- Snapshots are folders, not ipas; size accounting is recursive

## Screenshots

| Store | Apps |
|---|---|
| ![Store](./screenshots/store.png) | ![Apps](./screenshots/apps.png) |

| Downloads | Settings |
|---|---|
| ![Downloads](./screenshots/downloads.png) | ![Settings](./screenshots/settings.png) |

> Screenshots may lag behind the current version.

## FAQ

**Tapping Install does nothing?**
Multitask is off and the experimental file-level switch is off too. Configure multitask as above, or enable file-level install while multitask is off.

**The button still says "Install" after installing?**
With LC install, Livebox polls the installed version every 2 seconds for up to 120 seconds, but it only changes once you tap "Replace" in LC. File-level installs refresh the list immediately. Rolling tags (e.g. `nightly`) also require the release date to be newer than the install date.

**"No permission to access ipa_downloads"?**
The storage root's permission is stale (common after reinstalling). Pick the root again in Settings › Folders.

**GitHub check / binding fails?**
Usually rate limits: without a token, 60 requests/hour, and each bound repo costs one request; the Repos search API is about 10 requests/minute without a token, and "Only ipa" checks each repo's releases. Add a read-only token (Public repositories + Contents: Read-only) in Settings › GitHub Token to raise it to 5000 requests/hour, or reduce automatic refresh.

**Downloaded ipa files disappeared?**
They do not. Since 2.0.7 downloads are only written to disk — never deleted, never auto-installed. Only the LC hand-off copy is removed.

**Why are "Sources" and "External" gone from My Apps?**
Only "Bound / Unbound" remain. A confirmed GitHub binding wins; sources and external links no longer decide the category. The old "My external links" is now the saved links list under Downloads, also visible in Settings › Manage sources › My external links.

**What does "Bind" on Repos do?**
It links an app to a GitHub repository so updates can be checked in My Apps › Bound. Swipe right on a repo to bind; a not-installed app is first shown as Not installed (grey icon) and the real bundle ID is attached once its ipa is downloaded and installed. The Store does not bind.

**Why is there no Translate button?**
On-device translation needs iOS 18 or newer; on iOS 17.x the description is shown as-is. The first translation asks to download the language pack.

**File-level update failed?**
If the old `.app` has no `LCAppInfo.plist` the update is cancelled (to avoid an empty container); also quit the app being updated first. Roll back to the old build or a full snapshot from Apps or Repos.

**What does "Only .ipa" mean?**
It keeps repositories whose releases contain a `.ipa` asset; it does not require the repo to contain only ipa files and does not change the search terms (still app name / repo name / author, then each release is checked for an ipa asset). With "Only ipa" on, trending switches to searching ipa-related repos and checks each release for an `.ipa` asset.

**How to debug?**
Settings › Logs › Export log and send `app.log` (home path is replaced with `~`, tokens are masked).

## Version history

| Version | Highlights |
|---|---|
| 1.0 – 2.0 | Branding, bilingual UI, dark mode, GitHub bindings |
| 2.0.5 | Product renamed to `Livebox.app` / `Livebox.ipa` |
| 2.0.7 | Stop auto-extracting; downloads are no longer deleted |
| 2.0.9 | Multitask detection and gates, install polling, three-state bulk, logs, new icon |
| 2.0.11 | Update-check frequency, pre-release archive channel, package-name archiving, error logs |
| 2.1.0 – 2.1.9 | Backup redesign (latest/current/snapshot), settings rework, download segments, multitask install restored |
| 2.2.0 – 2.2.1 | Storage access fallback, open-source license page |
| **2.3.0 – 2.3.2** | Source/binding split, Sources tab, five-state store button, two refresh intervals, single open button |
| **2.3.3 – 2.3.6** | Source-tab batch states and refresh progress, Update/Install labels, version-based staleness, tighter Binding flow (scan-only source check) |
| **2.3.7 – 2.3.13** | Backup chain fixes, rolling-tag updates, data-safety fixes, hand-off folder row |
| **2.4.0** | Download file area fixed to 3 rows with inner scrolling |
| **2.4.1 – 2.4.4** | Source manager groups, github token, data restore, cached binding names |
| **2.4.5 – 2.4.6** | Source scan throttling and failure reasons, unified banners, app count bar |
| **2.4.7 – 2.4.9** | Bound-feed icons, self-update check, external links |
| **2.4.10 – 2.5.4** | UI fixes and rework: source manager groups, page titles, download cards, settings copy |
| **2.5.5 – 2.6.0** | Failure reason breakdown, cancellation log filter, manual token verify, store pre-release switch, icon cache, experimental file-level install/update, project renamed Livebox |
| **2.6.1 – 2.6.4** | Token button row, per-file long-press actions, web download indicator, long-press actions sheet |
| **2.7.0 – 2.7.4** | GitHub Repos tab (search/tags/sort/detail/library), saved links and in-app browser, download states |
| **2.8.0 – 2.8.2** | Bound-first apps, two app tabs, store source buttons / swipe bind / swipe-to-detail, repo tags and swipe binding, on-device translation, cache clearing, tab reset |
| **2.8.3 – 2.8.7** | Binding before install, three-row repo search and README description box, saved links unified with bookmarks, launch self-update check with download task, disk icon cache, Repos settings section (translation status), My Repos data restore, cache/reset completeness |
| **2.8.8 – 2.9.0** | Repos tab reset and absolute top, icon search/clear buttons, four green switches in Manage sources, segmented Add sheet defaulting to My repos, show/hide for repos/links/bindings, pending bindings in Manage sources and swipe unbind, Repos trending (today/week/month + programming and spoken language via GitHub Trending), line-based data restore, cache clearing completeness |
| **2.9.1** | Green show switch for pending bindings (uninstalled bound apps); README updated |
| **2.9.2 – 2.9.3** | Trending Only-ipa switches to ipa search and release checks, infinite carousel batches, white page with grey row cards for Downloads/Settings in light mode |
| **2.9.4** | Trending becomes a single-card carousel (arrows/swipe/dots, add & ignore repo, round summary with Done/Continue), For You algorithm and settings section, ignored repos persisted and restorable, trending cache counted in cache size, a few hardcoded English strings localized |
| **2.9.5** | Vertical compact trending card without arrows, app icon/forks/topics/updated date shown, add & ignore remove the repo immediately, no reset on tab switch, stats card becomes all-algorithm totals, algorithm switch buttons in Repos tab, "All languages" renamed to "Language" |
| **2.9.6** | Full-width algorithm buttons (GitHub Trending / For You), "Author:"/"Repo:" prefixes and a description Translate button on cards, vertically filled card, added/ignored repos permanently excluded from recommendations, Repos settings rows for algorithm and ignored repositories, Interest profile section (placeholder buttons), Ignore repo button in repo detail |

Full notes: [Releases](https://github.com/noneedtobesad7-sketch/Livebox/releases).

## Building it yourself

No Mac needed — build the unsigned package on GitHub Actions:

```
change code → push → Actions "Unsigned Build (Artifact)" → download Livebox-IPA.zip → unzip for Livebox.ipa
```

- Project `objectVersion = 77` requires **Xcode 26+**; CI uses `macos-26` (Xcode 26.5 / iOS 26.5 SDK). `macos-26` is a preview image with limited capacity; jobs are cancelled after 15 minutes in the queue — just re-run
- `macos-15` is not recommended: its default Xcode is 16 (iOS 18 SDK), which makes the UI fall back to the old look; you would have to select Xcode 26.3 manually, and the SDK becomes iOS 26.2
- Only one SPM dependency: ZIPFoundation 0.9.20
- Bundle ID: `NNSAD.Livebox`

## License and credits

- Based on [Lolendor/LBox](https://github.com/Lolendor/LBox), MIT License (see [LICENSE](./LICENSE))
- Host: [LiveContainer](https://github.com/LiveContainer/LiveContainer)
- Unzip: [ZIPFoundation](https://github.com/weichsel/ZIPFoundation)
- Icon: I.R.I.S
- In-app "Settings › Open-source licenses" shows the same notices
