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
no progress  SmugMug  >  Family                        no progress for 15m 02s; waiting for Lightroom
pending      Hard Drive  >  Archive                    3 new, 1 modified
up to date   Zenfolio  >  Prints                       nothing pending
waiting      SmugMug  >  Events
```

Discovery and publishing are interleaved: as soon as a collection with pending work is found, it starts publishing while the rest of the catalog is still being checked. Only one `publishNow` is ever handed to Lightroom at a time: the next collection starts only after Lightroom has really finished the current one. The window stays open when the run ends so you can read the results.

- **Skip current** — Lightroom's SDK cannot cancel a publish, so this does not start the next collection by itself; it waits until you cancel the publish in Lightroom's activity area (top left), then continues. Pressing it again (**Force next**) starts the next collection anyway, and Lightroom queues it behind the one still running.
- **Stop after current** — stops queueing new collections; the one in progress is allowed to finish.
- **Close window** — closes the window. The run keeps going.
- **Reveal log** — opens the folder containing the run log.
- **Flag no progress after** — how long a publish may show no progress before its row and the log flag it (default 15 minutes, remembered between runs). It never moves on by itself.

Lightroom's floating windows have no minimize button, so the run is also reported in Lightroom's own progress area at the top left. That stays visible after the window is closed and carries the cancel control for the whole run.

### Resilience

A publish service that fails usually puts up its own error dialog — for example `Can't update this collection. An internal error has occurred: bad argument #1 to '?' (string expected, got nil)`. That message comes from the service's own code, not from this plug-in, and cannot be suppressed from here. What this plug-in can do is refuse to get stuck behind one:

- An error raised by `publishNow` is recorded against that row and the run continues.
- The next collection starts only when Lightroom calls `publishNow`'s completion callback, or when two pending re-checks in a row find nothing left (for services that never call back). There is no timeout that moves on by itself: Lightroom cannot cancel a publish from the SDK, so moving on would only queue another job behind the one still running, which is how earlier versions stacked several publishes at once.
- While a collection publishes, its remaining count is re-checked every 20 seconds, or less often for big collections (the interval is ten times what one check takes, up to 5 minutes), so collections of any size are tracked. If nothing has completed within the limit, the row shows `no progress` and the log gets a `WAITING` line; the run keeps waiting for Lightroom.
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

## Development

`tools/check_lua_blocks.py` does a structural check of the Lua sources (UTF-8 encoding, block and bracket balance) — useful because Lightroom only reports load errors once the plug-in is added:

```bash
python tools/check_lua_blocks.py
```

Unit tests run outside Lightroom against fake SDK modules. They cover pending detection, log rotation, and status-window formatting. They need a Lua 5.1-compatible interpreter (`brew install luajit` or `apt install lua5.1`):

```bash
luajit tests/run_tests.lua                 # or: lua5.1 tests/run_tests.lua
python3 -m unittest discover -s tests      # tests for check_lua_blocks.py
```

GitHub Actions runs all of these on every push and pull request.

## Requirements

- Adobe Lightroom Classic (SDK 5+, for the floating window)
- One or more publish services configured in the catalog

## License

MIT
