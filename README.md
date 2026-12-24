# godot-perfetto

Put your game's own events into a [Perfetto](https://perfetto.dev) trace:
slices, instants and counters, from GDScript, on a stock Godot 4 export
template.

```gdscript
PerfettoTrace.begin("spawn_wave", {"enemies": 40})
spawn_wave()
PerfettoTrace.end()

PerfettoTrace.counter("enemies", enemies.size())
PerfettoTrace.instant("checkpoint", {"gate": 3})


func plan_route() -> void:
	var _scope = PerfettoTrace.scope("plan_route")  # ends when the function returns
	...
```

Record on an Android phone and the game's slices sit on the game's thread
beside the scheduler, CPU frequency and the frame timeline, so "why was this
frame slow" can be read off one screen at [ui.perfetto.dev](https://ui.perfetto.dev).

**Status: early.** It works on Android (arm64, x86_64), Linux, Windows and
macOS, and is tested as described under [Testing](#testing). Android and
Linux can put the game's events in a system trace; Windows and macOS record
in-process to a file. The release has no iOS or web library: iOS builds in
CI but has not been run on a device.

## How this differs from Godot's own Perfetto support

Godot can be [built with Perfetto](https://docs.godotengine.org/en/stable/engine_details/development/profiling/perfetto.html),
and from 4.7 Perfetto export templates are published with each stable
release. Those record the engine's own events (`godot`) and, in a slower
`godot_scripting` category, script execution. They need that special template,
are documented for Android, and have no API for a script to add its own named
slices, arguments or counters.

This addon traces the events *your game* chooses to mark and needs no special
template. The two
combine: on a Perfetto template, one system trace holds the engine's `godot`
category and the game's `game` category (`configs/android.pbtxt` enables
both).

## Install

1. Download `godot-perfetto-VERSION.zip` from the
   [latest release](https://github.com/KevinTCoughlin/godot-perfetto/releases/latest)
   and unpack it at the root of your project: it holds one folder,
   `addons/perfetto_trace/`, with the libraries for every supported platform.
   Or [build them](#build) yourself.
2. That is all: the extension registers an engine singleton, `PerfettoTrace`.
   Nothing has to be enabled.

The **Perfetto Trace** plugin (Project Settings, Plugins) is optional. It adds
a [Perfetto tab](#recording-a-trace) to the editor's Debugger panel and the
`Trace` autoload described next.

### A game that also runs elsewhere

On a platform with no library (iOS, the web), `PerfettoTrace`
does not exist, and a script that names it does not compile there. For such a
game, enable the **Perfetto Trace** plugin (Project Settings, Plugins). It
adds an autoload, `Trace`, with the same methods: they go to the library
where there is one and do nothing where there is not.

```gdscript
Trace.begin("spawn_wave", {"enemies": 40})
spawn_wave()
Trace.end()
```

It costs one more GDScript call per event. `Trace.is_available()` says
whether the library loaded; `demo/demo.gd` is written this way. To name the
autoload yourself, add `addons/perfetto_trace/trace.gd` under Project
Settings, Globals, and leave the plugin off.

Godot still logs three errors at startup about the missing library on those
platforms. To silence them in an export, add
`addons/perfetto_trace/*.gdextension` to that preset's exclude filter.

The same filter on any other preset ships that export without tracing: the
library is not packed and the `Trace` calls do nothing. A release preset is
the usual place for it.

## API

Everything is on the `PerfettoTrace` singleton, in the category `game`.
Every method may be called from any thread. The editor's help (F1,
"PerfettoTrace") has the same reference.

| Method | What it does |
| --- | --- |
| `begin(name, args = {})` | Opens a slice on the calling thread. `args` show as the slice's arguments: bool, int and float keep their type, anything else is its text. |
| `end(args = {})` | Closes the calling thread's innermost open slice, adding `args` to its arguments (see [Arguments at the end](#arguments-at-the-end)). |
| `scope(name, args = {})` | Opens a slice and returns a `PerfettoScope` that closes it when released: hold it in a local and the slice ends when the function returns, early returns included. Null, with nothing allocated, while no session is recording. |
| `instant(name, args = {})` | A point in time on the calling thread. |
| `counter(name, value, unit = "")` | A sample of the process-wide counter track `name`, its values in `unit` (see [Counter units](#counter-units)). |
| `begin_on(track, name, args = {}, id = 0)` | Opens a slice on the named track `track`, not on a thread: for work that spans frames or threads (a level load, a request, a match). |
| `end_on(track, id = 0, args = {})` | Closes that track's innermost open slice, from any thread, adding `args` to its arguments. |
| `instant_on(track, name, args = {}, id = 0)` | A point in time on that track. |
| `is_enabled()` | Whether any session is recording `game` now. Check it before building an expensive name or `args`. |
| `category(name)` | A `PerfettoCategory`: the same event methods, in a category of your own naming. |
| `start_recording(path, buffer_kb = 16384, categories = [])` | Starts an in-process recording into a ring buffer; `user://` paths work. Every category, or only those named. |
| `stop_recording()` | Stops it and writes the trace file. A recording still running when the game quits is written then. |
| `is_recording()` | Whether an in-process recording is running. |
| `has_system_backend()` | Whether this build also offers events to the system tracing service (Android, Linux). |
| `get_sdk_version()` | The Perfetto SDK the library was built with. |

`begin()` and `end()` pair up per thread. Slices on one named track must
nest; give ones that overlap (two downloads at once) different `id`s, and each
gets a track of its own under the same name.

### Arguments at the end

Some of what a slice should say is known only when it ends: how many steps a
path took, whether a load hit the cache. Give it to `end()`:

```gdscript
PerfettoTrace.begin("find_path", {"from": start})
var path := find_path(start, goal)
PerfettoTrace.end({"steps": path.size(), "found": not path.is_empty()})
```

The trace keeps them with the end event, and a viewer shows them among the
slice's own arguments, beside those `begin()` gave, typed the same way. A key
given to both shows the value given to `end()`. `end_on(track, id, args)`,
a category's `end(args)` and a scope's `close(args)` take them too; a scope
released without `close()` ends with none. A flow set with `flow()` is never
taken by an end: it waits for the next slice or instant begun.

### Counter units

A counter's third argument says what its values are in. The trace keeps it
with the track, for a viewer to label the values with:

```gdscript
PerfettoTrace.counter("heap", heap_bytes, "bytes")
PerfettoTrace.counter("ping", ping_ms, "ms")
PerfettoTrace.counter("gpu_temp", celsius, "°C")
```

`ns`, `bytes` and `count` are written as Perfetto's own units; any other
text as it is. The value is written as given, never converted. A track is
found by its name alone, so give one track the same unit every time: the
unit goes with the track's description, which each thread writes again as it
records, and a track given two units keeps whichever of them the first
description in the trace has. In
`trace_processor` the unit is `counter_track.unit`, and
`scripts/summarize.py` prints it beside each counter.

### Categories

A session records or leaves out a category by name, so verbose
instrumentation can stay in the game and out of most traces:

```gdscript
var ai := PerfettoTrace.category("ai")  # keep it; do not make one per event

func think() -> void:
	ai.begin("plan")
	plan()
	ai.end()
```

`PerfettoTrace.start_recording(path, 16384, ["game"])` then leaves `ai` out,
and a system trace takes it with `scripts/record_android.sh -g ai`, or
`enabled_categories: "ai"` beside `"game"` in its config (`configs/*.pbtxt`
enable `game` only). A named category's events
cost about what `game`'s do (see the table below).

### Flows

A flow joins slices with arrows: the one that queued a job to the one that ran
it, on whatever thread or track each is.

```gdscript
PerfettoTrace.flow(job_id)  # the next slice or instant here is a step of it
PerfettoTrace.begin("queue_job")
PerfettoTrace.end()

# on the worker thread
PerfettoTrace.flow(job_id)
PerfettoTrace.begin("run_job")
```

Any integer but zero is an id. Steps that share one are joined in order of
time.

### Without marking anything

With the plugin enabled, the `Trace` autoload fills in what every trace wants
before the game has marked a thing. Each part has a switch under Project
Settings, **Perfetto Trace**:

| Setting | Default | In the trace |
|---|---|---|
| `automatic/frame_slices` | on | A `frame` slice per process frame on a **Frames** track, a `draw` slice while the rendering server draws on a **Render** track, an instant per physics tick. Category `frames`. |
| `automatic/monitors` | on | Godot's monitors as counters (next section), and the game's own `Performance.add_custom_monitor()` monitors as `custom.<name>`. |
| `automatic/render_times` | off | The main viewport's render time on the CPU and the GPU and the frame's setup time, in milliseconds. Turns on the viewport's measurement, which has a small cost. |
| `automatic/errors` | on | Every error and warning as an instant where it happened, with its message and source line. Category `log`. Godot 4.5 or newer. |
| `hitches/enabled` | off | See [Catching hitches](#catching-hitches). |

`scripts/summarize.py --frame frame` reads its frame times from those `frame`
slices. A system trace records the two categories when its config enables
them; `configs/*.pbtxt` do.

`PerfettoFrames` is the node behind the first row, for a game that would
rather add it itself and leave the plugin off.

### Godot's monitors as counters

`PerfettoMonitors` (`addons/perfetto_trace/perfetto_monitors.gd`) is a node
that samples Godot's performance monitors every frame while a session is
recording: frame rate, process and physics time, draw calls, primitives, node
and orphan counts, static and video memory, as `godot.*` counter tracks.

```gdscript
add_child(PerfettoMonitors.new())
```

Its `monitors` dictionary (`Performance.Monitor` to track name), `units`
(`Performance.Monitor` to [unit](#counter-units): `s` for the process and
physics times, `bytes` for memory, `fps` for the frame rate) and
`every_frames` are yours to change. The render times are in `ms`. A custom
monitor added as memory or time (`Performance.MONITOR_TYPE_MEMORY`, `_TIME`)
gets `bytes` or `s`, on a Godot that has those types.

## Recording a trace

**From outside, with the system tracing service (Android, Linux).** Nothing
to call in the game:

```bash
scripts/record_android.sh -p com.example.mygame -t 10 -o mygame.perfetto-trace
```

Add `-g NAME` for each named category to record too, and `-s SERIAL` when
more than one device is attached. It runs `perfetto` on the device with `configs/android.pbtxt` (the
game's events, scheduler, CPU frequency, frame timeline), starts the package,
and pulls the trace. Perfetto's own
[`record_android_trace`](https://perfetto.dev/docs/quickstart/android-tracing)
works too: enable the `track_event` data source with the `game` category.

`-x` adds a data source from `configs/extras/` to that recording:

| | In the trace | Needs |
|---|---|---|
| `-x cpu` | The game's call stacks, sampled 100 times a second: what the CPU was doing under a slice, down to engine and library functions. | `-p` |
| `-x heap` | Native allocations with the call stack that made them. The game runs slower while they are followed. | `-p`, and not with `-x cpu` |
| `-x power` | Battery charge, current and voltage, and the power rails on devices that report them. | |

Godot's stock Android templates, release included, are profileable from the
shell, so `cpu` and `heap` work on a release export as they do on a debug
one. The templates are stripped: frames inside the engine show as addresses
unless the trace is symbolized against an unstripped build.

**From inside, on any supported platform.** For a tester's device with no
cable, or a desktop:

```gdscript
PerfettoTrace.start_recording("user://session.perfetto-trace")
# ... later
PerfettoTrace.stop_recording()
```

The buffer is a ring (16 MiB unless you say otherwise): a long session keeps
its most recent events. Event names are written again on a period that
shortens with the buffer (a second at 8 MiB and up, an eighth of a second at
1 MiB, 10 ms at the smallest), so the buffer must hold more than that period's
events: one that turns over faster keeps events no viewer can name, and the
viewer drops them. At 100,000 events a second, 1 MiB is enough. This trace
holds the game's events only.

For a session too long for any buffer, pass `true` as a fourth argument,
`streaming`: the buffer is emptied into the file on that same period, the
trace holds everything up to about 8 MB of events a second, and what was
written survives a crash.

`stop_recording()` returns `OK` only when all of the trace was written,
synced and closed without an error (on macOS the sync reports errors but does
not flush the drive's own cache). On a full disk, or any other write that
fails, streamed or not, it returns `ERR_FILE_CANT_WRITE` and leaves the file
it cut short in place: it still opens, with the events written before the
failure. A streamed recording keeps recording after a failed write until it
is stopped, but what it records from then on is dropped. Trace files are
written with the C runtime rather than `FileAccess`, so a Windows path over
260 characters, or an Android location only Godot's Java file access can
reach, cannot hold one.

**From the command line, from the first frame.** A game started with
`--perfetto-trace=` after the `--` that separates its arguments from the
engine's is recording before its first script runs, and the trace is written
when it quits. For startup, and for benchmark runs in CI:

```bash
godot --path . -- --perfetto-trace=user://run.perfetto-trace
# also: --perfetto-buffer-kb=65536 --perfetto-categories=game,ai --perfetto-streaming
```

### Catching hitches

The slow frame worth a trace is the one nobody was recording. With
`hitches/enabled` on, the autoload keeps a recording running in a ring buffer
and, when a frame runs over `hitches/budget_ms` (50 by default), saves it
half a second later as `user://perfetto/hitch_<time>_<ms>ms.perfetto-trace`:
the trace holds the seconds before the hitch and the moment after it. The
newest `hitches/keep` (5) are kept. `hitches/buffer_kb` (8192) is how far back
each reaches.

```gdscript
Trace.hitches.hitch_saved.connect(func(path, frame_ms): print("saved ", path))
```

Saving writes the whole buffer and is itself a slow frame, so the frames
right after a save are not judged. While it runs it owns the game's one
in-process recording: `start_recording()` and the editor's Perfetto tab are
refused until `Trace.hitches.paused = true`. `PerfettoHitches` is the node,
for a game that adds one itself.

**From the editor, with no code in the game.** Enable the plugin and run the
project: the Debugger panel has a **Perfetto** tab.

- **Record** / **Stop** start and collect a recording in the running game
  over the debugger connection, so it works the same for a game on this
  machine and one deployed to a device with remote debug.
- **Buffer** and **Categories** (comma-separated; empty records them all) are
  the arguments of `start_recording()`.
- The trace is saved under `user://perfetto/`, the project's own data folder
  on the editor's machine. **Open in Perfetto UI** serves that one file on
  `127.0.0.1:9001` for a minute, to `ui.perfetto.dev` only, and opens the
  browser: the page reads the trace from this machine and uploads nothing.
  **Show in File Manager** is there for everything else.

It needs a debug build (a release export has no debugger connection; on a
phone, the Internet permission too, which the editor's one-click deploy adds
when "Deploy with Remote Debug" is on), and it
is a recording inside the game: on Android, a system trace from
`scripts/record_android.sh` is still the one with scheduler and frame data.
While the tab is recording, the game's own `stop_recording()` returns
`ERR_ALREADY_IN_USE` and leaves it alone.

Open either file at [ui.perfetto.dev](https://ui.perfetto.dev), or query it
with [`trace_processor`](https://perfetto.dev/docs/analysis/trace-processor):

```sql
select name, count(*) as n, avg(dur) / 1000 as avg_us, max(dur) / 1000 as max_us
from slice where category = 'game' group by name order by max_us desc;
```

### From the terminal

`scripts/summarize.py` prints the same kind of answer without a viewer: every
slice with its count, total, median, 95th percentile and longest, every
counter's range, and, given the slice that wraps a frame, the frames over
budget and what the worst ones spent their time on.

```console
$ scripts/summarize.py demo.perfetto-trace --frame demo_frame --categories game --worst 3
Slices (ms)
  category  name        count     total    median       p95   longest
  game      demo_frame    378  1395.953     3.748     6.301    10.284
  game      sort          378  1090.647     2.927     5.126     8.547
  game      move          378   264.076     0.715     1.144     1.583
  game      draw          378   215.074     0.606     0.927     1.110
  ...
Frames (demo_frame): 378, 0 over 16.67 ms; median 3.748, p99 6.542, longest 10.284 ms
  10.284 ms at 6.539 s: sort 8.547, move 1.583
  6.863 ms at 7.186 s: sort 5.160, move 1.394
  6.618 ms at 7.735 s: sort 5.434, move 1.055
```

That is the demo on a Pixel 10 (rows trimmed). It needs Python 3.9+ and
`trace_processor_shell`, which `scripts/fetch_tools.sh` downloads for Linux
x86_64; elsewhere pass `--trace-processor`.

With the `Trace` autoload's own frame slices, `--frame frame` needs no
marking in the game, and the worst frames list the outermost slices any thread
began while each ran.

#### As a check in CI

A benchmark scene, a recording from the command line, and a failing exit when
it got slower:

```bash
# The game quits itself. An absolute path puts the trace here, not in user://.
godot --headless --path . -- --perfetto-trace="$PWD/bench.perfetto-trace"
# Fails on any frame over the budget, or on anything 20% slower than main's
# run; bench.json is this run's numbers, the next baseline.
scripts/summarize.py bench.perfetto-trace --frame frame \
    --max-over 0 \
    --baseline main.json --tolerance 20 \
    --json bench.json
```

`--baseline` compares the frame time (median and 99th percentile) and each
slice's median with a `--json` file from an earlier run. Differences under
0.05 ms and slices seen fewer than five times are left out as noise. Compare
runs from the same machine: a CI runner's speed varies more than 20% from one
job to the next, so a baseline kept in the repository will fail by chance.
Record both sides in one job (the base commit, then the change) or use a
generous tolerance.

## What an event costs

Measured from GDScript calling the singleton on Godot 4.7.2, in nanoseconds
per `begin()` + `end()` pair unless the row says otherwise. Desktop is a Ryzen
AI 7 PRO 350 (`tests/bench.gd`, the range of three runs). The phones ran the
demo's BENCH button: a Pixel 10 (two runs that agreed within 3%) and a Galaxy
S24 (the range of three).

| | Desktop | Pixel 10 | Galaxy S24 |
| --- | --- | --- | --- |
| No session recording | 200 to 400 | 320 | 420 to 450 |
| No session, as one `scope()` | 150 to 350 | 190 | 310 to 380 |
| Recording | 400 to 850 | 710 | 970 to 1040 |
| Recording, with two arguments | 900 to 1650 | 2050 | 2670 to 2740 |
| Recording, with two arguments to `end()` | 920 to 950 | not measured | not measured |
| Recording, as one `scope()` | 750 to 1100 | 1360 | 1820 to 1920 |
| Recording, `begin_on()` + `end_on()` | 600 to 900 | 1280 | 1700 to 1770 |
| Recording, in a named category | 450 to 700 | 780 | 1100 to 1210 |

Most of the no-session cost is the GDScript calls themselves. A dictionary
written in the call is built before the call, recording or not: two arguments
to `end()` with no session cost about 370 ns. Check `is_enabled()` first
where that matters. Tens or
hundreds of slices a frame are fine; one per entity in a loop of thousands is
not.

## Build

Requirements: CMake 3.22+, a C++17 compiler, and Ninja or Make (on Windows,
Visual Studio and Git Bash to run the script); for Android, an NDK
(`ANDROID_NDK_HOME`, or the newest under `$ANDROID_HOME/ndk`). CMake downloads
godot-cpp and the Perfetto SDK, both pinned.

```bash
scripts/build.sh -t editor                      # this machine, for the editor
scripts/build.sh -t template_release            # this machine's exports
scripts/build.sh -t template_debug --android    # Android arm64, debug exports
scripts/build.sh -t template_release --android  # Android arm64, release exports
scripts/build.sh -t template_release --android x86_64
```

Libraries land in `addons/perfetto_trace/bin/`, about 2 MB each on Linux and
Android. On macOS the one library is universal (arm64 and x86_64); on Windows
set `WINDOWS_ARCH=ARM64` to build for Windows on Arm.

`scripts/package.sh VERSION` packs the addon folder, the libraries built so
far and the licenses of what they contain into `dist/godot-perfetto-VERSION.zip`.
The `Package` workflow does the same for every library the addon names (Linux
and Windows on x86_64 and arm64, Android arm64 and x86_64, macOS universal),
then tries the zip the way a download is used: `scripts/smoke_zip.sh ZIP`
unpacks it into a new, empty project with the plugin enabled, opens that in a
headless editor and records a trace from a script, on Godot 4.4.1, 4.7.2 and 4.8.
On a `v*` tag the workflow also checks the tag against `plugin.cfg` and
attaches the zip to a draft release, with that version's section of
`CHANGELOG.md` as its notes.

### iOS

Experimental, and not in the released zip: `scripts/build.sh --ios` (on a Mac
with Xcode) compiles and links an arm64 device library, and CI does so on
every change, but nobody has loaded it on an iPhone. It records in-process
only, as on Windows and macOS. To try it, build `template_debug` and
`template_release` and add to the `[libraries]` section of
`addons/perfetto_trace/perfetto_trace.gdextension`:

```ini
ios.debug.arm64 = "res://addons/perfetto_trace/bin/libperfetto_trace.ios.template_debug.arm64.dylib"
ios.release.arm64 = "res://addons/perfetto_trace/bin/libperfetto_trace.ios.template_release.arm64.dylib"
```

Until someone has, use the `Trace` autoload on iOS: with no library its calls
do nothing.

## Demo

`demo/demo.tscn` bounces a few hundred squares and traces each part of its
frame, with a `waves` track of its own, Godot's monitors as counters, and
finer slices in a `demo.detail` category that a trace leaves out unless asked. Tap
to add a wave; BENCH measures what an event costs on that device; RECORD writes five seconds to `user://`. To run it
on a phone, export the `Android` preset in `export_presets.cfg` after
building the Android library.

## Testing

`scripts/run_tests.sh` (needs the `editor` library and Godot on `PATH`, or
`GODOT=`) records a known set of events twice and checks each trace with
Perfetto's `trace_processor_shell`: slice names and nesting, a worker
thread's slice on its own thread, argument types, arguments given at a slice's
end (by `end()`, `end_on()` from another thread, a category and a scope's
`close()`), counter samples and units,
scopes ended by a return, named-track slices closed from another thread, a monitor
sample, a named category, the `Trace` autoload (that it has every method the
library binds, and that all of them are harmless with no library). It also checks a flow between two
threads (and that one whose event is not recorded goes no further), a
recording limited to one category, a streamed one (in its file before the
stop), one left running when the game quits, one asked for on the command
line, and that `scripts/summarize.py` reads the trace. On Linux, recordings
to a 64 KiB tmpfs (in a user namespace, or through passwordless `sudo`) must
fail their stop, streamed or not. A game of edge cases checks counter values
at the limits of a double (NaN, infinities), named-track ids at the limits of
an int, flows handed to threads that start and end, recordings started three
times in a row that each read on their own, and 800 KB sent in about a second
to a 64 KiB buffer: as a ring the newest events read, streamed every one of
them is in the file. Another puts 5,000 slices on tracks with new ids and
1,500 counters with new names into one second: its thread must start its
incremental state over at least five times, and every slice and counter
must still read.

A game that runs real frames checks what the autoload adds by itself (frame
slices, physics ticks, a custom monitor, a warning as an instant on Godot 4.5
or newer) and the hitch recorder: three slow frames saved with the slice that
caused them, the oldest trace deleted, nothing saved from smooth frames, and
the recording handed over while paused. The `draw` slices and the render
times need a window and are not in the tests.

It then plays the editor to a second game process: a recording started,
stopped and collected over a debugger connection, first by raw messages and
then by pressing the Perfetto tab's own controls, with a buffer small enough
to wrap; and the file server behind **Open in Perfetto UI** (preflight, CORS
origin, one file, stops after serving it).

1. In-process, to a file.
2. Through a private `traced`, recorded by the `perfetto` command line: the
   path a system trace takes.

CI runs both on Linux (Godot 4.4.1, 4.7.2 and 4.8) and the first on Windows and
macOS (4.8): the second needs Perfetto's Linux tracing service. Nobody has
used the Windows or macOS library outside CI.

A separate **Godot trial** workflow can be run by hand on Linux against a later
snapshot (4.9-dev1 from `godotengine/godot-builds` by default). It uses the
same `scripts/install_godot.sh` and `scripts/run_tests.sh` path as CI, is not
part of the required matrix, and does not run on push or pull requests.

`scripts/fuzz.sh` builds `tests/fuzz/track_event_fuzz.cpp` with clang,
libFuzzer, ASan and UBSan, and runs it: the SDK calls the library makes, with
fuzzed names, ids, units, values, flows and arguments (on ends too), recorded
in one or two sessions, and each trace decoded again must hold exactly those
events. Pass
libFuzzer's own options after `--`, e.g. `-- -max_total_time=180 -jobs=4`.

By hand, on a Pixel 10 (Android 17, stock Godot 4.7.2 template): a system
trace recorded with `scripts/record_android.sh` held the demo's slices and
counters on the game thread beside scheduler and frame-timeline data, and the
demo's RECORD button wrote a readable trace. The same demo exported on
Godot's own Perfetto template (4.7.2, debug) put the engine's `godot` slices
(9,686 in six seconds) and the game's in one trace; with `godot_scripting`
enabled as well, 573,597 script-call slices. The demo's `demo.detail`
category stayed out of a default system trace and arrived with
`-g demo.detail`.

On a Galaxy S24 (Android 17, the same stock template): a system trace held the
demo's slices, its `waves` track, `demo.detail` and the monitor counters at
120 frames a second, and the RECORD button wrote a readable trace.

All of that was debug exports. A release export (`template_release`, signed
with a debug key) on both phones put the same slices and counters in a system
trace.

The automatic `frame`, `draw` and `physics_tick` events were in the Pixel 10's
system traces at 60 frames a second. There, `-x cpu` put sampled call stacks in the trace from a debug
export and from a release one; `-x heap` put 38,672 sampled allocations in
one and slowed the demo to about a third of its frame rate while it did;
`-x power` put the battery counters and the Pixel's power rails in. `cpu` and
`heap` in one recording left every CPU sample without a stack, so the script
refuses the pair. The device log (`android.log`) recorded nothing on this
retail build, so there is no `-x logcat`. A release export with the
`.gdextension` exclude filter held no library.

The Perfetto tab was loaded in a headless editor (it is added to the debugger
session without errors) and its controls are driven by the tests, on a
desktop and against the demo on the Pixel 10 over `adb reverse`: four seconds
recorded from the tab's controls came back with the demo's slices and monitor
counters at 60 frames a second. Nobody has clicked it in the editor's window
yet, or opened a trace in a browser from it.

To repeat the phone check, give the demo a debug export with the Internet
permission and remote debug to `tcp://127.0.0.1:6117` (the editor's one-click
deploy does both, to its own port), then:

```bash
adb reverse tcp:6117 tcp:6117
PERFETTO_TEST_ATTACH=1 godot --headless --path . --script res://tests/debugger_test.gd
# start the game on the phone within 30 seconds
```

Not tested: the class reference showing in the editor's help (it is compiled
into the editor library; nothing looks at the help page), Godot versions other
than 4.7.2 outside CI, the Android x86_64
build on a device or emulator, Linux arm64.

## Limits

- No Asset Library entry.
- No web build, and iOS is a build nobody has run (see [iOS](#ios)).
- Windows and macOS have no system tracing service to offer events to:
  `start_recording()` is the way to a trace there.
- The system backend needs a tracing service to talk to. Android runs one by
  default from version 11; a Linux desktop usually does not (the tests start
  their own).

## License

MIT for this repository. The built library contains the Perfetto SDK
(Apache-2.0); see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Not
affiliated with or endorsed by Google or the Godot Foundation.
