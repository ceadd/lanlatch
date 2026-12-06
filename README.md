<p align="center">
  <img src="docs/images/icon.png" width="128" height="128" alt="LanLatch icon">
</p>

<h1 align="center">LanLatch</h1>

<p align="center">
  <b>Your NAS, always mounted.</b><br>
  Add your NAS once, pick your shares, and LanLatch keeps them mounted: at login, after sleep, when you change networks, and over your VPN when you're away. Free, open source, and made for the Mac.
</p>

<p align="center">
  <a href="https://github.com/ceadd/lanlatch/releases/latest"><b>⬇︎ Download for Mac</b></a>
  &nbsp;·&nbsp; Apple Silicon · macOS 15+
  &nbsp;·&nbsp; Made by CEADD
  &nbsp;·&nbsp; <a href="#-support-lanlatch">☕ Donate</a>
</p>

<p align="center">
  <img src="docs/images/menu.png" width="300" alt="LanLatch menu showing two servers and their shares">
  &nbsp;&nbsp;
  <img src="docs/images/settings-server.png" width="520" alt="LanLatch settings for a server: address, home Wi-Fi and VPN alternate address">
</p>
<p align="center">
  <img src="docs/images/settings-activity.png" width="620" alt="LanLatch activity log">
</p>
<p align="center"><sub>Screenshots use made-up example servers.</sub></p>

## ☕ Support LanLatch

> **LanLatch is free, with no ads, no tracking, and no subscription. It's built and maintained by one person in their spare time.**
>
> If it's saved you from re-mounting your shares by hand (or from one more trip to **Go → Connect to Server**), consider sending a few bucks in Bitcoin. Every donation, however small, keeps updates coming.
>
> **Bitcoin:** `bc1qcz9j8l67glnq72xmxn82gctz2pc2wapq05cnyw`
>
> <details><summary>Show QR code</summary><br><img src="docs/images/bitcoin-qr.png" width="200" alt="Bitcoin QR code for bc1qcz9j8l67glnq72xmxn82gctz2pc2wapq05cnyw"></details>
>
> Not into crypto? A ⭐ on this repo helps more people find it, and that's free.

## Why

macOS is bad at keeping network drives around. Shares vanish after sleep, don't come back when you switch Wi-Fi, and Finder's **Network** sidebar shows your NAS one minute and forgets it the next. The usual fix is a login script full of `mount volume` lines that breaks the moment anything changes, and that can't switch to your VPN address when you leave the house.

LanLatch replaces that with a small menu bar app. It finds your NAS, signs in with the login you already saved in Keychain, mounts the shares you pick, and watches the network so they stay mounted.

## Features

- **Finds your NAS even when Finder doesn't:** searches Bonjour, scans your network for file sharing (and names what it finds the way Finder's Network browser does), and lists servers you've used before. Or type a name or address.
- **Mounts at login:** your chosen shares mount as soon as LanLatch starts.
- **Reconnects on its own:** after sleep, Wi-Fi changes, or a dropped network, without a storm of remounts or a frozen Finder.
- **Alternate address:** reach the same NAS at a different address (for example a Tailscale IP) when a VPN is connected, when you're away from your home Wi-Fi, or when the main address doesn't answer.
- **Careful with your work:** if files are open on a share, LanLatch waits for you to close them before switching addresses.
- **Uses your Keychain:** finds the login Finder already saved for your NAS. Passwords never leave the Keychain.
- **Menu bar status at a glance:** which servers are connected and which shares are mounted, with **Mount all** and **Unmount all**.
- **Optional notifications** when a server switches address, becomes unreachable, or rejects a sign-in.

## Getting started

