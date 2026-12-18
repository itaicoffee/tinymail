<p align="center"><img src="Resources/icon-1024.png" width="128" alt="TinyMail icon"></p>

<h1 align="center">tinymail</h1>

<p align="center">Your Gmail, tiny, on your desktop.<br>
A free, open-source macOS widget for your latest email across several Gmail accounts.<br>
<a href="https://itaihs.com/tinymail">itaihs.com/tinymail</a></p>

<p align="center"><img src="Resources/screenshot.png" width="340" alt="TinyMail showing six emails from two accounts"></p>

## Install

```sh
brew trust --cask itaicoffee/tap/tinymail
brew install --cask itaicoffee/tap/tinymail
```

Or [download TinyMail.zip](https://github.com/itaicoffee/tinymail/releases/latest/download/TinyMail.zip),
unzip it and drag **TinyMail.app** to Applications. The app isn't notarized by Apple, so macOS blocks
the first launch: click **System Settings → Privacy & Security → Open Anyway**, or run
`xattr -dr com.apple.quarantine /Applications/TinyMail.app`. Homebrew does this for you. Then follow the [one-time Google setup](#one-time-google-setup-5-min).

Requires macOS 14 (Sonoma) or later, on Apple silicon or Intel.

## Features

- Borderless translucent panel that sits **on the desktop** (behind windows, on every Space) or **floats** above everything.
  No header, no footer, no buttons: just your mail
- **Newest first across all your accounts.** Drag the corner to make it taller and it shows more at a glance
  (it snaps to whole rows); scroll for older mail, which keeps loading as you reach the bottom.
- Unread emails in bold, unread count in the menu bar, click a row to open the thread in Gmail.
  With more than one account, a coloured edge says which account each email is from
- **Hover preview:** hover a row and the whole email opens in a same-size panel beside the widget
  (on whichever side has room), switching as you move between rows and vanishing when you leave.
  Remote images are blocked by default so hovering doesn't trigger tracking pixels (toggle in Settings).
  Previewing never marks mail as read.
- **Row actions** (hover a row, or right-click), all with **Undo**:
  - 🗃 **Archive**. **Hold** it (or press `E`) to archive every inbox email from that sender
  - 🔕 **Unsubscribe**: archives it and every other inbox email from that sender, and tags this one
    `unsubscribe` for a bot to unsubscribe later
  - 🔥 **Nuke**: moves it and every earlier email from that sender to Trash, and creates a Gmail filter
    sending all their future mail to Trash
- **Keyboard control** (vim-style): **⌃⌥M** focuses the widget from anywhere (again, or Esc, to leave).
  `j`/`k` or arrows move, `g`/`G` top/bottom, `l`/`→`/Space preview, `h`/`←` close preview, Enter/`o` open,
  `e` archive, `E` archive all from sender, `u` unsubscribe, `n` nuke, `z` undo, `r` refresh, `?` help. Hover a row to select it too.
- Gmail API + OAuth. Refresh tokens are kept in the macOS Keychain.
- Checks every 30s but only re-downloads when the mailbox's `historyId` changes, so it's very cheap

## Build from source

```sh
./scripts/build-app.sh            # → build/TinyMail.app
./scripts/build-app.sh --install  # → copies to /Applications and launches
./scripts/build-app.sh --release  # → universal, ad-hoc signed build/TinyMail.zip
```

Requires Xcode / Swift 5.10+. "Launch at login" works best from `/Applications`.
The icon is drawn by `scripts/make-icon.swift`.

## One-time Google setup (~5 min)

TinyMail talks to Gmail with your own OAuth client, so no third party is involved.

1. Go to <https://console.cloud.google.com/> and **create a project** (e.g. "TinyMail").
2. **APIs & Services → Library → Gmail API → Enable.**
3. **Google Auth Platform → Get started** (the OAuth consent screen):
   app name `TinyMail`, your email as support/contact, **Audience: External**.
4. **Audience → Publish app** (move it from *Testing* to *In production*).
   ⚠️ Don't skip this. In *Testing* mode Google expires your sign-in every **7 days**.
   You do **not** need to submit for verification: you'll see a "Google hasn't verified this app"
   screen when signing in; click **Advanced → Go to TinyMail (unsafe)**. It's your own app.
5. **Clients → Create client → Application type: Desktop app** → create → **Download JSON**.
6. In TinyMail **Settings → Import client JSON…** (or paste the client ID and secret).
7. **Add Gmail account…** → sign in in the browser → repeat for each account.

If an account is a Google Workspace (work) account, its admin may block unverified apps.

## Using it

- **Move:** drag its edge (the margin above or below the emails). **Resize:** drag the bottom-right corner
  (it appears on hover); taller shows more emails. Position and size are remembered.
- **Right-click its edge**, or use the **menu bar** ✉︎ icon: refresh, settings, hide. The menu bar icon also
  shows the unread count and can open Gmail or quit.
- **Settings:** unread only, preview line, hover preview, desktop vs floating, launch at login, and each
  account's colour (click its dot).

## Notes

- Scopes are `gmail.modify` (the narrowest that allows archiving, labelling and trashing) and
  `gmail.settings.basic` (for Nuke's filter). Google's consent screen will say the app can read, compose
  and send email and manage filters; TinyMail only reads mail, changes labels, trashes and creates filters.
  Removing an account in Settings revokes its token at Google.
- Accounts added by an older build need to be **removed and re-added** before Nuke works (it needs the
  filter scope); the widget tells you if you try. Archive and Unsubscribe work without re-adding.
- `TINYMAIL_DEMO=1 build/TinyMail.app/Contents/MacOS/TinyMail` runs with fake emails and separate settings (for UI work).
- The build signs with your Apple Development certificate if you have one (override with `TINYMAIL_SIGN_ID`),
  so Keychain **Always Allow** sticks across rebuilds. Without one it's ad-hoc signed, and macOS asks again
  after every rebuild, once per Keychain item (client secret + one per account).
- Upgrading from GWidget (the old name)? Your accounts and settings are imported on first launch.
- Code: `MailStore.swift` (polling/state), `Gmail.swift` (API), `OAuth.swift` (loopback + PKCE),
  `WidgetView.swift` (UI), `AppDelegate.swift` (window, menu bar).

## License

[MIT](LICENSE). Contributions welcome.
