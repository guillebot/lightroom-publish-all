# Publish All Pending (Lightroom Classic)

Lightroom Classic plug-in that publishes **pending items** across every publish service and published collection (including nested collection sets), and shows what it is doing in a live status window.

Collections with nothing pending (no new, modified, or to-remove photos) are skipped. The rest are published sequentially via `publishNow()`. Lightroom only uploads what it already considers pending. It does **not** force-republish unchanged photos.

## Install

1. Download or clone this repository.
2. In Lightroom Classic: **File → Plug-in Manager… → Add**
3. Select the `PublishAll.lrplugin` folder from this repo (or copy it into `%APPDATA%\Adobe\Lightroom\Modules\`).

## Use

**Library → Plug-in Extras → Publish All Pending Collections**

A floating window opens with one row per published collection:

```
Publishing: Flickr  >  Travel / Iceland  ·  Checking 12 of 40
[========----------------------]  28%  (11/40)
Published 1   Incomplete 0   Skipped 0   Failed 0   |   Pending 3   Up to date 8   |   Checking 12/40

published    Flickr  >  Portfolio                      done in 41s
publishing   Flickr  >  Travel / Iceland               publishing... 1m 12s
incomplete   Hard Drive  >  Web exports                still 2 new
publishing   SmugMug  >  Family                         time limit reached; waiting for Lightroom…
pending      Hard Drive  >  Archive                    3 new, 1 modified
up to date   Zenfolio  >  Prints                       nothing pending
waiting      SmugMug  >  Events
```

Only one `publishNow` runs at a time. The next collection is not started until Lightroom's completion callback fires for the current one, so multi-hour exports never stack. **Skip** (or cancel) still waits for that callback first; only if Lightroom never signals done within three minutes does the run move on (a leftover export may still be running). Catalog scanning during a publish is off by default (it competes for CPU/disk); turn on **Scan while publishing** if you want interleaved discovery. The window stays open when the run ends so you can read the results.

- **Skip current** — marks the collection skipped, waits for Lightroom to finish the current export, then moves on (with the same callback wait / abandon safety net).
- **Stop after current** — stops queueing new collections; the one in progress is allowed to finish.
- **Close window** — closes the window. The run keeps going.
- **Reveal log** — opens the folder containing the run log.
- **Give up after** — optional wall-clock reminder for one collection (default **no limit**, remembered between runs). If the limit is reached, the UI warns but the plug-in **keeps waiting** for Lightroom's callback; it does not move on by itself. Use Skip if a service is truly stuck. Older installs that used 5- or 15-minute defaults are migrated to no limit once.
- **Pause between collections** — optional idle gap after each publish so disk / sync clients can catch up (remembered between runs).
- **Scan while publishing** — when checked, keeps discovering other collections during an export (heavier on the machine).

Lightroom's floating windows have no minimize button, so the run is also reported in Lightroom's own progress area at the top left. That stays visible after the window is closed and carries the cancel control for the whole run.

### Resilience

A publish service that fails usually puts up its own error dialog — for example `Can't update this collection. An internal error has occurred: bad argument #1 to '?' (string expected, got nil)`. That message comes from the service's own code, not from this plug-in, and cannot be suppressed from here. What this plug-in can do is refuse to get stuck behind one:

- An error raised by `publishNow` is recorded against that row and the run continues.
- While a collection publishes, its remaining count is re-checked every 20 seconds for the status display only. Many services (especially Hard Drive) do not update those counts until the export finishes, so a flat count is **not** treated as stuck or abandoned. An optional **Give up after** wall-clock limit only shows a warning; the default is no limit so multi-hour exports wait for the real completion callback.
- After each publish the collection is re-checked. If items are still pending, the row is marked `incomplete` rather than `published`, so a partial failure is visible instead of silently counted as success.
- Any unexpected error in the run itself is reported in the window instead of killing the task.

Collections needing attention are listed in the footer at the end of the run.

### Run log

Every run appends to `PublishAllPending.log` in your Documents folder, recording which collection was being published when something went wrong:

```
2026-09-19 17:52:04  publish  SmugMug  >  Family
2026-09-19 17:58:31  PARTIAL  SmugMug  >  Family -- finished in 6m 27s but still 4 new (the publish service probably reported an error)
```

This is the fastest way to find out which service raised an error dialog, since Lightroom's dialog does not name the collection.

### How "pending" is detected

Lightroom exposes no direct "has pending items" API. The plug-in compares collection membership against `getPublishedPhotos()` records:

| Condition | Counted as |
|---|---|
| In collection, no publication record | new |
| Record with no remote id / publish count 0 | new |
| Record with the edited flag set | modified |
| Published record no longer in the collection | to remove |

If a collection's status cannot be read, it is queued and published anyway rather than skipped.

Very large collections show live scan progress (`checking… members 400/12000`) and yield during the walk so the window does not look frozen on the first row.

## Development

`tools/check_lua_blocks.py` does a structural check of the Lua sources (UTF-8 encoding, block and bracket balance) — useful because Lightroom only reports load errors once the plug-in is added:

```bash
python tools/check_lua_blocks.py
```

## Requirements

- Adobe Lightroom Classic (SDK 5+, for the floating window)
- One or more publish services configured in the catalog

## License

MIT
