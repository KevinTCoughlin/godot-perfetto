# perfetto_trace

Game-side Perfetto tracing for Godot 4: the `PerfettoTrace` engine singleton.
See <https://github.com/KevinTCoughlin/godot-perfetto> for the API, how to
record a trace, and how to build the libraries that belong in `bin/`.

Enable the plugin only if the game also runs on a platform with no library:
it adds the `Trace` autoload, the same API that does nothing there.
