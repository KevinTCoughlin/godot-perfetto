# Changelog

Notable changes, newest first. Versions follow [semantic versioning](https://semver.org);
before 1.0 a minor version may change the API.

## Unreleased

- A thread that only ends slices begun on another (`end_on()` for requests a
  worker finishes, each with its own `id`) was left out of the limit on how
  many tracks a thread remembers, so in a system recording that never clears
  incremental state each such end was slower than the last. An end describes
  its track to the trace as a begin does; it now counts towards the limit.
- After the SDK dropped packets (a burst that outran its 256 KiB shared
  memory, as the stress test's odd input can), later events on that thread
  stayed unreadable until the session next cleared incremental state, up to
  a second later. A loaded runner could delay that clear further, and the
  macOS tests then missed `after_odd` and `flow step`. The next event on the
  thread now writes the names again as soon as the writer reports a drop.
- An opt-in Linux workflow tries the tests on a later Godot snapshot
  (4.9-dev1 by default). Required CI still runs 4.4.1, 4.7.2 and 4.8, and
  godot-cpp stays pinned to 4.4.1.
- Slices on a named track with a new `id` each time (a request id, say), or
  counters with ever new names, made every such event slower for the rest
  of a system recording whose config never clears incremental state (no
  `incremental_state_config`, as in `record_android_trace`'s own config).
  The SDK keeps each track a thread has described in a sorted array, which
  grew by one entry per id and was moved on each insert: an event took 4 µs
  at the start and 96 µs after a million ids. A thread now starts its
  incremental state over once it has described 1,024 tracks, as a session's
  own periodic clear does, which writes the thread's and those tracks'
  descriptions again.
- `end(args)`, `end_on(track, id, args)` and a scope's `close(args)`: a slice
  can be given arguments when it ends, for what is known only then (a result,
  a count, a cache hit), on `PerfettoTrace`, `PerfettoCategory`,
  `PerfettoScope` and the `Trace` autoload. A viewer shows them among the
  slice's arguments, beside those `begin()` gave; a key given to both shows
  the value given at the end. Calls without them are written as before.
- A streamed recording (`streaming`) lost events whenever more than its
  buffer arrived within a second: the buffer was written to the file once a
  second and the ring overwrote the rest unread, so a 64 KiB stream of a
  2 MB/s burst kept only its last tenth. It is now emptied on the same
  period as the event names are written again, which keeps up with about
  8 MB/s at any buffer size.
- `counter(name, value, unit)`: a counter track can say what its values are
  in (`ms`, `bytes`, `fps`, `°C`, ...), on `PerfettoTrace`,
  `PerfettoCategory` and the `Trace` autoload. `ns`, `bytes` and `count` are
  written as Perfetto's own units, anything else as text; the value is not
  converted. The unit is `counter_track.unit` in the trace processor, and
  `scripts/summarize.py` prints it beside each counter. Without one a
  counter is written as before.
- `PerfettoMonitors` gives Godot's monitors their units: `s` for the
  process and physics times, `bytes` for memory, `fps` for the frame rate,
  `ms` for the render times, set in its new `units` dictionary. A custom
  monitor added as memory or time gets `bytes` or `s` where Godot reports
  the type. The track names are unchanged.
- `scripts/summarize.py` stopped with a `UnicodeEncodeError` on Windows when
  its output went to a pipe or a file and a name held a character outside
  the ANSI code page, such as an emoji; other non-ASCII text came out in that
  code page. It now always writes UTF-8.
- `scripts/summarize.py` stopped with a `ValueError` on a counter whose
  samples were all NaN (the trace processor reads them as NULL). Its range
  now prints as `-`.
- PerfettoHitches could delete the trace it had just saved, before
  `hitch_saved` named it. Traces are pruned oldest first by name, and the
  names order by time only to the second: within one they order by the
  frame's milliseconds, so a 120 ms hitch saved after a 300 ms one in the
  same second counted as the older. A `perfetto_trace/hitches/keep` below 1
  deleted it every time. The trace just saved is now never pruned, and
  `keep` counts as at least 1.
- A `perfetto_trace/hitches/buffer_kb` outside 64 to 1048576 (the project
  setting is not held to the inspector's range) recorded nothing and logged
  an error every second. It is now clamped to that range.
- The Perfetto tab names a saved trace after the second it was saved in, so
  a second trace saved within that second replaced the first. It is now
  saved beside it with `_2` (then `_3`, ...) added to its name, as hitches'
  traces are.
- The Perfetto tab hands a saved trace to ui.perfetto.dev from
  127.0.0.1:9001 for up to a minute. That server now answers only requests
  whose `Host` header names 127.0.0.1:9001. Before, a web page open in the
  browser that pointed its own domain at 127.0.0.1 (DNS rebinding) could read
  the trace, whose name is the time it was saved; CORS does not stop a page
  reading its own origin.
- A request holding bytes outside ASCII logged a Unicode error in the
  editor's Output on every frame until the request ended, and one that never
  ended was kept, growing, for the whole minute. Requests are now read as
  ASCII. One holding a NUL byte is refused with 400, and one past 8 KiB
  without an end is refused with 431.

## 0.3.0

- `stop_recording()` returned `OK` for a trace that a full disk had cut
  short. A streamed recording's write errors were dropped (the SDK wrote its
  file and kept the errors to itself), and a recording kept in memory lost
  the error from its last write, when the file was closed. Both now return
  `ERR_FILE_CANT_WRITE` and log the path; the file cut short is left in place
  and opens with what it holds. A streamed recording keeps recording after a
  failed write until it is stopped, but drops what it records from then on.
- Every `stop_recording()` now syncs the trace file before closing it, so a
  write the disk refuses late is reported. That adds the time of one sync to
  each stop: a few milliseconds for 8 MiB on an NVMe drive.
- A recording kept in memory that cannot open its file returns
  `ERR_FILE_NOT_FOUND`, `ERR_FILE_NO_PERMISSION` or `ERR_FILE_CANT_OPEN`, as
  before. Trace files are no longer written through `FileAccess`, so a
  Windows path over 260 characters or an Android location only Godot's Java
  file access reaches cannot hold one.
- A ring buffer that turned over within a second came back with no events
  at all: event names were only written again once a second. The period now
  shortens with the buffer size.
- `scripts/summarize.py` failed on a trace with a slice or counter whose
  name held a double quote: the trace processor's CSV leaves those quotes
  unescaped, so the row split and the script stopped with a `ValueError`.
- The editor's Perfetto tab said a trace was saved when a full disk had cut
  its file short. It now checks the file's length after writing and shows
  "Could not write" instead.
- Tested on Godot 4.8 (4.8-stable): CI runs the tests on 4.4.1, 4.7.2 and
  4.8 on Linux and on 4.8 on Windows and macOS. The minimum stays 4.4.

## 0.2.0

- `PerfettoTrace.flow(id)`: arrows that join slices across threads and
  tracks.
- `start_recording(..., streaming = true)`: the trace is written to its file
  as it runs, for sessions longer than a buffer.
- `--perfetto-trace=PATH` on the game's command line records from before the
  first script runs.
- With the plugin enabled, the `Trace` autoload adds frame slices
  (`PerfettoFrames`), Godot's and the game's custom monitors, and errors and
  warnings as instants (Godot 4.5+), each with a project setting. Render
  times as counters are an option.
- `PerfettoHitches`: a recording kept running that is saved when a frame runs
  over budget.
- `configs/*.pbtxt` enable the `frames` and `log` categories.
- `scripts/summarize.py --max-over N`, `--json OUT` and `--baseline JSON`: a
  failing exit when frames run over budget or a run is slower than an earlier
  one. The worst frames of the autoload's `frame` slices list the work inside
  them.
- `scripts/build.sh --ios`: an arm64 iOS library that builds in CI and has
  not been run on a device; not in the zip.
- `scripts/record_android.sh -x cpu|heap|power`: sampled call stacks, native
  allocations, and battery and power rails in the same trace.

## 0.1.0

The first release.

### The `PerfettoTrace` singleton

- `begin()` / `end()`, `instant()` and `counter()` in the `game` category,
  with arguments from a Dictionary.
- `scope()`: a slice that ends when the returned `PerfettoScope` is released.
- `begin_on()` / `end_on()` / `instant_on()`: events on a named,
  process-wide track, for work that spans frames or threads.
- `category(name)`: the same methods in a category of the game's own naming
  (`PerfettoCategory`).
- `start_recording(path, buffer_kb, categories)` / `stop_recording()`: an
  in-process recording to a file. One still running when the game quits is
  written then.
- On Android and Linux the events are also offered to the system tracing
  service, so a system trace holds them beside scheduler and frame data.
- A class reference in the editor's help.

### GDScript in the addon

- `PerfettoMonitors`: Godot's performance monitors as counter tracks.
- `trace.gd`, and a plugin that adds it as the `Trace` autoload: the same
  API, doing nothing on a platform with no library.

### In the editor

- A **Perfetto** tab in the Debugger panel (with the plugin enabled): record
  the running game over the debugger connection, with a buffer size and
  categories, save the trace, and open it in the Perfetto UI. No code in the
  game.

### Tools

- `scripts/record_android.sh`: record a system trace on a device.
- `scripts/summarize.py`: slice statistics, counter ranges and the worst
  frames, from the terminal.
- `scripts/build.sh`, `scripts/package.sh` and a `Package` workflow that
  builds every library into one zip, and tries that zip in a new project
  (`scripts/smoke_zip.sh`).

### Platforms

Android (arm64, x86_64), Linux (x86_64, arm64), Windows (x86_64, arm64) and
macOS (universal). Godot 4.4 or newer. Built with Perfetto SDK v59.1.
