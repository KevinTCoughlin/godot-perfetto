# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends RefCounted

## Random requests against addons/perfetto_trace/trace_server.gd, the one
## listener the addon opens. While it serves, anything on the machine can reach
## 127.0.0.1:9001, and so can any web page through the browser. Whatever
## arrives must get a short answer or none, must never get the trace unless it
## is the request the Perfetto UI makes, and must never put an error in the
## editor's Output.
##
## Seeded, so a failure names the seed and the request that reproduces it.
## run_tests.gd runs a few hundred requests; raise FUZZ_REQUESTS to run more.

const TraceServer := preload("res://addons/perfetto_trace/trace_server.gd")
const NAME := "a trace.perfetto-trace"
## What a browser sends for the address serve() returns.
const HOST := "127.0.0.1:9001"

const METHODS: Array[String] = ["GET", "GET", "GET", "OPTIONS", "POST", "HEAD", "get", ""]
const PATHS: Array[String] = [
	"/a%20trace.perfetto-trace",  # what the Perfetto UI asks for
	"/a%20trace.perfetto-trace",
	"/a%20trace%2Eperfetto-trace",  # the same name, encoded differently
	"/a trace.perfetto-trace",  # unencoded: the space splits the request line
	"/a%20trace.perfetto-trace?x=1",
	"//a%20trace.perfetto-trace",
	"/A%20TRACE.PERFETTO-TRACE",
	"/other",
	"/%zz",
	"",
]
## Each entry is the Host headers of one request.
const HOSTS: Array = [
	[HOST],
	[HOST],
	[HOST],
	["rebound.example:9001"],  # a page whose own domain now points at 127.0.0.1
	["localhost:9001"],
	["127.0.0.1"],
	[],
	[HOST, "rebound.example:9001"],
]

var _failures := PackedStringArray()
var _rng := RandomNumberGenerator.new()
var _refused := 0


func run(fuzz_seed := 1, requests := 300) -> PackedStringArray:
	var env_requests := OS.get_environment("FUZZ_REQUESTS")
	if env_requests.is_valid_int():
		requests = env_requests.to_int()
	_rng.seed = fuzz_seed
	var trace := PackedByteArray()
	trace.resize(70_000)
	for index in trace.size():
		trace[index] = index % 253
	var server: RefCounted = TraceServer.new()
	# Logger arrived in Godot 4.5. On 4.4 the errors go unchecked, and the
	# calls go through call() so this still parses there.
	var log: Object = null
	if ClassDB.class_exists("Logger"):
		log = load("res://tests/error_log.gd").new()
		OS.call("add_logger", log)
	if server.serve(trace, NAME).is_empty():
		_failures.append("fuzz: could not listen on 127.0.0.1:9001")
	else:
		_check_oversized_complete_request(server, trace)
		_check_path_decoding(server, trace)
		_check_slow_reader_does_not_block(server)
	for index in requests:
		if not server.is_serving() and server.serve(trace, NAME).is_empty():
			_failures.append("fuzz: could not listen on 127.0.0.1:9001")
			break
		_one(server, trace, "seed %d request %d" % [fuzz_seed, index])
		if _failures.size() >= 5:
			break
	server.stop()
	if env_requests.is_valid_int():
		print("fuzz: %d requests, %d refused connections retried" % [requests, _refused])
	if log == null:
		return _failures
	OS.call("remove_logger", log)
	for error: String in log.errors.slice(0, 3):
		_failures.append("fuzz: a request put an error in the Output: %s" % error)
	return _failures


