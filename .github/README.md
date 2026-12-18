# Quota Bar N

See your weekly Codex allowance in the Mac menu bar. Click the gauge, then click the Codex row for weekly and five-hour percentages and reset countdowns. Expand **Connected agents** for local activity and versions.

**[Build Quota Bar N from source](#build-from-source)** · [Published releases and checksums](https://github.com/ayushdebbarma209-sudo/qoutabar/releases)

## Install

Use macOS 26 Tahoe or later, including macOS 27 Golden Gate. The same download contains Apple silicon and Intel code. Check **Apple menu → About This Mac** for your macOS version. The prebuilt app runs without Xcode, Homebrew, an API key, or a separate account.

1. Use the [build instructions](#build-from-source) for the current version. For a packaged release, extract **Quota-Bar-N.zip** in Finder. Earlier releases use the name Quota Glass.
2. Quit any older copy in Activity Monitor. Drag **Quota Bar N** to **Applications** and open it there.
3. Look for the gauge near the clock. Quota Bar N runs in the menu bar and has no Dock window.
4. Click the gauge, open the gear menu and optionally enable **Open at login**. If macOS asks for approval, check **System Settings → General → Login Items & Extensions**.

This community build uses an ad hoc signature and lacks Apple notarization. If macOS cannot verify the developer, check the ZIP against the release checksum. Only if you trust the source, try opening the app once, then go to **System Settings → Privacy & Security → Open Anyway** and confirm. Managed Macs may require administrator approval. See [Apple’s guidance on opening downloaded apps](https://support.apple.com/en-us/102445).

To check the download in Terminal, compare this output with the SHA-256 on the release page.

```sh
shasum -a 256 ~/Downloads/Quota-Bar-N.zip
```

## Read the gauge

| Display | Meaning |
| --- | --- |
| `83%` | 83% of the weekly Codex allowance remains. |
| `–` | No current weekly reading is available. Expand Codex to check the five-hour window. |

Quota Bar N reads recent local Codex session logs at launch, every minute, when you open the panel and when you click refresh. It shows the latest recorded usage. Refreshing rereads the files. After a reset, the next Codex usage record supplies the new percentage.

For automatic readings, use Codex locally under the same Mac user and complete a request that records usage. The default location is `~/.codex/sessions`. If the app process inherits a custom `CODEX_HOME`, it reads the sessions folder there. Finder launches generally do not inherit Terminal settings. Browser-only ChatGPT activity does not supply these files.

## Automatic discovery

Quota checks common application and CLI locations along with supported local data directories. The scan checks for Grok, OpenCode, oMLX, GitHub Copilot, DeepSeek Harness, Ollama, LM Studio, Cursor, Windsurf and Aider. Stored data can still appear after uninstalling an app.

Grok, OpenCode and Copilot can show local session counts. oMLX can show total requests. Other entries show the app version or detection status where available. These figures describe local activity. Codex reads local records. For Copilot quotas the app calls GitHub through the signed-in GitHub CLI. A slow network request can delay Copilot while Codex remains visible.

## Troubleshooting

- **No readings** — Open a local Codex session, finish a request and click refresh. The reader looks for rate-limit records in the 12 most recently modified session logs. A client that omits rate-limit records will show no reading.
- **Two gauges** — Quit the older app using Activity Monitor and remove its login entry. Keep one copy in Applications.
- **No gauge** — Open Quota Bar N from Applications. If menu bar space is tight, close another menu extra or switch to Finder.
- **Check local data** — Run the command below. It prints the menu reading and detected windows, then exits. Exit code 1 means no limits were found.

```sh
"/Applications/Quota Bar N.app/Contents/MacOS/QuotaBarN" --check
```

## Build from source

Install Xcode with a macOS 26 or later SDK and Swift support for both architectures. Launch Xcode once to complete setup. The release build uses Xcode 27.2. Run these commands in Terminal.

```sh
git clone https://github.com/ayushdebbarma209-sudo/qoutabar.git
cd qoutabar
bash build.sh
open "build/Quota Bar N.app"
```

The script compiles both architectures, combines them, verifies the signature and creates `build/Quota-Bar-N.zip`. The bundle metadata is in `Quota/Info.plist`. Launch the compiled app under `build/`.

## Update or remove

To quit, click the gauge, open the gear menu and choose **Quit Quota Bar N** (⌘Q). For older versions without this command, use Activity Monitor.

To update, quit Quota Bar N, replace the app in Applications with the latest release and reopen it. Saved entries persist across updates. To uninstall, turn off **Open at login**, quit the app and move it to Trash. To also erase saved entries and preferences, run `defaults delete local.ayush.QuotaGlass` after quitting.
