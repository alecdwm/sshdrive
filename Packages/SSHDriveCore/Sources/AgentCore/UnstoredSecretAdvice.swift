import Foundation
import Secrets
import SSHProcess

/// The last-error sentence for a refusal that followed a prompt the askpass answered empty
/// because nothing was stored (docs/design/secrets.md).
///
/// `ssh` says only `Permission denied (publickey)`, which reads as a key the server does
/// not accept. When the broker found no stored passphrase for a key, the server never
/// saw that key at all, and the fix is to store it: "the passphrase for ~/.ssh/id_nas is
/// not stored; run `sshdrive auth nas`".
public enum UnstoredSecretAdvice {

    /// Nil unless the attempt ended in an authentication refusal and at least one of the
    /// accounts names a stored answer the broker looked for and did not find.
    /// `unstoredSecrets` holds keychain accounts (`passphrase:<path>`,
    /// `password:<user>@<host>:<port>`), in the order `ssh` asked for them.
    public static func sentence(
        classification: SSHExitClassification, unstoredSecrets: [String], locationName: String
    ) -> String? {
        switch classification {
        case .authenticationFailed, .passwordRefused: break
        default: return nil
        }
        var subjects: [String] = []
        for account in unstoredSecrets {
            guard let subject = SecretKey(account: account)?.subject,
                !subjects.contains(subject)
            else { continue }
            subjects.append(subject)
        }
        guard !subjects.isEmpty else { return nil }
        let verb = subjects.count == 1 ? "is" : "are"
        return "\(joined(subjects)) \(verb) not stored; run `sshdrive auth \(argument(locationName))`"
    }

    /// "a", "a and b", "a, b and c".
    static func joined(_ items: [String]) -> String {
        guard items.count > 1, let last = items.last else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + " and " + last
    }

    /// The location's name as it has to be typed: bare when the shell leaves it alone,
    /// single-quoted otherwise ("My NAS" is two words to a shell).
    static func argument(_ name: String) -> String {
        let plain = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-+@:,/=")
        let needsQuoting = name.isEmpty
            || name.unicodeScalars.contains { !plain.contains($0) }
            || name.hasPrefix("-")
        return needsQuoting ? ShellQuoting.singleQuoted(name) : name
    }
}
