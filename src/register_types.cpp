// SPDX-FileCopyrightText: 2026 Kevin Coughlin
//
// SPDX-License-Identifier: MIT

#include "perfetto_trace.h"

#include <gdextension_interface.h>
#include <godot_cpp/classes/engine.hpp>
#include <godot_cpp/classes/engine_debugger.hpp>
#include <godot_cpp/variant/callable.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/defs.hpp>
#include <godot_cpp/core/memory.hpp>
#include <godot_cpp/godot.hpp>

using namespace godot;

namespace {

godot_perfetto::PerfettoTrace *singleton = nullptr;

void initialize_perfetto_trace_module(ModuleInitializationLevel p_level) {
	if (p_level != MODULE_INITIALIZATION_LEVEL_SCENE) {
		return;
	}
	godot_perfetto::initialize_tracing();
	// Made by PerfettoTrace.scope() only.
	GDREGISTER_ABSTRACT_CLASS(godot_perfetto::PerfettoScope);
	// Made by PerfettoTrace.category() only.
	GDREGISTER_ABSTRACT_CLASS(godot_perfetto::PerfettoCategory);
	GDREGISTER_CLASS(godot_perfetto::PerfettoTrace);
	singleton = memnew(godot_perfetto::PerfettoTrace);
	Engine::get_singleton()->register_singleton("PerfettoTrace", singleton);
	// For the editor's Perfetto debugger tab. Costs nothing with no debugger.
	EngineDebugger::get_singleton()->register_message_capture("perfetto", Callable(singleton, "_debugger_capture"));
	// Before any scene or autoload: a recording asked for on the command
	// line holds the game's startup.
	singleton->start_from_command_line();
}

void uninitialize_perfetto_trace_module(ModuleInitializationLevel p_level) {
	if (p_level != MODULE_INITIALIZATION_LEVEL_SCENE) {
		return;
	}
	if (singleton != nullptr) {
		EngineDebugger::get_singleton()->unregister_message_capture("perfetto");
		Engine::get_singleton()->unregister_singleton("PerfettoTrace");
		memdelete(singleton);
		singleton = nullptr;
	}
	godot_perfetto::shutdown_tracing();
}

} // namespace

extern "C" {

GDExtensionBool GDE_EXPORT perfetto_trace_library_init(GDExtensionInterfaceGetProcAddress p_get_proc_address,
		GDExtensionClassLibraryPtr p_library, GDExtensionInitialization *r_initialization) {
	const GDExtensionBinding::InitObject init_obj(p_get_proc_address, p_library, r_initialization);

	init_obj.register_initializer(initialize_perfetto_trace_module);
	init_obj.register_terminator(uninitialize_perfetto_trace_module);
	init_obj.set_minimum_library_initialization_level(MODULE_INITIALIZATION_LEVEL_SCENE);

	return init_obj.init();
}

} // extern "C"
