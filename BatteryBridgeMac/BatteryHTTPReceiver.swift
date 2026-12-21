//
//  BatteryHTTPReceiver.swift
//  BatteryBridgeMac
//
//  Created by PARAM NARAYAN MEHROTRA on 21/12/26.
//

import Foundation
import Network

/// Receives battery updates sent by an iPhone Shortcut over the local Wi-Fi network.
/// This is a small HTTP/1.1 receiver intended for trusted-LAN development use.
final class BatteryHTTPReceiver {

    
    private struct ShortcutPayload: Decodable {
        let deviceName: String?
        let batteryPercent: Int
        let batteryState: String?
        let isCharging: Bool?

        private enum CodingKeys: String, CodingKey {
            case deviceName
            case batteryPercent
            case batteryLevel
            case batteryState
            case isCharging
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)

            deviceName = try? container.decode(
                String.self, forKey: .deviceName
            )

            batteryState = try? container.decode(
                String.self, forKey: .batteryState
            )

            if let value = try? container.decode(
                Bool.self, forKey: .isCharging
            ) {
                isCharging = value
            } else if let value = try? container.decode(
                String.self, forKey: .isCharging
            ) {
                switch value.lowercased() {
                case "true", "yes", "1", "charging":
                    isCharging = true
                case "false", "no", "0", "unplugged":
                    isCharging = false
                default:
                    isCharging = nil
                }
            } else {
                isCharging = nil
            }

            if let value = Self.readPercent(
                from: container, key: .batteryPercent
            ) ?? Self.readPercent(
                from: container, key: .batteryLevel
            ) {
                batteryPercent = value
            } else {
                throw DecodingError.dataCorruptedError(
                    forKey: .batteryPercent,
                    in: container,
                    debugDescription:
                        "Expected batteryPercent as a number or numeric string."
                )
            }
        }

        private static func readPercent(
            from container: KeyedDecodingContainer<CodingKeys>,
            key: CodingKeys
        ) -> Int? {

            if let value = try? container.decode(Int.self, forKey: key) {
                return value
            }

            if let value = try? container.decode(Double.self, forKey: key) {
                guard value.isFinite else { return nil }
                return Int(value.rounded())
            }

            if let value = try? container.decode(String.self, forKey: key) {
                let cleaned = value
                    .replacingOccurrences(of: "%", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                if let number = Double(cleaned), number.isFinite {
                    return Int(number.rounded())
                }
            }

            return nil
        }
    }


    private let port: NWEndpoint.Port = 8766
    private let queue = DispatchQueue(label: "com.batterybridge.http-receiver")
    private let onStatus: (BatteryStatus) -> Void
    private let onMessage: (String) -> Void

    private var listener: NWListener?

    private let maximumHeaderBytes = 16 * 1024
    private let maximumBodyBytes = 16 * 1024

    init(
        onStatus: @escaping (BatteryStatus) -> Void,
        onMessage: @escaping (String) -> Void
    ) {
        self.onStatus = onStatus
        self.onMessage = onMessage
    }

    func start() {
        guard listener == nil else { return }

        do {
            let newListener = try NWListener(using: .tcp, on: port)

            newListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }

                switch state {
                case .ready:
                    self.onMessage("Shortcut receiver ready on port 8766")
                case .waiting(let error):
                    self.onMessage("Shortcut receiver waiting: \(error.localizedDescription)")
                case .failed(let error):
                    self.onMessage("Shortcut receiver error: \(error.localizedDescription)")
                case .cancelled:
                    self.onMessage("Shortcut receiver stopped")
                default:
                    break
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }

            listener = newListener
            newListener.start(queue: queue)
        } catch {
            onMessage("Could not start Shortcut receiver: \(error.localizedDescription)")
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(from: connection, accumulated: Data())
    }

    /// Reads one HTTP request, including requests whose headers/body arrive in multiple TCP packets.
    private func receiveRequest(from connection: NWConnection, accumulated: Data) {
        connection.receive(
            minimumIncompleteLength: 1,
            maximumLength: 16 * 1024
        ) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }

            var buffer = accumulated
            if let data, !data.isEmpty {
                buffer.append(data)
            }

            if let error {
                self.sendResponse(
                    on: connection,
                    statusCode: 400,
                    reason: "Bad Request",
                    payload: ["ok": false, "error": error.localizedDescription]
                )
                return
            }

            let headerSeparator = Data("\r\n\r\n".utf8)
            guard let separatorRange = buffer.range(of: headerSeparator) else {
                if buffer.count > self.maximumHeaderBytes || isComplete {
                    self.sendResponse(
                        on: connection,
                        statusCode: 400,
                        reason: "Bad Request",
                        payload: ["ok": false, "error": "Incomplete HTTP headers"]
                    )
                } else {
                    self.receiveRequest(from: connection, accumulated: buffer)
                }
                return
            }

            let headerData = Data(buffer[..<separatorRange.lowerBound])
            guard let headerText = String(data: headerData, encoding: .utf8) else {
                self.sendResponse(
                    on: connection,
                    statusCode: 400,
                    reason: "Bad Request",
                    payload: ["ok": false, "error": "Invalid HTTP headers"]
                )
                return
            }

