// SPDX-FileCopyrightText: 2026 Kevin Coughlin
//
// SPDX-License-Identifier: MIT

#include "perfetto_trace.h"

#include "trace_categories.h"
#include "trace_tracks.h"

#include <godot_cpp/classes/engine_debugger.hpp>
#include <godot_cpp/classes/engine.hpp>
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
#include <cerrno>
#include <chrono>
#include <climits>
#include <condition_variable>
#include <cstring>
#include <future>
#include <memory>
#include <string>
#include <thread>
#include <vector>

PERFETTO_TRACK_EVENT_STATIC_STORAGE_IN_NAMESPACE(godot_perfetto);

using namespace godot;

namespace godot_perfetto {

namespace {

constexpr int64_t MIN_BUFFER_KB = 64;
constexpr int64_t MAX_BUFFER_KB = 1024 * 1024;
constexpr int64_t DEFAULT_BUFFER_KB = 16384;
constexpr int64_t DEBUGGER_CHUNK_BYTES = 256 * 1024;
// How long a streamed recording's flush of every thread's events may take.
constexpr uint32_t STREAMING_FLUSH_TIMEOUT_MS = 1000;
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

// How many tracks a thread may describe before it starts its incremental
// state over, and how many events on named and counter tracks go between
// checks. The SDK remembers each track a thread has described, in a sorted
// array, until the session clears incremental state. A system session whose
// config sets no incremental_state_config (record_android_trace's own
// default, for one) never does: a track per request id grew that array by
// one entry per event for the whole recording, and each insert moved it, so
// events cost 4 us at the start and 96 us after a million ids. Starting over
// writes the thread's and those tracks' descriptions again, as a session's own
// periodic clear does.
constexpr size_t MAX_SEEN_TRACKS = 1024;
constexpr uint32_t SEEN_TRACKS_CHECK_EVERY = 64;
thread_local uint32_t track_events_until_check = 0;
/// After an event: once this thread's writer has dropped packets, start
/// incremental state over so the next event writes the names again. The
/// reader skips every later packet on the sequence until that happens. The
/// session's periodic clear can be a second away, and a loaded machine can
/// delay it further. The rewrite itself can miss the shared memory too, and
/// neither drop_count() nor written() says whether a packet landed, so after
/// the first drop every later event on the thread starts the state over.
/// Never inside an event, where the SDK is still writing what it interned.
void recover_dropped_state() {
	TrackEvent::Trace([](perfetto::internal::TrackEventDataSource::TraceContext p_ctx) {
		if (p_ctx.drop_count() > 0) {
			p_ctx.GetIncrementalState()->Clear();
		}
	});
}

/// After an event on a named or counter track: clears the calling thread's
/// incremental state, in every session, once it has described more than
/// MAX_SEEN_TRACKS tracks. Never inside an event, where the SDK is still
/// writing what the event interned.
void bound_seen_tracks() {
	if (track_events_until_check > 0) {
		track_events_until_check--;
		return;
	}
	track_events_until_check = SEEN_TRACKS_CHECK_EVERY;
	TrackEvent::Trace([](perfetto::internal::TrackEventDataSource::TraceContext p_ctx) {
		perfetto::internal::TrackEventIncrementalState *state = p_ctx.GetIncrementalState();
		if (state->seen_tracks.size() > MAX_SEEN_TRACKS) {
			// What the SDK itself calls when a session asks for a clear.
			state->Clear();
		}
	});
}

void after_event() {
	recover_dropped_state();
}

void after_track_event() {
	recover_dropped_state();
	bound_seen_tracks();
}

/// The dictionary as the event's debug annotations, shown as its arguments.
/// On an end event the trace processor adds them to the slice it closes.
void add_annotations(perfetto::EventContext &p_ctx, const Dictionary &p_args) {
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

/// The pending flow, then the dictionary as the event's arguments.
void add_args(perfetto::EventContext &p_ctx, const Dictionary &p_args) {
	if (pending_flow != 0) {
		perfetto::Flow::ProcessScoped(pending_flow)(p_ctx);
	}
	add_annotations(p_ctx, p_args);
}

/// Opens `p_path`, a Godot path, to write a trace into: -1 if it cannot, with
/// `r_error` saying why as FileAccess would.
int open_trace_file(const String &p_path, Error &r_error) {
	const String os_path = ProjectSettings::get_singleton()->globalize_path(p_path);
	int fd = -1;
#ifdef _WIN32
	// Wide, for a user folder with letters outside the code page.
	if (_wsopen_s(&fd, os_path.wide_string().get_data(), _O_WRONLY | _O_CREAT | _O_TRUNC | _O_BINARY, _SH_DENYWR, _S_IREAD | _S_IWRITE) != 0) {
		fd = -1;
	}
#else
	fd = open(os_path.utf8().get_data(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644); // NOLINT(cppcoreguidelines-pro-type-vararg)
#endif
	// _wsopen_s sets errno to the same values.
	const int reason = errno;
	if (fd >= 0) {
		r_error = OK;
	} else if (reason == ENOENT) {
		r_error = ERR_FILE_NOT_FOUND;
	} else if (reason == EACCES || reason == EPERM) {
		r_error = ERR_FILE_NO_PERMISSION;
	} else {
		r_error = ERR_FILE_CANT_OPEN;
	}
	return fd;
}

/// False if any of the bytes did not reach the file, a short write too.
bool write_all(int p_fd, const char *p_data, size_t p_size) {
	while (p_size > 0) {
#ifdef _WIN32
		const int written = _write(p_fd, p_data, static_cast<unsigned int>(std::min<size_t>(p_size, INT_MAX)));
#else
		const ssize_t written = write(p_fd, p_data, p_size);
		if (written < 0 && errno == EINTR) {
			continue;
		}
#endif
		if (written <= 0) {
			return false;
		}
		p_data += written;
		p_size -= static_cast<size_t>(written);
	}
	return true;
}

/// Syncs the file and closes it; false if either fails. A disk that takes
/// writes in and refuses them later (a network drive) says so only at the
/// sync. On macOS fsync() does not flush the drive's own cache, but it does
/// report those errors, which is all this is for.
bool close_trace_file(int p_fd) {
#ifdef _WIN32
	const bool synced = _commit(p_fd) == 0;
	return _close(p_fd) == 0 && synced;
#else
	int synced = 0;
	do {
		synced = fsync(p_fd);
	} while (synced != 0 && errno == EINTR);
	// EINVAL: a file with nothing to sync to, such as a pipe.
	const bool ok = synced == 0 || errno == EINVAL;
	// Not retried on EINTR: on Linux the descriptor is gone either way.
	return close(p_fd) == 0 && ok;
#endif
}

void print_write_error(const String &p_path) {
	ERR_PRINT(vformat("PerfettoTrace: could not write all of the trace to %s. The file left there holds only part of it.", p_path));
}

} // namespace

/// Writes a streamed recording to its file every `p_period_ms`, before its
/// ring buffer can wrap: at a fixed second a 64 KiB buffer kept only the last
/// tenth of a 2 MB/s burst, the rest overwritten unread. The SDK can do that
/// itself (TraceConfig::write_into_file), but drops its write errors: a short
/// write, a failed one, the sync and the close. A full disk then left a file
/// cut short that stop_recording() called a good trace.
class StreamWriter {
public:
	StreamWriter(perfetto::TracingSession &p_session, int p_fd, uint32_t p_period_ms) :
			session(p_session), fd(p_fd), period_ms(p_period_ms), thread([this] { run(); }) {}
	StreamWriter(const StreamWriter &) = delete;
	StreamWriter &operator=(const StreamWriter &) = delete;
	~StreamWriter() {
		stop();
		if (fd >= 0) {
			close_trace_file(fd);
		}
	}

	/// Before the session stops: no more writes from the thread.
	void stop() {
		{
			const std::lock_guard<std::mutex> lock(mutex);
			stopping = true;
		}
		wake.notify_one();
		if (thread.joinable()) {
			thread.join();
		}
	}

	/// After the session stops: the rest of the trace, then the file closed.
	/// False if any of it failed.
	bool finish() {
		stop();
		write_buffer();
		const bool closed = close_trace_file(fd);
		fd = -1;
		return written && closed;
	}

private:
	void run() {
		std::unique_lock<std::mutex> lock(mutex);
		while (!wake.wait_for(lock, std::chrono::milliseconds(period_ms), [this] { return stopping; })) {
			lock.unlock();
			// Events still in a thread's chunk reach the buffer only on a flush.
			session.FlushBlocking(STREAMING_FLUSH_TIMEOUT_MS);
			write_buffer();
			lock.lock();
		}
	}

	/// Moves what the buffer holds into the file. After a failed write the
	/// rest is read and dropped: the file is no longer a trace past that point.
	void write_buffer() {
		std::promise<void> done;
		session.ReadTrace([this, &done](perfetto::TracingSession::ReadTraceCallbackArgs p_args) {
			if (written && p_args.size > 0) {
				written = write_all(fd, p_args.data, p_args.size);
			}
			if (!p_args.has_more) {
				done.set_value();
			}
		});
		done.get_future().wait();
	}

	perfetto::TracingSession &session;
	int fd;
	const uint32_t period_ms;
	bool written = true;
	std::mutex mutex;
	std::condition_variable wake;
	bool stopping = false;
	// Last: it starts running once constructed.
	std::thread thread;
};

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
		after_event(); \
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
		after_event(); \
	} while (false)

#define GP_BEGIN_ON(m_category, m_track, m_id, m_name, m_args) \
	do { \
		const CharString gp_track = (m_track).utf8(); \
		const CharString gp_name = (m_name).utf8(); \
		if ((m_args).is_empty() && pending_flow == 0) { \
			TRACE_EVENT_BEGIN(m_category, dynamic(gp_name), named_track(dynamic(gp_track), m_id)); \
		} else { \
			TRACE_EVENT_BEGIN(m_category, dynamic(gp_name), named_track(dynamic(gp_track), m_id), \
					[&m_args](perfetto::EventContext p_ctx) { add_args(p_ctx, m_args); }); \
		} \
		pending_flow = 0; \
		after_track_event(); \
	} while (false)

#define GP_INSTANT_ON(m_category, m_track, m_id, m_name, m_args) \
	do { \
		const CharString gp_track = (m_track).utf8(); \
		const CharString gp_name = (m_name).utf8(); \
		if ((m_args).is_empty() && pending_flow == 0) { \
			TRACE_EVENT_INSTANT(m_category, dynamic(gp_name), named_track(dynamic(gp_track), m_id)); \
		} else { \
			TRACE_EVENT_INSTANT(m_category, dynamic(gp_name), named_track(dynamic(gp_track), m_id), \
					[&m_args](perfetto::EventContext p_ctx) { add_args(p_ctx, m_args); }); \
		} \
		pending_flow = 0; \
		after_track_event(); \
	} while (false)

// An end takes no flow: a flow is a step of the next slice begun, not of one
// that ends. The category is checked first so that no session costs no call
// into the engine for the arguments.
#define GP_END(m_category, m_args) \
	do { \
		if (!TRACE_EVENT_CATEGORY_ENABLED(m_category)) { \
			break; \
		} \
		if ((m_args).is_empty()) { \
			TRACE_EVENT_END(m_category); \
		} else { \
			TRACE_EVENT_END(m_category, [&m_args](perfetto::EventContext p_ctx) { add_annotations(p_ctx, m_args); }); \
		} \
		after_event(); \
	} while (false)

#define GP_END_ON(m_category, m_track, m_id, m_args) \
	do { \
		const CharString gp_track = (m_track).utf8(); \
		if ((m_args).is_empty()) { \
			TRACE_EVENT_END(m_category, named_track(dynamic(gp_track), m_id)); \
		} else { \
			TRACE_EVENT_END(m_category, named_track(dynamic(gp_track), m_id), \
					[&m_args](perfetto::EventContext p_ctx) { add_annotations(p_ctx, m_args); }); \
		} \
		after_track_event(); \
	} while (false)

#define GP_COUNTER(m_category, m_name, m_value, m_unit) \
	do { \
		const CharString gp_name = (m_name).utf8(); \
		const CharString gp_unit = (m_unit).utf8(); \
		TRACE_COUNTER(m_category, counter_track(dynamic(gp_name), gp_unit.get_data()), m_value); \
		after_track_event(); \
	} while (false)
// NOLINTEND(cppcoreguidelines-macro-usage)

// --- PerfettoScope

PerfettoScope::~PerfettoScope() {
	close();
}

void PerfettoScope::close(const Dictionary &p_args) {
	if (!open) {
		return;
	}
	open = false;
	if (category.is_valid()) {
		category->end(p_args);
	} else {
		GP_END("game", p_args);
	}
}

bool PerfettoScope::is_open() const {
	return open;
}

void PerfettoScope::_bind_methods() {
	ClassDB::bind_method(D_METHOD("close", "args"), &PerfettoScope::close, DEFVAL(Dictionary()));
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

void PerfettoCategory::end(const Dictionary &p_args) {
	if (category) {
		const perfetto::DynamicCategory named = *category;
		GP_END(named, p_args);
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

void PerfettoCategory::counter(const String &p_name, double p_value, const String &p_unit) {
	if (!is_enabled()) {
		return;
	}
	const perfetto::DynamicCategory named = *category;
	GP_COUNTER(named, p_name, p_value, p_unit);
}

void PerfettoCategory::begin_on(const String &p_track, const String &p_name, const Dictionary &p_args, int64_t p_id) {
	if (!is_enabled()) {
		pending_flow = 0;
		return;
	}
	const perfetto::DynamicCategory named = *category;
	GP_BEGIN_ON(named, p_track, p_id, p_name, p_args);
}

void PerfettoCategory::end_on(const String &p_track, int64_t p_id, const Dictionary &p_args) {
	if (!is_enabled()) {
		return;
	}
	const perfetto::DynamicCategory named = *category;
	GP_END_ON(named, p_track, p_id, p_args);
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
	ClassDB::bind_method(D_METHOD("end", "args"), &PerfettoCategory::end, DEFVAL(Dictionary()));
	ClassDB::bind_method(D_METHOD("scope", "name", "args"), &PerfettoCategory::scope, DEFVAL(Dictionary()));
	ClassDB::bind_method(D_METHOD("instant", "name", "args"), &PerfettoCategory::instant, DEFVAL(Dictionary()));
	ClassDB::bind_method(D_METHOD("counter", "name", "value", "unit"), &PerfettoCategory::counter, DEFVAL(String()));
	ClassDB::bind_method(D_METHOD("begin_on", "track", "name", "args", "id"), &PerfettoCategory::begin_on, DEFVAL(Dictionary()), DEFVAL(0));
	ClassDB::bind_method(D_METHOD("end_on", "track", "id", "args"), &PerfettoCategory::end_on, DEFVAL(0), DEFVAL(Dictionary()));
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

void PerfettoTrace::end(const Dictionary &p_args) {
	GP_END("game", p_args);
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

void PerfettoTrace::counter(const String &p_name, double p_value, const String &p_unit) {
	if (!TRACE_EVENT_CATEGORY_ENABLED("game")) {
		return;
	}
	GP_COUNTER("game", p_name, p_value, p_unit);
}

void PerfettoTrace::begin_on(const String &p_track, const String &p_name, const Dictionary &p_args, int64_t p_id) {
	if (!TRACE_EVENT_CATEGORY_ENABLED("game")) {
		pending_flow = 0;
		return;
	}
	GP_BEGIN_ON("game", p_track, p_id, p_name, p_args);
}

void PerfettoTrace::end_on(const String &p_track, int64_t p_id, const Dictionary &p_args) {
	if (!TRACE_EVENT_CATEGORY_ENABLED("game")) {
		return;
	}
	GP_END_ON("game", p_track, p_id, p_args);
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

	int fd = -1;
	if (p_streaming) {
		Error unused;
		fd = open_trace_file(p_path, unused);
		ERR_FAIL_COND_V_MSG(fd < 0, ERR_FILE_CANT_WRITE, vformat("PerfettoTrace: could not open %s to write the trace to.", p_path));
	}

	perfetto::TraceConfig config;
	config.add_buffers()->set_size_kb(static_cast<uint32_t>(p_buffer_kb));
	// A ring buffer overwrites its oldest data, which is where each thread
	// first wrote its event names and track descriptions. Without those the
	// newer events cannot be read, so have them written again regularly.
	const uint32_t period_ms = incremental_state_period_ms(p_buffer_kb);
	config.mutable_incremental_state_config()->set_clear_period_ms(period_ms);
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
	session->Setup(config);
	session->StartBlocking();
	recording_path = p_path;
	if (fd >= 0) {
		// Emptied as often as the names are written again: the same rate,
		// about 8 MB/s, that a ring buffer of this size keeps up with.
		stream = std::make_unique<StreamWriter>(*session, fd, period_ms);
	}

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
		streamed = stream != nullptr;
	}
	PackedByteArray bytes;
	const Error stopped = stop_session(bytes);
	if (stopped == ERR_FILE_CANT_WRITE) {
		print_write_error(path);
	}
	// A streamed trace is in its file already.
	if (stopped != OK || streamed) {
		return stopped;
	}
	// Not FileAccess: its close() drops the error from the last of the writes.
	Error opened = OK;
	const int fd = open_trace_file(path, opened);
	ERR_FAIL_COND_V_MSG(fd < 0, opened, vformat("PerfettoTrace: could not open %s to write the trace to.", path));
	const bool written = write_all(fd, reinterpret_cast<const char *>(bytes.ptr()), static_cast<size_t>(bytes.size()));
	if (!close_trace_file(fd) || !written) {
		print_write_error(path);
		return ERR_FILE_CANT_WRITE;
	}
	return OK;
}

Error PerfettoTrace::stop_session(PackedByteArray &r_bytes) {
	std::unique_ptr<perfetto::TracingSession> stopping;
	std::unique_ptr<StreamWriter> streamed;
	{
		const std::lock_guard<std::mutex> lock(session_mutex);
		if (!session) {
			return ERR_DOES_NOT_EXIST;
		}
		stopping = std::move(session);
		streamed = std::move(stream);
		recording_path = String();
	}
	godot_perfetto::TrackEvent::Flush();
	if (streamed) {
		streamed->stop();
	}
	stopping->StopBlocking();
	if (streamed) {
		const bool written = streamed->finish();
		streamed.reset();
		stopping.reset();
		return written ? OK : ERR_FILE_CANT_WRITE;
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
	ClassDB::bind_method(D_METHOD("end", "args"), &PerfettoTrace::end, DEFVAL(Dictionary()));
	ClassDB::bind_method(D_METHOD("scope", "name", "args"), &PerfettoTrace::scope, DEFVAL(Dictionary()));
	ClassDB::bind_method(D_METHOD("instant", "name", "args"), &PerfettoTrace::instant, DEFVAL(Dictionary()));
	ClassDB::bind_method(D_METHOD("begin_on", "track", "name", "args", "id"), &PerfettoTrace::begin_on, DEFVAL(Dictionary()), DEFVAL(0));
	ClassDB::bind_method(D_METHOD("end_on", "track", "id", "args"), &PerfettoTrace::end_on, DEFVAL(0), DEFVAL(Dictionary()));
	ClassDB::bind_method(D_METHOD("instant_on", "track", "name", "args", "id"), &PerfettoTrace::instant_on, DEFVAL(Dictionary()), DEFVAL(0));
	ClassDB::bind_method(D_METHOD("counter", "name", "value", "unit"), &PerfettoTrace::counter, DEFVAL(String()));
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
