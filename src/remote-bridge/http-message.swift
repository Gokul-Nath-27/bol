import Foundation

struct HTTPRequest: Equatable {
	var method: String
	var path: String
	var query: [String: String]
	var headers: [String: String]
	var body: Data

	func header(_ name: String) -> String? { headers[name.lowercased()] }
}

struct HTTPResponse {
	var status: Int
	var headers: [String: String] = [:]
	var body: Data = Data()

	static func json<T: Encodable>(_ value: T, status: Int = 200) -> HTTPResponse {
		let data = (try? RemoteJSON.encoder.encode(value)) ?? Data("{}".utf8)
		return HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: data)
	}

	static func error(_ status: Int, code: String, message: String, headers: [String: String] = [:]) -> HTTPResponse {
		var response = json(ErrorDTO(code: code, message: message), status: status)
		response.headers.merge(headers) { $1 }
		return response
	}

	func serialized(keepAlive: Bool = false) -> Data {
		var all = headers
		all["Content-Length"] = String(body.count)
		all["Connection"] = keepAlive ? "keep-alive" : "close"
		all["Cache-Control"] = "no-store"
		all["X-Content-Type-Options"] = "nosniff"
		var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
		for (key, value) in all.sorted(by: { $0.key < $1.key }) { head += "\(key): \(value)\r\n" }
		head += "\r\n"
		return Data(head.utf8) + body
	}

	static func streamHead() -> Data {
		Data(
			("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nConnection: keep-alive\r\n"
				+ "X-Accel-Buffering: no\r\nX-Content-Type-Options: nosniff\r\n\r\n").utf8)
	}

	static func rawStreamHead(headers: [String: String]) -> Data {
		var all = headers
		all["Connection"] = "close"
		all["Cache-Control"] = "no-store"
		all["X-Content-Type-Options"] = "nosniff"
		var head = "HTTP/1.1 200 OK\r\n"
		for (key, value) in all.sorted(by: { $0.key < $1.key }) { head += "\(key): \(value)\r\n" }
		return Data((head + "\r\n").utf8)
	}

	static func reason(_ status: Int) -> String {
		switch status {
		case 200: return "OK"
		case 201: return "Created"
		case 202: return "Accepted"
		case 400: return "Bad Request"
		case 401: return "Unauthorized"
		case 404: return "Not Found"
		case 405: return "Method Not Allowed"
		case 408: return "Request Timeout"
		case 411: return "Length Required"
		case 413: return "Payload Too Large"
		case 429: return "Too Many Requests"
		case 503: return "Service Unavailable"
		default: return "Error"
		}
	}
}

enum HTTPParseResult: Equatable {
	case incomplete
	case request(HTTPRequest, consumed: Int)
	case failure(status: Int, code: String)
}

enum HTTPParser {
	static let maxHeaderBytes = 16 * 1024

	static func parse(_ data: Data, maxBody: Int = RemoteAPI.maxUploadBytes) -> HTTPParseResult {
		let separator = Data("\r\n\r\n".utf8)
		guard let end = data.range(of: separator) else {
			return data.count > maxHeaderBytes ? .failure(status: 400, code: "headers_too_large") : .incomplete
		}
		guard let head = String(data: data[data.startIndex..<end.lowerBound], encoding: .utf8) else {
			return .failure(status: 400, code: "bad_request")
		}
		var lines = head.components(separatedBy: "\r\n")
		let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
		guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else {
			return .failure(status: 400, code: "bad_request")
		}
		var headers: [String: String] = [:]
		for line in lines {
			guard let colon = line.firstIndex(of: ":") else { return .failure(status: 400, code: "bad_request") }
			let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
			headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
		}
		if headers["transfer-encoding"] != nil { return .failure(status: 411, code: "length_required") }
		var length = 0
		if let raw = headers["content-length"] {
			guard let parsed = Int(raw), parsed >= 0 else { return .failure(status: 400, code: "bad_request") }
			length = parsed
		}
		guard length <= maxBody else { return .failure(status: 413, code: "too_large") }
		let bodyStart = end.upperBound
		guard data.endIndex - bodyStart >= length else { return .incomplete }
		let body = data.subdata(in: bodyStart..<(bodyStart + length))
		let target = String(requestLine[1])
		let (path, query) = splitTarget(target)
		return .request(
			HTTPRequest(
				method: String(requestLine[0]).uppercased(), path: path, query: query, headers: headers, body: body),
			consumed: bodyStart + length - data.startIndex)
	}

	static func splitTarget(_ target: String) -> (String, [String: String]) {
		guard let mark = target.firstIndex(of: "?") else { return (target, [:]) }
		var query: [String: String] = [:]
		for pair in target[target.index(after: mark)...].split(separator: "&") {
			let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
			let key = String(parts[0]).removingPercentEncoding ?? String(parts[0])
			let value = parts.count > 1 ? (String(parts[1]).removingPercentEncoding ?? "") : ""
			query[key] = value
		}
		return (String(target[..<mark]), query)
	}
}
