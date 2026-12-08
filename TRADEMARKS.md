# Trademark and Brand Policy

Tell's source code is licensed under the [MIT License](LICENSE). That gives you broad freedom to read, modify, self-host, and build from source.

The MIT License does **not** grant trademark rights. The following brand assets remain the property of Luca Schweigmann:

- The name **Tell** in connection with dictation, transcription, and meeting software
- The **Tell app icons and visual marks** (`app/Resources/AppIcon*`, `ios/HEXMobile/Assets.xcassets/AppIcon*`, `crossplatform/linux/share/tell.png`, and derived icon assets)
- The domain **usetell.app**, the bundle identifier **app.usetell.Tell**, and official signed releases (macOS DMG, App Store / TestFlight builds, Windows Setup / MSIX, Linux packages)

## What you can do freely

- Build Tell from source for personal or internal use.
- Fork the repository, open pull requests, and share code modifications.
- State factually that your project is forked from or based on Tell (for example: *"MyApp, forked from Tell"*).
- Self-host `tell-relay-worker` or `clip-worker` for yourself or your team.

## What requires a different name and icon

If you distribute modified binaries or publish a fork to the Apple App Store, Microsoft Store, Homebrew, WinGet, or any public download page:

1. Use a **distinct product name** that is not confusingly similar to "Tell".
2. Replace the **Tell app icon and logos** with your own artwork.
3. Use your own **bundle identifier, signing certificate, and update feed**.

This protects users so they can always tell official signed releases from third-party builds.
