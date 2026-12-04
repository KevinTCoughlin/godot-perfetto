# perfetto_trace

Game-side Perfetto tracing for Godot 4: the `PerfettoTrace` engine singleton.
See <https://github.com/KevinTCoughlin/godot-perfetto> for the API, how to
record a trace, and how to build the libraries that belong in `bin/`.

The plugin is optional. Enabling it adds:

- the `Trace` autoload, the same API that does nothing on a platform with no
  library;
- a **Perfetto** tab in the editor's Debugger panel, to record the running
  game and open the trace in the Perfetto UI.
