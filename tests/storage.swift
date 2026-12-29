import Foundation

func checkLocalStorage() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: dir) }
    let url = dir.appendingPathComponent("sample.log")
    let log = RollingLog(path: url.path, limit: 8, backups: 2)
    for index in 1...5 { log.append("line-\(index)") }
    log.flush()
    for i in 0...2 {
        let item = i == 0 ? url : url.appendingPathExtension(String(i))
        let text = try String(contentsOf: item, encoding: .utf8)
        precondition(text == "line-\(5-i)\n")
    }
    precondition(!fm.fileExists(atPath: url.path + ".3"))
    let key = dir.appendingPathComponent("agent-key.pem")
    let cert = dir.appendingPathComponent("agent-cert.pem")
    try AgentIdentity.prepareFiles(in: dir)
    try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: key.path)
    let original = try Data(contentsOf: cert)
    try AgentIdentity.prepareFiles(in: dir)
    let certAfter = try Data(contentsOf: cert)
    precondition(original == certAfter)
    for file in [key, cert, url] {
        let mode = try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        precondition(mode?.intValue == 0o600)
    }
    try fm.removeItem(at: key)
    do {
        try AgentIdentity.prepareFiles(in: dir)
        fatalError("unexpected identity replacement")
    } catch IdentityError.incompleteIdentity {}
    precondition(!fm.fileExists(atPath: key.path))
    print("  ✅ archive cap, permissions, identity reuse and incomplete identity handling")
}
try checkLocalStorage()
