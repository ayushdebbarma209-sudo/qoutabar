# Quota Glass

See your remaining Codex usage in the Mac menu bar. Click the gauge to see the five-hour and weekly limits, reset countdowns, and subscriptions you track manually.

**[Download Quota Glass for Mac](https://github.com/ayushdebbarma209-sudo/qoutabar/releases/latest/download/Quota-Glass.zip)** · [All releases and checksums](https://github.com/ayushdebbarma209-sudo/qoutabar/releases)

## Install

Use macOS 26 Tahoe or later, including macOS 27 Golden Gate. The same download contains Apple silicon and Intel code. Check **Apple menu → About This Mac** for your macOS version. The prebuilt app runs without Xcode, Homebrew, an API key, or a separate account.

1. Download the ZIP above and double-click it in Finder to extract **Quota Glass.app**.
2. Quit any older copy using its menu bar gauge. Drag **Quota Glass** to **Applications** and open it there.
3. Look for the gauge near the clock. Quota Glass runs in the menu bar and has no Dock window.
4. Click the gauge and optionally enable **Open at login**. If macOS asks for approval, check **System Settings → General → Login Items & Extensions**.

This community build uses an ad hoc signature and lacks Apple notarization. If macOS cannot verify the developer, check the ZIP against the release checksum. Only if you trust the source, try opening the app once, then go to **System Settings → Privacy & Security → Open Anyway** and confirm. Managed Macs may require administrator approval. See [Apple’s guidance on opening downloaded apps](https://support.apple.com/en-us/102445).

To check the download in Terminal, compare this output with the SHA-256 on the release page.

```sh
shasum -a 256 ~/Downloads/Quota-Glass.zip
```

## Read the gauge

| Display | Meaning |
| --- | --- |
| `83%` | 83% of your five-hour Codex allowance remains. |
| `W 97%` | Only the weekly window has a current reading. |
| `–` | No current Codex limit is available. Manual tracking still works. |

Quota Glass reads recent local Codex session logs at launch, every minute, when you open the panel and when you click refresh. It shows the latest recorded usage. Refreshing rereads the files. After a reset, the next Codex usage record supplies the new percentage.

For automatic readings, use Codex locally under the same Mac user and complete a request that records usage. The default location is `~/.codex/sessions`. If the app process inherits a custom `CODEX_HOME`, it reads the sessions folder there. Finder launches generally do not inherit Terminal settings. Browser-only ChatGPT activity does not supply these files.

## Track a subscription manually

1. Choose **Add limit**, enter a name and set the percentage remaining.
2. Select a schedule, then set the next reset time. Options include one-time, five-hour, daily, weekly and monthly resets.
3. Click **Save**. Click a saved row to change or remove it, or right-click for percentage shortcuts.

Recurring entries return to 100% at each reset. Update their consumption manually. Manual entries are stored in your Mac user preferences. The app processes logs on your Mac and sends no data to a server.

## Troubleshooting

- **No readings** — Open a local Codex session, finish a request and click refresh. The reader looks for rate-limit records in the 12 most recently modified session logs. If your client omits those records, use manual tracking.
- **Two gauges** — Quit the older app and remove its login entry. Keep one copy in Applications.
- **No gauge** — Open Quota Glass from Applications. If menu bar space is tight, close another menu extra or switch to Finder.
- **Check local data** — Run the command below. It prints the menu reading and detected windows, then exits. Exit code 1 means no limits were found.

```sh
"/Applications/Quota Glass.app/Contents/MacOS/QuotaGlass" --check
```

## Build from source

Install Xcode with a macOS 26 or later SDK and Swift support for both architectures. Launch Xcode once to complete setup. The release build uses Xcode 27.2. Run these commands in Terminal.

```sh
git clone https://github.com/ayushdebbarma209-sudo/qoutabar.git
cd qoutabar
bash build.sh
open "build/Quota Glass.app"
```

The script compiles both architectures, combines them, verifies the signature and creates `build/Quota-Glass.zip`. The app bundle under `Quota/` contains the metadata template. Launch the compiled app under `build/`.

## Update or remove

To update, quit Quota Glass, replace the app in Applications with the latest release and reopen it. Saved entries persist across updates. To uninstall, turn off **Open at login**, quit the app and move it to Trash. To also erase saved entries and preferences, run `defaults delete local.ayush.QuotaGlass` after quitting.