1. Download the latest **LanLatch** zip from [Releases](https://github.com/ceadd/lanlatch/releases/latest), unzip it, and drag **LanLatch** into your **Applications** folder.
2. Open it. LanLatch isn't signed with a paid Apple developer certificate, so the first time macOS will say it "can't verify" it. Get past it **once** with any of these:

   **Option A: Terminal (quickest).** Paste this and press Return:
   ```bash
   xattr -cr /Applications/LanLatch.app
   ```
   Then open LanLatch normally.

   **Option B: System Settings (no Terminal).** Try to open LanLatch and click **Done** on the warning. Go to **System Settings → Privacy & Security**, scroll down, click **Open Anyway** next to LanLatch, and confirm.

   **Option C: [NagMeNot](https://github.com/ceadd/nagmenot).** Drop LanLatch on NagMeNot's window.

3. When macOS asks whether LanLatch may find devices on your local network, click **Allow**. Without it LanLatch can't see your NAS.
4. Click the LanLatch icon in the menu bar and choose **Add a server…**

### Add your NAS

1. Pick your NAS under **On your network now**. If it isn't there, type its name or address (`nas.local`, `192.168.1.20` or `smb://nas.local`) under **Can't see it?** and click **Check**.
2. Sign in. If Finder already saved a login for your NAS, LanLatch fills in the name; leave the password empty to use the saved one (macOS asks once whether LanLatch may use it: click **Always Allow**). Or choose **Guest**.
3. Tick the shares you want and click **Add server**. They mount right away and every time LanLatch starts.

Change anything later in **Settings**: shares, sign-in, home networks, and the VPN address.

## When to connect

In **Settings**, select your server:

- **Home Wi-Fi networks:** the networks where LanLatch uses the main address. Click **Add “…”** to add the network you're on. Leave the list empty to use any Wi-Fi network. On any other network LanLatch unmounts and doesn't try to connect, for example at a friend's.
- **Connect on Ethernet:** on a wired network there's no Wi-Fi name. With this on, LanLatch tries the main address there.

macOS only shows the Wi-Fi name to apps that have Location access, so LanLatch asks for it when you add a home network.

## Away from home: Tailscale or another VPN

Turn on **Connect through an alternate address**, enter the address the NAS has on your VPN, and choose **This VPN is connected**. Pick **Tailscale**, a VPN that is connected right now, or **Other range…** to type its address range (like `10.8.0.0/24`). LanLatch only counts that VPN, so a public VPN never triggers it.

- On a home network, LanLatch uses the main address.
- On another network with your VPN connected, it mounts through the alternate address.
- On another network without your VPN, it stays unmounted.

**At home, use the main address even when the VPN is connected** is on by default because the local connection is faster. Turn it off to always use the VPN address while the VPN is connected, for example when the NAS only accepts VPN connections.

LanLatch checks every few seconds. When you switch Wi-Fi networks or your VPN connects or disconnects, it unmounts and remounts on the right address. If files are open on a share, it waits until they're closed. If the old address has stopped answering, it switches right away so Finder doesn't hang on a dead connection.

Without a VPN, you can also choose **The main address doesn't answer on a home network** to fall back to a second address at home.

### Example: Tailscale

1. Install Tailscale on your NAS and your Mac.
2. Find the NAS's Tailscale address: its IP (like `100.x.y.z`) or its MagicDNS name.
3. In LanLatch, add your home Wi-Fi under **Home Wi-Fi networks**. Turn on **Connect through an alternate address**, enter `100.x.y.z`, and choose **This VPN is connected: Tailscale**.

## Updates

LanLatch checks GitHub for a new release about once a week. When it finds one, it shows **Update available** in the menu bar and under **Settings › General › Software Update**. **Install and Relaunch** downloads the release, checks its checksum and signature, replaces the app and reopens it. Click **Check for Updates** to look right away, or turn off automatic checks in the same place.

Because LanLatch isn't notarized, macOS may ask again for Local Network and Location access after an update.

## Permissions

- **Local Network:** to find your NAS and connect to it.
- **Keychain:** your NAS password is stored in the macOS Keychain, never in LanLatch's settings, process arguments, or logs. LanLatch never deletes a Keychain item, even when you remove a server.
- **Location:** only if you use the Wi-Fi rule. macOS requires it before an app can read the Wi-Fi network's name.
- **Notifications:** optional. Choose which events notify you in **Settings → General**.
- **Login Items:** for **Launch at login**.

## Privacy

LanLatch only connects to your own network and the servers you add. There's no telemetry, analytics, or crash reporting. **Check for updates on GitHub** just opens the releases page in your browser.

## Something not working?

Open **Settings → Activity**, click **Copy log**, and paste it into an [issue](https://github.com/ceadd/lanlatch/issues). The log lists recent mounts, network changes, and errors, and never contains passwords.

## License

LanLatch is free software under the [MIT License](LICENSE).

## Building from source

You need Xcode 26 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```bash
brew install xcodegen
scripts/release.sh                          # builds build/LanLatch-<version>.zip (next build number)
swift test --package-path Packages/LanLatchKit   # unit tests
swift scripts/make-icon.swift               # re-renders the app icon
```

Release builds are ad-hoc signed with the hardened runtime. With an Apple Developer account, set `DEVELOPER_ID` and `NOTARY_PROFILE` and the script signs, notarizes, and staples instead.
