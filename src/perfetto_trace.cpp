// SPDX-FileCopyrightText: 2026 Kevin Coughlin
//
// SPDX-License-Identifier: MIT

#include "perfetto_trace.h"

#include "trace_categories.h"

#include <godot_cpp/classes/engine_debugger.hpp>
#include <godot_cpp/classes/engine.hpp>
#include <godot_cpp/classes/file_access.hpp>
#include <godot_cpp/classes/os.hpp>
#include <godot_cpp/classes/project_settings.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/char_string.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_string_array.hpp>
#include <godot_cpp/variant/utility_functions.hpp>
#include <godot_cpp/variant/variant.hpp>

#include <fcntl.h>
#include <sys/stat.h>
#ifdef _WIN32
#include <io.h>
#include <share.h>
#else
#include <unistd.h>
#endif

#include <algorithm>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

PERFETTO_TRACK_EVENT_STATIC_STORAGE_IN_NAMESPACE(godot_perfetto);

using namespace godot;

namespace godot_perfetto {

namespace {

constexpr int64_t MIN_BUFFER_KB = 64;
constexpr int64_t MAX_BUFFER_KB = 1024 * 1024;
constexpr int64_t DEFAULT_BUFFER_KB = 16384;
constexpr int64_t DEBUGGER_CHUNK_BYTES = 256 * 1024;
// How often each thread writes its event names and track descriptions again;
// see incremental_state_period_ms().
constexpr int64_t MAX_INCREMENTAL_STATE_PERIOD_MS = 1000;
constexpr int64_t MIN_INCREMENTAL_STATE_PERIOD_MS = 10;
constexpr uint32_t STREAMING_WRITE_PERIOD_MS = 1000;

// The descriptions must be written again before the ring buffer wraps, or a
// reader drops every event the thread recorded since: a 1 MiB buffer at 100k
// events a second wrapped in about 0.25 s, so a 1 s period left traces empty.
// An eighth of a millisecond per KiB keeps up with about 8 MB/s of events.
uint32_t incremental_state_period_ms(int64_t p_buffer_kb) {
	return static_cast<uint32_t>(std::clamp<int64_t>(p_buffer_kb / 8, MIN_INCREMENTAL_STATE_PERIOD_MS, MAX_INCREMENTAL_STATE_PERIOD_MS));
}

#if defined(__ANDROID__) || defined(__linux__)
constexpr bool SYSTEM_BACKEND = true;
#else
constexpr bool SYSTEM_BACKEND = false;
#endif

perfetto::DynamicString dynamic(const CharString &p_utf8) {
	return perfetto::DynamicString(p_utf8.get_data(), static_cast<size_t>(p_utf8.length()));
}

/// The flow PerfettoTrace.flow() asked the calling thread's next slice or
/// instant to be a step of. Zero for none.
thread_local uint64_t pending_flow = 0;

/// The pending flow, then the dictionary as the event's debug annotations,
/// shown as its arguments.
void add_args(perfetto::EventContext &p_ctx, const Dictionary &p_args) {
	if (pending_flow != 0) {
		perfetto::Flow::ProcessScoped(pending_flow)(p_ctx);
	}
	const Array keys = p_args.keys();
	for (int64_t i = 0; i < keys.size(); i++) {
		const Variant value = p_args[keys[i]];
		const CharString key = String(keys[i]).utf8();
		auto *annotation = p_ctx.event()->add_debug_annotations();
		annotation->set_name(key.get_data(), static_cast<size_t>(key.length()));
		switch (value.get_type()) {
			case Variant::BOOL:
				annotation->set_bool_value(static_cast<bool>(value));
				break;
			case Variant::INT:
				annotation->set_int_value(static_cast<int64_t>(value));
				break;
			case Variant::FLOAT:
				annotation->set_double_value(static_cast<double>(value));
				break;
			default: {
				const CharString text = String(value).utf8();
				annotation->set_string_value(text.get_data(), static_cast<size_t>(text.length()));
			} break;
		}
	}
}

/// The process-wide track `p_track`, told apart from others of that name by
/// `p_id`.
perfetto::NamedTrack named_track(const CharString &p_track, int64_t p_id) {
	return perfetto::NamedTrack(dynamic(p_track), static_cast<uint64_t>(p_id));
}

} // namespace

void initialize_tracing() {
	perfetto::TracingInitArgs args;
	args.backends = perfetto::kInProcessBackend;
	if (SYSTEM_BACKEND) {
		args.backends |= perfetto::kSystemBackend;
	}
	// The game only produces events; nothing here reads a system trace.
	args.enable_system_consumer = false;
	// The SDK narrates every session on stderr. Keep its errors, as Godot's.
	args.log_message_callback = [](perfetto::LogMessageCallbackArgs p_log) {
		if (p_log.level >= perfetto::base::kLogError) {
			ERR_PRINT(vformat("Perfetto: %s (%s:%d)", String::utf8(p_log.message), String::utf8(p_log.filename), p_log.line));
		}
	};
	perfetto::Tracing::Initialize(args);
	godot_perfetto::TrackEvent::Register();
}

void shutdown_tracing() {
	// The SDK runs a thread of its own. Left alive it would return into this
	// library after Godot unloads it at exit.
	perfetto::Tracing::Shutdown();
}

// Each event macro ends by dropping the pending flow: an event that was not
// recorded must not leave it for a later one.
//
// The SDK's event macros look a string literal up at compile time and take a
// DynamicCategory at run time, so the bodies shared by the `game` category
// (PerfettoTrace) and named ones (PerfettoCategory) are macros too.
// NOLINTBEGIN(cppcoreguidelines-macro-usage)
#define GP_BEGIN(m_category, m_name, m_args) \
	do { \
		const CharString gp_name = (m_name).utf8(); \
		if ((m_args).is_empty() && pending_flow == 0) { \
			TRACE_EVENT_BEGIN(m_category, dynamic(gp_name)); \
		} else { \
			TRACE_EVENT_BEGIN(m_category, dynamic(gp_name), \
					[&m_args](perfetto::EventContext p_ctx) { add_args(p_ctx, m_args); }); \
		} \
		pending_flow = 0; \
	} while (false)

#define GP_INSTANT(m_category, m_name, m_args) \
	do { \
		const CharString gp_name = (m_name).utf8(); \
		if ((m_args).is_empty() && pending_flow == 0) { \
			TRACE_EVENT_INSTANT(m_category, dynamic(gp_name)); \
		} else { \
			TRACE_EVENT_INSTANT(m_category, dynamic(gp_name), \
					[&m_args](perfetto::EventContext p_ctx) { add_args(p_ctx, m_args); }); \
		} \
		pending_flow = 0; \
	} while (false)

#define GP_BEGIN_ON(m_category, m_track, m_id, m_name, m_args) \
	do { \
		const CharString gp_track = (m_track).utf8(); \
		const CharString gp_name = (m_name).utf8(); \
		if ((m_args).is_empty() && pending_flow == 0) { \
			TRACE_EVENT_BEGIN(m_category, dynamic(gp_name), named_track(gp_track, m_id)); \
		} else { \
			TRACE_EVENT_BEGIN(m_category, dynamic(gp_name), named_track(gp_track, m_id), \
					[&m_args](perfetto::EventContext p_ctx) { add_args(p_ctx, m_args); }); \
		} \
		pending_flow = 0; \
	} while (false)

#define GP_INSTANT_ON(m_category, m_track, m_id, m_name, m_args) \
	do { \
		const CharString gp_track = (m_track).utf8(); \
		const CharString gp_name = (m_name).utf8(); \
		if ((m_args).is_empty() && pending_flow == 0) { \
			TRACE_EVENT_INSTANT(m_category, dynamic(gp_name), named_track(gp_track, m_id)); \
		} else { \
			TRACE_EVENT_INSTANT(m_category, dynamic(gp_name), named_track(gp_track, m_id), \
					[&m_args](perfetto::EventContext p_ctx) { add_args(p_ctx, m_args); }); \
		} \
		pending_flow = 0; \
	} while (false)

#define GP_END_ON(m_category, m_track, m_id) \
	do { \
		const CharString gp_track = (m_track).utf8(); \
		TRACE_EVENT_END(m_category, named_track(gp_track, m_id)); \
	} while (false)

#define GP_COUNTER(m_category, m_name, m_value) \
	do { \
		const CharString gp_name = (m_name).utf8(); \
		TRACE_COUNTER(m_category, perfetto::CounterTrack(dynamic(gp_name)), m_value); \
	} while (false)
// NOLINTEND(cppcoreguidelines-macro-usage)

// --- PerfettoScope

PerfettoScope::~PerfettoScope() {
	close();
}

void PerfettoScope::close() {
	if (!open) {
		return;
	}
	open = false;
	if (category.is_valid()) {
		category->end();
	} else {
		TRACE_EVENT_END("game");
	}
}

bool PerfettoScope::is_open() const {
	return open;
}

void PerfettoScope::_bind_methods() {
	ClassDB::bind_method(D_METHOD("close"), &PerfettoScope::close);
	ClassDB::bind_method(D_METHOD("is_open"), &PerfettoScope::is_open);
}

// --- PerfettoCategory
//
// Each method hands the SDK's macros a copy of the category. They evaluate
// their argument in a constant expression to tell a literal from a
// DynamicCategory, and clang accepts neither a reference nor a member there.

PerfettoCategory::PerfettoCategory() = default;
PerfettoCategory::~PerfettoCategory() = default;

String PerfettoCategory::get_name() const {
	return category ? String::utf8(category->name.c_str()) : String();
}

bool PerfettoCategory::is_enabled() const {
	if (!category) {
		return false;
	}
	const perfetto::DynamicCategory named = *category;
	return TRACE_EVENT_CATEGORY_ENABLED(named);
}

void PerfettoCategory::begin(const String &p_name, const Dictionary &p_args) {
	if (!is_enabled()) {
		pending_flow = 0;
		return;
	}
	const perfetto::DynamicCategory named = *category;
	GP_BEGIN(named, p_name, p_args);
}

void PerfettoCategory::end() {
	if (category) {
		const perfetto::DynamicCategory named = *category;
		TRACE_EVENT_END(named);
	}
}

Ref<PerfettoScope> PerfettoCategory::scope(const String &p_name, const Dictionary &p_args) {
	if (!is_enabled()) {
		pending_flow = 0;
		return Ref<PerfettoScope>();
	}
	const perfetto::DynamicCategory named = *category;
	GP_BEGIN(named, p_name, p_args);
	PerfettoScope *opened = memnew(PerfettoScope);
	opened->open = true;
	opened->category = Ref<PerfettoCategory>(this);
	return Ref<PerfettoScope>(opened);
}

void PerfettoCategory::instant(const String &p_name, const Dictionary &p_args) {
	if (!is_enabled()) {
		pending_flow = 0;
		return;
	}
	const perfetto::DynamicCategory named = *category;
	GP_INSTANT(named, p_name, p_args);
}

void PerfettoCategory::counter(const String &p_name, double p_value) {
	if (!is_enabled()) {
		return;
	}
	const perfetto::DynamicCategory named = *category;
	GP_COUNTER(named, p_name, p_value);
}

void PerfettoCategory::begin_on(const String &p_track, const String &p_name, const Dictionary &p_args, int64_t p_id) {
	if (!is_enabled()) {
		pending_flow = 0;
		return;
	}
	const perfetto::DynamicCategory named = *category;
	GP_BEGIN_ON(named, p_track, p_id, p_name, p_args);
}

void PerfettoCategory::end_on(const String &p_track, int64_t p_id) {
	if (!is_enabled()) {
		return;
	}
	const perfetto::DynamicCategory named = *category;
	GP_END_ON(named, p_track, p_id);
}

void PerfettoCategory::instant_on(const String &p_track, const String &p_name, const Dictionary &p_args, int64_t p_id) {
	if (!is_enabled()) {
		pending_flow = 0;
		return;
	}
	const perfetto::DynamicCategory named = *category;
	GP_INSTANT_ON(named, p_track, p_id, p_name, p_args);
}

void PerfettoCategory::_bind_methods() {
	ClassDB::bind_method(D_METHOD("get_name"), &PerfettoCategory::get_name);
	ClassDB::bind_method(D_METHOD("is_enabled"), &PerfettoCategory::is_enabled);
	ClassDB::bind_method(D_METHOD("begin", "name", "args"), &PerfettoCategory::begin, DEFVAL(Dictionary()));
	ClassDB::bind_method(D_METHOD("end"), &PerfettoCategory::end);
	ClassDB::bind_method(D_METHOD("scope", "name", "args"), &PerfettoCategory::scope, DEFVAL(Dictionary()));
	ClassDB::bind_method(D_METHOD("instant", "name", "args"), &PerfettoCategory::instant, DEFVAL(Dictionary()));
	ClassDB::bind_method(D_METHOD("counter", "name", "value"), &PerfettoCategory::counter);
	ClassDB::bind_method(D_METHOD("begin_on", "track", "name", "args", "id"), &PerfettoCategory::begin_on, DEFVAL(Dictionary()), DEFVAL(0));
	ClassDB::bind_method(D_METHOD("end_on", "track", "id"), &PerfettoCategory::end_on, DEFVAL(0));
	ClassDB::bind_method(D_METHOD("instant_on", "track", "name", "args", "id"), &PerfettoCategory::instant_on, DEFVAL(Dictionary()), DEFVAL(0));
}

// --- PerfettoTrace

PerfettoTrace::PerfettoTrace() = default;

PerfettoTrace::~PerfettoTrace() {
	// A game that quits while recording still gets its trace. One the editor
	// started has nowhere left to go.
	if (is_recording_for_debugger()) {
		PackedByteArray dropped;
		stop_session(dropped);
	} else if (is_recording()) {
		stop_recording();
	}
}

bool PerfettoTrace::is_enabled() const {
	return TRACE_EVENT_CATEGORY_ENABLED("game");
}

Ref<PerfettoCategory> PerfettoTrace::category(const String &p_name) {
	const CharString name = p_name.utf8();
	ERR_FAIL_COND_V_MSG(name.length() == 0 || p_name.contains(",") || p_name.contains("*") || p_name.contains("\""),
			Ref<PerfettoCategory>(), "PerfettoTrace: a category needs a name, without commas, asterisks or quotes.");
	PerfettoCategory *made = memnew(PerfettoCategory);
	made->category = std::make_unique<perfetto::DynamicCategory>(std::string(name.get_data(), static_cast<size_t>(name.length())));
	return Ref<PerfettoCategory>(made);
}

void PerfettoTrace::begin(const String &p_name, const Dictionary &p_args) {
	if (!TRACE_EVENT_CATEGORY_ENABLED("game")) {
		pending_flow = 0;
		return;
	}
	GP_BEGIN("game", p_name, p_args);
}

void PerfettoTrace::end() {
	TRACE_EVENT_END("game");
}

Ref<PerfettoScope> PerfettoTrace::scope(const String &p_name, const Dictionary &p_args) {
	if (!TRACE_EVENT_CATEGORY_ENABLED("game")) {
		pending_flow = 0;
		return Ref<PerfettoScope>();
	}
	GP_BEGIN("game", p_name, p_args);
	PerfettoScope *opened = memnew(PerfettoScope);
	opened->open = true;
	return Ref<PerfettoScope>(opened);
}

void PerfettoTrace::instant(const String &p_name, const Dictionary &p_args) {
	if (!TRACE_EVENT_CATEGORY_ENABLED("game")) {
		pending_flow = 0;
		return;
	}
	GP_INSTANT("game", p_name, p_args);
}

void PerfettoTrace::counter(const String &p_name, double p_value) {
	if (!TRACE_EVENT_CATEGORY_ENABLED("game")) {
		return;
	}
	GP_COUNTER("game", p_name, p_value);
}

void PerfettoTrace::begin_on(const String &p_track, const String &p_name, const Dictionary &p_args, int64_t p_id) {
	if (!TRACE_EVENT_CATEGORY_ENABLED("game")) {
		pending_flow = 0;
		return;
	}
	GP_BEGIN_ON("game", p_track, p_id, p_name, p_args);
}

void PerfettoTrace::end_on(const String &p_track, int64_t p_id) {
	if (!TRACE_EVENT_CATEGORY_ENABLED("game")) {
		return;
	}
	GP_END_ON("game", p_track, p_id);
}

void PerfettoTrace::instant_on(const String &p_track, const String &p_name, const Dictionary &p_args, int64_t p_id) {
	if (!TRACE_EVENT_CATEGORY_ENABLED("game")) {
		pending_flow = 0;
		return;
	}
	GP_INSTANT_ON("game", p_track, p_id, p_name, p_args);
}

void PerfettoTrace::flow(int64_t p_id) {
	pending_flow = static_cast<uint64_t>(p_id);
}

Error PerfettoTrace::start_recording(const String &p_path, int64_t p_buffer_kb, const PackedStringArray &p_categories, bool p_streaming) {
	ERR_FAIL_COND_V_MSG(p_path.is_empty(), ERR_INVALID_PARAMETER, "PerfettoTrace: a recording needs a path to be written to.");
	ERR_FAIL_COND_V_MSG(p_buffer_kb < MIN_BUFFER_KB || p_buffer_kb > MAX_BUFFER_KB, ERR_INVALID_PARAMETER,
			"PerfettoTrace: the buffer must be between 64 KiB and 1 GiB.");
	return start_session(p_path, p_buffer_kb, p_categories, p_streaming);
}

void PerfettoTrace::start_from_command_line() {
	// The editor and the project manager see the same arguments; only a
	// running game records.
	if (Engine::get_singleton()->is_editor_hint()) {
		return;
	}
	String path;
	int64_t buffer_kb = DEFAULT_BUFFER_KB;
	PackedStringArray categories;
	bool as_stream = false;
	// Everything after the first `=` is the value: a path may hold one too.
	const auto value = [](const String &p_argument) { return p_argument.substr(p_argument.find("=") + 1); };
	for (const String &argument : OS::get_singleton()->get_cmdline_user_args()) {
		if (argument.begins_with("--perfetto-trace=")) {
			path = value(argument);
		} else if (argument.begins_with("--perfetto-buffer-kb=")) {
			buffer_kb = value(argument).to_int();
		} else if (argument.begins_with("--perfetto-categories=")) {
			categories = value(argument).split(",", false);
		} else if (argument == "--perfetto-streaming") {
			as_stream = true;
		}
	}
	if (path.is_empty()) {
		return;
	}
	const Error started = start_recording(path, buffer_kb, categories, as_stream);
	ERR_FAIL_COND_MSG(started != OK, vformat("PerfettoTrace: --perfetto-trace=%s did not start a recording.", path));
}

Error PerfettoTrace::start_session(const String &p_path, int64_t p_buffer_kb, const PackedStringArray &p_categories, bool p_streaming) {
	const std::lock_guard<std::mutex> lock(session_mutex);
	if (session) {
		return ERR_ALREADY_IN_USE;
	}

	// A streamed trace is written by the SDK itself, which wants a file
	// descriptor, not a Godot path.
	int fd = -1;
	if (p_streaming) {
		const String os_path = ProjectSettings::get_singleton()->globalize_path(p_path);
#ifdef _WIN32
		// Wide, for a user folder with letters outside the code page.
		if (_wsopen_s(&fd, os_path.wide_string().get_data(), _O_WRONLY | _O_CREAT | _O_TRUNC | _O_BINARY, _SH_DENYWR, _S_IREAD | _S_IWRITE) != 0) {
			fd = -1;
		}
#else
		fd = open(os_path.utf8().get_data(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644); // NOLINT(cppcoreguidelines-pro-type-vararg)
#endif
		ERR_FAIL_COND_V_MSG(fd < 0, ERR_FILE_CANT_WRITE, vformat("PerfettoTrace: could not open %s to write the trace to.", p_path));
	}

	perfetto::TraceConfig config;
	if (p_streaming) {
		config.set_write_into_file(true);
		config.set_file_write_period_ms(STREAMING_WRITE_PERIOD_MS);
	}
	config.add_buffers()->set_size_kb(static_cast<uint32_t>(p_buffer_kb));
	// A ring buffer overwrites its oldest data, which is where each thread
	// first wrote its event names and track descriptions. Without those the
	// newer events cannot be read, so have them written again regularly.
	config.mutable_incremental_state_config()->set_clear_period_ms(incremental_state_period_ms(p_buffer_kb));
	auto *source = config.add_data_sources()->mutable_config();
	source->set_name("track_event");
	perfetto::protos::gen::TrackEventConfig track_events;
	if (p_categories.is_empty()) {
		// Everything this library can emit: `game` and any named category.
		track_events.add_enabled_categories("*");
	} else {
		track_events.add_disabled_categories("*");
		for (const String &name : p_categories) {
			const CharString utf8 = name.utf8();
			track_events.add_enabled_categories(std::string(utf8.get_data(), static_cast<size_t>(utf8.length())));
		}
	}
	source->set_track_event_config_raw(track_events.SerializeAsString());

	session = perfetto::Tracing::NewTrace(perfetto::kInProcessBackend);
	session->Setup(config, fd);
	if (fd >= 0) {
		// The session holds a copy of its own.
#ifdef _WIN32
		_close(fd);
#else
		close(fd);
#endif
	}
	session->StartBlocking();
	recording_path = p_path;
	streaming = p_streaming;

	// Name the process's track after the project, not the engine binary.
	const CharString project = String(ProjectSettings::get_singleton()->get_setting("application/config/name", "Godot")).utf8();
	const perfetto::ProcessTrack process = perfetto::ProcessTrack::Current();
	perfetto::protos::gen::TrackDescriptor descriptor = process.Serialize();
	descriptor.mutable_process()->set_process_name(std::string(project.get_data(), static_cast<size_t>(project.length())));
	godot_perfetto::TrackEvent::SetTrackDescriptor(process, descriptor);
	return OK;
}

Error PerfettoTrace::stop_recording() {
	String path;
	bool streamed = false;
	{
		const std::lock_guard<std::mutex> lock(session_mutex);
		if (!session) {
			return ERR_DOES_NOT_EXIST;
		}
		// A recording the editor's debugger started is the editor's to stop.
		if (recording_path.is_empty()) {
			return ERR_ALREADY_IN_USE;
		}
		path = recording_path;
		streamed = streaming;
	}
	PackedByteArray bytes;
	const Error stopped = stop_session(bytes);
	// A streamed trace is in its file already.
	if (stopped != OK || streamed) {
		return stopped;
	}
	const Ref<FileAccess> file = FileAccess::open(path, FileAccess::WRITE);
	if (file.is_null()) {
		const Error error = FileAccess::get_open_error();
		ERR_FAIL_V_MSG(error == OK ? ERR_CANT_OPEN : error, vformat("PerfettoTrace: could not write the trace to %s.", path));
	}
	file->store_buffer(bytes);
	const Error error = file->get_error();
	file->close();
	return error;
}

Error PerfettoTrace::stop_session(PackedByteArray &r_bytes) {
	std::unique_ptr<perfetto::TracingSession> stopping;
	bool streamed = false;
	{
		const std::lock_guard<std::mutex> lock(session_mutex);
		if (!session) {
			return ERR_DOES_NOT_EXIST;
		}
		stopping = std::move(session);
		recording_path = String();
		streamed = streaming;
		streaming = false;
	}
	godot_perfetto::TrackEvent::Flush();
	stopping->StopBlocking();
	if (streamed) {
		// Stopping wrote what was left to the file.
		stopping.reset();
		return OK;
	}
	const std::vector<char> trace = stopping->ReadTraceBlocking();
	stopping.reset();

	r_bytes.resize(static_cast<int64_t>(trace.size()));
	if (!trace.empty()) {
		std::memcpy(r_bytes.ptrw(), trace.data(), trace.size());
	}
	return OK;
}

bool PerfettoTrace::is_recording_for_debugger() const {
	const std::lock_guard<std::mutex> lock(session_mutex);
	return session != nullptr && recording_path.is_empty();
}

void PerfettoTrace::send_debugger_state(Error p_error) const {
	Array state;
	state.push_back(is_recording());
	state.push_back(is_recording_for_debugger());
	state.push_back(get_sdk_version());
	state.push_back(static_cast<int64_t>(p_error));
	EngineDebugger::get_singleton()->send_message("perfetto:state", state);
}

bool PerfettoTrace::_debugger_capture(const String &p_message, const Array &p_data) {
	EngineDebugger *debugger = EngineDebugger::get_singleton();
	if (p_message == "status") {
		send_debugger_state(OK);
		return true;
	}
	if (p_message == "start") {
		const int64_t buffer_kb = p_data.size() > 0 ? static_cast<int64_t>(p_data[0]) : DEFAULT_BUFFER_KB;
		const PackedStringArray categories = p_data.size() > 1 ? PackedStringArray(p_data[1]) : PackedStringArray();
		if (buffer_kb < MIN_BUFFER_KB || buffer_kb > MAX_BUFFER_KB) {
			send_debugger_state(ERR_INVALID_PARAMETER);
		} else {
			// No path: the trace goes back to the editor, not to a file here.
			send_debugger_state(start_session(String(), buffer_kb, categories, false));
		}
		return true;
	}
	if (p_message == "stop") {
		if (!is_recording_for_debugger()) {
			send_debugger_state(ERR_DOES_NOT_EXIST);
			return true;
		}
		PackedByteArray bytes;
		const Error stopped = stop_session(bytes);
		if (stopped != OK) {
			send_debugger_state(stopped);
			return true;
		}
		// In pieces: one debugger message has a size limit well under a trace.
		Array begin;
		begin.push_back(bytes.size());
		debugger->send_message("perfetto:trace_begin", begin);
		for (int64_t offset = 0; offset < bytes.size(); offset += DEBUGGER_CHUNK_BYTES) {
			Array chunk;
			chunk.push_back(bytes.slice(offset, MIN(offset + DEBUGGER_CHUNK_BYTES, bytes.size())));
			debugger->send_message("perfetto:trace_chunk", chunk);
		}
		debugger->send_message("perfetto:trace_end", Array());
		send_debugger_state(OK);
		return true;
	}
	return false;
}

bool PerfettoTrace::is_recording() const {
	const std::lock_guard<std::mutex> lock(session_mutex);
	return session != nullptr;
}

bool PerfettoTrace::has_system_backend() const {
	return SYSTEM_BACKEND;
}

String PerfettoTrace::get_sdk_version() const {
	return String(PERFETTO_SDK_VERSION);
}

void PerfettoTrace::_bind_methods() {
	ClassDB::bind_method(D_METHOD("is_enabled"), &PerfettoTrace::is_enabled);
	ClassDB::bind_method(D_METHOD("begin", "name", "args"), &PerfettoTrace::begin, DEFVAL(Dictionary()));
	ClassDB::bind_method(D_METHOD("end"), &PerfettoTrace::end);
	ClassDB::bind_method(D_METHOD("scope", "name", "args"), &PerfettoTrace::scope, DEFVAL(Dictionary()));
	ClassDB::bind_method(D_METHOD("instant", "name", "args"), &PerfettoTrace::instant, DEFVAL(Dictionary()));
	ClassDB::bind_method(D_METHOD("begin_on", "track", "name", "args", "id"), &PerfettoTrace::begin_on, DEFVAL(Dictionary()), DEFVAL(0));
	ClassDB::bind_method(D_METHOD("end_on", "track", "id"), &PerfettoTrace::end_on, DEFVAL(0));
	ClassDB::bind_method(D_METHOD("instant_on", "track", "name", "args", "id"), &PerfettoTrace::instant_on, DEFVAL(Dictionary()), DEFVAL(0));
	ClassDB::bind_method(D_METHOD("counter", "name", "value"), &PerfettoTrace::counter);
	ClassDB::bind_method(D_METHOD("category", "name"), &PerfettoTrace::category);
	ClassDB::bind_method(D_METHOD("flow", "id"), &PerfettoTrace::flow);
	ClassDB::bind_method(D_METHOD("start_recording", "path", "buffer_kb", "categories", "streaming"), &PerfettoTrace::start_recording, DEFVAL(16384), DEFVAL(PackedStringArray()), DEFVAL(false));
	ClassDB::bind_method(D_METHOD("stop_recording"), &PerfettoTrace::stop_recording);
	ClassDB::bind_method(D_METHOD("_debugger_capture", "message", "data"), &PerfettoTrace::_debugger_capture);
	ClassDB::bind_method(D_METHOD("is_recording"), &PerfettoTrace::is_recording);
	ClassDB::bind_method(D_METHOD("has_system_backend"), &PerfettoTrace::has_system_backend);
	ClassDB::bind_method(D_METHOD("get_sdk_version"), &PerfettoTrace::get_sdk_version);
}

} // namespace godot_perfetto
