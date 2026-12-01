# iOS build and install: Windows and Codespaces

Xcode and iOS device signing run on macOS; Windows and GitHub Codespaces cannot
build an iPhone app natively. The least-cost options are:

## Free: macOS build on GitHub Actions

1. Push this branch to GitHub.
2. On a public repository, use GitHub-hosted macOS runners. A simulator build
   is free within GitHub Actions allowances and is produced as an artifact.
3. An `.app` for the iOS Simulator cannot be installed on a physical iPhone.

## Free: sideload with a personal Apple account

The most convenient Windows/Codespaces-compatible workflow is an unsigned
IPA plus SideStore or iloader:

1. Download `VisionClaw-unsigned.ipa` from the GitHub Actions artifact.
2. Install SideStore and LocalDevVPN, then import the IPA. SideStore uses the
   user's free Apple ID to create a personal development signature.
3. Trust the personal developer profile in iPhone Settings after installation.
4. Keep LocalDevVPN enabled while refreshing and reinstalling the app.
5. A free Apple account normally requires refreshing every 7 days.

The initial SideStore setup is a user-side computer action. Do not enter the
Apple ID or certificate files into this repository or Codespaces. The unsigned
IPA is not directly installable until SideStore or Xcode signs it.

The more direct alternative is Xcode on a Mac:

1. Sign in to Xcode with the same Apple ID used on the iPhone.
2. Open `samples/CameraAccess/CameraAccess.xcodeproj`.
3. Set the app signing Team and change `PRODUCT_BUNDLE_IDENTIFIER` if the
   current identifier is unavailable.
4. Copy `Secrets.swift.example` to `CameraAccess/Secrets.swift`, add the Gemini
   key locally, and select iPhone 14 Pro.
5. Build and Run.

## Free: Windows remote access to macOS

Windows users can access a Mac through Remote Desktop, VNC, or VS Code remote
SSH and run Xcode there. This is the simplest reliable physical-device build
path, but it requires an existing Mac or a Mac rental.

## Paid: App Store or TestFlight

An Apple Developer Program membership costs money and requires Apple approval.
TestFlight is appropriate for repeatable signed builds and beta distribution,
but do not enable it or submit builds without explicit approval. GitHub Actions
can perform signed builds after the user supplies Apple signing secrets.

## Codespaces limitation

Codespaces runs Linux and cannot provide Xcode or code-sign with Apple. It can:

- edit and test server code;
- run `swiftc`-only checks where supported;
- generate unsigned artifacts on GitHub Actions;
- prepare signing configuration for a macOS runner.

Do not add signing certificates or API keys to the repository.
