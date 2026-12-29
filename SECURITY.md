# Security

Fleet puts a small helper on each of your computers, and that helper can restart the computer when your iPhone asks. So a security problem in Fleet can matter more than in most apps, and reports are very welcome.

## Reporting a problem

Please report it privately, not in a public issue: open this repository's **Security** tab and choose **Report a vulnerability**. Only the maintainer sees the report. Say what you found, which part of Fleet it is in, and how to reproduce it if you can.

You'll get a reply as soon as possible. A fix goes out as a new release of the part concerned, and the report is credited in the release notes if you'd like that.

## What counts

Anything that lets someone other than you read a computer's status or make it do something, such as:

- a command (restart, sleep, lock, keep awake, fan profiles, backups, downloads, containers, wake) that is carried out without the computer's key;
- a helper that answers on a network it shouldn't, or that a web page can reach;
- a way to get a key, or an iPhone's SSH access, that wasn't given, or to pair an iPhone without someone allowing it on the computer;
- an installer that leaves files or settings others can change;
- a download or an update that could be swapped without the checksums or signatures catching it.

## What the helpers can do

The helpers do a fixed list of things and nothing else. None runs a command it is sent.

- **On a Mac** (`fleetd`, inside `Fleet.app`, running as you): restart, sleep, lock, keep awake, Time Machine's Back Up Now, fan profiles where the separate fan controller is installed, pausing and resuming downloads, waking another Mac, starting containers, and asking you on screen whether to let an iPhone's SSH key in.
- **On Linux** (`helper/`, running as root under systemd): restart, and starting or restarting containers.
- **On Windows** (`helper/`, running as the system account): restart.

Every command must be a `POST` with Fleet's own header, no web origin, and a key: one an iPhone got when you allowed it, or the computer's own. Keys are compared in constant time, and a helper keeps only the SHA-256 of an iPhone's key. The helpers answer on `127.0.0.1`, on the computer's Tailscale address, and for iPhones on the same network on port 4792 over TLS, from home-network addresses only. On the first two, every helper also refuses requests addressed to any name but its own. A new iPhone gets in only when both screens show the same six digits and someone allows it on the computer. A Linux or Windows helper updates itself only to a newer release whose `SHA256SUMS` carries the signature of Fleet's release key. `README.md` describes each part in full.

## Supported versions

The latest release of each part: the Mac app and its helper, the Linux and Windows helpers, and the iPhone app. Older releases don't get fixes, so updating is the fix.
