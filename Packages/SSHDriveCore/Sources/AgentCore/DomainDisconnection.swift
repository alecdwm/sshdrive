import Foundation
import SSHProcess

/// The stops that disconnect a location's File Provider domain, and the sentence the
/// domain shows while one lasts (docs/design/offline.md).
///
/// A disconnect is for a stop that only the user can end: the server refused a password
/// the askpass gave it, its host key changed, or the location's root resolves somewhere
/// other than the path recorded for it (`RootCheck`). While the domain is disconnected the
/// system answers every request for it itself, draws the sentence across the top of the
/// mount's Finder window, serves what is downloaded and queues every write, and the
/// extension is not started at all (`MQ-091`). Every other stop leaves the domain
/// connected. A refused key and a host key `known_hosts` does not hold are retried on the
/// slow schedule. A deadline stop is re-armed by a request that arrives with the user
/// present, so its requests have to keep arriving (`MQ-038`).
///
/// The sentence is the one `sshdrive status` gives for the same stop: the unstored-secret
/// advice, or the breaker's own sentence, for a refused password, the host-key advice
/// with its commands for a changed key, and `RootCheck`'s sentence for a moved root.
/// Finder cuts it at the width of the window, so each starts with what happened.
public enum DomainDisconnection {

    /// The sentence a stop disconnects the domain with, or nil for a stop that leaves it
    /// connected.
    ///
    /// - Parameters:
    ///   - lastError: the failed attempt's own text, `ssh`'s stderr included, which is
    ///     what tells a changed host key from one `known_hosts` does not hold, and for a
    ///     moved root the sentence itself (`RootCheck.Moved`).
    ///   - unstoredSecrets: the stored-answer accounts the attempt's prompts found
    ///     nothing under (`UnstoredSecretAdvice`).
    ///   - host: the location's host, with `port`, for the `ssh-keygen -R` name when
    ///     `ssh`'s own sentence does not give one (`HostKeyAdvice`).
    public static func reason(
        classification: SSHExitClassification, lastError: String?, unstoredSecrets: [String],
        locationName: String, host: String, port: Int?
    ) -> String? {
        switch classification {
        case .passwordRefused:
            if let advice = UnstoredSecretAdvice.sentence(
                classification: classification, unstoredSecrets: unstoredSecrets,
                locationName: locationName)
            {
                return advice
            }
            return CircuitBreaker.Reason.stopped(classification).sentence
                .replacingOccurrences(
                    of: "<name>", with: UnstoredSecretAdvice.argument(locationName))
        case .hostKeyFailed:
            guard let lastError, HostKeyAdvice.isChangedKey(lastError),
                let advice = HostKeyAdvice.advice(
                    lastError: lastError, host: host, port: port, locationName: locationName)
            else { return nil }
            return advice.problem + " " + advice.commands.joined(separator: ", then ")
        case .rootChanged:
            return lastError
                ?? CircuitBreaker.Reason.stopped(classification).sentence
                .replacingOccurrences(
                    of: "<name>", with: UnstoredSecretAdvice.argument(locationName))
        default:
            return nil
        }
    }

    /// The sentence a command fails with when the connection it needs meets a stop
    /// (docs/design/cli.md): the disconnect's sentence for a stop that disconnects, and
    /// for any other what `status` gives for it - the host-key advice with its command for
    /// a key `known_hosts` does not hold, the unstored-secret advice, and otherwise the
    /// breaker's own sentence for the stop, or `ssh`'s words for a host-key failure the
    /// advice does not cover.
    public static func commandSentence(
        classification: SSHExitClassification, lastError: String?, unstoredSecrets: [String],
        locationName: String, host: String, port: Int?
    ) -> String {
        if let disconnect = reason(
            classification: classification, lastError: lastError,
            unstoredSecrets: unstoredSecrets, locationName: locationName, host: host,
            port: port)
        {
            return disconnect
        }
        if classification == .hostKeyFailed {
            if let advice = HostKeyAdvice.advice(
                lastError: lastError, host: host, port: port, locationName: locationName)
            {
                return advice.problem + " " + advice.commands.joined(separator: ", then ")
            }
            if let lastError, !lastError.isEmpty { return lastError }
        }
        if let advice = UnstoredSecretAdvice.sentence(
            classification: classification, unstoredSecrets: unstoredSecrets,
            locationName: locationName)
        {
            return advice
        }
        return CircuitBreaker.Reason.stopped(classification).sentence
            .replacingOccurrences(
                of: "<name>", with: UnstoredSecretAdvice.argument(locationName))
    }
}
