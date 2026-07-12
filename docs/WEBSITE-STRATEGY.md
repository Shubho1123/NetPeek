# Website download strategy (planned — `website/` is currently empty)

When the website is built, its download call-to-action should detect the
visitor's OS and default to the right download, while always leaving a
manual override visible:

- **Detected macOS** → primary button: "Download NetPeek for macOS",
  secondary link: "Download for Windows".
- **Detected Windows** → primary button: "Download NetPeek for Windows",
  secondary link: "Download for macOS".
- **Unknown / other OS** (Linux, mobile, detection failure) → show both
  options with equal weight, no assumed default.

Detection should be a simple `navigator.platform` / `userAgentData` check
client-side with a server-side fallback (default to showing both buttons)
if JavaScript is disabled — never leave a visitor with no visible way to
choose their platform.

Download links point at the latest GitHub Release's platform-specific asset
(the DMG for macOS, the installer/portable ZIP for Windows), so the website
never needs to be redeployed just because a new version shipped — see
[RELEASE-PROCESS.md](RELEASE-PROCESS.md).

This is a plan, not an implementation — `website/` is intentionally left
empty until the site itself is built.