func _one(server: RefCounted, trace: PackedByteArray, label: String) -> void:
	var method: String = METHODS[_rng.randi() % METHODS.size()]
	var path: String = PATHS[_rng.randi() % PATHS.size()]
	var hosts: Array = HOSTS[_rng.randi() % HOSTS.size()]
	var head := ("%s %s HTTP/1.1\r\n" % [method, path]).to_ascii_buffer()
	var lines: Array[PackedByteArray] = []
	for host: String in hosts:
		var name: String = ["Host", "host", "HOST"][_rng.randi() % 3]
		var space: String = ["", " ", "  "][_rng.randi() % 3]
		lines.append(("%s:%s%s\r\n" % [name, space, host]).to_ascii_buffer())
	for noise in _rng.randi() % 4:
		lines.append(_noise_header())
	lines.shuffle()
	for line in lines:
		head.append_array(line)

	var oversized := _rng.randf() < 0.03
	var complete := not oversized and _rng.randf() >= 0.08
	if oversized:
		while head.size() <= TraceServer.MAX_REQUEST:
			head.append_array(_noise_header())
	if complete:
		head.append_array("\r\n".to_ascii_buffer())

	var want := _expected(
		method, path, hosts, complete, oversized, head.slice(0, TraceServer.MAX_REQUEST + 1).has(0)
	)
	var answer := _exchange(server, _chunks(head), 5000 if want != 0 else 150)
	var shown := head.duplicate()
	for index in shown.size():
		if shown[index] == 0:
			shown[index] = 0x3F  # "?": decoding would stop at the NUL
	var request := shown.get_string_from_ascii().c_escape().left(300)
	var status := answer.slice(0, 12).get_string_from_ascii()
	if want == 0:
		if not answer.is_empty() or not server.is_serving():
			_failures.append("fuzz %s: %s got %s; want no answer yet" % [label, request, status])
		return
	# A request refused as it arrives (400, 431) may still be arriving when the
	# server hangs up. Closing with input unread resets the connection, and on
	# Windows the client then loses the answer: no answer is fine too.
	if (want == 400 or want == 431) and answer.is_empty():
		if not server.is_serving():
			_failures.append("fuzz %s: %s stopped the server" % [label, request])
		return
	if not status.begins_with("HTTP/1.1 %d" % want):
		_failures.append("fuzz %s: %s got %s; want %d" % [label, request, status, want])
		return
	if want == 200:
		var split := answer.get_string_from_ascii().find("\r\n\r\n")
		if answer.slice(split + 4) != trace or server.is_serving():
			_failures.append("fuzz %s: the trace did not arrive whole, or it kept serving" % label)
	elif not server.is_serving():
		_failures.append("fuzz %s: %s stopped the server" % [label, request])


## The answer's status, or 0 for none yet: the server waits for the end of the
## request, unless the request has grown past MAX_REQUEST without one. A NUL
## byte, which no request may hold, is refused when it arrives.
func _expected(
	method: String, path: String, hosts: Array, complete: bool, oversized: bool, nul: bool
) -> int:
	var want := 404
	if nul:
		want = 400
	elif oversized:
		want = 431
	elif not complete:
		want = 0
	elif hosts != [HOST]:
		want = 404
	elif method == "OPTIONS":
		want = 204
	elif method == "GET" and not path.contains(" ") and path.uri_decode() == "/" + NAME:
		want = 200
	return want
	if method == "OPTIONS":
		return 204
	if method == "GET" and not path.contains(" ") and path.uri_decode() == "/" + NAME:
		return 200
	return 404


