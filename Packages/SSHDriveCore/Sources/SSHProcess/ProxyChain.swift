import Foundation

/// One entry of a `ProxyJump` chain: `[user@]host[:port]`, `ssh://[user@]host[:port]`, or a
/// bare `~/.ssh/config` alias, which is the usual case.
///
/// User and port stay separate from the host because `ssh` does not parse the
/// `user@host:port` form itself — `ssh -G alec@10.0.0.1:2222` resolves the host to the
/// literal `10.0.0.1:2222` — so the agent splits it and passes `-l` and `-p`
/// (docs/design/ssh.md). When the entry names an alias with neither, the alias is
/// passed through untouched so the hop's own host block still applies, exactly as it
/// would under `ssh -J`.
public struct JumpHop: Sendable, Equatable {
    public var host: String
    public var user: String?
    public var port: Int?

    public init(host: String, user: String? = nil, port: Int? = nil) {
        self.host = host
        self.user = user
        self.port = port
    }

    /// The hop as `show` prints it and `--jump` takes it: `[user@]host[:port]`, with a host
    /// that holds a `:` in brackets so that it parses back to the same hop.
    public var spec: String {
        var text = host.contains(":") ? "[\(host)]" : host
        if let user { text = "\(user)@\(text)" }
        if let port { text += ":\(port)" }
        return text
    }

    /// Parses one comma-separated element of a resolved `proxyjump` value, or of the
    /// `--jump` sugar the CLI accepts. IPv6 literals are written `[::1]:22` as `ssh`
    /// writes them. `ssh -G` prints the last hop of a chain as `[user@]host[:port]` and
    /// every hop before it as it was written (SQ-090), so an `ssh://` hop reaches this
    /// from any position but the last, and from a `--jump`.
    ///
    /// The host runs to the first `:`, or past the `]` of a bracketed one, and the port
    /// after it is read by `port(_:)`, or is none when it is empty (`bastion:`), as `ssh`
    /// reads them.
    public static func parse(_ specification: String) throws -> JumpHop {
        var rest = specification.trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty, rest != "none" else { throw SSHProcessError.malformedJumpHost(specification) }
        if rest.hasPrefix(uriScheme) {
            guard let hop = parseURI(rest.dropFirst(uriScheme.count)) else {
                throw SSHProcessError.malformedJumpHost(specification)
            }
            return hop
        }
        var user: String?
        if let at = rest.lastIndex(of: "@") {
            user = String(rest[rest.startIndex ..< at])
            rest = String(rest[rest.index(after: at)...])
            if user?.isEmpty ?? true { throw SSHProcessError.malformedJumpHost(specification) }
        }
        var port: Int?
        if rest.hasPrefix("[") {
            guard let close = rest.firstIndex(of: "]") else {
                throw SSHProcessError.malformedJumpHost(specification)
            }
            let host = String(rest[rest.index(after: rest.startIndex) ..< close])
            let after = rest[rest.index(after: close)...]
            if after.hasPrefix(":") {
                port = try portNumber(after.dropFirst(), of: specification)
            } else if !after.isEmpty {
                throw SSHProcessError.malformedJumpHost(specification)
            }
            guard !host.isEmpty else { throw SSHProcessError.malformedJumpHost(specification) }
            return JumpHop(host: host, user: user, port: port)
        }
        if let colon = rest.firstIndex(of: ":") {
            port = try portNumber(rest[rest.index(after: colon)...], of: specification)
            rest = String(rest[rest.startIndex ..< colon])
        }
        guard !rest.isEmpty else { throw SSHProcessError.malformedJumpHost(specification) }
        return JumpHop(host: rest, user: user, port: port)
    }

    /// The port of a plain hop: none when empty, otherwise what `port(_:)` reads.
    private static func portNumber(_ text: Substring, of specification: String) throws -> Int? {
        guard !text.isEmpty else { return nil }
        guard let value = port(text) else { throw SSHProcessError.malformedJumpHost(specification) }
        return value
    }

