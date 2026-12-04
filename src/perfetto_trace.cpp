// SPDX-FileCopyrightText: 2026 Kevin Coughlin
//
// SPDX-License-Identifier: MIT

#include "perfetto_trace.h"

#include "trace_categories.h"

#include <godot_cpp/classes/file_access.hpp>
#include <godot_cpp/classes/project_settings.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/variant/array.hpp>
#include <godot_cpp/variant/char_string.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/utility_functions.hpp>
#include <godot_cpp/variant/variant.hpp>

#include <cstring>
#include <string>
#include <vector>

PERFETTO_TRACK_EVENT_STATIC_STORAGE_IN_NAMESPACE(godot_perfetto);

using namespace godot;

namespace godot_perfetto {

namespace {

constexpr int64_t MIN_BUFFER_KB = 64;
constexpr int64_t MAX_BUFFER_KB = 1024 * 1024;

#if defined(__ANDROID__) || defined(__linux__)
constexpr bool SYSTEM_BACKEND = true;
#else
constexpr bool SYSTEM_BACKEND = false;
#endif

perfetto::DynamicString dynamic(const CharString &p_utf8) {
	return perfetto::DynamicString(p_utf8.get_data(), static_cast<size_t>(p_utf8.length()));
}

/// The dictionary as the event's debug annotations, shown as its arguments.
void add_args(perfetto::EventContext &p_ctx, const Dictionary &p_args) {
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

PerfettoTrace::PerfettoTrace() = default;

PerfettoTrace::~PerfettoTrace() {
	const std::lock_guard<std::mutex> lock(session_mutex);
	if (session) {
		session->StopBlocking();
		session.reset();
	}
}

bool PerfettoTrace::is_enabled() const {
	return TRACE_EVENT_CATEGORY_ENABLED("game");
}

void PerfettoTrace::begin(const String &p_name, const Dictionary &p_args) {
	if (!TRACE_EVENT_CATEGORY_ENABLED("game")) {
		return;
	}
	const CharString name = p_name.utf8();
	if (p_args.is_empty()) {
		TRACE_EVENT_BEGIN("game", dynamic(name));
	} else {
		TRACE_EVENT_BEGIN("game", dynamic(name), [&p_args](perfetto::EventContext ctx) { add_args(ctx, p_args); });
	}
}

void PerfettoTrace::end() {
	TRACE_EVENT_END("game");
}

Ref<PerfettoScope> PerfettoTrace::scope(const String &p_name, const Dictionary &p_args) {
	if (!TRACE_EVENT_CATEGORY_ENABLED("game")) {
		return Ref<PerfettoScope>();
	}
	begin(p_name, p_args);
	PerfettoScope *opened = memnew(PerfettoScope);
	opened->open = true;
	return Ref<PerfettoScope>(opened);
}

PerfettoScope::~PerfettoScope() {
	close();
}

void PerfettoScope::close() {
	if (open) {
		open = false;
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

void PerfettoTrace::begin_on(const String &p_track, const String &p_name, const Dictionary &p_args, int64_t p_id) {
	if (!TRACE_EVENT_CATEGORY_ENABLED("game")) {
		return;
	}
	const CharString track = p_track.utf8();
	const CharString name = p_name.utf8();
	if (p_args.is_empty()) {
		TRACE_EVENT_BEGIN("game", dynamic(name), named_track(track, p_id));
	} else {
		TRACE_EVENT_BEGIN("game", dynamic(name), named_track(track, p_id),
				[&p_args](perfetto::EventContext ctx) { add_args(ctx, p_args); });
	}
}

void PerfettoTrace::end_on(const String &p_track, int64_t p_id) {
	if (!TRACE_EVENT_CATEGORY_ENABLED("game")) {
		return;
	}
	const CharString track = p_track.utf8();
	TRACE_EVENT_END("game", named_track(track, p_id));
}

void PerfettoTrace::instant_on(const String &p_track, const String &p_name, const Dictionary &p_args, int64_t p_id) {
	if (!TRACE_EVENT_CATEGORY_ENABLED("game")) {
		return;
	}
	const CharString track = p_track.utf8();
	const CharString name = p_name.utf8();
	if (p_args.is_empty()) {
		TRACE_EVENT_INSTANT("game", dynamic(name), named_track(track, p_id));
	} else {
		TRACE_EVENT_INSTANT("game", dynamic(name), named_track(track, p_id),
				[&p_args](perfetto::EventContext ctx) { add_args(ctx, p_args); });
	}
}

void PerfettoTrace::instant(const String &p_name, const Dictionary &p_args) {
	if (!TRACE_EVENT_CATEGORY_ENABLED("game")) {
		return;
	}
	const CharString name = p_name.utf8();
	if (p_args.is_empty()) {
		TRACE_EVENT_INSTANT("game", dynamic(name));
	} else {
		TRACE_EVENT_INSTANT("game", dynamic(name), [&p_args](perfetto::EventContext ctx) { add_args(ctx, p_args); });
	}
}

void PerfettoTrace::counter(const String &p_name, double p_value) {
	if (!TRACE_EVENT_CATEGORY_ENABLED("game")) {
		return;
	}
	const CharString name = p_name.utf8();
	TRACE_COUNTER("game", perfetto::CounterTrack(dynamic(name)), p_value);
}

Error PerfettoTrace::start_recording(const String &p_path, int64_t p_buffer_kb) {
	ERR_FAIL_COND_V_MSG(p_path.is_empty(), ERR_INVALID_PARAMETER, "PerfettoTrace: a recording needs a path to be written to.");
	ERR_FAIL_COND_V_MSG(p_buffer_kb < MIN_BUFFER_KB || p_buffer_kb > MAX_BUFFER_KB, ERR_INVALID_PARAMETER,
			"PerfettoTrace: the buffer must be between 64 KiB and 1 GiB.");
	const std::lock_guard<std::mutex> lock(session_mutex);
	if (session) {
		return ERR_ALREADY_IN_USE;
	}

	perfetto::TraceConfig config;
	config.add_buffers()->set_size_kb(static_cast<uint32_t>(p_buffer_kb));
	auto *source = config.add_data_sources()->mutable_config();
	source->set_name("track_event");
	perfetto::protos::gen::TrackEventConfig track_events;
	track_events.add_disabled_categories("*");
	track_events.add_enabled_categories("game");
	source->set_track_event_config_raw(track_events.SerializeAsString());

	session = perfetto::Tracing::NewTrace(perfetto::kInProcessBackend);
	session->Setup(config);
	session->StartBlocking();
	recording_path = p_path;

	// Name the process's track after the project, not the engine binary.
	const CharString project = String(ProjectSettings::get_singleton()->get_setting("application/config/name", "Godot")).utf8();
	const perfetto::ProcessTrack process = perfetto::ProcessTrack::Current();
	perfetto::protos::gen::TrackDescriptor descriptor = process.Serialize();
	descriptor.mutable_process()->set_process_name(std::string(project.get_data(), static_cast<size_t>(project.length())));
	godot_perfetto::TrackEvent::SetTrackDescriptor(process, descriptor);
	return OK;
}

Error PerfettoTrace::stop_recording() {
	std::unique_ptr<perfetto::TracingSession> stopping;
	String path;
	{
		const std::lock_guard<std::mutex> lock(session_mutex);
		if (!session) {
			return ERR_DOES_NOT_EXIST;
		}
		stopping = std::move(session);
		path = recording_path;
		recording_path = String();
	}
	godot_perfetto::TrackEvent::Flush();
	stopping->StopBlocking();
	const std::vector<char> trace = stopping->ReadTraceBlocking();
	stopping.reset();

	PackedByteArray bytes;
	bytes.resize(static_cast<int64_t>(trace.size()));
	if (!trace.empty()) {
		std::memcpy(bytes.ptrw(), trace.data(), trace.size());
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
	ClassDB::bind_method(D_METHOD("start_recording", "path", "buffer_kb"), &PerfettoTrace::start_recording, DEFVAL(16384));
	ClassDB::bind_method(D_METHOD("stop_recording"), &PerfettoTrace::stop_recording);
	ClassDB::bind_method(D_METHOD("is_recording"), &PerfettoTrace::is_recording);
	ClassDB::bind_method(D_METHOD("has_system_backend"), &PerfettoTrace::has_system_backend);
	ClassDB::bind_method(D_METHOD("get_sdk_version"), &PerfettoTrace::get_sdk_version);
}

} // namespace godot_perfetto