## A complete HTTP request whose headers exceed MAX_REQUEST must be refused
## with 431 even when it arrives whole with its terminating blank line.
func _check_oversized_complete_request(server: RefCounted, trace: PackedByteArray) -> void:
	var prefix := ("GET /%s HTTP/1.1\r\nHost: %s\r\n" % [NAME.uri_encode(), HOST]).to_ascii_buffer()
	var header_prefix := "X-Pad: ".to_ascii_buffer()
	var oversized := prefix.duplicate()
	var over_remaining := TraceServer.MAX_REQUEST + 1 - oversized.size() - header_prefix.size() - 4
	oversized.append_array(header_prefix)
	oversized.append_array("a".repeat(over_remaining).to_ascii_buffer())
	oversized.append_array("\r\n\r\n".to_ascii_buffer())

	var answer := _exchange(server, [oversized], 5000)
	var status := answer.slice(0, 12).get_string_from_ascii()
	if not status.begins_with("HTTP/1.1 431") or not server.is_serving():
		_failures.append(
			(
				"fuzz oversized complete: got %s (serving=%s); want 431 and keep serving"
				% [status, server.is_serving()]
			)
		)
		return

	# A request right at MAX_REQUEST bytes is still accepted.
	var exact := prefix.duplicate()
	var remaining := TraceServer.MAX_REQUEST - exact.size() - header_prefix.size() - 4
	exact.append_array(header_prefix)
	exact.append_array("a".repeat(remaining).to_ascii_buffer())
	exact.append_array("\r\n\r\n".to_ascii_buffer())
	var ok_answer := _exchange(server, [exact], 5000)
	var ok_status := ok_answer.slice(0, 12).get_string_from_ascii()
	var split := ok_answer.get_string_from_ascii().find("\r\n\r\n")
	if not ok_status.begins_with("HTTP/1.1 200") or ok_answer.slice(split + 4) != trace:
		_failures.append("fuzz max-size request: got %s; want 200 with full trace" % ok_status)


## Path matching must use RFC 3986 percent-decoding without logging UTF-8
## errors, truncating on %00, or translating '+' to spaces.
func _check_path_decoding(server: RefCounted, trace: PackedByteArray) -> void:
	if not server.is_serving() and server.serve(trace, NAME).is_empty():
		_failures.append("fuzz path decoding: could not listen on 127.0.0.1:9001")
		return
	var rejected := [
		["/%FF", HOST, "invalid percent-encoded UTF-8"],
		["/%C0%AF", "rebound.example:9001", "invalid percent-encoded UTF-8 with wrong host"],
		["/a%20trace.perfetto-trace%00evil", HOST, "encoded NUL byte suffix"],
		["/a+trace.perfetto-trace", HOST, "plus sign must not match space"],
	]
	for entry: Array in rejected:
		var raw := ("GET %s HTTP/1.1\r\nHost: %s\r\n\r\n" % [entry[0], entry[1]]).to_ascii_buffer()
		var answer := _exchange(server, [raw], 5000)
		var status := answer.slice(0, 12).get_string_from_ascii()
		if not status.begins_with("HTTP/1.1 404") or not server.is_serving():
			_failures.append(
				(
					"fuzz path (%s): got %s (serving=%s); want 404 and keep serving"
					% [entry[2], status, server.is_serving()]
				)
			)

	for file_case: Array in [
		["trace+1.perfetto-trace", "/trace+1.perfetto-trace", "literal plus in filename"],
		["tést.perfetto-trace", "/t%C3%A9st.perfetto-trace", "UTF-8 filename"],
	]:
		if server.serve(trace, file_case[0]).is_empty():
			_failures.append("fuzz path (%s): could not listen" % file_case[2])
			return
		var raw := ("GET %s HTTP/1.1\r\nHost: %s\r\n\r\n" % [file_case[1], HOST]).to_ascii_buffer()
		var answer := _exchange(server, [raw], 5000)
		var status := answer.slice(0, 12).get_string_from_ascii()
		var split := answer.get_string_from_ascii().find("\r\n\r\n")
		if (
			not status.begins_with("HTTP/1.1 200")
			or answer.slice(split + 4) != trace
			or server.is_serving()
		):
			_failures.append(
				"fuzz path (%s): got %s; want 200 with full trace" % [file_case[2], status]
			)


