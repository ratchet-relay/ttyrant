import Accounts
import Foundation

/// Keeps an account's sign-in in the login Keychain, in an entry of its own.
struct KeychainAccountVault: AccountVault {
    private let keychain: KeychainSecrets
    private let account: String

    init(account: String, service: String = KeychainSecrets.accountService) {
        self.account = account
        keychain = KeychainSecrets(service: service)
    }

    func read() throws -> Data? {
        try keychain.secret(account).map { Data($0.utf8) }
    }

    func write(_ data: Data?) throws {
        let status = keychain.replace(data.map { String(decoding: $0, as: UTF8.self) }, for: account)
        guard status == errSecSuccess else { throw KeychainSecrets.ReadError(status: status) }
    }
}