    /// A hop's port as OpenSSH's `a2port` reads it, in either form: a number from 1 to
    /// 65535, or else a service name, which `ssh` looks up in the services database for
    /// TCP (`ssh` is 22). Nil for 0 and for anything else.
    static func port(_ text: Substring) -> Int? {
        if let value = Int(text) { return (1 ... 65535).contains(value) ? value : nil }
        return servicePort(String(text))
    }

    /// `getservbyname(name, "tcp")`. The entry it answers is a buffer the whole process
    /// shares, so lookups take turns and copy the port out before the next one.
    private static func servicePort(_ name: String) -> Int? {
        guard !name.isEmpty, !name.utf8.contains(0) else { return nil }
        servicesLock.lock()
        defer { servicesLock.unlock() }
        guard let entry = getservbyname(name, "tcp") else { return nil }
        let value = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: entry.pointee.s_port)))
        return value > 0 ? value : nil
    }

    private static let servicesLock = NSLock()

    /// The scheme OpenSSH reads a hop as a URI by. The match is case-sensitive: `ssh` reads
    /// `SSH://alec@bastion` as a plain hop whose user is `SSH://alec`.
    static let uriScheme = "ssh://"

    /// `[user[;parameters]@]host[:port][/]`, the part of an `ssh://` hop after the scheme,
    /// read as OpenSSH's `parse_ssh_uri` reads it (SQ-090):
    ///
    /// - the user runs to the first `@`, loses anything from a `;` on, may not be empty,
    ///   and is percent-decoded, with `+` read as a space;
    /// - the host runs to the first `:` or `/`, or past the `]` of a bracketed one, and
    ///   loses its brackets; it must be a hostname or an IPv4 address (`hostname(_:)`),
    ///   and a trailing dot is dropped, so an IPv6 address is refused in this form, as
    ///   `ssh` refuses it;
    /// - the port is read by `port(_:)`, and an empty one is none;
    /// - a path is refused, and an empty one, `ssh://bastion/`, is no path.
    ///
    /// Nil where `ssh` refuses the hop, and for one hop it reads: a user that decodes to
    /// bytes that are not UTF-8.
    static func parseURI(_ uri: Substring) -> JumpHop? {
        var rest = uri
        var user: String?
        if let at = rest.firstIndex(of: "@") {
            var info = rest[rest.startIndex ..< at]
            if let semicolon = info.firstIndex(of: ";") {
                info = info[info.startIndex ..< semicolon]
            }
            guard !info.isEmpty, let decoded = percentDecoded(info) else { return nil }
            user = decoded
            rest = rest[rest.index(after: at)...]
        }

        var host: Substring
        var delimiter: Character?
        if rest.hasPrefix("[") {
            guard let close = rest.firstIndex(of: "]") else { return nil }
            host = rest[rest.index(after: rest.startIndex) ..< close]
            rest = rest[rest.index(after: close)...]
            if let next = rest.first {
                guard next == ":" || next == "/" else { return nil }
                delimiter = next
                rest = rest.dropFirst()
            }
        } else if let cut = rest.firstIndex(where: { $0 == ":" || $0 == "/" }) {
            host = rest[rest.startIndex ..< cut]
            delimiter = rest[cut]
            rest = rest[rest.index(after: cut)...]
        } else {
            host = rest
            rest = rest[rest.endIndex...]
        }
        guard let name = hostname(host) else { return nil }

        var port: Int?
        if delimiter == ":", !rest.isEmpty {
            let digits: Substring
            if let slash = rest.firstIndex(of: "/") {
                digits = rest[rest.startIndex ..< slash]
                rest = rest[rest.index(after: slash)...]
            } else {
                digits = rest
                rest = rest[rest.endIndex...]
            }
            guard let value = Self.port(digits) else { return nil }
            port = value
        }
        guard rest.isEmpty else { return nil }
        return JumpHop(host: name, user: user, port: port)
    }

    /// `%XX` and `+` decoded as OpenSSH's `urldecode` decodes them; nil for a `%` that two
    /// hex digits do not follow, for `%00`, and for bytes that are not UTF-8.
    static func percentDecoded(_ text: Substring) -> String? {
        var bytes: [UInt8] = []
        var input = Array(text.utf8)[...]
        while let byte = input.popFirst() {
            switch byte {
            case UInt8(ascii: "+"):
                bytes.append(UInt8(ascii: " "))
            case UInt8(ascii: "%"):
                guard input.count >= 2,
                    let high = hexValue(input[input.startIndex]),
                    let low = hexValue(input[input.startIndex + 1])
                else { return nil }
                let decoded = (high << 4) | low
                guard decoded != 0 else { return nil }
                bytes.append(decoded)
                input = input.dropFirst(2)
            default:
                bytes.append(byte)
            }
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0") ... UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
        case UInt8(ascii: "a") ... UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A") ... UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
        default: return nil
        }
    }

    /// A URI hop's host as Apple's `ssh` checks it (`valid_domain`), case kept: ASCII
    /// letters, digits, `_`, `-` and `.`, with no `-` or `.` first and no two dots
    /// together, and a trailing dot dropped. Nil for anything else.
    static func hostname(_ host: Substring) -> String? {
        func isNameCharacter(_ byte: UInt8) -> Bool {
            (UInt8(ascii: "a") ... UInt8(ascii: "z")).contains(byte | 0x20)
                || (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
                || byte == UInt8(ascii: "_")
        }
        let bytes = Array(host.utf8)
        guard let first = bytes.first, isNameCharacter(first) else { return nil }
        var previous: UInt8 = 0
        for byte in bytes {
            let allowed = isNameCharacter(byte) || byte == UInt8(ascii: "-")
                || byte == UInt8(ascii: ".")
            guard allowed, !(byte == UInt8(ascii: ".") && previous == UInt8(ascii: "."))
            else { return nil }
            previous = byte
        }
        var name = String(host)
        if name.hasSuffix(".") { name.removeLast() }
        return name
    }

    /// Splits a resolved `proxyjump` value: `testbed-bastion-a,testbed-bastion-b`.
    public static func parseChain(_ value: String) throws -> [JumpHop] {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.lowercased() != "none" else { return [] }
        return try trimmed.split(separator: ",").map { try parse(String($0)) }
    }
}

