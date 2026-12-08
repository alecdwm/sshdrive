import Foundation

/// The keychain items a prompt from one `ssh` can be answered from
/// (docs/design/secrets.md): the password for its destination and the passphrase of each
/// identity file it offers, keyed the way `AskpassBroker` keys a prompt from the same
/// resolution. Nothing here reads the keychain; an item counts whether it exists or not.
///
/// `sshdrive remove` deletes an item only when no remaining location can be answered
/// from it, which is a question about resolutions and not only about the `secrets`
/// lists: a list holds what that location's own collect connection used and what `auth`
/// or an earlier `remove` recorded for it, which need not be everything it can use.
public struct ReachableSecrets: Sendable, Equatable {

    /// The items whose keys the resolutions spell out.
    public private(set) var keys: Set<SecretKey> = []

    /// Identity files `ssh -G` printed with a `%` token or a `${…}` variable in them,
    /// `~` already expanded. `ssh` expands those only as it loads the key, and the
    /// passphrase prompt names the expanded path, so the item each one is keyed under
    /// cannot be read off the resolution: every passphrase item whose path one of them
    /// could expand to counts as reachable.
    public private(set) var unexpandedIdentityFiles: [String] = []

    public init() {}

    /// What a prompt from an `ssh` with this resolution is answered from.
    public init(_ resolution: SSHResolution) {
        keys.insert(.password(resolution.destination))
        for file in resolution.identityFiles {
            if file.contains("%") || file.contains("${") {
                if !unexpandedIdentityFiles.contains(file) { unexpandedIdentityFiles.append(file) }
                continue
            }
            // The prompt prints the path through `%.100s` (SQ-048), and the broker maps
            // what arrives back onto this same list, so a long path is keyed in full
            // only where its first 100 bytes name one file.
            let prompted = AskpassBroker.identityPath(
                matching: Self.promptText(file), in: resolution)
            keys.insert(.passphrase(path: prompted))
        }
    }

    public mutating func formUnion(_ other: ReachableSecrets) {
        keys.formUnion(other.keys)
        for file in other.unexpandedIdentityFiles where !unexpandedIdentityFiles.contains(file) {
            unexpandedIdentityFiles.append(file)
        }
    }

    /// Whether a prompt could be answered from this item: its key is spelled out, or it
    /// is a passphrase for a path one of the unexpanded identity files could become.
    public func includes(_ key: SecretKey) -> Bool {
        if keys.contains(key) { return true }
        guard case .passphrase(let path) = key else { return false }
        return unexpandedIdentityFiles.contains { Self.identityFile($0, couldExpandTo: path) }
    }

    /// A path as `ssh`'s passphrase prompt prints it: at most its first 100 bytes.
    static func promptText(_ path: String) -> String {
        let bytes = Array(path.utf8)
        guard bytes.count > 100 else { return path }
        return String(decoding: bytes.prefix(100), as: UTF8.self)
    }

    /// Whether `path` is one `ssh` could make of `pattern` when it loads the key. Each
    /// `%` token and each `${…}` variable stands for any text, and `%%` for a `%`. A path
    /// of 100 bytes or more may be the prompt's truncation, so it need only begin the
    /// way the pattern does.
    static func identityFile(_ pattern: String, couldExpandTo path: String) -> Bool {
        // The literal runs between the tokens, in order; there is a token between each
        // two of them.
        var literals: [[Character]] = [[]]
        let characters = Array(pattern)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            if character == "%", let next {
                if next == "%" {
                    literals[literals.count - 1].append("%")
                } else {
                    literals.append([])
                }
                index += 2
            } else if character == "$", next == "{",
                let close = characters[(index + 2)...].firstIndex(of: "}")
            {
                literals.append([])
                index = close + 1
            } else {
                literals[literals.count - 1].append(character)
                index += 1
            }
        }

        let text = Array(path)
        let first = literals[0]
        if path.utf8.count >= 100 {
            // Cut inside the first run, or anywhere after the first token began.
            if first.starts(with: text) { return true }
            if literals.count > 1, text.starts(with: first) { return true }
        }
        guard text.starts(with: first) else { return false }
        if literals.count == 1 { return text.count == first.count }
        let last = literals[literals.count - 1]
        guard text.count >= first.count + last.count,
            Array(text.suffix(last.count)) == last
        else { return false }
        // The middle runs, each at its earliest place after the one before: with tokens
        // that match any text, the earliest place never rules out a match a later one
        // would allow.
        var position = first.count
        let end = text.count - last.count
        for literal in literals.dropFirst().dropLast() where !literal.isEmpty {
            var found: Int?
            var start = position
            while start + literal.count <= end {
                if Array(text[start ..< start + literal.count]) == literal {
                    found = start
                    break
                }
                start += 1
            }
            guard let found else { return false }
            position = found + literal.count
        }
        return true
    }
}
