import Foundation

/// What `status` prints under a location stopped on a host key (docs/design/secrets.md).
///
/// The agent's masters run `StrictHostKeyChecking=yes`, so a key `known_hosts` does not
/// hold and a key that differs from the one it holds both end the connection with
/// `Host key verification failed.`, and the slow retry only checks the same file again.
/// `sshdrive auth` runs the collect connection under `ask`: an unknown key's fingerprint
/// question reaches the terminal, `ssh` writes the answer to `known_hosts`, and the
/// location reconnects at once. A changed key raises no question under `ask` either
/// (`SQ-049`), so its old entry is removed with `ssh-keygen -R` first.
public struct HostKeyAdvice: Sendable, Equatable {
    /// The line printed above the commands.
    public var problem: String
    /// What to run, in order, each spelled the way a shell has to be given it.
    public var commands: [String]

    public init(problem: String, commands: [String]) {
        self.problem = problem
        self.commands = commands
    }

    /// Nil unless `lastError` is a host-key verification failure. A failure to agree on a
    /// host-key algorithm (`no matching host key type found`) is classified with them but
    /// gets nothing, because neither command changes the key types a server offers; nor
    /// does a warning about a key on a connection that went ahead.
    ///
    /// - Parameter lastError: `ssh`'s stderr, or the gate's sentence that carries it.
    /// - Parameter host: the location's host, with `port`, for the `ssh-keygen -R` name
    ///   when `ssh`'s own sentence does not give one.
    public static func advice(
        lastError: String?, host: String, port: Int?, locationName: String
    ) -> HostKeyAdvice? {
        guard let lastError else { return nil }
        let auth = "sshdrive auth \(UnstoredSecretAdvice.argument(locationName))"
        if isChangedKey(lastError) {
            let name = changedKeyName(in: lastError) ?? knownHostsName(host: host, port: port)
            return HostKeyAdvice(
                problem: "the server's host key changed. If the server really has a new key, run:",
                commands: ["ssh-keygen -R \(UnstoredSecretAdvice.argument(name))", auth])
        }
        guard lastError.lowercased().contains("host key verification failed") else { return nil }
        return HostKeyAdvice(
            problem: "the server's host key is not in known_hosts. To check its fingerprint and "
                + "accept it, run:",
            commands: [auth])
    }

    /// True when `ssh` refused a key that differs from the one `known_hosts` holds.
    public static func isChangedKey(_ stderr: String) -> Bool {
        let text = stderr.lowercased()
        return text.contains("remote host identification has changed")
            || text.contains("has changed and you have requested strict checking")
    }

    /// The name `known_hosts` holds a changed key under, which is what `ssh-keygen -R`
    /// needs, read from `ssh`'s "Host key for <name> has changed and you have requested
    /// strict checking.": the `HostKeyAlias` where the config sets one, and `[host]:port`
    /// off port 22. The location's own host can be an alias of `~/.ssh/config` that
    /// `known_hosts` never names. Nil when the sentence is not there.
    public static func changedKeyName(in stderr: String) -> String? {
        var from = stderr.startIndex
        while let lead = stderr.range(
            of: "host key for ", options: .caseInsensitive, range: from ..< stderr.endIndex)
        {
            from = lead.upperBound
            let rest = stderr[lead.upperBound...]
            guard let end = rest.firstIndex(where: \.isWhitespace) else { return nil }
            let name = rest[..<end]
            if !name.isEmpty, rest[end...].lowercased().hasPrefix(" has changed") {
                return String(name)
            }
        }
        return nil
    }

    /// `host`, or `[host]:port` off port 22: the name `known_hosts` gives a host when the
    /// config sets no `HostKeyAlias`.
    static func knownHostsName(host: String, port: Int?) -> String {
        guard let port, port != 22 else { return host }
        return "[\(host)]:\(port)"
    }
}
