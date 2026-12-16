// SPDX-FileCopyrightText: 2026 Kevin Coughlin
//
// SPDX-License-Identifier: MIT

#pragma once

// The tracks PerfettoTrace writes events onto, built from plain C++ types so
// that tests/fuzz builds them the same way without Godot.

#include <perfetto.h>

#include <algorithm>
#include <cstdint>
#include <cstring>

namespace godot_perfetto {

// How often each thread writes its event names and track descriptions again.
// They must be written again before the ring buffer wraps, or a reader drops
// every event the thread recorded since: a 1 MiB buffer at 100k events a
// second wrapped in about 0.25 s, so a 1 s period left traces empty. An eighth
// of a millisecond per KiB keeps up with about 8 MB/s of events.
inline uint32_t incremental_state_period_ms(int64_t p_buffer_kb) {
	constexpr int64_t MIN_PERIOD_MS = 10;
	constexpr int64_t MAX_PERIOD_MS = 1000;
	return static_cast<uint32_t>(std::clamp<int64_t>(p_buffer_kb / 8, MIN_PERIOD_MS, MAX_PERIOD_MS));
}

/// The process-wide track `p_name`, told apart from others of that name by
/// `p_id`.
inline perfetto::NamedTrack named_track(perfetto::DynamicString p_name, int64_t p_id) {
	return perfetto::NamedTrack(p_name, static_cast<uint64_t>(p_id));
}

/// The process-wide counter track `p_name`, its values in `p_unit` (a C
/// string; empty for none). The three units Perfetto has a name for are
/// written as that name; any other is written as text. The track is the same
/// one whatever the unit: only its name tells tracks apart.
inline perfetto::CounterTrack counter_track(perfetto::DynamicString p_name, const char *p_unit) {
	using Unit = perfetto::CounterTrack::Unit;
	const perfetto::CounterTrack track(p_name);
	if (p_unit[0] == '\0') {
		return track;
	}
	if (std::strcmp(p_unit, "ns") == 0) {
		return track.set_unit(Unit::UNIT_TIME_NS);
	}
	if (std::strcmp(p_unit, "bytes") == 0) {
		return track.set_unit(Unit::UNIT_SIZE_BYTES);
	}
	if (std::strcmp(p_unit, "count") == 0) {
		return track.set_unit(Unit::UNIT_COUNT);
	}
	// Read when the event writes the track's description, before p_unit goes.
	return track.set_unit_name(p_unit);
}

} // namespace godot_perfetto
