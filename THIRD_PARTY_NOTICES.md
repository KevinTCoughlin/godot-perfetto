# Third-party notices

The library built from this repository links the following. Neither is
vendored here: CMake fetches both at configure time, pinned.

| Component | Version | License | Use |
| --- | --- | --- | --- |
| [Perfetto SDK](https://github.com/google/perfetto) | v59.1 (`perfetto-cpp-sdk-src.zip`, checked by SHA-256) | Apache-2.0 | The tracing library: track events, the in-process and system backends |
| [godot-cpp](https://github.com/godotengine/godot-cpp) | `godot-4.4.1-stable` | MIT | GDExtension C++ bindings |

A distributed build of `libperfetto_trace` contains Perfetto code. Ship
Perfetto's `LICENSE` (in the SDK archive) with it.

Perfetto is a Google open source project. This addon is not affiliated with
or endorsed by Google or the Godot Foundation.