/// Builds the agent's own `ProxyCommand` for a `ProxyJump` chain (docs/design/ssh.md).
///
/// `ssh` is never given the `ProxyJump`: left to itself it spawns the hop as
/// `<argv[0]> -W '[%h]:%p' … <jump>`, and that child reads the config files but receives
/// none of the parent's command-line `-o` options — so it would attach to a
/// `ControlMaster auto` socket from the user's terminal, run with
/// `StrictHostKeyChecking=ask`, and sign through the key agent during the
/// `IdentityAgent=none` pass. So the chain is cancelled with `ProxyJump=none` and rebuilt
/// here, hop by hop, innermost first.
public enum ProxyChainBuilder {

    /// The overrides a hop carries: the master's set with `ControlMaster=no` **and**
    /// `ControlPath=none` in place of the mux settings. `no` alone is not enough — with
    /// it `ssh` still attaches to an existing socket at whatever `ControlPath` the config
    /// names for the bastion, and `ssh -G` prints the config's `controlpath` unchanged
    /// under `-o ControlMaster=no`. Only `ControlPath=none` clears it.
    static func hopOptions(identityAgentNone: Bool, hostKeyChecking: String = "yes")
        -> [(String, String)]
    {
        var pairs: [(String, String)] = [("ControlMaster", "no"), ("ControlPath", "none")]
        pairs += SSHCommandBuilder.commonOptions(hostKeyChecking: hostKeyChecking)
        if identityAgentNone { pairs.append(("IdentityAgent", "none")) }
        return pairs
    }

