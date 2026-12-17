// SPDX-FileCopyrightText: 2026 Kevin Coughlin
//
// SPDX-License-Identifier: MIT

#pragma once

#include <godot_cpp/classes/global_constants.hpp>
#include <godot_cpp/classes/object.hpp>
#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_string_array.hpp>
#include <godot_cpp/variant/string.hpp>

#include <memory>
#include <mutex>

namespace perfetto {
class DynamicCategory;
class TracingSession;
} // namespace perfetto

namespace godot_perfetto {

class PerfettoCategory;
class PerfettoTrace;
class StreamWriter;

/// A slice that closes itself: `PerfettoTrace.scope()` opens it and it ends
/// when the last reference to this object goes, which for a local variable is
/// when the function returns, by whichever path.
///
/// It must be released on the thread that opened it.
class PerfettoScope : public godot::RefCounted {
	GDCLASS(PerfettoScope, godot::RefCounted)

public:
	PerfettoScope() = default;
	~PerfettoScope() override;

	/// End the slice now, before the object is released, adding `p_args` to
	/// its arguments. Later calls do nothing.
	void close(const godot::Dictionary &p_args = godot::Dictionary());
	bool is_open() const;

protected:
	static void _bind_methods();

private:
	friend class PerfettoTrace;
	friend class PerfettoCategory;
	bool open = false;
	/// Null for the `game` category.
	godot::Ref<PerfettoCategory> category;
};

/// The same events as PerfettoTrace, in a category of the game's own naming,
/// so a session can record `ai` and leave `net` out. Made by
/// `PerfettoTrace.category()`; keep it, as building one each call costs more
/// than the event.
class PerfettoCategory : public godot::RefCounted {
	GDCLASS(PerfettoCategory, godot::RefCounted)

public:
	PerfettoCategory();
	~PerfettoCategory() override;

	godot::String get_name() const;
	bool is_enabled() const;
	void begin(const godot::String &p_name, const godot::Dictionary &p_args = godot::Dictionary());
	void end(const godot::Dictionary &p_args = godot::Dictionary());
	godot::Ref<PerfettoScope> scope(const godot::String &p_name, const godot::Dictionary &p_args = godot::Dictionary());
	void instant(const godot::String &p_name, const godot::Dictionary &p_args = godot::Dictionary());
	void counter(const godot::String &p_name, double p_value, const godot::String &p_unit = godot::String());
	void begin_on(const godot::String &p_track, const godot::String &p_name, const godot::Dictionary &p_args = godot::Dictionary(), int64_t p_id = 0);
	void end_on(const godot::String &p_track, int64_t p_id = 0, const godot::Dictionary &p_args = godot::Dictionary());
	void instant_on(const godot::String &p_track, const godot::String &p_name, const godot::Dictionary &p_args = godot::Dictionary(), int64_t p_id = 0);

protected:
	static void _bind_methods();

private:
	friend class PerfettoTrace;
	std::unique_ptr<perfetto::DynamicCategory> category;
};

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

	/// The same events in a category named `p_name`, for a session to record
	/// or leave out by that name. Null for an empty name or one with a comma,
	/// an asterisk or a quote.
	godot::Ref<PerfettoCategory> category(const godot::String &p_name);

	/// Open a slice on the calling thread. `args` (String keys; bool, int,
	/// float or anything else as its text) appear as the slice's arguments.
	void begin(const godot::String &p_name, const godot::Dictionary &p_args = godot::Dictionary());
	/// Close the calling thread's innermost open slice. `args` are added to
	/// that slice's arguments: for what is known only at its end, such as a
	/// result or a count.
	void end(const godot::Dictionary &p_args = godot::Dictionary());
	/// Open a slice that ends when the returned object is released: keep it in
	/// a local variable and the slice lasts until the function returns. Null,
	/// and nothing to release, while no session is recording.
	godot::Ref<PerfettoScope> scope(const godot::String &p_name, const godot::Dictionary &p_args = godot::Dictionary());
	/// A point in time on the calling thread.
	void instant(const godot::String &p_name, const godot::Dictionary &p_args = godot::Dictionary());
	/// A sample of the process-wide counter track `p_name`. `p_unit` says
	/// what its values are in, for a trace viewer to label them with: `ns`,
	/// `bytes` and `count` are Perfetto's own; anything else (`ms`, `fps`,
	/// `°C`) is shown as written. Give a track the same unit every time.
	void counter(const godot::String &p_name, double p_value, const godot::String &p_unit = godot::String());

