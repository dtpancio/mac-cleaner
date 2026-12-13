# mac-cleaner

A free, single-file, interactive shell script that cleans up a Mac: junk files, leftovers of uninstalled apps, and a "where did my space go" report. Think of the cleanup side of CleanMyMac, without the subscription.

It is written in plain bash 3.2 (the version that ships with macOS), has no dependencies, and **moves things to the Trash instead of deleting them**, so you can always put them back.

> **Use at your own risk, and start with `--dry-run`.** The script is careful, but it works on your files. Review every list before you confirm.

## Features

The script has three sections.

### 1. Junk files

Seven categories, each shown as a selectable list with sizes so you can see exactly what would go:

| # | Category | Pre-selected? |
|---|----------|---------------|
| 1 | App caches (`~/Library/Caches`, Apple's own excluded) | Only if unused for 30 days, not on the keep list, and containing no database |
| 2 | App logs (`~/Library/Logs`) | Yes |
| 3 | Xcode: DerivedData, device support, simulator caches, unavailable simulators | Yes |
| 4 | Developer caches: npm, NuGet, Gradle, Maven, pip, pnpm, Yarn, Cargo, Homebrew, Go modules | Yes |
| 5 | Installers (`.dmg`, `.pkg`, `.mpkg`) in Downloads | Only if older than 7 days |
| 6 | System caches and temp files (`/private/var/folders`) | Never; only items untouched for 2 days |
| 7 | Things you downloaded on purpose: Ollama models, Hugging Face, LM Studio, Xcode archives, Android emulators, iPhone/iPad backups | Never |

Some caches are deliberately left unselected even when old, because rebuilding them is slow or loses data (Adobe and Camera Raw previews, Spotify offline music, JetBrains indexes). Anything containing SQLite/CoreData-style databases is treated as possible user data, not cache.

### 2. Leftovers of uninstalled apps

Looks in the usual places (Application Support, Preferences, Containers, Group Containers, Application Scripts, Saved Application State, HTTPStorages, WebKit, Cookies, CrashReporter, LaunchAgents/Daemons, PrivilegedHelperTools) for items that no longer belong to anything installed.

To avoid false positives it builds an inventory of what is installed from app bundles, `Info.plist` data (identifiers, names, developer copyright), Homebrew, audio plug-ins (VST/AU/AAX/CLAP), preference panes, `pkgutil` receipts and code-signing team IDs.

Each candidate gets a confidence level:

- `high`: nothing installed matches the name or the developer
- `medium`: a plain folder name that matches no app
- `low`: the name does not match, but the same developer has other software installed (hidden unless you pass `--all`)

Nothing is pre-selected in this list. A text report is also saved under `~/.config/mac-cleaner/reports/`.

### 3. Where is the space (report only)

Never deletes anything. Shows a folder tree of the heaviest folders, local Time Machine snapshots, Messages and Mail attachments, downloads older than 90 days, and files over 1 GB.

## Safety model

- Everything goes to the **Trash through the Finder**, so "Put Back" works. A single Finder request is used for each batch, so you hear the Trash sound once, not once per file.
- The exceptions are entries run by a command (`brew cleanup`, `xcrun simctl delete unavailable`, `go clean -modcache`, `ollama rm`). They delete permanently, and the script says so before you confirm.
- It never touches `com.apple.*` items or system folders, and it skips anything macOS protects (locked files, SIP-restricted items, data vaults such as the QuickLook thumbnail cache).
- It asks for confirmation before moving anything.
- It never uses `sudo`. Items that need an administrator password are left alone, and the script prints the exact `sudo mv ...` commands (and `launchctl bootout ...` for launch items) so you can review and run them yourself.
- Launch agents and daemons are stopped only after their file has been moved.
- Symlinks are never sent through the Finder, since the Finder would trash the file they point to.

## Requirements

- macOS (uses `osascript`, `PlistBuddy`, `mdfind`, `pkgutil`, `codesign`, `tmutil` and BSD `find`/`du`/`stat`)
- Terminal (it needs an interactive terminal)
- For full coverage, give your terminal app **Full Disk Access** (System Settings > Privacy & Security > Full Disk Access). The script warns you if it is missing.

## Usage

```sh
chmod +x mac-cleaner.sh
./mac-cleaner.sh --dry-run    # shows what it would do, moves nothing
./mac-cleaner.sh              # interactive menu
./mac-cleaner.sh --all        # also show low-confidence leftovers
./mac-cleaner.sh --help
```

Do not run it with `sudo`: it has to work on your own home folder.

### Keys in the lists

| Key | Action |
|-----|--------|
| `↑` `↓` | move |
| `←` `→` | page up / down |
| `space` | select / deselect |
| `a` | select all / none |
| `i` | ignore forever (marks a false positive) |
| `enter` | confirm |
| `q` or `Esc` | go back |

### Ignore list

Items you mark with `i` are saved to `~/.config/mac-cleaner/ignore.txt` and are never proposed again. You can edit the file by hand: one path or glob pattern per line, `#` for comments, `~` is expanded.

```
~/Library/Preferences/com.soundtoys.*
/Library/Application Support/Logitech.localized
@brew
```

`@brew`, `@simctl` and `@gomod` hide the corresponding command-based entries.

## How leftovers detection works, and its limits

Matching is heuristic. It compares identifiers, names, developer names and code-signing team IDs against what is installed, but an app that is no longer on disk and shares nothing with the rest of your software can only be recognised by its name. Expect a few false positives, mostly at `medium` and `low`, and use the `i` key to teach the script. When in doubt, leave it unselected: a leftover preference file costs a few kilobytes, a wrongly removed one costs you a setting.

## Not included

- No active uninstaller (use something like AppCleaner for that).
- No malware scanning, no performance tuning, no startup-item manager.

## Contributing

Issues and pull requests are welcome, especially for new cache locations, false positives and macOS version differences. If you report a false positive, please include the path and which app it belongs to.

## License

[MIT](LICENSE) © 2026 Mattia Panciroli