## A slow or stalled client fetching a large trace must not block poll(), must
## still receive the whole trace once it reads, and must stop serving if the
## deadline expires.
func _check_slow_reader_does_not_block(server: RefCounted) -> void:
	var big := PackedByteArray()
	big.resize(2 * 1024 * 1024)
	big.fill(42)
	big[0] = 1
	big[1024 * 1024] = 2
	big[big.size() - 1] = 3
	if server.serve(big, "big.perfetto-trace").is_empty():
		_failures.append("fuzz slow reader: could not listen on 127.0.0.1:9001")
		return

	var done_lock := Mutex.new()
	var done_state := [false]
	var thread := Thread.new()
	thread.start(_fetch_delayed_client.bind(done_lock, done_state, 350))

	var max_poll_ms := 0
	var deadline := Time.get_ticks_msec() + 6000
	while Time.get_ticks_msec() < deadline:
		done_lock.lock()
		var finished: bool = done_state[0]
		done_lock.unlock()
		if finished:
			break
		var poll_start := Time.get_ticks_msec()
		server.poll()
		var poll_ms := Time.get_ticks_msec() - poll_start
		if poll_ms > max_poll_ms:
			max_poll_ms = poll_ms
		OS.delay_msec(5)
	var result: Array = thread.wait_to_finish()
	if not result[0]:
		_failures.append("fuzz slow reader: client did not connect")
		return
	if max_poll_ms >= 200:
		_failures.append(
			"fuzz slow reader: poll() blocked for %d ms while client paused reading" % max_poll_ms
		)
		return
	var answer: PackedByteArray = result[1]
	var status := answer.slice(0, 12).get_string_from_ascii()
	var split := answer.get_string_from_ascii().find("\r\n\r\n")
	if (
		not status.begins_with("HTTP/1.1 200")
		or split == -1
		or answer.slice(split + 4) != big
		or server.is_serving()
	):
		var body_len := answer.size() - (split + 4) if split != -1 else -1
		_failures.append(
			(
				"fuzz slow reader: got %s len=%d (expected %d, serving=%s)"
				% [status, body_len, big.size(), server.is_serving()]
			)
		)
		return
	_check_stalled_deadline(server, big)


func _check_stalled_deadline(server: RefCounted, big: PackedByteArray) -> void:
	if server.serve(big, "big.perfetto-trace").is_empty():
		_failures.append("fuzz slow reader deadline: could not listen on 127.0.0.1:9001")
		return
	var stalled := _connect(server)
	if stalled == null:
		return
	var req := ("GET /big.perfetto-trace HTTP/1.1\r\nHost: %s\r\n\r\n" % HOST).to_ascii_buffer()
	stalled.put_data(req)
	var start_deadline := Time.get_ticks_msec() + 500
	while Time.get_ticks_msec() < start_deadline:
		var poll_start := Time.get_ticks_msec()
		server.poll()
		var poll_ms := Time.get_ticks_msec() - poll_start
		if poll_ms >= 200:
			stalled.disconnect_from_host()
			_failures.append("fuzz slow reader deadline: poll() blocked for %d ms" % poll_ms)
			return
		if not server._out_body_sent.is_empty() and server._out_body_sent[0] >= 0:
			break
		OS.delay_msec(1)
	server._deadline = Time.get_ticks_msec() - 1
	server.poll()
	var still_serving: bool = server.is_serving()
	stalled.disconnect_from_host()
	if still_serving:
		_failures.append("fuzz slow reader deadline: server stayed active past deadline")


