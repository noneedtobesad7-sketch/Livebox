# Livebox

[简体中文](README.md) · English

<img src="./screenshots/livebox_icon.png" width="120" alt="Livebox">

**Download, update and back up sideloaded apps from inside LiveContainer.**

Livebox is a maintained fork of [Lolendor/LBox](https://github.com/Lolendor/LBox) (MIT, discontinued), rebuilt around one job: running as a guest inside LiveContainer while managing sources, GitHub bindings, update checks, ipa downloads, backups and snapshots — all following the way LiveContainer actually installs apps.

> This repository ships **unsigned IPAs**. Sign them yourself (Sideloadly / AltStore / SideStore).

---

## Contents

- [Why](#why)
- [Features](#features)
- [Requirements](#requirements)
- [Install & first-run setup](#install--first-run-setup)
- [Multitask is required](#multitask-is-required)
- [How an install or update works](#how-an-install-or-update-works)
- [Folder layout](#folder-layout)
- [Screenshots](#screenshots)
- [Troubleshooting](#troubleshooting)
- [Version history](#version-history)
- [Building it yourself](#building-it-yourself)
- [License & credits](#license--credits)

---

## Why

LiveContainer runs re-signed apps on a non-jailbroken device, but it only runs them. Finding builds, downloading them, keeping an older copy and putting it back is a separate problem.

Livebox covers that:

- Search and download from AltStore / SideStore / any AltStore-compatible source
- Bind installed apps to GitHub Releases and compare versions
- Keep downloads, archived ipas, backups and full snapshots apart
- Hand every install to LiveContainer's own installer — only that path patches the binary so the app launches inside LC and keeps its data

Livebox is itself a guest inside LiveContainer, and its UI and install hand-off follow from that.

## Features

**Store**

- Top: **My sources** (source picker; built-in + everything you added), **External** and **My bindings** (local feeds generated from external links and GitHub bindings)
- Search, sort by name / name (Z-A) / version / release date
- Optional strict grouping by bundle ID + name + source + description
- Detail page button follows the state: **Get → Update → Latest / Install**, with a fixed **Open** button once installed

**My Apps**

- Four tabs: **Sources / External / Bound / Unbound**
  - Sources: any app that exists in one of *My sources* (regardless of how it was installed)
  - External: not in any source, but bound to a direct .ipa link (HEAD-only change detection)
  - Bound: not in any source, but has a GitHub binding
  - Unbound: none of the above
- Row button: **Download → Install → Latest**, with progress / continue while downloading
- Bulk: **Update All** (download missing ipas) / **Install All** (serial hand-off to LiveContainer) / **No Updates**
- "Refresh sources" only refreshes the sources that contain these apps; "Check updates" queries GitHub Releases

**Download manager**

- Four segments: **Downloads / Latest / Backups / Snapshots**
- History: newest 3 rows, fixed height, retry for failures, deleted files are marked
- "Import local IPA": keep both or replace on name clashes
- Each segment shows location, item count and recursive size

**Backups**

| Feature | Folder | Count |
|---|---|---|
| Keep newest downloaded ipa | `ipa_backups/latest/` | newest N versions per app |
| Back up current ipa before update | `ipa_backups/current/` | N old installers per app |
| Full snapshot before update | `ipa_fullsnapshots/` | N snapshots per app (`.app` + data container) |

- Oldest entries are pruned first; ipa backups and snapshots live in separate folders
- Rollback entries are always visible in the long-press menu: roll back to an old ipa (through LC) or to a full snapshot (file-level restore with rollback on failure)

**Other**

- Chinese/English UI (follow system / Simplified Chinese / English), dark mode
- Logs: toggle, view and export `app.log` (installs, polling, archiving, GitHub calls and rate limits, external link checks, icon sources, self-update checks)
- Settings › Open-source licenses: Livebox (based on LBox, MIT), ZIPFoundation (MIT), LiveContainer

## Requirements

| Item | Requirement |
|---|---|
| OS | iOS / iPadOS **17.6+**, arm64 |
| LiveContainer | **3.5.0+** (multitask arrived in 3.5.0) |
| LC install option | **Keep App Extensions** (the `LiveProcess` extension) |
| Classic mode | Must be **off** |
| Signing | Sign it yourself; builds here are **unsigned** |

## Install & first-run setup

1. Sign `Livebox-x.y.z-unsigned.ipa` (Sideloadly / AltStore / SideStore) and install it — preferably into LiveContainer.
2. Open Livebox; the first launch asks to finish setup.
3. Settings › Folders:
   - **LiveContainer folder** — where LC keeps its data
   - **Storage root** — a folder you can find later
4. Four paths are shown: downloads, latest, backups, snapshots.
5. Check the built-in sources or add your own; bind GitHub repositories if you want update checks.

## Multitask is required

In **single-task** mode LC's process *becomes* the guest (Livebox), so the host UI is gone and LC's guest hook rejects `livecontainer://install`.

In **multitask** mode the guest runs in the `LiveProcess` extension while the host stays alive, so the install request is received and LC shows its dialog.

Set it once:

- LC → Livebox app settings → Multitask → **Yes**, or
- LC → Settings › Multitask → enable **Auto Launch in Multitask Mode**

Livebox checks this before every install and shows a guide (with a copy button) instead of firing a URL that cannot work.

## How an install or update works

```
Tap Download        → ipa lands in ipa_downloads, button becomes Install
Tap Install         → validate the ipa → archive to ipa_backups/latest
                    → back up the current build to ipa_backups/current (optional)
                    → full snapshot to ipa_fullsnapshots (optional)
                    → copy a throwaway file into LC's hand-off folder
                    → open livecontainer://install?url=…
LC shows "Replace / Install as new" → choose Replace to keep data
LC patches and installs → back to Livebox
Version polling sees the new build → list reloads → button becomes Latest
```

Notes:

- The original download is never deleted; only the hand-off copy is consumed by LC
- Hand-off copies are cleaned on foreground and anything older than 10 minutes at launch
- The "Replace / Install as new" dialog belongs to LC and **must be tapped by you**
- Bulk updates run serially; if no version change is detected within 120 s the queue pauses and asks Continue / Stop

## Folder layout

```
<storage root>
├── ipa_downloads/            downloaded and imported ipas (never auto-deleted)
├── ipa_backups/
│   ├── latest/               "keep newest downloaded ipa"
│   └── current/              "back up current ipa before update"
└── ipa_fullsnapshots/        full snapshots (<App>_<version>_<uuid>/)
```

## Screenshots

| Store | Apps |
|---|---|
| ![Store](./screenshots/store.png) | ![Apps](./screenshots/apps.png) |

| Downloads | Settings |
|---|---|
| ![Downloads](./screenshots/downloads.png) | ![Settings](./screenshots/settings.png) |

## Troubleshooting

**Tapping Install does nothing.**
Multitask is off. Set it once as described above, restart Livebox and retry.

**The button still says Install after installing.**
Livebox polls every 2 s for up to 120 s, but the change only happens after LC's "Replace". Rolling tags (`nightly`) additionally require the release date to be newer than the installed build.

**"No permission to access ipa_downloads".**
The storage root's security scope went stale (common after an overwrite install). Re-select the root in Settings › Folders; since 2.2.0 the app also re-acquires access before writing.

**GitHub checks or binding fail.**
Usually rate limiting: 60 requests/hour without a token, and **each bound repo costs one request**. Add a read-only token (Public repositories + Contents: Read-only) in Settings › GitHub Token to raise it to 5000/hour, or disable automatic refresh.

**A downloaded ipa disappeared.**
It does not: since 2.0.7 downloads are only saved, never deleted or auto-installed. Only the LC hand-off copy is removed.

**An app is missing from the Sources tab.**
The tab is based on presence in *My sources*. Make sure the source is enabled and has been fetched successfully.

**Need to diagnose something?**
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

Full notes: [Releases](https://github.com/noneedtobesad7-sketch/Livebox/releases).

## Building it yourself

No Mac needed — GitHub Actions produces the unsigned build:

```
edit → push → Actions "Unsigned Build (Artifact)" → download Livebox-IPA.zip → unzip for Livebox.ipa
```

- The project uses `objectVersion = 77`, so **Xcode 26+** is required. CI defaults to `macos-latest`; switch `runs-on` to `macos-26` when the queue stalls (an Xcode 16 / iOS 18 SDK build reverts the UI to the old look)
- Only SPM dependency: ZIPFoundation 0.9.20
- Bundle ID: `NNSAD.Livebox`

## License & credits

- Fork of [Lolendor/LBox](https://github.com/Lolendor/LBox), MIT License (see [LICENSE](./LICENSE))
- Host runtime: [LiveContainer](https://github.com/LiveContainer/LiveContainer)
- Unzipping: [ZIPFoundation](https://github.com/weichsel/ZIPFoundation)
- Icon: drawn by the author
- The same notices are available in-app under Settings › Open-source licenses
