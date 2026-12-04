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

const PORT := 9001
const ORIGIN := "https://ui.perfetto.dev"
const TIMEOUT_MSEC := 60_000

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
			_requests[index].append_array(client.get_data(available)[1])
		var request := _requests[index].get_string_from_utf8()
		if not request.contains("\r\n\r\n"):
			continue
		served = _answer(client, request) or served
		client.disconnect_from_host()
		_clients.remove_at(index)
		_requests.remove_at(index)
	if served:
		stop()


## Answers one request. True once the trace itself has been sent.
func _answer(client: StreamPeerTCP, request: String) -> bool:
	var first := request.get_slice("\r\n", 0).split(" ")
	var method := first[0] if first.size() > 0 else ""
	var path := first[1].uri_decode() if first.size() > 1 else ""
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
	if method != "GET" or path != "/" + _file_name:
		client.put_data(
			(
				"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
				. to_utf8_buffer()
			)
		)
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
