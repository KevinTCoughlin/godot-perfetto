# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT
extends RefCounted

## Hands one trace file to the Perfetto UI in a browser.
##
## ui.perfetto.dev opens a trace named in its address only from
## http://127.0.0.1:9001, the address Perfetto's own record_android_trace
## serves on. This serves that one file there, to that one site, and stops
## once the page has fetched it or `TIMEOUT_MSEC` has passed.
##
## Any program on the machine, and any web page through the browser, can
## connect while it serves. Only a request naming this host gets anything, and
## a request is answered or dropped once it reaches `MAX_REQUEST` bytes.

const PORT := 9001
const ORIGIN := "https://ui.perfetto.dev"
const TIMEOUT_MSEC := 60_000
## The Host header a browser sends for the address `serve()` returns.
const HOST := "127.0.0.1:%d" % PORT
## Longest request kept while waiting for its end. The Perfetto UI's is a few
## hundred bytes.
const MAX_REQUEST := 8192

var _server := TCPServer.new()
var _bytes := PackedByteArray()
var _file_name := ""
var _deadline := 0
var _clients: Array[StreamPeerTCP] = []
var _requests: Array[PackedByteArray] = []


## Start serving `bytes` as `file_name`. Returns the address to give the
## Perfetto UI, or an empty string if the port is taken.
func serve(bytes: PackedByteArray, file_name: String) -> String:
	stop()
	if _server.listen(PORT, "127.0.0.1") != OK:
		return ""
	_bytes = bytes
	_file_name = file_name
	_deadline = Time.get_ticks_msec() + TIMEOUT_MSEC
	return "%s/#!/?url=http://127.0.0.1:%d/%s" % [ORIGIN, PORT, file_name.uri_encode()]


func is_serving() -> bool:
	return _server.is_listening()


func stop() -> void:
	for client in _clients:
		client.disconnect_from_host()
	_clients.clear()
	_requests.clear()
	_server.stop()
	_bytes = PackedByteArray()


## Call every frame while `is_serving()`.
func poll() -> void:
	if not _server.is_listening():
		return
	if Time.get_ticks_msec() > _deadline:
		stop()
		return
	while _server.is_connection_available():
		_clients.append(_server.take_connection())
		_requests.append(PackedByteArray())
	var served := false
	for index in range(_clients.size() - 1, -1, -1):
		var client := _clients[index]
		client.poll()
		if client.get_status() != StreamPeerTCP.STATUS_CONNECTED:
			_clients.remove_at(index)
			_requests.remove_at(index)
			continue
		var available := client.get_available_bytes()
		if available > 0:
			var limit := MAX_REQUEST + 1 - _requests[index].size()
			if limit > 0:
				_requests[index].append_array(client.get_data(mini(available, limit))[1])
		# A request is ASCII; decoding it as UTF-8 would log an error on
		# every poll for each stray byte. Decoding stops at a NUL byte, which
		# no request may hold.
		var request := _requests[index].get_string_from_ascii()
		var header_end := request.find("\r\n\r\n")
		if _requests[index].has(0):
			_reply(client, "400 Bad Request")
		elif (
			(header_end == -1 and _requests[index].size() > MAX_REQUEST)
			or (header_end != -1 and header_end + 4 > MAX_REQUEST)
		):
			_reply(client, "431 Request Header Fields Too Large")
		elif header_end != -1:
			served = _answer(client, request) or served
		else:
			continue
		client.disconnect_from_host()
		_clients.remove_at(index)
		_requests.remove_at(index)
	if served:
		stop()


## Answers one request. True once the trace itself has been sent.
func _answer(client: StreamPeerTCP, request: String) -> bool:
	var lines := request.get_slice("\r\n\r\n", 0).split("\r\n")
	var first := lines[0].split(" ")
	var method := first[0] if first.size() > 0 else ""
	var raw_path := first[1] if first.size() > 1 else ""
	var hosts := PackedStringArray()
	for line in lines.slice(1):
		if line.to_lower().begins_with("host:"):
			hosts.append(line.substr(5).strip_edges())
	# A page that points its own domain at 127.0.0.1 (DNS rebinding) is
	# same-origin with this server, so CORS would not keep the trace from it.
	# Its requests name its domain, not this host.
	if hosts != PackedStringArray([HOST]):
		_reply(client, "404 Not Found")
		return false
	var cors := "Access-Control-Allow-Origin: %s\r\n" % ORIGIN
	if method == "OPTIONS":
		client.put_data(
			(
				(
					(
						"HTTP/1.1 204 No Content\r\n%sAccess-Control-Allow-Methods: GET\r\n"
						+ "Content-Length: 0\r\nConnection: close\r\n\r\n"
					)
					% cors
				)
				. to_utf8_buffer()
			)
		)
		return false
	if method != "GET" or _decode_path(raw_path) != ("/" + _file_name).to_utf8_buffer():
		_reply(client, "404 Not Found")
		return false
	var head := (
		(
			"HTTP/1.1 200 OK\r\n%sCache-Control: no-cache\r\n"
			+ "Content-Type: application/octet-stream\r\nContent-Length: %d\r\n"
			+ "Connection: close\r\n\r\n"
		)
		% [cors, _bytes.size()]
	)
	client.put_data(head.to_utf8_buffer())
	client.put_data(_bytes)
	return true


## An empty answer with `status`, such as "404 Not Found".
func _reply(client: StreamPeerTCP, status: String) -> void:
	client.put_data(
		("HTTP/1.1 %s\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" % status).to_utf8_buffer()
	)


## Decodes percent-encoded bytes from a request path per RFC 3986 without
## turning '+' into a space, truncating on %00, or logging UTF-8 errors.
## Returns an empty array on malformed escapes or non-ASCII characters.
static func _decode_path(raw: String) -> PackedByteArray:
	var out := PackedByteArray()
	var index := 0
	var length := raw.length()
	while index < length:
		var code := raw.unicode_at(index)
		if code == 37:  # '%'
			if index + 2 >= length:
				return PackedByteArray()
			var hi := _hex_value(raw.unicode_at(index + 1))
			var lo := _hex_value(raw.unicode_at(index + 2))
			if hi < 0 or lo < 0:
				return PackedByteArray()
			out.append((hi << 4) | lo)
			index += 3
		elif code >= 128:
			return PackedByteArray()
		else:
			out.append(code)
			index += 1
	return out


static func _hex_value(code: int) -> int:
	if code >= 48 and code <= 57:  # '0'-'9'
		return code - 48
	if code >= 65 and code <= 70:  # 'A'-'F'
		return code - 55
	if code >= 97 and code <= 102:  # 'a'-'f'
		return code - 87
	return -1