    /// The argv of one hop, as a vector. Not quoted: `commandLine` does that.
    ///
    /// The destination's own `IdentityFile`/`User`/`Port` overrides are deliberately not
    /// forwarded here — they describe the far end, not the bastion. A hop takes its
    /// identity from the config, and its user and port from the chain entry.
    public static func hopArguments(
        _ hop: JumpHop,
        identityAgentNone: Bool,
        innerProxyCommand: String?,
        hostKeyChecking: String = "yes"
    ) -> [String] {
        var arguments = [SSHProcess.sshBinaryPath, "-W", "%h:%p"]
        arguments += SSHCommandBuilder.flatten(
            hopOptions(identityAgentNone: identityAgentNone, hostKeyChecking: hostKeyChecking))
        if let innerProxyCommand {
            // This hop is reached through the one before it. Cancel any ProxyJump its own
            // host block may carry, since we are supplying the route - and put the
            // ProxyCommand first, because `ProxyJump=none` ahead of it drops it (see
            // SSHCommandBuilder.master and docs/design/ssh.md).
            arguments += ["-o", "ProxyCommand=\(innerProxyCommand)", "-o", "ProxyJump=none"]
        }
        if let user = hop.user { arguments += ["-l", user] }
        if let port = hop.port { arguments += ["-p", String(port)] }
        arguments.append(hop.host)
        return arguments
    }

    /// `%` doubled, so one round of `ssh`'s percent expansion leaves the string as it was.
    ///
    /// This is the second escaping a nested hop needs and the one that is easy to miss.
    /// `ssh` percent-expands the **whole** `ProxyCommand` string before handing it to
    /// `/bin/sh -c`, including the `%h:%p` belonging to a hop nested inside it, so an
    /// unescaped two-hop chain has hop 1 dialling the *destination's* host and port
    /// instead of hop 2's. Measured against the testbed, 2026-09-04: hop 2 found itself
    /// talking to `inner` while checking `bastion-b`'s host key and failed with "REMOTE
    /// HOST IDENTIFICATION HAS CHANGED". Every embedding doubles again, so a
    /// three-hop chain's innermost `-W` is written `%%%%h:%%%%p`.
    static func escapingPercentsForOneExpansion(_ command: String) -> String {
        command.replacingOccurrences(of: "%", with: "%%")
    }

    /// The whole chain as the single `ProxyCommand` string the master carries. Nil when
    /// there is no chain at all.
    ///
    /// `ssh` runs a `ProxyCommand` through `/bin/sh -c`, so every element is
    /// single-quoted (docs/design/security.md), and the nested `ProxyCommand` of an
    /// inner hop is quoted again as it is embedded, which is what makes an identity path
    /// containing a space and a quote survive two levels of shell, and percent-escaped
    /// once more for each level it descends.
    public static func proxyCommand(
        for hops: [JumpHop], identityAgentNone: Bool, hostKeyChecking: String = "yes"
    ) -> String? {
        guard !hops.isEmpty else { return nil }
        var inner: String?
        for hop in hops {
            let nested = inner.map(escapingPercentsForOneExpansion)
            let arguments = hopArguments(
                hop, identityAgentNone: identityAgentNone, innerProxyCommand: nested,
                hostKeyChecking: hostKeyChecking)
            inner = ShellQuoting.commandLine(arguments)
        }
        return inner
    }

    /// A hand-written `ProxyCommand` that itself invokes `ssh` escapes every override the
    /// agent applies: that inner `ssh` is found through `PATH`, reads the config
    /// unmodified, attaches to any `ControlMaster auto` socket for the bastion, and signs
    /// through the key agent during the `IdentityAgent=none` collect pass. `add` detects
    /// it, says so, and recommends `ProxyJump`; the location is still created
    /// (docs/design/ssh.md).
    public static func isHandWrittenSSHProxyCommand(_ resolved: String?) -> Bool {
        guard let resolved else { return false }
        let trimmed = resolved.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.lowercased() != "none" else { return false }
        var words = trimmed.split(separator: " ").map(String.init)
        // `exec ssh …` runs the same `ssh` in place of the shell the command is started in.
        if words.first == "exec" { words.removeFirst() }
        guard let first = words.first else { return false }
        return first == "ssh" || first.hasSuffix("/ssh")
    }
}
