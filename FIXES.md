# Unofficial fixes for Files-on-demand on macOS (Nextcloud desktop 35)

> **Unofficial.** This is not a Nextcloud product and is not supported by Nextcloud GmbH.
> Use it at your own risk and keep a backup of your files.

I'm not a programmer. I had these problems with the official Nextcloud desktop app 35.0.5 on
macOS with **Files-on-demand** (virtual files, the macOS "File Provider"). I investigated and
fixed them with an AI coding assistant (Claude Code). Every File Provider fix comes with
automated tests. I have been running this build against my own Nextcloud server
since December 2026, tested on one Mac (Apple Silicon, macOS 27).

The fixes are on branch [`vfs-fixes-35.0`](https://github.com/Radek27/nextcloud-macos-vfs-fixes/commits/vfs-fixes-35.0), one commit per fix,
on top of the official `stable-35.0` branch (35.0.7 plus a few later upstream commits).
To build it yourself, see [HOW-TO-BUILD.md](HOW-TO-BUILD.md).

**Not released yet:** sections 31–40, "Smaller fixes" and the upload progress on bundles are on
the branch, but not in a release. The last release is v35.0.7-vfs.2.

---

## How serious each problem was

A rough rating by the worst that could happen, not by how often it did. New features have no rating.
The entries under [Smaller fixes](#smaller-fixes) are rated there.

**🔴 Critical** — files or edits could be lost or end up wrong, or changes from the server stopped arriving without any warning.

- [1. Files from the server show up in Finder very late (minutes, hours, sometimes days)](#1-files-from-the-server-show-up-in-finder-very-late-minutes-hours-sometimes-days)
- [3. Stuck uploads leave big temporary files behind](#3-stuck-uploads-leave-big-temporary-files-behind)
- [6. Files from the server stop arriving in Finder completely, and nothing tells you](#6-files-from-the-server-stop-arriving-in-finder-completely-and-nothing-tells-you)
- [31. A save on this Mac could silently replace a newer version on the server](#31-a-save-on-this-mac-could-silently-replace-a-newer-version-on-the-server)
- [32. Edits stay only on this Mac when the folder was deleted, renamed or moved on the server](#32-edits-stay-only-on-this-mac-when-the-folder-was-deleted-renamed-or-moved-on-the-server)

**🟠 High** — files did not sync, went missing from this Mac or could not be used, often until you did something about it.

- [2. Uploads fail and the file keeps a "cloud with !" icon](#2-uploads-fail-and-the-file-keeps-a-cloud-with--icon)
- [7. Moving a file fails and leaves a "cloud with !" icon](#7-moving-a-file-fails-and-leaves-a-cloud-with--icon)
- [12. A big upload fails for good after the connection drops](#12-a-big-upload-fails-for-good-after-the-connection-drops)
- [13. Excel (or another app) can't save: "sharing violation" or the file is locked by yourself](#13-excel-or-another-app-cant-save-sharing-violation-or-the-file-is-locked-by-yourself)
- [19. A new folder stays "not synchronized" forever](#19-a-new-folder-stays-not-synchronized-forever)
- [33. Files disappear from Finder and come back, or are downloaded again right after uploading](#33-files-disappear-from-finder-and-come-back-or-are-downloaded-again-right-after-uploading)
- [35. Trash: folders can't be deleted, contents get scattered, new files can't be put back](#35-trash-folders-cant-be-deleted-contents-get-scattered-new-files-cant-be-put-back)
- [37. Some older files can't be opened after "Remove Download"](#37-some-older-files-cant-be-opened-after-remove-download)
- [38. A copied package appears twice, once empty, and is never uploaded](#38-a-copied-package-appears-twice-once-empty-and-is-never-uploaded)
- [39. Subfolders look empty and links are gone in a folder that replaced a deleted one](#39-subfolders-look-empty-and-links-are-gone-in-a-folder-that-replaced-a-deleted-one)

**🟡 Medium** — something was slow, refused or wrong, but no files were at risk.

- [4. Emptying the Trash or deleting a big folder makes everything hang for minutes](#4-emptying-the-trash-or-deleting-a-big-folder-makes-everything-hang-for-minutes)
- [8. Files changed while the app was closed keep the error icon for many minutes](#8-files-changed-while-the-app-was-closed-keep-the-error-icon-for-many-minutes)
- [10. Folder icons flicker and the app keeps asking the server about the same folders](#10-folder-icons-flicker-and-the-app-keeps-asking-the-server-about-the-same-folders)
- [11. A file that was just uploaded is reported as changed again](#11-a-file-that-was-just-uploaded-is-reported-as-changed-again)
- [15. The tray says "Syncing" or "A problem was encountered" when the server can't be reached](#15-the-tray-says-syncing-or-a-problem-was-encountered-when-the-server-cant-be-reached)
- [16. "Some files couldn't be synced!" but the list is empty](#16-some-files-couldnt-be-synced-but-the-list-is-empty)
- [18. Some folders can't be moved to the Trash](#18-some-folders-cant-be-moved-to-the-trash)
- [20. Files keep uploading from a folder you moved to the Trash](#20-files-keep-uploading-from-a-folder-you-moved-to-the-trash)
- [21. The Files-on-demand part uses full CPU for hours on a big account](#21-the-files-on-demand-part-uses-full-cpu-for-hours-on-a-big-account)
- [22. Files keep failing with "Its folder is not known to the server yet"](#22-files-keep-failing-with-its-folder-is-not-known-to-the-server-yet)
- [23. More items that can't be moved to the Trash (the error keeps coming back)](#23-more-items-that-cant-be-moved-to-the-trash-the-error-keeps-coming-back)
- [25. Emptying a big Trash takes very long and holds back uploads](#25-emptying-a-big-trash-takes-very-long-and-holds-back-uploads)
- [27. The Files-on-demand part is busy nonstop on a big account](#27-the-files-on-demand-part-is-busy-nonstop-on-a-big-account)
- [28. Files inside a folder deleted on the server stay on this Mac](#28-files-inside-a-folder-deleted-on-the-server-stay-on-this-mac)
- [36. Scripts and programs lose their "executable" permission](#36-scripts-and-programs-lose-their-executable-permission)
- [40. "Remove Downloaded Items" is missing on a folder](#40-remove-downloaded-items-is-missing-on-a-folder)

**⚪ Low** — only the display was wrong or something small was missing.

- [5. The menu bar icon stays yellow ("Problem") although everything works](#5-the-menu-bar-icon-stays-yellow-problem-although-everything-works)
- [9. No progress pie next to the file name in Finder](#9-no-progress-pie-next-to-the-file-name-in-finder)
- [14. No way to see who locked a file](#14-no-way-to-see-who-locked-a-file)
- [17. "Syncing" never ends](#17-syncing-never-ends)
- [24. "Could not upload the file" stays for files that are uploaded, and failed items can't be found](#24-could-not-upload-the-file-stays-for-files-that-are-uploaded-and-failed-items-cant-be-found)
- [26. The tray turns red for a few seconds on every start](#26-the-tray-turns-red-for-a-few-seconds-on-every-start)
- [29. "Show in Finder" does nothing for an item that has moved; bundles kept on this Mac can't be opened](#29-show-in-finder-does-nothing-for-an-item-that-has-moved-bundles-kept-on-this-mac-cant-be-opened)
- [30. Symbolic links keep failing to sync](#30-symbolic-links-keep-failing-to-sync)
- [34. Folders show a download icon while files upload, or a progress that never ends](#34-folders-show-a-download-icon-while-files-upload-or-a-progress-that-never-ends)

---

## 1. Files from the server show up in Finder very late (minutes, hours, sometimes days)

**Severity:** 🔴 Critical

**What you see:** you save a photo on your phone or upload a file in the web interface.
The desktop app shows it under "Recent activity", but it does not appear in Finder for a
long time — in my case anything from 30 minutes to 3 days.

**Why:** several problems added up:

- **One stuck folder blocked everything.** If a folder was moved to the trash on the server
  while macOS was still being told about changes in it, the whole batch of changes failed,
  and macOS retried the same failing batch forever. Nothing newer ever reached Finder.
- **Change notifications were lost during a scan.** When the server announced a change while
  the app was already checking for changes, macOS ignored the new signal. The change then
  waited for the *next* unrelated notification.
- **Checking for changes was very slow.** On every notification the app re-read every folder
  you had ever opened, one after the other. With my account that was ~5800 server requests
  and about 20 minutes per check.
- **A slow lookup made the desktop app give up.** The app waits one second for an answer about
  which files changed; with a large account the lookup took longer, and the notification was lost.

**Fixes (commits):**
- `do not let one unrecoverable item hold back all working-set changes` — skips the one
  broken item instead of failing the whole batch.
- `signal the working set again after a scan that missed a change notification` and
  `do not signal the working set again when the system already rescans` — remembers
  notifications that arrive during a check and asks macOS once more afterwards.
- `scan only the folders a change notification named` — a notification from the server says
  which folders changed; only those are re-read.
- `run working-set scan reads concurrently` — reads 6 folders at a time (adapted from a change
  already made in Nextcloud's development version).
- `find materialised items by lookup in the working-set scan` — removes a slow search inside the check.
- `look up pushed file identifiers in the database` — answers the desktop app fast enough
  (Nextcloud's development version does the same).

**Result on my account:** a full check went from about 20 minutes to about 3 minutes, and a
photo saved on the phone appeared in Finder about 30 seconds after the server announced it,
even though a full check was running at that moment.

## 2. Uploads fail and the file keeps a "cloud with !" icon

**Severity:** 🟠 High

**What you see:** you copy a file into the Nextcloud folder, it never reaches the server, and
it keeps the error icon until you change the file again.

**Why:** when an upload failed for a *temporary* reason, the app told macOS the failure was
permanent, so macOS never retried. For example:

- Office files **locked** on the server (open somewhere else) — error 423. Seen in my logs.
- Proxy or gateway errors and rate limits (502, 504, 408, 429).
- Files copied while the app was still **starting up** (opening its database took ~25 s, and
  everything in that time was refused). Seen in my logs.
- A big upload that was interrupted could never be resumed, because its temporary pieces were
  already gone ("File empty"). Seen in my logs.
- Creating a file inside a folder that had just been moved to the trash crashed the
  File Provider extension in development builds, cancelling all uploads in progress.

**Fixes (commits):**
- `retry temporary server errors and locked items`
- `retry requests that arrive before the database is open`
- `restart a chunked upload whose local chunks are gone`
- `refuse to create an item in a folder moved to the trash`

Files that already show the error icon from *before* the fix may need a small change (for
example adding and removing a Finder tag) to make macOS try again.

## 3. Stuck uploads leave big temporary files behind

**Severity:** 🔴 Critical — because a resumed upload could leave a mix of old and new content on the server

**What you see:** free disk space goes down; large hidden temporary files stay around. When you
add several big files at once, the disk can fill up completely while they are "getting ready"
to upload, and the uploads fail.

**Why:** big files (over 100 MB) are uploaded in pieces. The app first copied the **whole file**
into pieces in a temporary folder, and only then started uploading. A 20 GB file needed another
20 GB of free space, and the pieces were deleted only after the whole upload finished. Because of
problem 2, stuck uploads were never retried, so their pieces stayed forever.

On top of that, an upload only started if free space was at least **3× the file size**. Every
file checked this on its own when it started, so several big files added together all passed the
check, then all copied themselves at the same time and filled the disk.

**Fixes (commits):**
- Same commits as problem 2 — retried uploads either finish or start over, and
  `restart a chunked upload whose local chunks are gone` deletes the broken leftovers.
- `upload big files one chunk at a time instead of copying them first` — the app now writes one
  piece (100 MB), uploads it, deletes it, then writes the next one. Each running upload needs only
  about 100 MB of extra space, whatever the file size, so 5 big files together need about 500 MB.
  The 3× rule is gone. The server sees exactly the same requests as before.

**Possible problems with the new way, and how they are handled:**
- *An interrupted upload continues later* (also after a restart): the missing pieces are cut again
  from your file. If you changed the file in the meantime, the upload starts over with the new
  content. The app recognises a change by size, date **and a checksum of the content**, so even
  tools that keep the old date (`cp -p`, `rsync -t`, some backup apps) are caught — before this,
  the server could end up with a mix of old and new content, or silently keep the old version.
  Commit `do not resume a chunked upload whose content changed with the same size and date`.
  If the saved list of pieces does not fit the file any more, the upload starts over too.
- *The server already threw away an unfinished upload* (it does that after a while): all pieces
  are uploaded again.
- *The disk is almost full:* the app keeps at least 512 MB free. If there is not enough room for
  the next piece, the upload waits and macOS retries it later, instead of the file getting the
  error icon for good.
- *Editing a big file that changed on the server meanwhile:* the "has it changed?" check is now
  sent only with the final step, not with every piece. Before, it could make every piece fail.
- *Speed:* writing a piece takes well under a second; the network is the slow part. Uploads start
  sooner than before, because there is no big copy first.

**How to check it:** copy several big files (5–10 GB each) into the Nextcloud folder at once and
watch free disk space in Activity Monitor or `df -h`: it should go down by roughly the size of the
files themselves, not by several times that. Turn Wi-Fi off in the middle and back on: the uploads
should continue and finish.

## 4. Emptying the Trash or deleting a big folder makes everything hang for minutes

**Severity:** 🟡 Medium

**What you see:** after deleting a large folder (or emptying the Trash with many Nextcloud
files in it), nothing syncs for a long time and the File Provider extension uses a full CPU core.

**Why:** every file inside the deleted folder was recorded as deleted in its own separate
database write. With a large account each write is slow.

**Fix:** `mark the children of a deleted folder in one transaction`. In the test, deleting a
folder with 3000 files went from 28 seconds to 0.2 seconds.

---

## 5. The menu bar icon stays yellow ("Problem") although everything works

**Severity:** ⚪ Low

**What you see:** the Nextcloud icon in the menu bar shows the yellow warning, but files sync
fine. It stays like that until something else happens in the app.

**Why:** when the app can't reach the Files-on-demand extension once, it remembers "unreachable"
for 5 minutes. If the icon is updated during those 5 minutes it turns yellow, and nothing updates
it again afterwards.

**Fix:** `recompute tray status when the file provider unreachable cache expires` — the icon is
checked again right after the 5 minutes are over.

---

## 6. Files from the server stop arriving in Finder completely, and nothing tells you

**Severity:** 🔴 Critical

**What you see:** new files from your phone or the web interface never show up in Finder, for
days. The app looks fine: no error, the menu bar icon is green.

**Why:** if the app is asked for the list of server changes during the first seconds after it
starts (before its database is open), it answered with an error that macOS treats as serious.
After three such errors macOS stops asking for server changes **for good** for that account —
across app restarts and even a Mac restart. Nobody is told about it.

**Fixes (commits):**
- `retry enumerator requests that arrive before the database is open` — the app now answers
  "not ready yet, ask again", and tells macOS to ask again as soon as the database is open.
  (The same idea as the earlier `retry requests that arrive before the database is open`, which
  covered uploads but not this request.)
- `warn when the system stops fetching server changes` — if the server announced a change and macOS
  has not fetched it for 30 minutes, the account turns red in the menu bar with the message
  "Files on this Mac no longer receive changes from the server. Remove the account and add it again."
  (Time asleep doesn't count; a long check already running is allowed up to 2 hours.)

**If it already happened to you:** the fix prevents it, but can't undo it. Remove the account
in the app and add it again — that was the only thing that helped here. Before removing it, copy out
anything you changed that has not reached the server yet (files with a "cloud with !" icon).
The warning itself has been tested with automated tests; I have not had a real block since the fix.

## 7. Moving a file fails and leaves a "cloud with !" icon

**Severity:** 🟠 High

**What you see:** you move a file to another folder in Finder (for example out of an external
storage or a share), and it gets the error icon. Nothing is moved on the server.

**Why:** on the server, moving a file to another folder needs permission to **delete** it from the
old folder. The app allowed the move in Finder whenever the file could be renamed, without
checking that permission, so the server refused the move (error 403) and the file stayed stuck.

**Fix:** `only allow moving and trashing items the server lets us delete` — Finder now refuses
the move (and moving to the Trash) right away; renaming in the same folder still works.
Tested with automated tests; Finder refusing the drag has not been tried by hand yet.

## 8. Files changed while the app was closed keep the error icon for many minutes

**Severity:** 🟡 Medium

**What you see:** you change files while the Nextcloud app is not running (or it restarts). After
you open it again, those files keep the "cloud with !" icon for up to ~15 minutes.

**Why:** while the app is closed, macOS can't upload, marks those files as failed and waits
longer and longer before trying again. When the app came back, it did not tell macOS that the
reason for the failures was gone.

**Fix:** `retry items that failed while the app was closed` — on start the app tells macOS to retry
them now. Here a stuck file uploaded 3 seconds after the app started instead of 7 minutes later.

## 9. No progress pie next to the file name in Finder

**Severity:** ⚪ Low

**What you see:** while a file downloads, Finder shows no progress at all. While a big file
uploads, the small pie next to the name jumps to full and starts again for every piece.

**Why:** downloads did not report their progress to macOS. Uploads reported every small request
belonging to the upload (asking for free space, server settings) as if it was the upload itself.

**Fixes (commits):** `report download progress for single files to Finder` and
`show upload progress next to the file name in Finder` — the pie now fills smoothly once from
empty to full, for downloads and uploads.

## 10. Folder icons flicker and the app keeps asking the server about the same folders

**Severity:** 🟡 Medium

**What you see:** a folder's icon switches between cloud and download arrow every 2–3 seconds,
and the server is under constant load. Seen with external storage on the server.

**Why:** with some external storage setups, simply *reading* a folder makes the server think it
changed, and it announces that change back to the app. The app then reads the folder again, which
announces another change — an endless loop. The fixes for problem 1 made the app react much faster to
announcements, and that turned "every few minutes" into "every 2–3 seconds".

**Fixes (commits):**
- `stop push echoes from rescanning the same folders every few seconds` — a folder that was just read
  is read again at most once a minute. If a check finds new or deleted **files** (for example a
  series of photos from your phone), the next check runs at once, so photos still arrive within seconds.
- `signal the working set again when the system ignored a signal` — if macOS doesn't start a check
  within 5 seconds of being asked, the app asks once more.

The real cure for the loop is on the server: make sure the web server can read the external
storage folders, or set the external storage's "Check for changes" to "Never" and scan with
`occ files:scan`.

## 11. A file that was just uploaded is reported as changed again

**Severity:** 🟡 Medium

**What you see:** possibly Numbers, Pages or another document app refusing to save with "the file
has been changed by another application" while you edit a file in the Nextcloud folder. (Not
confirmed that this fix cures that dialog — see below.)

**Why:** after an upload, the app keeps the file's exact modification time, but the server stores
only whole seconds. When the app checked the folder again, the server's rounded time looked like a
change, so the file was reported to macOS again, and macOS could then rewrite the file's date.

**Fix (commit):** `ignore server-rounded modification dates` — if the server says the file itself
is unchanged, times less than one second apart count as the same. Covered by tests; the date rewrite
was not observed live, so the link to the save dialog is not confirmed.

## New: copy on the server instead of download and upload

Copying an online-only file or folder in Finder downloads it and uploads it again. The app can't
tell that a new file is a copy, so it can't avoid that. Instead, there are new entries in the
Finder right-click menu (under the Nextcloud name):

- **Copy on Server** — remember the selected files and folders.
- **Paste Here on Server** — copy them into this folder (right-click the folder, or any file inside it).
- **Duplicate on Server** — make a copy next to the original ("name copy", like Finder).

The server copies the files itself; nothing is downloaded and the copies stay online-only.
Finder's own Copy, Paste and Duplicate work as before.

Commits: `copy items on the server from the Finder context menu`,
`offer "Paste Here on Server" on files for their folder`, and
`refresh cached items when their menu flags change without a version change` — the last one makes
macOS pick up new menu entries for files it already knows. **After updating, relaunch Finder** once
(Option + right-click the Finder icon in the Dock → Relaunch) or the entries may not show up.

## 12. A big upload fails for good after the connection drops

**Severity:** 🟠 High

**What you see:** a large file (hundreds of MB or more) that was uploading when Wi-Fi dropped or the
cable was pulled never finishes. It keeps the "cloud with !" icon and is not tried again.

**Why:** the server keeps the cut-off piece ("chunk") of the upload open for about a minute and then
deletes it, even a good copy that was uploaded again in the meantime. The last step then failed with
"Chunks on server do not sum up", and the app treated that as a permanent error.

**Fix (commits):** `re-upload chunks lost on the server when resuming`, `restart chunked upload in a
fresh folder after a lost connection`, `resume a chunked upload safely after a lost connection` — the
cut-off piece is uploaded last, after the server's cleanup; if pieces are still missing, the app
checks which ones and uploads only those again. Checked live: 1 GB upload, cable pulled, finished
without starting over.

## 13. Excel (or another app) can't save: "sharing violation" or the file is locked by yourself

**Severity:** 🟠 High

**What you see:** while a document is open, saving fails, or Excel reports a sharing violation, and
the file becomes read-only — locked by your own app. More likely in folders with accents in the name
(e.g. "Nákup").

**Why:** the lock the app takes on the server was sent back in a form the server did not recognise
for such folder names, and reading the folder during a save could forget the lock. Saves refused
with "423 Locked" were then retried only after macOS's own wait, which can be over an hour.

**Fix (commits):** `percent-encode the path in the lock-token If header`, `keep the lock token when a
folder is read during an upload`, `retry uploads refused with 423 once the lock is released`.

## 14. No way to see who locked a file

**Severity:** ⚪ Low

**Fix (commit):** `Locked badge in Finder and clearer unlock results` — files someone else has locked
get a "Locked" badge in Finder. Unlocking says whether it worked, whether the file was already
unlocked, or who holds the lock, in which app, and until when, with "Open in Browser".

## 15. The tray says "Syncing" or "A problem was encountered" when the server can't be reached

**Severity:** 🟡 Medium

**What you see:** with a VPN or a bad network, the tray kept saying "Syncing" while nothing worked,
or showed a yellow "A problem was encountered." that never went away.

**Fix (commits):** `show offline when the extension cannot reach the server` — the tray shows
Offline with "Cannot reach the server". `recover when the extension stops responding or its domain
disappears` — a stuck Files-on-demand part gets a notification with a Restart button, and a
Nextcloud location that disappeared from Finder is added back by itself. (The Restart path was not
tested against a really stuck extension.)

## 16. "Some files couldn't be synced!" but the list is empty

**Severity:** 🟡 Medium

**Fix (commit):** `list items that failed to sync in the activity view` — each file that failed is
listed with the reason and its folder, until it syncs.

## 17. "Syncing" never ends

**Severity:** ⚪ Low

**What you see:** after deleting a folder while it was still downloading, the app kept saying
"Syncing" (stuck at e.g. 99.98 %) and never finished.

**Why:** macOS drops the deleted files without counting their bytes, so its overall progress never
reaches 100 %.

**Fix (commit):** `don't show syncing forever when the system's progress gets stuck` — progress
that hasn't moved for 2 minutes while nothing is transferring is ignored.

## 18. Some folders can't be moved to the Trash

**Severity:** 🟡 Medium

**What you see:** moving an app-like "package" folder that is already on the server to the Trash
fails again and again, with a "was not synchronized" warning.

**Fix (commit):** `let packages on the server be moved to the trash`. Renaming or moving them
elsewhere is still refused.

## 19. A new folder stays "not synchronized" forever

**Severity:** 🟠 High

**What you see:** you create a folder and it never syncs; every retry fails.

**Why:** the server created the folder, but its answer got lost, so every retry was told the
folder already exists.

**Fix (commit):** `use the existing server folder when creating a folder collides`.

## 20. Files keep uploading from a folder you moved to the Trash

**Severity:** 🟡 Medium

**Fix (commit):** `stop uploads into a folder moved to the trash` — uploads stop when the folder
goes to the Trash and continue if you put it back.

## 21. The Files-on-demand part uses full CPU for hours on a big account

**Severity:** 🟡 Medium

**What you see:** the Mac's fan runs and "FileProviderExt" uses 100 % CPU for hours, and changes
are very slow to appear.

**Why:** the app's file database grows full of empty space after a big sync and never shrinks,
and every save to it walks the whole file. Many small saves queued up behind each other.

**Fix (commits):** `compact a mostly empty database on launch`, `also compact a database with
100 MB or more free`, `make fewer database write commits`, `cheaper ancestor walk and one write per
upload`, `resolve an item and its parent from one Realm snapshot`, `configure NextcloudKit logging
once per process`, `cheaper "Remove download" check for folders`.

## 22. Files keep failing with "Its folder is not known to the server yet"

**Severity:** 🟡 Medium

**What you see:** after a folder was deleted on the server, the activity list fills up with
errors for files that used to be inside it, and they come back on every retry.

**Why:** when the Mac accepted the folder's deletion, the app forgot only the folder itself and
kept its records of everything inside it, now without a parent.

**Fix (commit):** `drop rows below a folder whose deletion was acknowledged`.

## 23. More items that can't be moved to the Trash (the error keeps coming back)

**Severity:** 🟡 Medium

**What you see:** moving a folder or a package (for example a leftover from an unpacker, or an
Icon Composer `.icon` file) to the Trash shows a sync error that never goes away.

**Why:** two cases. An item the server never had was treated as a new upload into the server's
trash, which can't work. And when the Trash gave the item a new name ("untitled folder 2"), the
app first renamed it on the server, which fails if another item there already has that name.

**Fix (commits):** `keep items created in the trash local`, `trash an item even when its trash
name is taken on the server`.

## 24. "Could not upload the file" stays for files that are uploaded, and failed items can't be found

**Severity:** ⚪ Low

**What you see:** the Activities window lists upload errors for files that are on the server;
for a failed item, Open and Show in Finder are greyed out, and the reason isn't shown.

**Why:** when an upload reached the server although the call reported a failure, the error entry
was never cleared. Failed entries also carried no file path, so the file menu had nothing to act on.

**Fix (commits):** `forget failed uploads the server has by now`, `let the file menu act on items
that failed to sync`, `show why an item failed to sync under its name`.

## 25. Emptying a big Trash takes very long and holds back uploads

**Severity:** 🟡 Medium

**What you see:** after emptying the Trash, uploads wait for minutes.

**Why:** every permanently deleted item listed the whole server trash again, about 2 seconds each.

**Fix (commit):** `share one trash listing between purges close together`.

## 26. The tray turns red for a few seconds on every start

**Severity:** ⚪ Low

**What you see:** right after the app starts, the menu bar icon shows a sync error, then goes back to normal.

**Why:** macOS replays pending changes before the app has finished connecting. Those requests are
retried anyway, but they were also counted as errors.

**Fix (commit):** `no sync error while the app is still connecting`.

## 27. The Files-on-demand part is busy nonstop on a big account

**Severity:** 🟡 Medium

**What you see:** FileProviderExt keeps using CPU, and the log says a request "took too long".

**Why:** macOS gives the extension about 3 minutes to answer "the downloaded files changed". It
compared every downloaded file before answering, which took over 4 minutes, so macOS cancelled and
asked again at once.

**Fix (commit):** `stop the downloaded-files check from timing out`.

## 28. Files inside a folder deleted on the server stay on this Mac

**Severity:** 🟡 Medium

**What you see:** a folder deleted on the server stays in Finder with the files you had downloaded.

**Why:** the scan reported only the folder as deleted. macOS removes a folder only once it is empty,
so the downloaded files inside it were never reported.

**Fix (commit):** `report items below a folder deleted on the server`.

## 29. "Show in Finder" does nothing for an item that has moved; bundles kept on this Mac can't be opened

**Severity:** ⚪ Low

**What you see:** in the Activities window, Show in Finder does nothing, or Open and Show in
Finder are greyed out, and "Show on Nextcloud" opens nothing for items that stay on this Mac.

**Fix (commits):** `show the nearest existing folder when an item has moved`, `show timeline files
where they are now`, `show in Finder for bundles kept on this Mac`, `no server link for issues
about items kept on this Mac`.

## 30. Symbolic links keep failing to sync

**Severity:** ⚪ Low

**What you see:** a symbolic link (outside an app) shows a sync error that comes back on every retry.

**Why:** the server can't store links. They now stay on this Mac and are marked as not synced, like ignored files.

**Fix (commit):** `exclude symbolic links outside apps from sync`.

## 31. A save on this Mac could silently replace a newer version on the server

**Severity:** 🔴 Critical

**What you see:** nothing, and that was the problem. Someone changes a file on the server or on another
computer, you save your copy before your Mac has noticed, and their version is gone from the folder.

**Why:** uploads did not check which version they were replacing.

**Now:** if the server has a version your Mac did not know, that version stays, and yours is uploaded next to
it as "Name (conflict from Mac <date time>)". There is no copy if both have the same contents. The same goes
for bundles and for a new file whose name is already taken on the server. Exception: for files inside `.app`
bundles the last save still wins, because a mix of two versions could break the app.

**Fixes (commits):** `Do not overwrite newer server versions of a file`, `Do not overwrite server edits made
before a file was locked`, `Do not replace an unknown server file with a new one`, `keep both versions when a
bundle was edited on both sides`.

## 32. Edits stay only on this Mac when the folder was deleted, renamed or moved on the server

**Severity:** 🔴 Critical

**What you see:** you edit, rename or add a file in a folder that was just deleted or moved on the server. The
change never reaches the server, and in one case macOS could delete the edited file.

**Why:** the app reported an error that macOS never retries.

**Now:** a deleted folder is created again for your edit. If the folder was renamed or moved, the change goes
to its new place.

**Fixes (commits):** `upload new items put into a folder deleted on the server`, `Sync edits and moves in a
folder deleted on the server`, `Upload edits made in a folder moved on the server`, `Keep edits to a renamed
item deleted on the server`, `Keep edits to a renamed item in a deleted folder`, `Retry a rename or move of an
item that was moved on the server`.

## 33. Files disappear from Finder and come back, or are downloaded again right after uploading

**Severity:** 🟠 High

**What you see:** a file you just uploaded vanishes for some seconds, or its download starts again. Renaming a
folder while the app checks for changes could remove the downloaded files in it from this Mac.

**Why:** the app compared its files with a list from the server that was already out of date.

**Fixes (commits):** `Keep files uploaded while their folder is listed`, `Ignore outdated listings of files
just uploaded`, `Do not take items renamed during a scan for deleted`.

## 34. Folders show a download icon while files upload, or a progress that never ends

**Severity:** ⚪ Low

**Fixes (commits):** `Do not show folders as downloading during uploads`, `Complete the progress of every
finished operation`.

## 35. Trash: folders can't be deleted, contents get scattered, new files can't be put back

**Severity:** 🟠 High

**What you see:** "Operation not permitted" when you delete a folder from the Trash, inner folders of a package
lying loose in the Trash, or a file created on this Mac that can't be restored. Trashing a large folder could
block the app for a long time.

**Known limit:** items that were already locked in the Trash before this fix stay locked.

**Fixes (commits):** `Keep the contents of a trashed folder in it and deletable`, `Restore files created on
this Mac from the trash`, `Do not block the extension when a large folder is trashed`, `Delete a folder in one
transaction, handle a failed listing after trashing`, `Do not list creates in a trashed folder as failed uploads`.

## 36. Scripts and programs lose their "executable" permission

**Severity:** 🟡 Medium

**Why:** the server does not store it, so it was lost whenever the file was read again or edited.

**Fixes (commits):** `Keep the executable permission of files`, `Keep the executable permission when a file is
edited`.

## 37. Some older files can't be opened after "Remove Download"

**Severity:** 🟠 High

**Why:** for files with a resource fork (extra data used by old Mac files), macOS asks for one exact version,
and every such request was refused. The resource fork itself is still not uploaded.

**Fix (commit):** `Download files the system requests by version`.

## 38. A copied package appears twice, once empty, and is never uploaded

**Severity:** 🟠 High

**What you see:** some bundles, such as Final Cut Pro libraries, show up twice after copying. Finished uploads
could also stay stuck because of an app that macOS already knew as a package.

**Fixes (commits):** `Keep a package the system sends as a plain folder a folder`, `Keep presenting apps as
packages if macOS has them so`.

## 39. Subfolders look empty and links are gone in a folder that replaced a deleted one

**Severity:** 🟠 High

**What you see:** you delete a folder or bundle and put another one with the same name in its place. Later its
subfolders look empty in Finder and symbolic links are missing, although the files are on the server.

**Why:** the clean-up of the deleted folder looked for its contents by path and found those of the new folder.
Folders damaged this way are repaired at the next check for changes.

**Fix (commit):** `Keep the contents of a folder that replaced a deleted one`.

## 40. "Remove Downloaded Items" is missing on a folder

**Severity:** 🟡 Medium

**What you see:** the action is missing on a folder or bundle you uploaded from this Mac, or on a folder you
moved downloaded files into.

**Why:** macOS reads a folder while it is still empty, and nothing told it to look again.

**Known limits:** a folder whose last downloaded files you moved away may keep offering the action. Moves made
on the server or another computer are not covered.

**Fixes (commits):** `Offer "Remove Downloaded Items" on folders after an upload`, `Offer "Remove Downloaded
Items" on folders after a move`.

## Smaller fixes

- 🔴 Critical: `Read the working set fast and to its end` — one item with a missing parent folder could stop all changes
  from reaching Finder. Looking up items is also much faster.
- 🟡 Medium: `Do not crash on items deleted meanwhile` — the Files-on-demand part could crash.
- 🟡 Medium: `Name the item in the way when a move collides` — swapping the names of two files could fail.
- 🟡 Medium: `Lock the document that belongs to the lock file` — opening an Office file could lock a similarly named
  document in another folder.
- ⚪ Low: `Build the File Provider extensions as Release in dev builds` — a self-built app saves much faster in a big account.

## New: upload progress on bundles sent as plain folders

Commits: `Show that a bundle is being uploaded`, `Show the upload progress on bundles sent as plain folders`,
`Show the upload of a bundle in steps of 2 percent`.

macOS uploads some bundles, such as Final Cut Pro libraries, file by file, and Finder shows no progress on them.
They now have a badge with a pie that fills up. It is updated from time to time, so it moves in jumps on
small bundles.

## New: sync apps and packages (experimental, off by default)

Commits: `sync apps and packages as server folders`, `sync apps folder by folder and speed up
change checks`, `present server bundles as packages via a bundle mark`, `show upload progress for
apps and packages in Finder`, and fixes for Unicode names, long chunk names, bundle copies,
frameworks and manifest markers.

- Settings > General > "Sync apps and packages". Without it, apps and packages stay on this Mac (as before).
- Apps and packages (.app, .pages, .logic, …) are stored on the server as normal folders plus one
  hidden `.nc-bundle.json` file that keeps what WebDAV loses: links, permissions, flags and
  extended attributes (so apps keep their code signature).
- Only changed files are sent, and Finder shows the upload progress.
- Another Mac recognises such a folder as a package by a mark the server keeps on it.

## New: Activities window paging and long paths

Commits: `reliable paging, month sections and stable scrolling`, `join server activities split at
five files`, `load the whole page of older activities on one press`, `pages of 100 rows, packages
count as one file`, `no flash when older activities arrive`, `show loading progress away from the
footer`, `show long folder paths shortened, full path on hover`.

- "Load older activities" always adds rows, also with a filter or search; the list keeps its place.
- Big changes no longer show as many rows of "5 files".
- A long folder is shortened folder by folder ("Documents › … › December"); the full path shows on hover.

## New: more in the Activities window

Commits: `full file menu in "On this Mac"; open deleted files in the trash bin`, `button to turn
grouping of similar changes on or off`.

- "On this Mac" has the full file menu (share, copy link, show on Nextcloud, versions, copy path).
- For a file that was deleted since, "Show on Nextcloud" opens it in the server's deleted files.
- A button next to search switches between grouped rows ("4 files") and one row per file.

## New: a redesigned Activities window

Commits: `timeline activity window`, `"On this Mac" list of downloaded files in the Activities
window`, `live File Provider progress in the Activities status bar`, `per-file progress in the
Activities window`, `open files on double-click and add an "Open With" menu`.

- Activities sorted into Today, Yesterday, Last 7 days …, with similar changes folded into "N files",
  search, filters and a menu per file (open, Open With, show in Finder, share, copy link, versions,
  download / remove download).
- Files open on double-click, as in Finder; a single click only selects.
- **On this Mac:** every downloaded file with its size, biggest first, so you can see what takes up
  space and remove downloads (the files stay on the server).
- **Syncing now:** each file being uploaded or downloaded with its own progress, plus the overall
  progress, time left and a "N failed" link at the bottom.

## New: sync progress in the menu bar

Commits: `sync progress row in the macOS menu-bar popup`, `Finishing, failed count and syncing icon
for the macOS sync row`, `leave translations/ alone; singular and plural sync row titles`.

While files transfer, the menu-bar popup shows a row per account: "Uploading 2 files", time left, a
progress bar and speed, then waiting and failed counts. The menu-bar icon shows syncing.

## New: pause and resume

Commit: `pause and resume sync per account`. Pause in the account menu stops all uploads and
downloads of that account, also after a restart, until you press Resume. An interrupted big upload
continues where it stopped.

---

## Changes needed to build it yourself

- `fix(mac-crafter): do not skip signing when extension dSYM directory is missing` — the
  build tool silently skipped signing and installing the app in this build mode.
- `give NextcloudDev its own bundle identifier` — your self-built app ("NextcloudDev") is kept
  completely separate from the official Nextcloud app, so both can be installed at the same time
  and the self-built one can never remove the official app's Files-on-demand folders.

## Not fixed

- After a network change with VPN / network filter apps (NordVPN, AdGuard, Little Snitch), the
  app sometimes stayed on "host not found" until restarted. I traced this to the network
  filter, not to Nextcloud, so it is not changed here.
- "Remove Download" is sometimes refused with "The file … cannot be evicted", seen on files
  inside a folder that was just copied in Finder. This comes from macOS itself, not from this
  app. Possible workaround (not confirmed yet): turn "Always Keep Downloaded" on for that folder
  and off again.

## Upstream

These fixes are against the stable 35 version. Nextcloud's development version is changing
this part of the app a lot, so some of these problems may be fixed differently in a future
release. If you are a Nextcloud developer and find something useful here, feel free to take it.
