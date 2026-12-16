// kelpie-push: the reference push sender (macOS), and a way to test the phone's notifications.
//
//   swift run kelpie-push --p8 <AuthKey.p8> --key-id <id> [--title T] [--body B] [--state blocked]
//                        [--kind permission] [--terminal t0] [--core studio] [--environment sandbox]
//
// Reads the phone records from this Mac's herdr-core (document herdr-mobile-devices), seals the
// message to each phone's ML-KEM-1024 notify key (PushSeal, wire format v1) and sends it to APNs
// over HTTP/2 with curl. herdr-app's Rust sender must produce exactly what this produces.
//
// The APNs auth token is an ES256 JWT: Apple only accepts P-256 here; it authenticates this
// sender to Apple and protects nothing in the payload (that is ML-KEM-1024 + AES-256-GCM).
import CryptoKit
import Foundation
import HerdrKit

struct Options {
    var p8 = ""
    var keyID = ""
    var team = "98HL9432XR"
    var environment = "sandbox"
    var message = PushMessage(core: "studio", terminal: "t0", title: "Herdr test", body: "A test notification from kelpie-push.",
                              state: "blocked", kind: "permission", turn: 0, msg: "A test notification from kelpie-push.")
}

func parse() -> Options {
    var o = Options()
    var args = CommandLine.arguments.dropFirst().makeIterator()
    while let flag = args.next() {
        let value = args.next() ?? ""
        switch flag {
        case "--p8": o.p8 = value
        case "--key-id": o.keyID = value
        case "--team": o.team = value
        case "--environment": o.environment = value
        case "--title": o.message.title = value
        case "--body": o.message.body = value; o.message.msg = value
        case "--state": o.message.state = value
        case "--kind": o.message.kind = value
        case "--terminal": o.message.terminal = value
        case "--core": o.message.core = value
        default: fatalError("unknown option \(flag)")
        }
    }
    return o
}

func jwt(p8 path: String, keyID: String, team: String) throws -> String {
    let pem = try String(contentsOfFile: path, encoding: .utf8)
    let key = try P256.Signing.PrivateKey(pemRepresentation: pem)
    func b64(_ d: Data) -> String { d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
    let header = b64(try JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": keyID]))
    let claims = b64(try JSONSerialization.data(withJSONObject: ["iss": team, "iat": Int(Date().timeIntervalSince1970)]))
    let signature = try key.signature(for: Data("\(header).\(claims)".utf8)).rawRepresentation
    return "\(header).\(claims).\(b64(signature))"
}

let options = parse()
let client = FramedClient(transport: try ProcessTransport())
try await client.start()
let doc = try await client.call("doc.get", ["name": .string(PushRegistration.document)])
await client.close()
guard case .object(let devices)? = doc["value"], !devices.isEmpty else {
    print("no phones registered in \(PushRegistration.document)")
    exit(1)
}
let token = try jwt(p8: options.p8, keyID: options.keyID, team: options.team)
for (id, value) in devices {
    let record = try value.decode(DeviceRecord.self)
    guard record.environment == options.environment else {
        print("\(record.name): skipped (\(record.environment) token, sending to \(options.environment))")
        continue
    }
    guard let keyData = Data(base64Encoded: record.notifyKey) else { continue }
    let sealed = try PushSeal.seal(options.message, to: MLKEM1024.PublicKey(rawRepresentation: keyData))
    let payload: [String: Any] = [
        "aps": ["alert": ["title": "Kelpie", "body": "An agent needs you"], "mutable-content": 1,
                "category": options.message.category, "sound": "default",
                "thread-id": options.message.core + "/" + options.message.terminal],
        "h": sealed,
    ]
    let body = try JSONSerialization.data(withJSONObject: payload)
    let bodyFile = FileManager.default.temporaryDirectory.appendingPathComponent("kelpie-push-\(id).json")
    try body.write(to: bodyFile)
    let host = options.environment == "production" ? "api.push.apple.com" : "api.sandbox.push.apple.com"
    let curl = Process()
    curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    curl.arguments = ["-sS", "--http2", "-o", "/dev/stderr", "-w", "%{http_code}",
                      "-H", "authorization: bearer \(token)", "-H", "apns-topic: \(record.topic)",
                      "-H", "apns-push-type: alert", "-H", "apns-priority: 10",
                      "--data-binary", "@\(bodyFile.path)", "https://\(host)/3/device/\(record.token)"]
    let out = Pipe()
    curl.standardOutput = out
    try curl.run()
    curl.waitUntilExit()
    try? FileManager.default.removeItem(at: bodyFile)
    let status = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    print("\(record.name) (\(record.environment)): HTTP \(status), payload \(body.count) bytes")
}
