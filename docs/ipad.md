# Cherry Flow for iPad

Cherry Flow for iPad connects an iPad to CherryAgent on your Mac over your Tailscale network, with an https address and a token that belongs to that one iPad. The iPad pairs, checks that the Mac answers, and then shows the board. It reads the Mac only when you open the app, bring it to the front, pull down or tap Refresh or Try again: no push notifications, background refresh, widgets or timer.

## What you need

- The Mac running Cherry Flow, and an iPad on iPadOS 26.
- Tailscale on both, signed in to the same tailnet.
- Xcode 27.2 on the Mac (the version this project was built with; CherryCore did not compile with the Swift 6.2 and 6.3 toolchains of earlier Xcode releases), and an Apple ID. A free Personal Team is enough.

## 1. Tailscale on the Mac and the iPad

1. Install Tailscale on the Mac and on the iPad and sign in to the same account on both.
2. In the Tailscale admin console, open **DNS** and turn on **MagicDNS**.
3. On the same page, turn on **Enable HTTPS** (HTTPS Certificates).

> **Name warning:** HTTPS certificates are recorded in a public Certificate Transparency log. Your tailnet name and the Mac's machine name (for example `mac-name.tailnet-name.ts.net`) become public in that certificate log. Rename the Mac in Tailscale before you enable HTTPS if its name says something you don't want public, such as your own name or a client's.

## 2. Pair an iPad on the Mac

1. CherryAgent must listen on its loopback port, which is off by default. Its LaunchAgent's ProgramArguments need `--remote-port 47821` (or the port shown in Settings ▸ iPad, if you changed it); restart CherryAgent after adding it. Settings ▸ iPad shows this line when the port does not answer.
2. On the Mac, open Cherry Flow ▸ **Settings ▸ iPad ▸ Share with iPad**. This sets up Tailscale Serve so CherryAgent answers on the Mac's `https://….ts.net` address.
3. Choose **Add an iPad** and give it a name. Cherry Flow shows a pairing string that starts with `cherryflow-pair:v1:`.
4. Keep that window open; you paste the string on the iPad in section 4 (Connect). The string holds the iPad's token: don't post it anywhere else.

## 3. Build and install the app

1. Open `Apps/CherryFlowiPad/CherryFlowiPad.xcodeproj` in Xcode.
2. Select the **CherryFlowiPad** target ▸ **Signing & Capabilities** and choose your **Personal Team** under Team. The project commits no team, so each person picks their own.
3. If Xcode says the bundle identifier `app.cherryflow.ipad` is taken, change it to a unique value such as `app.cherryflow.ipad.<yourname>`. Don't commit that change, or the team setting.
4. Connect the iPad with a cable (or pair it over Wi-Fi in Xcode's Devices window), select it as the run destination, and press **Run**.
5. The first time, the iPad refuses to open the app. On the iPad, open **Settings ▸ General ▸ VPN & Device Management**, tap your Apple ID under Developer App, and tap **Trust**. Turn on **Developer Mode** too if iPadOS asks for it (Settings ▸ Privacy & Security).

## 4. Connect

1. Open **Cherry Flow** on the iPad.
2. Paste the pairing string and tap **Connect**. If iPadOS asks to find devices on your local network, allow it.
3. What you may see:
   - The board: the Mac answered and took the token. See "Using the board" below.
   - "This iPad was removed on the Mac. Pair it again.": the iPad's token was removed in Settings ▸ iPad. Add the iPad again and paste the new string.
   - "Your Mac can't be reached. Check Tailscale is on on both devices and the Mac is awake.": nothing answered. Check that Tailscale is connected on both, the Mac is awake, CherryAgent runs with `--remote-port` and Share with iPad is on, then tap **Try again**; the saved pairing is reused, so you don't paste the string again. If you denied local network access, turn Cherry Flow on in Settings ▸ Privacy & Security ▸ Local Network.
   - "…couldn't save the pairing…" or "…couldn't remove the pairing…": the iPad's Keychain refused the change. Nothing else changed; try again.
4. **Disconnect** removes the token from the iPad's Keychain and forgets the Mac's address.

## 5. Using the board

- The columns are the Mac's: To Do, Ready, Building, Verifying, Needs you and Done (Done cards from the last 7 days). Side by side on a full-width iPad; in a narrow window (Split View, Slide Over) pick one column from the menu at the top.
- The line at the bottom says "Last updated" with the time of the last read, or "Couldn't reach your Mac" when the last read failed or took more than 20 seconds. The board read before stays on screen.
- Tap a card to see its text and its latest 50 comments, move it and write a comment. As on the Mac, a card moves by hand only to Ready, Backlog or Discarded, and never out of Done. Touch and hold a card for the same Move menu.
- In the side-by-side columns you can also drag a card onto Ready, Backlog or Discarded. Dragging is an extra and has not been tried on a real iPad yet; if a drop does nothing, use the Move buttons.
- After a move the board is read again. The Mac's wording is used: "Moved to …", "Not moved. …", "Comment added", "Not sent. …".

## Reinstall every 7 days

With a free Personal Team, Apple's provisioning profile and App ID expire after **7 days**. After that the app won't open: connect the iPad, open the project in Xcode and press Run again. A free account also allows at most 10 App IDs and 3 devices, which is why the app uses no capability a free account lacks (no push, App Groups or iCloud).

The token stays in the iPad's Keychain across a reinstall from the same team, so you usually don't need to paste the pairing string again.
