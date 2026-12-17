// SPDX-FileCopyrightText: 2026 Kevin Coughlin
//
// SPDX-License-Identifier: MIT

// libFuzzer target for what PerfettoTrace writes: slices, instants, events on
// named tracks, counters with units, flows and arguments (on ends too), with fuzzed names,
// ids and values, recorded by the SDK in one or two in-process sessions. Each
// trace is decoded again and must hold exactly those events: names byte for
// byte, counter values bit for bit (NaN and infinities too), each event on the
// track the API promised and each track described with its name and unit,
// and flows on the event after flow(). See scripts/fuzz.sh.

#include "trace_categories.h"
#include "trace_tracks.h"

#include <fuzzer/FuzzedDataProvider.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <optional>
#include <set>
#include <string>
#include <vector>

PERFETTO_TRACK_EVENT_STATIC_STORAGE_IN_NAMESPACE(godot_perfetto);

namespace {

using perfetto::protos::pbzero::TrackEvent;

[[noreturn]] void fail(const char *p_what, const std::string &p_detail = std::string()) {
	std::fprintf(stderr, "track_event_fuzz: %s %s\n", p_what, p_detail.c_str());
	std::abort();
}

void check(bool p_ok, const char *p_what, const std::string &p_detail = std::string()) {
	if (!p_ok) {
		fail(p_what, p_detail);
	}
}

std::string printable(const std::string &p_text) {
	std::string out;
	for (const unsigned char c : p_text) {
		if (c >= 0x20 && c < 0x7f) {
			out += static_cast<char>(c);
		} else {
			char hex[5];
			std::snprintf(hex, sizeof(hex), "\\x%02x", c);
			out += hex;
		}
	}
	return out;
}

struct Arg {
	std::string name;
	int kind = 0; // 0 bool, 1 int, 2 double, 3 string
	int64_t int_value = 0;
	double double_value = 0;
	std::string text;
};

/// One event the trace must hold, in the order written.
struct Expected {
	int type = 0;
	std::string name;
	std::string category;
	/// Unset: the thread's own track.
	std::optional<uint64_t> track;
	double value = 0;
	std::optional<uint64_t> flow;
	std::vector<Arg> args;
};

struct TrackInfo {
	std::string name;
	bool counter = false;
	/// Units this counter track was given, any of which its description may
	/// carry (the first, or a later one after an incremental state reset).
	std::set<std::string> units;
};

struct Recorded {
	std::vector<Expected> events;
	std::map<uint64_t, TrackInfo> tracks;
};

/// What PerfettoTrace's add_annotations() writes, from fuzzed arguments.
void write_annotations(perfetto::EventContext &p_ctx, const std::vector<Arg> &p_args) {
	for (const Arg &arg : p_args) {
		auto *annotation = p_ctx.event()->add_debug_annotations();
		annotation->set_name(arg.name.data(), arg.name.size());
		switch (arg.kind) {
			case 0:
				annotation->set_bool_value(arg.int_value != 0);
				break;
			case 1:
				annotation->set_int_value(arg.int_value);
				break;
			case 2:
				annotation->set_double_value(arg.double_value);
				break;
			default:
				annotation->set_string_value(arg.text.data(), arg.text.size());
				break;
		}
	}
}

/// What PerfettoTrace's add_args() writes: the flow, then the arguments.
void write_args(perfetto::EventContext &p_ctx, uint64_t p_flow, const std::vector<Arg> &p_args) {
	if (p_flow != 0) {
		perfetto::Flow::ProcessScoped(p_flow)(p_ctx);
	}
	write_annotations(p_ctx, p_args);
}

// The bodies of GP_END and GP_END_ON: arguments but never a flow, which stays
// pending for the next slice begun.
#define FUZZ_END(m_category, m_on_track, m_track, m_id, m_args) \
	do { \
		const std::vector<Arg> &fuzz_args = (m_args); \
		const auto fuzz_lambda = [&](perfetto::EventContext p_ctx) { write_annotations(p_ctx, fuzz_args); }; \
		if (m_on_track && fuzz_args.empty()) { \
			TRACE_EVENT_END(m_category, godot_perfetto::named_track(dynamic(m_track), m_id)); \
		} else if (m_on_track) { \
			TRACE_EVENT_END(m_category, godot_perfetto::named_track(dynamic(m_track), m_id), fuzz_lambda); \
		} else if (fuzz_args.empty()) { \
			TRACE_EVENT_END(m_category); \
		} else { \
			TRACE_EVENT_END(m_category, fuzz_lambda); \
		} \
	} while (false)

std::vector<Arg> consume_args(FuzzedDataProvider &p_data) {
	std::vector<Arg> args;
	const int count = p_data.ConsumeIntegralInRange(0, 3);
	for (int i = 0; i < count; i++) {
		Arg arg;
		arg.name = p_data.ConsumeRandomLengthString(32);
		arg.kind = p_data.ConsumeIntegralInRange(0, 3);
		arg.int_value = p_data.ConsumeIntegral<int64_t>();
		arg.double_value = p_data.ConsumeFloatingPoint<double>();
		if (arg.kind == 2 && p_data.ConsumeBool()) {
			uint64_t bits = p_data.ConsumeIntegral<uint64_t>();
			std::memcpy(&arg.double_value, &bits, sizeof(bits));
		}
		arg.text = p_data.ConsumeRandomLengthString(64);
		args.push_back(arg);
	}
	return args;
}

perfetto::DynamicString dynamic(const std::string &p_text) {
	return perfetto::DynamicString(p_text.data(), p_text.size());
}

// The bodies of PerfettoTrace's (category `game`) and PerfettoCategory's
// (a DynamicCategory) methods, with the same SDK calls.
#define FUZZ_EMIT(m_category, m_on, m_name, m_track, m_id, m_flow, m_args) \
	do { \
		const std::vector<Arg> &fuzz_args = (m_args); \
		const uint64_t fuzz_flow = (m_flow); \
		if (fuzz_args.empty() && fuzz_flow == 0) { \
			if (m_on == 0) { \
				TRACE_EVENT_BEGIN(m_category, dynamic(m_name)); \
			} else if (m_on == 1) { \
				TRACE_EVENT_INSTANT(m_category, dynamic(m_name)); \
			} else if (m_on == 2) { \
				TRACE_EVENT_BEGIN(m_category, dynamic(m_name), godot_perfetto::named_track(dynamic(m_track), m_id)); \
			} else { \
				TRACE_EVENT_INSTANT(m_category, dynamic(m_name), godot_perfetto::named_track(dynamic(m_track), m_id)); \
			} \
		} else { \
			const auto fuzz_lambda = [&](perfetto::EventContext p_ctx) { write_args(p_ctx, fuzz_flow, fuzz_args); }; \
			if (m_on == 0) { \
				TRACE_EVENT_BEGIN(m_category, dynamic(m_name), fuzz_lambda); \
			} else if (m_on == 1) { \
				TRACE_EVENT_INSTANT(m_category, dynamic(m_name), fuzz_lambda); \
			} else if (m_on == 2) { \
				TRACE_EVENT_BEGIN(m_category, dynamic(m_name), godot_perfetto::named_track(dynamic(m_track), m_id), fuzz_lambda); \
			} else { \
				TRACE_EVENT_INSTANT(m_category, dynamic(m_name), godot_perfetto::named_track(dynamic(m_track), m_id), fuzz_lambda); \
			} \
		} \
	} while (false)

const char *const CATEGORIES[] = { "game", "dyn", "off" };

/// Runs one session's worth of operations; returns what it must have written.
Recorded run_ops(FuzzedDataProvider &p_data, int p_ops) {
	Recorded recorded;
	const perfetto::DynamicCategory dyn("dyn");
	const perfetto::DynamicCategory off("off");
	uint64_t pending_flow = 0;
	const auto note_track = [&recorded](uint64_t p_uuid, const std::string &p_name, bool p_counter, const char *p_unit) {
		auto found = recorded.tracks.find(p_uuid);
		if (found == recorded.tracks.end()) {
			found = recorded.tracks.emplace(p_uuid, TrackInfo{ p_name, p_counter, {} }).first;
		} else if (found->second.name != p_name || found->second.counter != p_counter) {
			// Two different tracks, one uuid. NamedTrack mixes the id into the
			// name's hash with xor, so a game can pick ids that do this; it
			// takes ids chosen for it, so say so without failing.
			static bool told = false;
			if (!told) {
				told = true;
				std::fprintf(stderr, "track_event_fuzz: note: uuid %llx shared by \"%s\" and \"%s\"\n",
						static_cast<unsigned long long>(p_uuid), printable(found->second.name).c_str(), printable(p_name).c_str());
			}
		}
		if (p_counter) {
			found->second.units.insert(p_unit);
		}
	};
	for (int op = 0; op < p_ops && p_data.remaining_bytes() > 0; op++) {
		const int kind = p_data.ConsumeIntegralInRange(0, 6);
		const int which = p_data.ConsumeIntegralInRange(0, 2);
		const char *category_name = CATEGORIES[which];
		const bool enabled = which != 2;
		const std::string name = p_data.ConsumeRandomLengthString(256);
		Expected event;
		event.name = name;
		event.category = category_name;
		switch (kind) {
			case 0: // begin / instant on the thread
			case 1:
			case 2: // begin_on / instant_on a named track
			case 3: {
				const std::string track = p_data.ConsumeRandomLengthString(64);
				const int64_t id = p_data.ConsumeIntegral<int64_t>();
				const std::vector<Arg> args = consume_args(p_data);
				const uint64_t flow = pending_flow;
				pending_flow = 0;
				if (!enabled) {
					break;
				}
				if (which == 0) {
					FUZZ_EMIT("game", kind, name, track, id, flow, args);
				} else {
					FUZZ_EMIT(dyn, kind, name, track, id, flow, args);
				}
				event.type = (kind == 0 || kind == 2) ? TrackEvent::TYPE_SLICE_BEGIN : TrackEvent::TYPE_INSTANT;
				if (kind >= 2) {
					const uint64_t uuid = godot_perfetto::named_track(dynamic(track), id).uuid;
					event.track = uuid;
					note_track(uuid, track, false, "");
				}
				event.flow = flow != 0 ? std::optional<uint64_t>(flow ^ perfetto::ProcessTrack::Current().uuid) : std::nullopt;
				event.args = args;
				recorded.events.push_back(event);
			} break;
			case 4: { // end, or end_on, with or without arguments
				const bool on_track = p_data.ConsumeBool();
				const std::string track = p_data.ConsumeRandomLengthString(64);
				const int64_t id = p_data.ConsumeIntegral<int64_t>();
				const std::vector<Arg> args = consume_args(p_data);
				if (!enabled) {
					break;
				}
				event.type = TrackEvent::TYPE_SLICE_END;
				event.name.clear();
				event.args = args;
				if (on_track) {
					const uint64_t uuid = godot_perfetto::named_track(dynamic(track), id).uuid;
					event.track = uuid;
					note_track(uuid, track, false, "");
				}
				if (which == 0) {
					FUZZ_END("game", on_track, track, id, args);
				} else {
					FUZZ_END(dyn, on_track, track, id, args);
				}
				recorded.events.push_back(event);
			} break;
			case 5: { // counter
				double value = p_data.ConsumeFloatingPoint<double>();
				if (p_data.ConsumeBool()) {
					uint64_t bits = p_data.ConsumeIntegral<uint64_t>();
					std::memcpy(&value, &bits, sizeof(bits));
				}
				static const char *const UNITS[] = { "", "ns", "bytes", "count", "ms" };
				std::string unit = p_data.ConsumeBool() ? std::string(UNITS[p_data.ConsumeIntegralInRange(0, 4)])
														: p_data.ConsumeRandomLengthString(16);
				// A C string to the library: Godot's text stops at its first NUL.
				unit = unit.c_str();
				if (!enabled) {
					break;
				}
				const perfetto::CounterTrack track = godot_perfetto::counter_track(dynamic(name), unit.c_str());
				if (which == 0) {
					TRACE_COUNTER("game", track, value);
				} else {
					TRACE_COUNTER(dyn, track, value);
				}
				event.type = TrackEvent::TYPE_COUNTER;
				event.track = track.uuid;
				event.value = value;
				note_track(track.uuid, name, true, unit.c_str());
				recorded.events.push_back(event);
			} break;
			default: // flow
				pending_flow = p_data.ConsumeIntegral<uint64_t>();
				break;
		}
	}
	// Leave nothing pending for the next session.
	return recorded;
}

/// The unit a counter descriptor says, as the library's argument was.
std::string unit_of(const perfetto::protos::pbzero::CounterDescriptor_Decoder &p_counter) {
	using perfetto::protos::pbzero::CounterDescriptor;
	if (p_counter.has_unit_name()) {
		return p_counter.unit_name().ToStdString();
	}
	switch (p_counter.unit()) {
		case CounterDescriptor::UNIT_TIME_NS:
			return "ns";
		case CounterDescriptor::UNIT_SIZE_BYTES:
			return "bytes";
		case CounterDescriptor::UNIT_COUNT:
			return "count";
		default:
			return "";
	}
}

uint64_t bits_of(double p_value) {
	uint64_t bits = 0;
	std::memcpy(&bits, &p_value, sizeof(bits));
	return bits;
}

/// Decodes `p_trace` and checks it holds exactly `p_recorded`.
void verify(const std::vector<char> &p_trace, const Recorded &p_recorded) {
	using namespace perfetto::protos::pbzero;
	protozero::ProtoDecoder trace(reinterpret_cast<const uint8_t *>(p_trace.data()), p_trace.size());
	std::map<uint32_t, std::map<uint64_t, std::string>> event_names;
	std::map<uint32_t, std::map<uint64_t, std::string>> category_names;
	std::map<uint32_t, uint64_t> default_tracks;
	std::map<uint64_t, std::string> track_names;
	std::map<uint64_t, std::string> track_units;
	std::set<uint64_t> counter_tracks;
	uint32_t event_sequence = 0;
	size_t next = 0;
	for (auto field = trace.ReadField(); field.valid(); field = trace.ReadField()) {
		check(field.id() == 1, "a trace field other than packet");
		TracePacket_Decoder packet(field.as_bytes());
		if (packet.has_track_descriptor()) {
			TrackDescriptor_Decoder track(packet.track_descriptor());
			const std::string name = track.has_static_name() ? track.static_name().ToStdString() : track.name().ToStdString();
			const auto described = track_names.find(track.uuid());
			// Described again after a reset: still the same track.
			check(described == track_names.end() || described->second == name, "a track described with two names",
					printable(name));
			track_names[track.uuid()] = name;
			if (track.has_counter()) {
				counter_tracks.insert(track.uuid());
				CounterDescriptor_Decoder counter(track.counter());
				track_units[track.uuid()] = unit_of(counter);
			}
		}
		// Per sequence: what one thread interned and its default track.
		const uint32_t sequence = packet.trusted_packet_sequence_id();
		if ((packet.sequence_flags() & TracePacket::SEQ_INCREMENTAL_STATE_CLEARED) != 0) {
			event_names[sequence].clear();
			category_names[sequence].clear();
		}
		if (packet.has_trace_packet_defaults()) {
			TracePacketDefaults_Decoder defaults(packet.trace_packet_defaults());
			TrackEventDefaults_Decoder event_defaults(defaults.track_event_defaults());
			default_tracks[sequence] = event_defaults.track_uuid();
		}
		if (packet.has_interned_data()) {
			InternedData_Decoder interned(packet.interned_data());
			for (auto it = interned.event_names(); it; ++it) {
				EventName_Decoder entry(*it);
				event_names[sequence][entry.iid()] = entry.name().ToStdString();
			}
			for (auto it = interned.event_categories(); it; ++it) {
				EventCategory_Decoder entry(*it);
				category_names[sequence][entry.iid()] = entry.name().ToStdString();
			}
		}
		if (!packet.has_track_event()) {
			continue;
		}
		// The test's events come from one thread: one sequence.
		if (event_sequence == 0) {
			event_sequence = sequence;
		}
		check(sequence == event_sequence, "events on a second sequence");
		check(!packet.previous_packet_dropped() || next == 0, "a packet dropped mid-trace");
		const uint64_t default_track = default_tracks[sequence];
		TrackEvent_Decoder event(packet.track_event());
		check(next < p_recorded.events.size(), "more events than were written");
		const Expected &want = p_recorded.events[next];
		const std::string at = std::to_string(next);
		next++;
		check(event.type() == want.type, "event type", at);
		std::string name;
		if (event.has_name_iid()) {
			const auto found = event_names[sequence].find(event.name_iid());
			check(found != event_names[sequence].end(), "an event name id not interned", at);
			name = found->second;
		} else {
			name = event.name().ToStdString();
		}
		if (want.type != TrackEvent::TYPE_SLICE_END && want.type != TrackEvent::TYPE_COUNTER) {
			check(name == want.name, "event name", at + ": " + printable(name) + " != " + printable(want.name));
		}
		std::string category;
		for (auto it = event.category_iids(); it; ++it) {
			const auto found = category_names[sequence].find(*it);
			check(found != category_names[sequence].end(), "a category id not interned", at);
			category = found->second;
		}
		for (auto it = event.categories(); it; ++it) {
			category = (*it).ToStdString();
		}
		// An end names no category: it closes whatever its track has open.
		if (want.type != TrackEvent::TYPE_COUNTER && want.type != TrackEvent::TYPE_SLICE_END) {
			check(category == want.category, "event category", at + ": " + category);
		}
		const uint64_t track = event.has_track_uuid() ? event.track_uuid() : default_track;
		if (want.track) {
			check(track == *want.track, "event track", at);
			const auto described = track_names.find(track);
			check(described != track_names.end(), "an event on a track never described", at);
			const TrackInfo &info = p_recorded.tracks.at(track);
			// The SDK writes a track's name as a C string: it ends at a NUL.
			check(described->second == info.name.c_str(), "track name", at + ": " + printable(described->second) + " != " + printable(info.name));
			check(info.counter == (counter_tracks.count(track) != 0), "a counter on a track not described as one", at);
			if (info.counter) {
				check(info.units.count(track_units[track]) != 0, "counter unit", at + ": " + printable(track_units[track]));
			}
		} else {
			check(counter_tracks.count(track) == 0 && track != 0 && track == default_track, "a thread event off its thread's track", at);
		}
		if (want.type == TrackEvent::TYPE_COUNTER) {
			check(event.has_double_counter_value(), "a counter without its double value", at);
			check(bits_of(event.double_counter_value()) == bits_of(want.value), "counter value", at);
		}
		std::vector<uint64_t> flows;
		for (auto it = event.flow_ids(); it; ++it) {
			flows.push_back(*it);
		}
		for (auto it = event.flow_ids_old(); it; ++it) {
			flows.push_back(*it);
		}
		if (want.flow) {
			check(flows.size() == 1 && flows[0] == *want.flow, "flow id", at);
		} else {
			check(flows.empty(), "a flow on an event that was given none", at);
		}
		size_t arg = 0;
		for (auto it = event.debug_annotations(); it; ++it, ++arg) {
			check(arg < want.args.size(), "more arguments than were given", at);
			const Arg &given = want.args[arg];
			DebugAnnotation_Decoder annotation(*it);
			check(annotation.name().ToStdString() == given.name, "argument name", at);
			switch (given.kind) {
				case 0:
					check(annotation.has_bool_value() && annotation.bool_value() == (given.int_value != 0), "bool argument", at);
					break;
				case 1:
					check(annotation.has_int_value() && annotation.int_value() == given.int_value, "int argument", at);
					break;
				case 2:
					check(annotation.has_double_value() && bits_of(annotation.double_value()) == bits_of(given.double_value),
							"double argument", at);
					break;
				default:
					check(annotation.string_value().ToStdString() == given.text, "string argument", at);
					break;
			}
		}
		check(arg == want.args.size(), "fewer arguments than were given", at);
	}
	check(next == p_recorded.events.size(), "events missing from the trace",
			std::to_string(next) + " of " + std::to_string(p_recorded.events.size()));
}

std::unique_ptr<perfetto::TracingSession> start(int64_t p_buffer_kb) {
	perfetto::TraceConfig config;
	config.add_buffers()->set_size_kb(static_cast<uint32_t>(p_buffer_kb));
	config.mutable_incremental_state_config()->set_clear_period_ms(godot_perfetto::incremental_state_period_ms(p_buffer_kb));
	auto *source = config.add_data_sources()->mutable_config();
	source->set_name("track_event");
	perfetto::protos::gen::TrackEventConfig track_events;
	track_events.add_disabled_categories("*");
	track_events.add_enabled_categories("game");
	track_events.add_enabled_categories("dyn");
	source->set_track_event_config_raw(track_events.SerializeAsString());
	auto session = perfetto::Tracing::NewTrace(perfetto::kInProcessBackend);
	session->Setup(config);
	session->StartBlocking();
	return session;
}

} // namespace

extern "C" int LLVMFuzzerInitialize(int *, char ***) {
	perfetto::TracingInitArgs args;
	args.backends = perfetto::kInProcessBackend;
	args.log_message_callback = [](perfetto::LogMessageCallbackArgs) {};
	perfetto::Tracing::Initialize(args);
	godot_perfetto::TrackEvent::Register();
	return 0;
}

extern "C" int LLVMFuzzerTestOneInput(const uint8_t *p_data, size_t p_size) {
	FuzzedDataProvider data(p_data, p_size);
	// Two sessions in a row: the second's trace must read on its own, with
	// nothing interned or described only in the first.
	const int sessions = data.ConsumeIntegralInRange(1, 2);
	for (int i = 0; i < sessions; i++) {
		auto session = start(1024);
		const Recorded recorded = run_ops(data, 48);
		godot_perfetto::TrackEvent::Flush();
		session->StopBlocking();
		verify(session->ReadTraceBlocking(), recorded);
	}
	return 0;
}
