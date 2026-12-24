import Foundation
import Security

/// All of Pluck's secrets (review link keys, NAS host and API keys, Edit Anywhere pairings, Library codes) in ONE
/// login-keychain item. Until 4.1.5 Pluck was signed with its own certificate, not a Developer ID, so macOS tied a keychain
/// item to each build and asked for the password once per item after every update; with one item it asks once (owner, 2026-11-16).
/// Old separate items move in the first time they're asked for, then they're deleted.
final class PluckVault: @unchecked Sendable {
    static let shared = PluckVault(backend: KeychainBackend())

    /// Where the vault and the old items live (the real keychain, or a dictionary in tests).
    protocol Backend: AnyObject {
        func read(service: String, account: String) -> Found
        /// False: not written (what was there stays).
        @discardableResult func write(_ data: Data, service: String, account: String) -> Bool
        func delete(service: String, account: String)
    }

    /// What reading an item gave. `failed` isn't "nothing there": the item may well hold every secret.
    enum Found {
        case data(Data), nothing
        /// `refused`: the person said no at the password prompt (not asked again for every key looked up).
        case failed(refused: Bool)
    }

    private struct Key: Hashable { var service: String, account: String }

    static let service = "Pluck", account = "secrets"

    private let backend: Backend
    private let lock = NSLock()
    /// service → account → secret, as last read from (or written to) the keychain. Nil: not read yet, or it couldn't be.
    private var secrets: [String: [String: Data]]?
    /// Changes that couldn't be stored yet (the vault unreadable, or the write refused): used from here, stored with the
    /// next change that works. Nil: a secret to delete.
    private var waiting: [Key: Data?] = [:]
    /// Secrets asked for while they couldn't be read. A new one made since because "there was none" (an identity, a list
    /// of paired Macs) doesn't replace the stored one.
    private var missed: Set<Key> = []
    /// The same for the whole session: what was made then is still in memory, and saved again and again.
    private var guarded: Set<Key> = []
    private var refused = false

    init(backend: Backend) { self.backend = backend }

    func load(_ account: String, service: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        let key = Key(service: service, account: account)
        if case .data(let data) = find(key) { return data }
        return waiting[key] ?? nil
    }

    /// `replacing`: a secret someone typed, or a new one that must take the old one's place. False: Pluck's own list or
    /// identity, kept in memory; when the stored one couldn't be read before, this isn't built on it and doesn't replace it.
    func save(_ data: Data, as account: String, service: String, replacing: Bool = true) {
        lock.lock(); defer { lock.unlock() }
        let key = Key(service: service, account: account)
        if !replacing, guarded.contains(key) {
            refused = false
            switch find(key) {
            case .data: return // The stored one can be read after all: kept.
            case .failed: waiting[key] = data; return
            case .nothing: break
            }
        }
        if store(data, for: key) { backend.delete(service: service, account: account) }
    }

    func delete(_ account: String, service: String) {
        lock.lock(); defer { lock.unlock() }
        store(nil, for: Key(service: service, account: account))
        backend.delete(service: service, account: account)
    }

    // (All called with the lock held.)

    private func find(_ key: Key) -> Found {
        if let change = waiting[key], !missed.contains(key) { return change.map { .data($0) } ?? .nothing }
        if secrets == nil, !refused { secrets = stored() }
        guard let secrets else { miss(key); return .failed(refused: refused) }
        if let data = secrets[key.service]?[key.account] {
            if missed.remove(key) != nil { waiting.removeValue(forKey: key) }
            return .data(data)
        }
        // Not in the vault yet: an item from before 4.0.4 moves in (one password prompt for it, once).
        switch backend.read(service: key.service, account: key.account) {
        case .data(let old):
            missed.remove(key)
            if store(old, for: key) { backend.delete(service: key.service, account: key.account) }
            return .data(old)
        case .nothing:
            missed.remove(key)
            return .nothing
        case .failed(let refused):
            miss(key)
            return .failed(refused: refused)
        }
    }

    private func miss(_ key: Key) {
        missed.insert(key)
        guarded.insert(key)
    }

    /// The vault as it is in the keychain now. Nil: it's there but can't be read.
    private func stored() -> [String: [String: Data]]? {
        switch backend.read(service: Self.service, account: Self.account) {
        case .nothing: return secrets ?? [:]
        case .failed(let refused):
            self.refused = refused
            return nil
        case .data(let data):
            refused = false
            if let vault = try? JSONDecoder().decode([String: [String: Data]].self, from: data) { return vault }
            // Not something this version reads: a copy is put aside before a new vault takes its place.
            return backend.write(data, service: Self.service, account: "\(Self.account) unreadable \(Int(Date.now.timeIntervalSince1970))") ? [:] : nil
        }
    }

    /// One change (nil: deleted), put into the vault as it is in the keychain now: another copy of Pluck may have changed
    /// it since it was read here. False: not stored; what's in the keychain is left as it was.
    /// shortcut: two copies saving in the same instant can still lose one change; lock a file around it if that ever shows.
    @discardableResult private func store(_ data: Data?, for key: Key) -> Bool {
        missed.remove(key)
        waiting[key] = .some(data)
        guard var vault = stored() else { return false }
        let before = vault
        for (key, data) in waiting where !(missed.contains(key) && vault[key.service]?[key.account] != nil) {
            if let data { vault[key.service, default: [:]][key.account] = data } else { vault[key.service]?[key.account] = nil }
        }
        guard vault != before else { secrets = vault; waiting = [:]; return true }
        guard let json = try? JSONEncoder().encode(vault), backend.write(json, service: Self.service, account: Self.account) else {
            secrets = before
            return false
        }
        secrets = vault
        waiting = [:]
        return true
    }

    /// The login keychain, generic passwords, this device only.
    final class KeychainBackend: Backend {
        private func query(_ service: String, _ account: String) -> [String: Any] {
            [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        }

        func read(service: String, account: String) -> Found {
            var item = query(service, account)
            item[kSecReturnData as String] = true
            item[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: AnyObject?
            switch SecItemCopyMatching(item as CFDictionary, &result) {
            case errSecSuccess: return (result as? Data).map { .data($0) } ?? .failed(refused: false)
            case errSecItemNotFound: return .nothing
            case errSecUserCanceled, errSecAuthFailed: return .failed(refused: true)
            default: return .failed(refused: false)
            }
        }

        func write(_ data: Data, service: String, account: String) -> Bool {
            let update: [String: Any] = [kSecValueData as String: data]
            let status = SecItemUpdate(query(service, account) as CFDictionary, update as CFDictionary)
            guard status == errSecItemNotFound else { return status == errSecSuccess }
            var item = query(service, account)
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
        }

        func delete(service: String, account: String) {
            SecItemDelete(query(service, account) as CFDictionary)
        }
    }

    /// Tests: a dictionary instead of the keychain.
    final class MemoryBackend: Backend {
        var items: [String: Data] = [:]
        var reads = 0
        /// The keychain locked or refused: reads and writes fail.
        var readsFail = false, writesFail = false
        func read(service: String, account: String) -> Found {
            reads += 1
            if readsFail { return .failed(refused: false) }
            return items[service + "/" + account].map { .data($0) } ?? .nothing
        }
        func write(_ data: Data, service: String, account: String) -> Bool {
            if writesFail { return false }
            items[service + "/" + account] = data
            return true
        }
        func delete(service: String, account: String) { items[service + "/" + account] = nil }
    }
}
