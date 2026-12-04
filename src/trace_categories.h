// SPDX-FileCopyrightText: 2026 Kevin Coughlin
//
// SPDX-License-Identifier: MIT

#pragma once

#include <perfetto.h>

// One category for the MVP. A session enables it by name (`game`) or with
// `*`; the engine's own categories on a Perfetto template are `godot_*`.
PERFETTO_DEFINE_CATEGORIES_IN_NAMESPACE(
		godot_perfetto,
		perfetto::Category("game").SetDescription("Events the game emits through PerfettoTrace"));

PERFETTO_USE_CATEGORIES_FROM_NAMESPACE(godot_perfetto);
