import CryptoKit
import Foundation

let client = Pairing()
let sender = Process()
sender.executableURL = URL(fileURLWithPath: "/usr/bin/env")
sender.arguments = ["java", "-cp", "build/interop", "com.wildsoft.wildwebcam.Interop"]
let input = Pipe()
let output = Pipe()
sender.standardInput = input
sender.standardOutput = output
try sender.run()
try input.fileHandleForWriting.write(contentsOf: client.hello)
let hello = output.fileHandleForReading.readData(ofLength: 69)
let channel = try client.establish(peerHello: hello, isClient: true)
let proof = try channel.clientProof(using: P256.Signing.PrivateKey())
try input.fileHandleForWriting.write(contentsOf: proof)
let hd = VideoProfile(width: 1280, height: 720, fps: 30)
let uhd = VideoProfile(width: 3840, height: 2160, fps: 60)
let profiles = [hd, uhd]
let reader = output.fileHandleForReading
precondition(reader.readData(ofLength: 6) == Data(channel.code.utf8))
func readRecord() throws -> Data {
    let size = reader.readData(ofLength: 4).reduce(0) { ($0 << 8) + Int($1) }
    precondition((17...645).contains(size))
    return try channel.open(reader.readData(ofLength: size))
}
let initial = try VideoSettings(data: readRecord())
precondition(initial == VideoSettings(front: false, profiles: profiles, selected: hd))
let requests = [
    VideoRequest(front: false, profile: uhd),
    VideoRequest(front: true, profile: hd),
    VideoRequest(front: false, profile: hd)
]
for request in requests {
    try input.fileHandleForWriting.write(contentsOf: channel.sealCommand(request.encode()))
}
try input.fileHandleForWriting.close()
for i in 0..<3 {
    let settings = try VideoSettings(data: readRecord())
    precondition(settings == VideoSettings(front: false, profiles: profiles,
                                           selected: i == 2 ? hd : uhd, failed: i == 1))
    let bytes = try readRecord()
    precondition(bytes == Data([UInt8(i), 0, 0, 0, 2, 65, 1]))
}
sender.waitUntilExit()
precondition(sender.terminationStatus == 0)
print("Android JCA ↔ Swift CryptoKit: RC03 proof, code, 3 commands, 4 settings and 3 frame records verified.")
