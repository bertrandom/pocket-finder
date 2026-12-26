// Test driver: reads one JSON command per line, writes one JSON reply per line.
import FatCore
import Foundation

let fd = open(CommandLine.arguments[1], O_RDWR)
guard fd >= 0 else { perror("open"); exit(1) }
let device = try BlockDevice(fd: fd)
let volume: FatVolume
do { volume = try FatVolume(device: device) } catch { print(error.localizedDescription); exit(2) }

func folder(_ path: [String]) throws -> UInt32 {
    try path.reduce(volume.root) { dir, name in
        guard let e = try volume.find(name, in: dir), e.isDirectory else { throw FatError.notFound(name) }
        return e.cluster
    }
}

func run(_ c: [String: Any]) throws -> [String: Any] {
    let dir = try folder(c["dir"] as? [String] ?? [])
    let name = c["name"] as? String ?? ""
    switch c["op"] as! String {
    case "ls":
        return ["entries": try volume.list(dir).map { ["name": $0.name, "dir": $0.isDirectory, "size": $0.size] as [String: Any] }]
    case "put":
        let data = try Data(contentsOf: URL(fileURLWithPath: c["src"] as! String))
        var at = 0
        try volume.write(name, in: dir, size: Int64(data.count), modified: Date()) { buf in
            if let stop = c["cancelAt"] as? Int, at >= stop { throw FatError.cancelled }
            data.copyBytes(to: buf, from: at..<at + buf.count)
            at += buf.count
        }
    case "get":
        var out = Data()
        try volume.read(name, in: dir) { out.append(contentsOf: $0) }
        try out.write(to: URL(fileURLWithPath: c["dst"] as! String))
    case "mkdir": try volume.makeDirectory(name, in: dir)
    case "rm": try volume.remove(name, in: dir)
    case "mv": try volume.rename(name, to: c["to"] as! String, in: dir)
    case "finish": try volume.finish()
    case "failAfter": device.writesBeforeFailure = c["n"] as? Int
    case "stats": return ["read": device.bytesRead, "free": volume.freeSpace ?? -1, "dirty": volume.wasDirty, "cluster": volume.clusterSize]
    default: fatalError("unknown op")
    }
    return [:]
}

while let line = readLine() {
    var reply: [String: Any]
    do { reply = try run(try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]) }
    catch { reply = ["error": error.localizedDescription] }
    print(String(decoding: try JSONSerialization.data(withJSONObject: reply), as: UTF8.self))
    fflush(stdout)
}
