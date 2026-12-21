# Changelog

## GP2.4-beta22: WiFi joins without re-plugging the adapter

- Connecting to a network now restarts the WiFi service cleanly with the new settings (what re-plugging the adapter did). Before, the Network screen could hang after entering the password until the adapter was unplugged and plugged back in.
- Every WiFi command has a time limit (8 s), so the Network screen can't hang on a stuck driver.
- If a join hasn't completed after 45 s, the WiFi service is restarted once more; still nothing after that is logged as a likely wrong password (`net.log`).

## GP2.4-beta21: version label, online updates

- The running version is shown in small text under the ArchGX logo on the library screen (game rows cover it when the list is long).
- **Settings > Updates > Check for updates:** asks GitHub for the latest published ArchGX release (drafts and pre-releases never count), downloads its signed `archgx-<version>.gxu` and offers it (Install now / Later). Needs WiFi. The file's signature is checked as for any update.
- **Check at start** (off by default): once per boot, as soon as WiFi is up; silent unless there's a newer release, which the library then offers.
- Over SSH: `gx-update online` checks, downloads, installs and restarts in one command (`online-check` / `online-get` for the parts).
- Tests: a first line in `ArchGX/update-url.txt` on the SD card points the check at another repository (`owner/repo`) or a direct `.gxu` link. `scripts/make-test-update.sh` makes a copy of a release that differs only in its version name.
- `gx-update` has Go's HTTPS client and Mozilla's CA list built in (MPL-2.0, see THIRD_PARTY.md); certificates are checked at no earlier than the build date (the console has no clock that survives a power cut).
- Releases need one more file from now on: the signed `archgx-<version>.gxu`, attached with the installers.

## GP2.4-beta20: update from a USB stick on plug-in, faster USB Flash HuCard

- Plug in a USB stick with an update file (`archgx-<version>.gxu` at its top level, in `ArchGX/` or `ArchGX/updates/`): the console offers it at once (Install now / Later). Reader firmware files on the stick are copied and offered too.
- USB Flash HuCard: sends each packet no faster than the card's USB chip can pass it on (no USB NAK delays), and checks the chip's latency timer; both logged. Expected: about 1 minute per game, like IncognitoChip's Windows tool (beta19: 4 minutes).
- RetroArch refresh rate set explicitly to 60.00 Hz (measured on the console). Settings in `gx-retroarch.cfg` are now always explicit: RetroArch saves its config, so a removed line would keep the old value.

## GP2.4-beta19: back to the beta17 timing, safer USB Flash HuCard