func _fetch_delayed_client(done_lock: Mutex, done_state: Array, pause_msec: int) -> Array:
	var client := StreamPeerTCP.new()
	client.connect_to_host("127.0.0.1", TraceServer.PORT)
	var connect_deadline := Time.get_ticks_msec() + 1000
	while Time.get_ticks_msec() < connect_deadline:
		client.poll()
		if client.get_status() == StreamPeerTCP.STATUS_CONNECTED:
			break
		if client.get_status() != StreamPeerTCP.STATUS_CONNECTING:
			break
		OS.delay_msec(1)
	var connected := client.get_status() == StreamPeerTCP.STATUS_CONNECTED
	var answer := PackedByteArray()
	if connected:
		var req := (
			"GET /big.perfetto-trace HTTP/1.1\r\nHost: %s\r\n\r\n" % HOST
		).to_ascii_buffer()
		client.put_data(req)
		# Pause before reading so a synchronous put_data() blocks poll().
		OS.delay_msec(pause_msec)
		var read_deadline := Time.get_ticks_msec() + 5000
		while Time.get_ticks_msec() < read_deadline:
			client.poll()
			if client.get_status() != StreamPeerTCP.STATUS_CONNECTED:
				break
			var available := client.get_available_bytes()
			if available > 0:
				answer.append_array(client.get_data(available)[1])
			else:
				OS.delay_msec(1)
	client.disconnect_from_host()
	done_lock.lock()
	done_state[0] = true
	done_lock.unlock()
	return [connected, answer]


## A header line of random bytes, never a line break.
func _noise_header() -> PackedByteArray:
	var line := "X-%d: " % _rng.randi_range(0, 99)
	var bytes := line.to_ascii_buffer()
	for index in _rng.randi_range(0, 40):
		var byte := _rng.randi_range(0, 255)
		if byte != 10 and byte != 13:
			bytes.append(byte)
	bytes.append_array("\r\n".to_ascii_buffer())
	return bytes


## The request in one to three pieces, sent on successive polls.
func _chunks(bytes: PackedByteArray) -> Array[PackedByteArray]:
	var cuts: Array[int] = [0, bytes.size()]
	for cut in _rng.randi() % 3:
		cuts.append(_rng.randi_range(0, bytes.size()))
	cuts.sort()
	var chunks: Array[PackedByteArray] = []
	for index in cuts.size() - 1:
		if cuts[index + 1] > cuts[index]:
			chunks.append(bytes.slice(cuts[index], cuts[index + 1]))
	return chunks


## Sends the chunks, polling the server by hand as the editor would, and
## returns whatever comes back before the server hangs up or `wait_msec` ends.
func _exchange(
	server: RefCounted, chunks: Array[PackedByteArray], wait_msec: int
) -> PackedByteArray:
	var answer := PackedByteArray()
	var client := _connect(server)
	if client == null:
		_failures.append("fuzz: 127.0.0.1:%d refused five connections in a row" % TraceServer.PORT)
		return answer
	var sent := 0
	var deadline := Time.get_ticks_msec() + wait_msec
	while Time.get_ticks_msec() < deadline:
		server.poll()
		client.poll()
		var status := client.get_status()
		if status == StreamPeerTCP.STATUS_CONNECTED:
			# Read before writing: a write to a connection the server has already
			# answered and closed fails and closes this end (seen on macOS), and
			# reading it then logs an error that the test blames on the server.
			if client.get_available_bytes() > 0:
				answer.append_array(client.get_data(client.get_available_bytes())[1])
			if sent < chunks.size():
				client.put_data(chunks[sent])
				sent += 1
		else:
			break
		OS.delay_msec(1)
	client.disconnect_from_host()
	# Let the server notice the hang-up before the next request.
	for index in 3:
		server.poll()
		OS.delay_msec(1)
	return answer


## A connection to the server. Opening thousands of connections to one port
## within seconds, as this test does, the system now and then refuses one
## before the server sees it, more often on a busy machine: 4 in 9,000 on macOS
## with every core loaded. That says nothing about the server, so it is retried.
func _connect(server: RefCounted) -> StreamPeerTCP:
	for attempt in 5:
		var client := StreamPeerTCP.new()
		client.connect_to_host("127.0.0.1", TraceServer.PORT)
		var deadline := Time.get_ticks_msec() + 1000
		while Time.get_ticks_msec() < deadline:
			server.poll()
			client.poll()
			var status := client.get_status()
			if status == StreamPeerTCP.STATUS_CONNECTED:
				return client
			if status != StreamPeerTCP.STATUS_CONNECTING:
				break
			OS.delay_msec(1)
		_refused += 1
	return null
