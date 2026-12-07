<img src="docs/app-icon.png" alt="Music Import’s Dual Records app icon" width="128" height="128">

# Music Import for macOS

Music Import syncs verified track favorites, album favorites, and artist follows between Apple Music and Qobuz on neurolambda.

## Run on neurolambda

Open the signed release at `/Applications/Music Import.app` from the macOS account that connected Apple Music and Qobuz. Closing the window keeps the scheduler running. Choose **Open Music Import** from the Dual Records menu bar icon to reopen it. Turn on **Launch at Login** in **Accounts** to start Music Import after signing in to macOS.

**Sync** shows the last successful check and the next scheduled check. Music Import checks every 30 minutes while macOS and the app are running. **Sync Now** runs the same check immediately and can apply up to five verified additions. **Pause Sync** stops new writes and allows an already-dispatched write to finish readback. **Resume Sync** revalidates the connected accounts and favorite coverage before enabling their verified directions.

If a service needs authorization, open **Accounts** and reconnect to the same account. **Sync → Advanced** shows collection coverage, enabled directions, retry timing, and recent write details. For a pending write, use **Recheck Readback**. **Review and Close…** checks the destination again and retains the write intent if the favorite is absent, suppressing automatic replay of that item.

## Qobuz reconnect

For browser sign-in, keep Chrome installed and configure the pinned helper using a Node installation with npm. The helper is installed in your Music Import Application Support folder.

~~~sh
QOBUZ_NODE_PATH=/absolute/path/to/node bash scripts/install-qobuz-helper.sh
~~~

Click **Reconnect…** beside Qobuz, confirm the storefront, and sign in on Qobuz’s own site in Chrome. Music Import verifies the session and saves it in Keychain. Use **Advanced setup** in the connection dialog if you have a Qobuz-issued application ID and browser authorization key or a manually authorized session.

## Build and update

Build the **MusicImport** scheme in full Xcode using the registered MusicKit bundle ID `dev.kalambet.apps.musicimports` and the existing Apple Development signing identity. For fixture checks, run the shared Xcode test scheme or `swift run MusicImportPilot`.

Pause sync and quit before replacing the signed bundle. Keep the existing Music Import database in `~/Library/Application Support/Music Import/` and the existing Keychain entries. Take a consistent SQLite backup before cutover. Verify the signed app and both accounts, then use **Resume Sync**. For rollback, retain the newest compatible journal so it includes any writes sent after the backup.
