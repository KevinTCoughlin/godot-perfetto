// SPDX-FileCopyrightText: 2026 Kevin Coughlin
//
// SPDX-License-Identifier: MIT

#pragma once

#include <godot_cpp/classes/global_constants.hpp>
#include <godot_cpp/classes/object.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/string.hpp>

#include <memory>
#include <mutex>

namespace perfetto {
class TracingSession;
}

namespace godot_perfetto {

/// The game's side of a Perfetto trace: slices, instants and counters in the
/// `game` category, written through the Perfetto SDK's track-event data
/// source.
///
/// The events go wherever a tracing session asks for them. On Android and
/// Linux that includes the system tracing service (`traced`), so a trace
/// recorded with `perfetto` or `record_android_trace` shows the game's events
/// beside the scheduler, the GPU and, on a Perfetto engine template, the
/// engine's own events. On every platform `start_recording()` runs a session
/// inside the process and `stop_recording()` writes it to a file.
///
/// Registered as the engine singleton `PerfettoTrace`. Every method may be
/// called from any thread; `begin()` and `end()` pair up per thread.
class PerfettoTrace : public godot::Object {
	GDCLASS(PerfettoTrace, godot::Object)

public:
	PerfettoTrace();
	~PerfettoTrace() override;

	/// Whether any session is recording the `game` category now. Events cost
	/// one atomic load while this is false; check it before building a name
	/// or arguments that are expensive to make.
	bool is_enabled() const;

	/// Open a slice on the calling thread. `args` (String keys; bool, int,
	/// float or anything else as its text) appear as the slice's arguments.
	void begin(const godot::String &p_name, const godot::Dictionary &p_args = godot::Dictionary());
	/// Close the calling thread's innermost open slice.
	void end();
	/// A point in time on the calling thread.
	void instant(const godot::String &p_name, const godot::Dictionary &p_args = godot::Dictionary());
	/// A sample of the process-wide counter track `p_name`.
	void counter(const godot::String &p_name, double p_value);

	/// Start an in-process recording of the `game` category into a ring
	/// buffer of `p_buffer_kb`, to be written to `p_path` (`user://` and
	/// `res://` work) by `stop_recording()`. ERR_ALREADY_IN_USE while one is
	/// running.
	godot::Error start_recording(const godot::String &p_path, int64_t p_buffer_kb = 16384);
	/// Stop the recording and write the trace. ERR_DOES_NOT_EXIST when none
	/// is running, or the file error.
	godot::Error stop_recording();
	bool is_recording() const;

	/// Whether this build also offers its events to the system tracing
	/// service (Android and Linux).
	bool has_system_backend() const;
	/// The Perfetto SDK this library was built with, such as `v59.1`.
	godot::String get_sdk_version() const;

protected:
	static void _bind_methods();

private:
	mutable std::mutex session_mutex;
	std::unique_ptr<perfetto::TracingSession> session;
	godot::String recording_path;
};

/// Start the SDK and register the track-event data source. Once per process.
void initialize_tracing();
/// Stop the SDK's threads and close its sockets, so the library can be
/// unloaded. Nothing may emit an event afterwards.
void shutdown_tracing();

} // namespace godot_perfetto
