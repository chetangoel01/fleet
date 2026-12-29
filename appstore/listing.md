# App Store listing (draft)

The words and answers for Fleet's App Store Connect record, kept here so they change with the app. A draft for the public launch planned on 2026-12-29: it describes the first run over home Wi‑Fi with six digits, which is being built, so check every line against the app before submitting. Nothing here has been submitted.

## Name and subtitle

- **Name** (30 characters at most): `Fleet`. App Store names are unique, and "Fleet: Mobile Fleet Management" already exists, so if `Fleet` is taken: `Fleet for Home Computers`.
- **Subtitle** (30): `Your computers, on your iPhone`
- **Category:** Utilities. Secondary: Developer Tools.
- **Copyright:** `2026 Chetan Goel`
- **Price:** Free. No in-app purchases.

## Promotional text (170)

See how your Macs, Linux machines and Windows PCs are doing, and restart one with a tap. Works on your home Wi‑Fi with no account.

## Description (4,000)

Fleet shows how each of your computers is doing, right on your iPhone: how busy it is, how much memory and disk it has left, its network, its battery and what's keeping it awake. When one needs it, restart it with a tap.

It works with Macs, Linux machines and Windows PCs. Put Fleet's small helper on each one, tap it on your iPhone, check that both show the same six digits, and click Allow. No account, and nothing to set up on a router.

AT HOME, WITH NO ACCOUNT
Fleet finds your computers on your home Wi‑Fi. Matching six digits pair each one with your iPhone, and from then on only your iPhone can read it or send it commands.

FROM ANYWHERE, WITH TAILSCALE
Sign in to Tailscale inside Fleet, with a free personal account, and reach your computers from anywhere: from work, on mobile data, on holiday. Fleet carries its own Tailscale connection, so the Tailscale app isn't needed on your iPhone.

ON EACH COMPUTER'S PAGE
• CPU, memory and network over the last three hours
• Drives and free space, battery and power
• Containers, each started or restarted on its own
• Updates waiting, and what keeps a Mac awake
• Restart, and on a Mac also Sleep, Lock and Keep Awake

TERMINAL, FILES AND SCREEN
Open a terminal on a Mac or Linux machine, browse and preview its files with code in colour, or see and control a Mac's screen. Face ID guards all three.

YOUR COMPUTERS STAY YOURS
Fleet has no servers and collects nothing. Your iPhone talks straight to your own computers, over your home network or your own Tailscale network. Fleet is open source under the MIT license.

WHAT YOU NEED
• An iPhone with iOS 26
• Fleet's helper on each computer: Fleet for Mac (macOS 15 or later, Apple silicon), or the Linux or Windows helper, all free from the Fleet website

## Screenshots

Six, in this order, each 1206 × 2622 (the size App Store Connect takes for an iPhone with Dynamic Island, medium display, checked 2026-12-29; Fleet is iPhone-only, so no iPad set). Each is a real screenshot of the sample computers, from the site's own simulator with `-hideSamplesNote YES` and the status bar at 9:41, set in a plain dark frame under one line of Inter Display on Fleet's light grey:

1. The list: "All your computers, at a glance." / "Macs, Linux machines and Windows PCs, on one screen."
2. Restarting nas: "Restart one with a tap." / "Fleet asks first, then shows it coming back."
3. studio's page: "See how each one is doing." / "CPU, memory and network over the last three hours."
4. The pairing digits: "Six digits. No account." / "Pair each computer on your home Wi‑Fi."
5. nas's containers: "Your server's apps, too." / "Restart one container without touching the rest."
6. gaming-pc's page: "Windows PCs, too." / "Every computer gets its own page."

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

Fleet reads the health of the user's own computers and can restart them. It needs Fleet's helper on a computer to show anything, so the reviewer can tap **Look Around with Sample Computers** at the end of the first screen: it fills Fleet with four made-up computers (two Macs, a Linux server and a Windows PC) whose readings come with the app. Every command on them (Restart, Sleep, Keep Awake, Lock, Back Up Now, starting a container) is acted out in the app and goes nowhere. Terminal, Files and Screen need a real computer, so samples don't offer them. **Set Up Your Own** takes the samples off.

- **Local network:** Fleet asks once to find devices on the local network, to find computers running its helper on the same Wi‑Fi (Bonjour). It connects to nothing else on the network.
- **Tailscale:** optional, for reaching the user's own computers from away. Fleet embeds Tailscale's open-source library (libtailscale) as a connection inside the app, used only for Fleet's own traffic to the user's computers. It does not set up a VPN for the device and does not use the Network Extension framework. Signing in uses Tailscale's own sign-in page; Fleet has no accounts of its own (guideline 4.8's exception for clients of a third-party service).
- **Screen:** a view of the user's own Mac's whole screen through macOS Screen Sharing, not a mirror of particular software (guideline 4.2.7 does not apply).
- **Linux helper:** the app carries Fleet's Linux helper as a file and, when the user asks, copies it to the user's own Linux machine over SSH and installs it there. The app itself never runs it (guideline 2.5.2).
- **Restart:** every command asks for confirmation on the iPhone and is carried out only by a computer the iPhone is paired with.

## Export compliance (to check when uploading)

Fleet uses encryption beyond what iOS provides: SSH (swift-nio-ssh and swift-crypto), Tailscale's WireGuard (in libtailscale), and the encryption of its own traffic on the home network. All are standard, published algorithms used to protect the user's own data in transit. Answer App Store Connect's questions on that basis, set `ITSAppUsesNonExemptEncryption` to match the answer so each upload doesn't ask again, and check France's declaration rules before offering Fleet there.

## EU

App Store Connect asks every developer whether they are a trader under the EU's Digital Services Act. A trader's address, phone and email are shown on EU store pages. Chetan's call.
