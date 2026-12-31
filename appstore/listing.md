# App Store listing (draft)

The words and answers for Fleet's App Store Connect record, kept here so they change with the app. A draft for the public launch planned on 2026-12-29: it describes the first run over home Wi‑Fi with six digits, which is being built, so check every line against the app before submitting. Nothing here has been submitted.

## Name and subtitle

- **Name** (30 characters at most): `Homefleet: Remote Access`, chetan's pick on 2026-12-31. App Store names are unique: plain `Fleet` and plain `Homefleet` are taken. On the iPhone's home screen the app is still called Fleet (`CFBundleDisplayName`).
- **Subtitle** (30): `See and restart your computers`
- **Category:** Utilities. Secondary: Developer Tools.
- **Copyright:** `2026 Chetan Goel`
- **Price:** Free. No in-app purchases.

## Promotional text (170)

See how your Macs, Linux machines and Windows PCs are doing, and restart one with a tap. Fleet works on your home Wi‑Fi without an account.

## Description (4,000)

Fleet shows how each of your computers is doing, right on your iPhone: how busy it is, how much memory and disk it has left, its network, its battery and what's keeping it awake. When one needs it, you can restart it with a tap.

It works with Macs, Linux machines and Windows PCs. Put Fleet's small helper on each one, tap it on your iPhone, check that both show the same six digits, and click Allow. You don't need an account, and nothing on your router changes.

At home, Fleet finds your computers on your Wi‑Fi. The six digits pair each one with your iPhone, and after that only your iPhone can read it or send it commands.

To reach your computers from anywhere, sign in to Tailscale inside Fleet with a free personal account. Fleet carries its own Tailscale connection, so you don't need the Tailscale app on your iPhone.

Each computer's page shows:
• CPU, memory and network over the last three hours
• Drives and free space, battery and power
• Containers, each of which you can start or restart on its own
• Updates waiting, and what keeps a Mac awake
• Restart, and on a Mac also Sleep, Lock and Keep Awake

You can also open a terminal on a Mac or Linux machine, browse and preview its files with code in colour, or see and control a Mac's screen. Face ID guards all three.

Fleet has no servers and collects nothing. Your iPhone talks straight to your own computers, over your home network or your own Tailscale network. Fleet is open source under the MIT license.

You'll need an iPhone with iOS 26, and Fleet's helper on each computer: Fleet for Mac (macOS 15 or later, Apple silicon), or the Linux or Windows helper. They're all free from the Fleet website.

## Screenshots

Nine, in this order, each 1206 × 2622 (the size App Store Connect takes for an iPhone with Dynamic Island, medium display, checked 2026-12-29; Fleet is iPhone-only, so no iPad set). Each is a real screenshot of Fleet from main, taken in Fleet's own simulator with the status bar at 9:41, set in a plain dark frame that fills most of the picture, under one plain sentence in Inter Display on Fleet's light grey. No slogans or clipped phrases (chetan, 2026-12-29), and no mostly empty screens. Retaken on 2026-12-30 to show Terminal, Files and Screen, after qBittorrent left Fleet.

The list, Restart, the containers and the Windows PC are the sample computers (`-hideSamplesNote YES`). Terminal, Files, the document, Screen and the Mac's page are a made-up Mac, "studio": stand-ins on the build Mac's own loopback for its SSH (a home of its own, with a made-up account, alex, a small photo-site project and a recipe in Documents, a PDF made for these pictures), its screen (a made-up desktop with Fleet's menu open) and its helper (the studio sample's status). Nothing in them is anyone's real computer, name or address.

1. The list: "See how all your computers are doing on one screen."
2. Restarting nas: "Restart any computer from your iPhone."
3. Terminal on studio: "Open a terminal on any Mac or Linux machine."
4. Screen on studio, upright, with the trackpad under it: "See and control a Mac's screen." (Upright rather than turned sideways: chetan, 2026-12-30.)
5. Files on studio: "Browse a computer's files from your iPhone."
6. The recipe PDF open from studio's Documents: "Open your computer's documents on your iPhone." (It replaced a file of code, which chetan found weak, 2026-12-30.)
7. studio's page, with Terminal, Files and Screen: "Check a Mac's CPU, memory and network."
8. nas's containers: "Restart one container without touching the rest."
9. gaming-pc's page: "Check on your Windows PCs in the same app."

The files are kept outside the repository, with the uncaptioned originals.

## Keywords (100)

`mac,linux,windows,server,homelab,restart,monitor,status,cpu,tailscale,ssh,terminal,remote,menu bar`

## Links

- **Support URL:** `https://chetangoel01.github.io/fleet/support.html`
- **Marketing URL:** `https://chetangoel01.github.io/fleet/`
- **Privacy policy URL:** `https://chetangoel01.github.io/fleet/privacy.html`

## App Privacy

**Data Not Collected.** Fleet has no servers and no analytics. What it keeps (the computers you added, their keys, its own Tailscale state) stays on the iPhone. Tailscale's sign-in is Tailscale's own page; Tailscale's privacy policy covers it.

## Age rating

None of the questionnaire's content applies: 4+.

## Notes for App Review (draft)

Fleet reads the health of the user's own computers and can restart them. It needs Fleet's helper on a computer to show anything, so the reviewer can tap **Try Sample Computers** at the end of the first screen: it fills Fleet with four made-up computers (two Macs, a Linux server and a Windows PC) whose readings come with the app. Every command on them (Restart, Sleep, Keep Awake, Lock, Back Up Now, starting a container) is acted out in the app and goes nowhere. Terminal, Files and Screen need a real computer, so samples don't offer them. **Set Up Your Own** takes the samples off.

- **Local network:** Fleet asks once to find devices on the local network, to find computers running its helper on the same Wi‑Fi (Bonjour). It connects to nothing else on the network.
- **Tailscale:** optional, for reaching the user's own computers from away. Fleet embeds Tailscale's open-source library (libtailscale) as a connection inside the app, used only for Fleet's own traffic to the user's computers. It does not set up a VPN for the device and does not use the Network Extension framework. Signing in uses Tailscale's own sign-in page; Fleet has no accounts of its own (guideline 4.8's exception for clients of a third-party service).
- **Screen:** a view of the user's own Mac's whole screen through macOS Screen Sharing, not a mirror of particular software (guideline 4.2.7 does not apply).
- **Linux helper:** the app carries Fleet's Linux helper as a file and, when the user asks, copies it to the user's own Linux machine over SSH and installs it there. The app itself never runs it (guideline 2.5.2).
- **Restart:** every command asks for confirmation on the iPhone and is carried out only by a computer the iPhone is paired with.

## Export compliance (to check when uploading)

Fleet uses encryption beyond what iOS provides: SSH (swift-nio-ssh and swift-crypto), Tailscale's WireGuard (in libtailscale), and the encryption of its own traffic on the home network. All are standard, published algorithms used to protect the user's own data in transit. Answer App Store Connect's questions on that basis, set `ITSAppUsesNonExemptEncryption` to match the answer so each upload doesn't ask again, and check France's declaration rules before offering Fleet there.

## EU

App Store Connect asks every developer whether they are a trader under the EU's Digital Services Act. A trader's address, phone and email are shown on EU store pages. Chetan's call.