- RetroArch refresh rate back to the stock 59.94 (beta18's 60.00 made games feel a little fast and the controller sluggish).
- The real display refresh rate is now logged: measured once per boot by the launcher (`launcher.log`), and the HDMI pixel clock in `gx-start.log`.
- USB Flash HuCard: won't write while the card is also in the HuCard slot (asks to take it out); asks to unplug its USB cable before the slot check; logs erase and write times per packet.

## GP2.4-beta18: USB Flash HuCard, reader update fix, EverDrive fixes

- USB Flash HuCard (IncognitoChip V3.0-C, FTDI 0403:6001): plug it into a console USB port to write a game from the library (1 MB max, about a minute), with an optional check through the cart slot. "Write it for a Japanese PC Engine" inverts the data bits. Works without the GX Reader board (`gx-cart icflash`).
- Reader firmware update: waits until the board's RP2350 loader (2e8a:000f) is on its USB port before using its drive, so the reader's own cart drive is never taken for it (the false "couldn't be updated" seen since beta12).
- RetroArch `video_refresh_rate = 60.0` (the HDMI output's real rate; the stock config said 59.94).
- EverDrive (merged from `gp2.4-flash` `565163a`): the in-game menu always starts, even when a game is slow to show a picture; unfinished copies are removed at start-up; Play now holds the library copy while the game reads; games in the EverDrive's `ArchGX` folder play/copy as their library copy.

## GP2.4-beta17: smoother picture and sound

- RetroArch audio sync on (the stock config had it off): the game is paced by the audio output.
- Options > Integer scale (on by default): whole-number picture size, 3x at 720p, even pixel rows. Applied live from the in-game menu.
- From a customer report: both settings "made a big difference".

## GP2.4-beta16: faster Copy to EverDrive

- Copy to EverDrive uses GX Reader firmware 1.5.0's bulk write (the board runs the 1 KB acks); older firmware keeps the old path. Write speed logged (`gx-cart: put ... KB/s`).
- Instant play: head start at most 6 MB / 20 s in 512 KB pieces; one 128 KB block per fetch once the game runs.
- `pace:` logged only for sessions over 60 s.

## GP2.4-beta15: play-while-copying default, Copy to EverDrive

- EverDrive CD games: Play = play-while-copying again (beta11). Instant play, reworked (worker thread, stream-ahead, head start), is "Play now (experimental)".
- `pace:` line in `gx-start.log` after every game (real speed vs full speed).
- Copy to EverDrive (TED PRO): game options in the library tabs copy a game into `ArchGX/<folder>` on the EverDrive's SD card, read back and CRC-checked.
- Empty cart slot: a busy reader unmount is detached (`umount -l`) instead of leaving the next mount failing every 3 s; what kept it busy is logged once.
- Needs GX Reader firmware 1.4.2.

## GP2.4-beta14: EverDrive instant play

- CD games on a Turbo EverDrive start within seconds: `gx-cart ted mount` serves the game from the cart through FUSE while it copies into the library in the background. If the mount doesn't work, the console falls back to play-while-copying (beta11).
- The EverDrive tab header says "EverDrive PRO" / "EverDrive v2", so it no longer touches "Game Library".
- Needs GX Reader firmware 1.4.2.

## GP2.4-beta13: reader update fix, rewind switch

- Reader firmware updates no longer show "The reader couldn't be updated" when the board did restart into its update mode (the restart command can report an error as the board resets). The updater now waits for the update drive and only reports a failure if it never appears. The restart command's result is logged.
- Options > Rewind snapshots (on by default). Turning it off stops the snapshot (game state + picture) taken every 10 seconds, to test whether it causes small regular hitches. Rewind then has nothing to go back to.

## GP2.4-beta12: GX Reader firmware updates from the console

- Everything in beta11.
- Update the GX Reader board without opening the console or plugging it into a PC. Put the `.uf2` file (`gxreader_a.uf2` or `gxreader_b.uf2`) in `reader-fw` on the SD card (WinSCP, or a USB stick's `ArchGX/reader-fw`). ArchGX offers a newer file once, and Settings > Reader firmware lists the files for your board.
- Over SSH: `gx-reader-update` (newest file for this board), `gx-reader-update FILE.uf2`, `gx-reader-update list`, `gx-reader-update recover`.
- How: the board restarts into the RP2350's own loader (in the chip's ROM), the file is copied onto it, and the board comes back with the new version, which is checked. Files are checked first (UF2 for the RP2350, intact, right board, version inside). Works with reader firmware 1.1.0 and newer; no reader firmware change.
- If an update is cut short (power off), the board waits in its loader and ArchGX flashes it again at the next start. Log: `logs/reader-update.log` (in bug reports).
- The loader's drive is never mistaken for a USB stick.

## GP2.4-beta11: reliable EverDrive copies while playing

- Copies that run while a CD game plays no longer stop on a hiccup: each part that fails is retried (up to 3 times) and the reason logged. Reader firmware 1.4.2 loads each part in one step. A transfer left running by a cancelled copy is cleared, so the EverDrive tab no longer says "read failed" until the cart is re-inserted.
- The in-game menu shows the copy's progress. If you quit before it finishes: "Still copying … Keep copying / Stop and delete it".
- I on an EverDrive game that isn't in the library: Play (for CDs, "Play (starts while it copies)") / Copy to library / Copy the whole folder / Cancel.
- The EverDrive header shows just the current folder name.

## GP2.4-beta10: faster EverDrive copies, play CD games while they copy

- With reader firmware 1.4.1, EverDrive copies use the reader's fast USB mode: about 470 KB/s from the PRO (beta9: about 265), so a full CD copies in about 21 minutes. The v2 uses it too. Older firmware keeps working at the old speed.
- Play on a CD game (.cue) in the EverDrive tab copies the game's data first and starts it once that's in; the rest copies while you play (keep the EverDrive in until it finishes). A music track the game reaches before it's copied plays silent. .ccd and .chd are copied whole first.
- `gx-cart ted speed` progress shows the real total.

## GP2.4-beta9: EverDrive tab (Works with Turbo EverDrive)

- With the GX Reader board (reader firmware 1.3.1) and a Turbo EverDrive (PRO or v2) in the slot, an **EverDrive** tab shows the cart's SD card folders. Pick a game to play it, or copy it (or a whole folder) to the ArchGX library. CD games from the PRO (.cue with its tracks, .ccd, .chd) are copied to `CD Games`. Progress with time left; II cancels.
- An EverDrive is never sent flash commands; the Flash cart tab is hidden while one is in. With the stock reader nothing changes.
- `gx-cart ted` (detect, ls, get, getset, speed).

## GP2.4-beta8: updates without removing the SD card, SFTP, more space

- **Install updates from a file.** Copy a signed `archgx-<version>.gxu` into `updates` on the SD card (WinSCP/SCP), or import it from a USB stick with the USB menu. The console offers it ("… is ready to install"), or use Settings > Updates. It checks the signature, builds the new system on the SD card, writes it to the system partition and restarts. Games and saves aren't touched. Steps are logged to `logs/update.log`, which bug reports include.
- Only files signed with the ArchGX key are accepted (Ed25519; public key in `keys/archgx-signing.pub`). `tools/archgx-sign` makes the key and signs release archives.
- **SFTP** for WinSCP and FileZilla (OpenSSH 9.6p1 `sftp-server`).
- **More space:** Hyperkin's unused Chinese fonts (14.6 MB) are left out of the system. 33.5 of 50.3 MB is used, against 47.0 MB before.
- Installer: the system image is built with files read on demand (much less memory; same output).

## GP2.4-beta7: SSH login fix

- SSH and WinSCP logins work: root's shell (/bin/sh) is now in /etc/shells. The stock list has only /bin/bash, so Dropbear refused root whatever the password.
- The Network screen shows the login as Address / User: root / Password.

## GP2.4-beta6: WiFi start-up fix, more flash chips

- WiFi no longer sticks on "Working...": wpa_supplicant starts in the background and the Network screen waits 20 s at most. A slow WiFi adapter shows "Adapter starting..." and finishes on its own.
- WiFi and SSH background programs no longer keep holding the "one change at a time" lock.
- wpa_supplicant brings the WiFi interface up itself, and logs in detail until it's ready, so `wpa.log` shows where a slow start stops.
- The country is set only when the WiFi driver loads (the second, wpa_supplicant country step is gone).
- After a minute of "Working...", the Network screen suggests unplugging the WiFi adapter and plugging it back in.
- Flash cart tab: Fujitsu MBM29F080A (Tengu HuCard 2024) named. A chip the GX Reader firmware can't write yet shows as "Unknown flash chip xx/yy" instead of "not a flash cart". The reader's raw answer is logged for carts that aren't recognised.

## GP2.4-beta5: WiFi + flash carts together

Merges the two GP2.4 lines (beta4 was never built):
- the WiFi line (GP2.4-beta1/2, branch `gp2-beta`), and
- the flash-cart line for the GX Reader board (GP2.4-beta1–3, branch `gp2.4-flash`).

Tabs: Recent, PC Engine, TurboGrafx-16, SuperGrafx, CD Games, **Flash cart** (GX Reader board only), Settings. Settings: Controller test, **Network (WiFi / SSH)**, About, Save bug report, RetroArch (advanced), Restart console.

### WiFi and SSH (WiFi line, GP2.4-beta1/2)

- **Settings > Network:** switch WiFi on, pick a network, type its password on an on-screen keyboard. Shows the console's address.
- **WiFi adapters:** Realtek RTL8821AU / RTL8811AU USB dongles (e.g. TP-Link Archer T2U, T2U Plus, T2U Nano). The stock kernel has no WiFi support, so ArchGX adds it as kernel modules built for the same kernel (4.4.159), loaded only while WiFi is on. Nothing replaces the kernel. If the console ever stops while loading them, WiFi is switched off at the next start.
- **Remote access (SSH):** off by default. When on, Settings shows `ssh root@<address>` and a password made on the console; *New SSH password* replaces it. scp works too.
- **Country** setting (default US) for the WiFi channels, so 5 GHz hotspots work; it takes effect at the next start.
- Network changes run in the background with a "Working..." note; switching WiFi off disconnects without shutting the adapter down (that could hang the Realtek driver and freeze the console in beta1).
- Logs: `logs/net.log` and `logs/wpa.log` (connection details), included in bug reports. WiFi passwords are never logged.

### Flash carts (flash line)

#### GP2.4-beta3: Flash cart tab

- **Flash cart tab** replaces the pop-up: Play the cart, Write a game from the library, Back up to the library, Erase the cart, with the cart's game, chip, size and type shown. A flash cart now plays like any HuCard when inserted; an empty one opens the tab.
- **Shown only with the GX Reader upgrade board.** With the console's own reader there is no Flash cart tab and no flash wording anywhere.
- Removed: Settings → Flash cart and the "Check inserted HuCards" setting (no longer needed).
- MBM29F800 and Am29F800 chips are named in the tab.

#### GP2.4-beta2: RetroBlaster flash carts

- RetroBlaster RBV1 flash HuCards (MX29F800) can be written, backed up and erased like Guinea Pig Games flash carts. Needs GX Reader firmware 1.1.1. The menu shows "MX29F800 (RetroBlaster)". Writing always erases the whole cart on these.

#### GP2.4-beta1: flash carts (GX Reader upgrade board)

Private test build. Needs the GX Reader upgrade board (firmware 1.1.0 or later); with the console's own reader nothing changes.

- **Flash cart found:** inserting a flash HuCard asks what to do: **Play it**, **Write a game from the library**, **Back up to the library** or **Erase the cart**. An empty cart offers only Write.
- **Write a game:** pick a game from the library (only HuCard games that fit the chip are shown), confirm, then a progress screen (erase → write → check). The reader reads the cart again and the game starts.
- **Settings → Flash cart** opens the same menu for the cart in the slot. **Settings → Check inserted HuCards for a flash cart** turns the question on insert off (setting `flashcheck`). (Replaced in beta3.)
- New tool `gx-cart` (C, libusb): the console version of the bench tool. The console asks the reader once per connection whether it is the upgrade board, so a stock reader gets at most one unknown USB request per plug-in.

## GP2.3: choose which controller is which player

- **In-game menu → Controllers** (RUN+SELECT): lists the connected controllers and their players. Left/Right moves a controller to another player; **Default order** resets it. Changes apply straight away, with no restart, and are remembered for later games.
- **USB pads are player 1 by default.** Before, the console's two controller ports always took players 1 and 2, even when empty, so a USB pad was player 3 and did nothing in one-player games. Now USB pads come first, then the console ports.
- **USB pads with no RetroArch profile** get one made automatically from SDL's controller database the first time they are seen in the library, so they work in games and can open the RUN+SELECT menu.
- A controller plugged in during a game gets a player straight away; the saved order applies whenever its controllers are connected.

## GP2.2: fix for menus scrolling by themselves

- **Fix ([#5](https://github.com/ArchGX/ArchGX/issues/5)):** on some consoles, an empty controller port reads as Up held forever. GP2's hold-to-scroll then scrolled the menus up on their own when no TurboGrafx pad was plugged in (with no controller, or only a USB one). A pad's d-pad is now used only once it has been seen centred, which a real controller is as soon as you let go, and an empty port stuck on a direction never is. Hold-to-scroll works as before.
- **Controller test:** pads are labelled **Port 1 / Port 2** (the console's ports) or **USB pad**, and a port stuck on a direction shows "No controller".

## GP2.1: easier updates, a visible first start

- **Update from any version in one go:** the installer now updates the ArchGX system on the card in place, so the stock backup is no longer needed to update (only to uninstall). Stock → GP2.1 and GP1 → GP2.1 both work directly, with no versions in between, and give exactly the same system. Clearer messages say what the backup is for.
- **"Preparing your SD card" screen:** on the first start of a freshly flashed card, enlarging and formatting the storage partition used to happen behind the boot logo, which looked frozen on big cards. Each step now shows on screen; the disk tool answers every kind of question it can ask and is stopped if it ever waits; every step is logged to `logs/fix_storage-steps.log`, kept even if formatting fails.
- The card now lists ArchGX's own files (`/etc/archgx-files`), so an update can remove files a newer version no longer ships.

## GP2: SuperGrafx, CD games, a library with tabs and folders, USB copies

The big one. Everything below was built and tested over 14 betas; the beta entries further down have the details.

- **SuperGrafx games** with their own core (Beetle SuperGrafx, built by ArchGX), recognised automatically.
- **CD games:** play `.cue`/`.chd` games from the card, and **copy CDs from a USB CD drive** (progress, cancel, damaged areas skipped). A System Card HuCard is saved as the CD BIOS when you insert it.
- **Library tabs:** Recent, PC Engine, TurboGrafx-16, SuperGrafx, CD Games and **Settings**. Your own **folders** inside a tab, **Move to…**, and **Rename** renames the file and its saves. Games copied anywhere into `games/` are sorted into the right tab, and zip-style CD folders are unwrapped.
- **USB stick import and export** with pickers (tick games, folders or everything), cancel, and a watchdog that stops a stuck copy.
- **Better HuCard reads:** a second read checks unknown carts, a third settles any differences byte by byte; flash carts and region-free dumps are turned into the standard ROM; US cards go to TurboGrafx-16. Library colours show verified, modified and unknown dumps.
- **Readable names on the card:** dumps and copied CDs get their game's name; the card itself is named RETRONGX.
- **Easier to use:** the library returns to where you left off; hold the d-pad to scroll; composite colours option; autosave every minute.
- **Bug reports:** one button saves every log in a .zip (to a USB stick or the card); a crash saves one by itself.
- **Fixes:** non-US HuCards refused in beta10; the library never remembered your place; d-pad repeat on the console's own pads.

## GP2-beta14: hold to scroll, tidier CD folders

- **Hold the d-pad to scroll:** holding Up or Down repeats after half a second (about 12 rows a second), then speeds up after 2 seconds (about 30 a second). Works in the game library, the USB import/export pickers, Move to…, the menus, the in-game menu and the keyboard (all four directions there). Left/Right in lists stays one step per press, so you don't fly past tabs or out of folders. The old repeat lost track on pads that report the d-pad as axes (the console's own pads), and the USB pickers had none.
- **Zip-style CD folders unwrapped:** a CD in a folder of the same name (`Strider/Strider/Strider.cue`, as many downloads unpack) is moved up one level at start-up and after an import, so it shows directly in CD Games. Folders with other names are left as they are.

## GP2-beta13: back where you left off, smarter sorting

- **The library remembers your place:** after a game, Controller test, RetroArch (advanced) or a USB copy you're back on the same tab, folder and game. (Earlier betas tried to remember the last game but saved it to a folder that doesn't exist on the console.) A new HuCard dump or CD copy opens on that game's tab. A fresh power-on still opens on Recent.
- **Games in any folder are sorted:** games copied into `games/` outside the tabs, loose or in folders with any name (an imported `SGX` folder, say), are moved into their tabs: known SuperGrafx games to SuperGrafx, US games to TurboGrafx-16, CDs to CD Games. Folders left empty are removed; other files stay where they are.
- **Bug report names say where they were saved:** `ArchGX-report-001_USB.zip` or `ArchGX-report-001_SD.zip`.

## GP2-beta12: Settings tab, bug reports

- **Settings tab** after CD Games: Controller test, About, RetroArch (advanced) and Restart console moved here, so the game tabs list only games, your folders and the pinned HuCard / CD / USB entries. Left from Recent wraps to Settings. The Debug screen is still SELECT held on About.
- **Save bug report** (Settings tab, and "Export a bug report" in the USB menu): every log plus a system summary in one .zip, saved to the USB stick or to `logs/` on the card. No games, saves or BIOS inside. New `zipit` tool writes a .zip any computer opens.
- **Automatic crash report:** when a game won't start or RetroArch quits with a real error, `logs/last-crash.zip` is saved.
- **USB pickers:** "Clear all ticks" under Everything.
- The six tabs are spaced to fit the screen; an empty tab no longer shows a cursor.

## GP2-beta11: folders of your own, Move to…, USB pickers, safer copies

- **Fix:** beta10 refused every HuCard that isn't a US card ("Could not prepare the game").
- **Your own folders inside a tab:** shown at the top of the tab ("Folder"); I opens one, II goes back. SELECT on a folder renames it or deletes it when empty. The Recent tab has no folders.
- **Move to…** (SELECT on a game): a folder of the tab, the tab itself, the other HuCard tab (PC Engine ↔ TurboGrafx-16, to fix a game filed in the wrong one) or a **New folder…** named with the keyboard. CDs move with their whole folder.
- **USB import picker:** browse the stick; I ticks a game or a CD's folder (or opens any other folder), SELECT ticks a whole folder, RUN copies. "Everything" is the first entry. Games land in the right tab.
- **USB export picker:** the same over your library (tabs and folders kept on the stick); each exported game's saves go with it.
- **Cancel with II** during import/export: the file in progress is removed, finished files stay.
- **Watchdog:** a copy that makes no progress for 30 seconds is stopped ("The USB drive stopped responding"); mounting and unmounting a stick also give up after 30 seconds. A pulled or full stick stops the copy at the first error.
- **Readable names on the card:** at start-up, games still named by code (`cart-e7f8375c.pce`, a CD's `cd-c19b138e` folder) take their library name; saves, recent list and colours follow.

## GP2-beta10: library tabs, Rename renames the file, USB import/export, card name

- **Tabs** (Left/Right): **Recent** (the 5 last played: a quick pick), **PC Engine**, **TurboGrafx-16**, **SuperGrafx**, **CD Games**, each with its game count. Each system tab is a folder in `games/`. New dumps go to the right one: SuperGrafx carts to SuperGrafx, bit-swapped (US) carts to TurboGrafx-16, other HuCards to PC Engine, copied CDs to CD Games. Games left loose in `games/` (copied from a computer or a USB stick) are moved into the folders at start-up; other folders stay where they are.
- **Pinned entries:** "Play the HuCard in the slot", "Play the CD in the drive" and "USB stick" are at the top of every tab, when there is something to play or copy.
- **Rename renames the file:** a HuCard's file and its saves get the new name (`cart-7ee8cdcd.pce` → `Neutopia II.pce`); a CD's folder is renamed (its tracks keep their names). The SD card now reads like the library. "Mark as SuperGrafx / HuCard" also moves the game to its tab's folder.
- **USB stick import and export** (FAT32): import copies `games/`, `saves/`, `bios/` and `patches/` from the stick's `ArchGX` folder (or its top level) and skips what the card already has; export copies `games/` and `saves/` to `ArchGX/` on the stick, ready for another console. Progress bar, space check, and the cart reader is never mistaken for a stick.
- **Card name:** a card formatted on a computer (no name) is named **RETRONGX** at start-up (new `fat-label` tool; a name you chose is kept).
- **CD copies:** a disc already in the library is found wherever it is (renamed or moved) and plays straight away. The log line for a named disc no longer repeats the title.

## GP2-beta9: faster, cancellable CD copies; CD names

From the first real-drive test (Bonk 3 CD, Sapphire and Nexzr copied at about 1.2 MB/s; Nexzr's last 2,489 sectors were unreadable and took about 22 minutes of retries):
- **Cancel a CD copy with II.** The partial copy is deleted.
- **Damaged areas are skipped.** After 16 bad sectors in a row, only one sector per second of audio is tried, once, until reads work again ("skipping a damaged area..."). Nexzr's damaged edge would now take seconds.
- **Bigger reads:** 48 sectors per request instead of 16 (halved automatically if a drive refuses them).
- **CD names:** a copied disc is named from `cddb.csv` by its disc id. Renaming a CD on the console adds it to `cddb-local.csv`, ready to share like `gamedb-local.csv`.

## GP2-beta8: verified library, flash-cart dumps, autosave, Debug screen

- **Unreadable carts aren't added.** If some bytes differ in all three reads, the game isn't saved: "Couldn't get a clean read of this HuCard". If the vote settles every byte, the read is used.
- **Library colours:** green = matches the game database, amber + "Modified?" = a known title with a different checksum (hack, revision or bad read), grey = not in the database (homebrew, CD games). Games copied from a computer are checked once, in the menu (`read-check.txt` now stores each HuCard's checksum).
- **Standard dumps from flash carts and odd sizes:** huconv.py's 384 KB layout is rebuilt; a known game inside a bigger read (768 KB Darius Plus read as 1 MB, flash-cart leftovers) is trimmed; a region-free patch is undone. The saved file is the standard ROM.
- **Same game, no duplicate:** a dump matches library files with a 512-byte copier header, and files one folder down.
- **Database:** Darius Plus header (it was named Darius Alpha); Dai Makaimura Improvement Hack (SuperGrafx), Darius Alpha/Plus SG Enhanced, Die Hard (English), Dinoforce, Gunhed variants.
- **Autosave every minute** (CD backup RAM) and a flush to the card while a game runs: switching off loses at most a minute.
- **Dropped frames** logged after every game in `gx-start.log` and `logs/last-session.txt`.
- **Debug screen** (hold SELECT for 3 s on About): FPS counter, checksums in the library, read every HuCard twice, pause the USB log during games (on by default), hardware status, last game's frames and how it closed.

## GP2-beta7: bad-read indicator

- A cart read is checked two ways: **unstable** (two reads differed; settled by majority vote) and **mismatch** (the header names a known game but the checksum isn't that game's, so the read is probably damaged).
- Either one shows a red message before the game starts and marks the game **Bad read?** in the library (red, with a hint to clean the HuCard and insert it again). Recorded in `read-check.txt` on the card.
- Inserting the same cart again and getting a good read replaces the bad copy and clears the mark. Saves stay, because the file name doesn't change.

## GP2-beta6: reliable cart reads, easier SuperGrafx, composite colours

From the GP2-beta4 hardware test:
- **Bad reads found:** the SuperGrafx carts that went to a white screen were damaged reads, not an emulation problem. Two reads of Aldynes gave two different checksums; the Daimakaimura read had 358 wrong bytes (bits 0x20/0x60 flipped) and still ran. The unrecognised System Cards were bad reads too (headers like `3838383822222222`).
- **Verified reads:** a cart that isn't an exact database match is read a second time. If the two reads differ, a third read settles every byte by majority vote (`pce-normalize --vote`) and the console says the cart reads unreliably (clean the contacts). Exact matches still start straight away.
- **SuperGrafx by name:** a cart identified by its header as a "(Super Grafx)" title is now filed as `.sgx` even when its checksum doesn't match.
- **New HuCard chooser:** an unknown cart now asks how to run it: Play as PC Engine / Play as SuperGrafx / Use as CD System Card / Not now. No more black screen, quit, SELECT, change.
- **Cart reader warning:** only for the cart reader, and only after it has been missing for 30 seconds in a row (it disconnects briefly at every cart change). The USB ports are shown in About only.
- **Composite colours** (Options): the composite-video palette of both cores (`pce_fast_palette` / `sgx_palette`), applied live.
- **Performance:** RetroArch's own frame-by-frame rewind (on in the stock config: a save state every 10 frames into a 20 MB buffer) is switched off. ArchGX's rewind is unaffected. This should reduce the CD skips (2.6 % dropped frames in Rondo of Blood and Lords of Thunder).

## GP2-beta5: copy CDs from a USB CD drive

- New `cd-rip`: with a USB CD drive in a front port and a disc inserted, **Play the CD in the drive** appears in the library. The first time it copies the disc to `games/cd-<id>/` (one `.bin` per track plus a `.cue`, raw 2352-byte sectors), with a progress bar showing the track, speed and time left, then plays it. A disc copied before is recognised by its table of contents and plays straight away.
- Bad reads are retried (chunk twice, then sector by sector three times); unreadable sectors are zero-filled and reported. Drives that refuse raw data reads fall back to 2048-byte data sectors. Copying happens in a hidden folder, so an interrupted copy never shows up in the library. Free space is checked first.
- Copied discs are named "Unknown CD (id)"; Rename starts with an empty name for any "Unknown ..." game.

## GP2-beta4: hardware check on screen

- 20 seconds after power-on, the library checks for the cart reader (2e25:988c) and the front USB ports (hub 1a40:0101) every 2 seconds. If one is missing, a red line under the list says so ("Cart reader not found: HuCards and the controller ports won't work", "Front USB ports not found", or "Cart reader is in update mode: restart the console"). It clears by itself when the device comes back.
- About shows "Cart reader: OK / not found" and "Front USB ports: OK / not found". The result also goes to `logs/launcher.log`.

## GP2-beta3: USB event log (hardware work)

- `logs/usb.log` lists the USB devices present at start-up, then every device that appears (+) or disappears (−), with its ID, speed and name. Read-only: nothing is sent to any device.
- Game database: header signatures for 1941 Counter Attack, Aldynes and Daimakaimura.

## GP2-beta2: game options for SuperGrafx and System Card dumps

Hardware test of GP2-beta1: SuperGrafx games and a CD game (Sylphia, .cue) ran at full speed. System Card and SuperGrafx carts were dumped as unknown HuCards, because the reader dumps 1 MB whatever the card holds.

- **Game options (SELECT):** **Mark as SuperGrafx** / **Mark as HuCard** changes only the file extension, so saves, title and recent order stay. **Use as CD System Card** saves the first 256 KB to `bios/` (named after the card when its checksum is known, else `syscard3.pce`) and removes the dump from the library.
- **Better detection:** cart dumps are also checked by the checksum of their first 256 KB and 512 KB, so oversized System Card and SuperGrafx dumps are recognised. Both checksums are logged to help grow the database.
- Footer hint now reads "SELECT  Game options".

## GP2-beta1: SuperGrafx and CD games (beta)

**New**
- **SuperGrafx:** ArchGX now ships Beetle SuperGrafx, built from upstream source. SuperGrafx games (`.sgx`, or a known SuperGrafx HuCard by checksum) run on it; everything else stays on the stock core. SuperGrafx HuCards dumped in the slot are stored as `.sgx`. "Reduce flicker" also applies to this core.
- **CD games:** `.cue`/`.bin`, `.chd`, `.ccd` and `.m3u` (multi-disc) in `games/`, loose or one folder per game. Tracks and discs named by a playlist are hidden; a folder holding one game shows the folder name.
- **System Card as BIOS:** inserting a System Card saves it to `bios/` instead of playing it. CD games pick the best System Card present (3.0 > US 3.0 > 2.x > US 2.0 > 1.0); without one a clear message says what to do.
- Library markers **SGX** and **CD**. Deleting a CD game removes its tracks and empty folder.

**Under the hood**
- glibc 2.26 shim: `fstatat64`, `arc4random*`, `__libc_single_threaded`, `__ioctl_time64` (needed by the new core).
- The startup log shows the installed build from `/etc/archgx-release`.

**Known issues / to check on hardware**
- CD speed on the Cortex-A7, especially `.chd` (decompressed on the fly).
- SuperGrafx speed (two video chips: heavier than PCE).
- Arcade Card games are not supported by the stock core.
- The System Card checksums for 1.0/2.0/2.1 come from the game database and are not yet confirmed with real cards.

## GP1: first public build

**Install**
- New installer (`installer/archgx-install.sh`) that patches the user's own card. It:
  - checks for the supported stock system (`RubyMain-20250709`);
  - backs up the original system partition;
  - verifies after writing;
  - can update and uninstall (`restore`).
- Installer **app** for Windows, macOS and Linux: finds the card by itself, one confirmation, no other tools needed. It contains its own SquashFS reader/writer and does the same as the script.
- Only the system partition changes. Nothing from Hyperkin or Rockchip is distributed.

**Library**
- Game Library with names, the five most recently played first, rename and delete.
- Controller test and About screens.
- New ArchGX look: logo, emblem, background and yellow accents.

**HuCards**
- A cart is read with a progress percentage, then cleaned (bit order, copier headers, mirrored dumps) and identified: CRC32 first, header bytes as fallback.
- Each cart is stored once; unknown carts can be named on the console.
- Pulling a cart mid-game saves and returns to the library.

**In-game menu** (hold RUN + SELECT)
- Resume, Save/Load State (4 slots with pictures), Rewind, Screenshot, Options, Restart, RetroArch Menu, Quit.
- Rewind: a snapshot every 10 s, the last 2 minutes, chosen by picture.
- Options:
  - aspect ratio (and the front switch, live);
  - screen filter: Scanlines or Composite TV;
  - smoothing, volume, reduce flicker, turbo I/II.
- "Resume last save / Start new game" when starting a game that has a save.

**Reliability**
- Save states are kept in RAM until you save, so the SD card is written less.
- Options are applied once, on leaving the Options screen; rapid changes crashed RetroArch.
- If the display system dies, it is restarted automatically; if that fails, the console reboots.
- First start enlarges the storage partition to fill the card and keeps any files already on it.
- Logs are kept on the card in `logs/`.

**RetroArch**
- RetroArch 1.7.4 built from source, replacing the manufacturer's build. The patch adds:
  - the live aspect switch;
  - live settings and turbo;
  - a fix for the stdin command interface in builds without networking;
  - a scanline filter.

**Known issues**
- A dirty or badly seated HuCard can read wrongly and appear as an unknown cart. Delete it, clean the contacts and reinsert.
- RetroArch exits with a crash code after saving during SDL/Mali shutdown. This is harmless; the manufacturer's build does the same.
- The console has no clock, so saves and recently played games have no dates.

### Before GP1

ArchGX was developed in private test builds (S1 to S2g) on one console from November 2026:
- an independent launcher;
- our own RetroArch build;
- game identification and the library;
- the in-game menu, Options and Rewind;
- crash fixes.

The project was called GPGX during that time.
