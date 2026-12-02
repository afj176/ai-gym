import Foundation

/// The Hugging Face read token: a Keychain item beside connection keys, under its own account name.
/// Used only for Hugging Face (model and dataset downloads, gated repositories), never sent to inference connections.
/// Mirrors the Windows "Hugging Face access" dialog: public repositories need no token.
public enum HubToken {
    static let account = "huggingface-read-token"
    /// Kept for this run where there is no Keychain (Linux contract checks).
    nonisolated(unsafe) static var session = ""

    /// The saved token, or "" when there is none.
    public static func load() -> String {
        if !session.isEmpty { return session }
        return KeychainStore.read(account) ?? ""
    }

    /// Saves a token beginning with hf_; throws otherwise.
    public static func save(_ token: String) throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: "^hf_[A-Za-z0-9]+$", options: .regularExpression) != nil else {
            throw HubTokenError.invalid
        }
        session = trimmed
        KeychainStore.write(account, trimmed)
    }

    public static func clear() {
        session = ""
        KeychainStore.delete(account)
    }
}

public enum HubTokenError: Error, LocalizedError {
    case invalid
    public var errorDescription: String? { "Enter a Hugging Face token beginning with hf_." }
}