	/// Open a slice on the process-wide track `p_track`, not on a thread: for
	/// work that spans frames or threads (a level load, a request, a match).
	/// It may be closed from any thread. Slices on one track must nest; give
	/// overlapping ones (two downloads at once) different `p_id`s.
	void begin_on(const godot::String &p_track, const godot::String &p_name, const godot::Dictionary &p_args = godot::Dictionary(), int64_t p_id = 0);
	/// Close the innermost open slice of that track, adding `p_args` to its
	/// arguments.
	void end_on(const godot::String &p_track, int64_t p_id = 0, const godot::Dictionary &p_args = godot::Dictionary());
	/// A point in time on that track.
	void instant_on(const godot::String &p_track, const godot::String &p_name, const godot::Dictionary &p_args = godot::Dictionary(), int64_t p_id = 0);

	/// Make the next slice or instant the calling thread begins, in any
	/// category, a step of flow `p_id`. A trace viewer joins the steps of
	/// one flow with arrows, in order of time: from the slice that queued a
	/// job to the slice that ran it on another thread. Zero means no flow.
	void flow(int64_t p_id);

	/// Start an in-process recording into a ring buffer of `p_buffer_kb`, to
	/// be written to `p_path` (`user://` and `res://` work) by
	/// `stop_recording()`, or when the game quits. It records every category,
	/// or only those named in `p_categories`. With `p_streaming` the buffer
	/// is written to the file every second instead, so the trace holds the
	/// whole session however long it runs. ERR_ALREADY_IN_USE while one is
	/// running.
	godot::Error start_recording(const godot::String &p_path, int64_t p_buffer_kb = 16384,
			const godot::PackedStringArray &p_categories = godot::PackedStringArray(), bool p_streaming = false);
	/// Start the recording the game's own command line asks for, if it does:
	/// `--perfetto-trace=PATH`, with `--perfetto-buffer-kb=N`,
	/// `--perfetto-categories=A,B` and `--perfetto-streaming`, after the `--`
	/// that separates the game's arguments from the engine's.
	void start_from_command_line();
	/// Stop the recording and write the trace. ERR_DOES_NOT_EXIST when none
	/// is running, ERR_ALREADY_IN_USE when the one running was started from
	/// the editor's debugger tab, or ERR_FILE_CANT_WRITE (or the error opening
	/// the file) when any of the trace could not be written. A file cut short
	/// is left in place: what it holds still opens.
	godot::Error stop_recording();
	bool is_recording() const;

	/// Whether this build also offers its events to the system tracing
	/// service (Android and Linux).
	bool has_system_backend() const;
	/// The Perfetto SDK this library was built with, such as `v59.1`.
	godot::String get_sdk_version() const;

	/// The editor's Perfetto debugger tab talks to the running game through
	/// this: `start` [buffer_kb, categories], `stop` and `status`, answered
	/// with `perfetto:state` and, after a stop, the trace in
	/// `perfetto:trace_begin` / `trace_chunk` / `trace_end` messages.
	bool _debugger_capture(const godot::String &p_message, const godot::Array &p_data);

protected:
	static void _bind_methods();

private:
	godot::Error start_session(const godot::String &p_path, int64_t p_buffer_kb, const godot::PackedStringArray &p_categories,
			bool p_streaming);
	godot::Error stop_session(godot::PackedByteArray &r_bytes);
	bool is_recording_for_debugger() const;
	void send_debugger_state(godot::Error p_error) const;

	mutable std::mutex session_mutex;
	std::unique_ptr<perfetto::TracingSession> session;
	/// Empty while the recording is one the editor's debugger asked for.
	godot::String recording_path;
	/// Writes a streamed recording's trace to its file as it goes.
	std::unique_ptr<StreamWriter> stream;
};

/// Start the SDK and register the track-event data source. Once per process.
void initialize_tracing();
/// Stop the SDK's threads and close its sockets, so the library can be
/// unloaded. Nothing may emit an event afterwards.
void shutdown_tracing();

} // namespace godot_perfetto
