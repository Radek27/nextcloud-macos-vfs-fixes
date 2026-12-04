# Unofficial fixes for Files-on-demand on macOS (Nextcloud desktop 35)

> **Unofficial.** This is not a Nextcloud product and is not supported by Nextcloud GmbH.
> Use it at your own risk and keep a backup of your files.

I'm not a programmer. I had these problems with the official Nextcloud desktop app 35.0.5 on
macOS with **Files-on-demand** (virtual files, the macOS "File Provider"). I investigated and
fixed them with an AI coding assistant (Claude Code). Every File Provider fix comes with
automated tests. I have been running this build against my own Nextcloud server
since December 2026, tested on one Mac (Apple Silicon, macOS 27).

The fixes are on branch [`vfs-fixes-35.0`](https://github.com/Radek27/nextcloud-macos-vfs-fixes/commits/vfs-fixes-35.0), one commit per fix,
on top of the official `stable-35.0` branch (35.0.5 plus a few later upstream commits).
To build it yourself, see [HOW-TO-BUILD.md](HOW-TO-BUILD.md).

---

## 1. Files from the server show up in Finder very late (minutes, hours, sometimes days)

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

**What you see:** after deleting a large folder (or emptying the Trash with many Nextcloud
files in it), nothing syncs for a long time and the File Provider extension uses a full CPU core.

**Why:** every file inside the deleted folder was recorded as deleted in its own separate
database write. With a large account each write is slow.

**Fix:** `mark the children of a deleted folder in one transaction`. In the test, deleting a
folder with 3000 files went from 28 seconds to 0.2 seconds.

---

## 5. The menu bar icon stays yellow ("Problem") although everything works

**What you see:** the Nextcloud icon in the menu bar shows the yellow warning, but files sync
fine. It stays like that until something else happens in the app.

**Why:** when the app can't reach the Files-on-demand extension once, it remembers "unreachable"
for 5 minutes. If the icon is updated during those 5 minutes it turns yellow, and nothing updates
it again afterwards.

**Fix:** `recompute tray status when the file provider unreachable cache expires` — the icon is
checked again right after the 5 minutes are over.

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

## Upstream

These fixes are against the stable 35 version. Nextcloud's development version is changing
this part of the app a lot, so some of these problems may be fixed differently in a future
release. If you are a Nextcloud developer and find something useful here, feel free to take it.
