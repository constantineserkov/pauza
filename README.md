# Pauza

Pauza is a macOS menu bar app that mutes ads in the Spotify desktop app and restores your previous Spotify volume when the music returns.

## Install

Download `Pauza-macOS.zip` from the release, move `Pauza.app` to Applications, and open it. Open Spotify and allow Pauza to control it when macOS asks. The menu bar icon opens the controls for **Mute ads**, **Launch at Login**, and **Quit**.

The release build runs on Apple silicon with macOS 13 or later. It is locally signed and has no Apple notarization. You can also build it locally on your Mac.

Pauza briefly mutes Spotify around predicted track changes to cover the start of an ad. Some transitions may have a short dip, and an unexpected ad can still be audible before Spotify reports it.

## Build

With Xcode Command Line Tools installed, run `./build.sh`. The app appears at `build/Pauza.app` and is built for your Mac’s architecture.

## License

[MIT](LICENSE)