            let headerLines = headerText.components(separatedBy: "\r\n")
            guard let requestLine = headerLines.first else {
                self.sendResponse(
                    on: connection,
                    statusCode: 400,
                    reason: "Bad Request",
                    payload: ["ok": false, "error": "Missing request line"]
                )
                return
            }

            let requestParts = requestLine.split(separator: " ")
            guard requestParts.count >= 2 else {
                self.sendResponse(
                    on: connection,
                    statusCode: 400,
                    reason: "Bad Request",
                    payload: ["ok": false, "error": "Malformed request line"]
                )
                return
            }

            let method = String(requestParts[0]).uppercased()
            let path = String(requestParts[1])

            // Health check lets you test the Mac endpoint from Safari.
            if method == "GET" && path == "/health" {
                self.sendResponse(
                    on: connection,
                    statusCode: 200,
                    reason: "OK",
                    payload: ["ok": true, "service": "BatteryBridge", "port": 8766]
                )
                return
            }

            guard method == "POST" else {
                self.sendResponse(
                    on: connection,
                    statusCode: 405,
                    reason: "Method Not Allowed",
                    payload: ["ok": false, "error": "Use POST for /battery"]
                )
                return
            }

            guard path == "/battery" else {
                self.sendResponse(
                    on: connection,
                    statusCode: 404,
                    reason: "Not Found",
                    payload: ["ok": false, "error": "Unknown endpoint"]
                )
                return
            }

            guard let contentLength = self.contentLength(from: headerLines) else {
                self.sendResponse(
                    on: connection,
                    statusCode: 411,
                    reason: "Length Required",
                    payload: ["ok": false, "error": "Content-Length header is required"]
                )
                return
            }

            guard contentLength >= 0 && contentLength <= self.maximumBodyBytes else {
                self.sendResponse(
                    on: connection,
                    statusCode: 413,
                    reason: "Payload Too Large",
                    payload: ["ok": false, "error": "Request body is too large"]
                )
                return
            }

            let bodyStart = separatorRange.upperBound
            let availableBodyBytes = buffer.distance(from: bodyStart, to: buffer.endIndex)

            guard availableBodyBytes >= contentLength else {
                if isComplete {
                    self.sendResponse(
                        on: connection,
                        statusCode: 400,
                        reason: "Bad Request",
                        payload: ["ok": false, "error": "Incomplete request body"]
                    )
                } else {
                    self.receiveRequest(from: connection, accumulated: buffer)
                }
                return
            }

            let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
            let body = Data(buffer[bodyStart..<bodyEnd])
            self.processBatteryBody(body, on: connection)
        }
    }

    private func contentLength(from headerLines: [String]) -> Int? {
        for line in headerLines.dropFirst() {
            guard let colonIndex = line.firstIndex(of: ":") else { continue }

            let name = line[..<colonIndex]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()

            if name == "content-length" {
                let valueStart = line.index(after: colonIndex)
                let value = line[valueStart...]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return Int(value)
            }
        }

        return nil
    }

    private func processBatteryBody(_ body: Data, on connection: NWConnection) {
        do {
            let payload = try JSONDecoder().decode(ShortcutPayload.self, from: body)

            guard (0...100).contains(payload.batteryPercent) else {
                sendResponse(
                    on: connection,
                    statusCode: 422,
                    reason: "Unprocessable Entity",
                    payload: ["ok": false, "error": "batteryPercent must be between 0 and 100"]
                )
                return
            }

            let suppliedName = payload.deviceName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let deviceName = (suppliedName?.isEmpty == false) ? suppliedName! : "iPhone"

            let suppliedState = payload.batteryState?.lowercased()
            let batteryState: String
            if let suppliedState,
               ["charging", "unplugged", "full", "unknown"].contains(suppliedState) {
                batteryState = suppliedState
            } else if payload.isCharging == true {
                batteryState = "charging"
            } else {
                batteryState = "unplugged"
            }

            let status = BatteryStatus(
                deviceName: deviceName,
                batteryPercent: payload.batteryPercent,
                batteryState: batteryState,
                updatedAt: Date()
            )

            onStatus(status)
            onMessage("Shortcut update received: \(deviceName) · \(payload.batteryPercent)%")

            sendResponse(
                on: connection,
                statusCode: 200,
                reason: "OK",
                payload: ["ok": true, "received": true]
            )
        } catch {
            sendResponse(
                on: connection,
                statusCode: 400,
                reason: "Bad Request",
                payload: ["ok": false, "error": "Invalid JSON: \(error.localizedDescription)"]
            )
        }
    }

    private func sendResponse(
        on connection: NWConnection,
        statusCode: Int,
        reason: String,
        payload: [String: Any]
    ) {
        let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        let headers = "HTTP/1.1 \(statusCode) \(reason)\r\n" +
            "Content-Type: application/json\r\n" +
            "Content-Length: \(body.count)\r\n" +
            "Cache-Control: no-store\r\n" +
            "Connection: close\r\n\r\n"

        var response = Data(headers.utf8)
        response.append(body)

        connection.send(content: response, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
