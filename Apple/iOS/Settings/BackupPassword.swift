import UIKit

/// The password of a backup: set when one is made, asked for when one is imported.
extension UIViewController {
    /// Asks for the new backup's password, typed twice. `done(nil)`: a backup without one; not
    /// called when cancelled.
    func askNewBackupPassword(problem: String? = nil, done: @escaping (String?) -> Void) {
        let a = UIAlertController(title: L("backup.password.title"), message: problem ?? L("backup.password.message"), preferredStyle: .alert)
        for (hint, id) in [(L("backup.password.field"), "backupPassword"), (L("backup.password.repeat"), "backupPasswordRepeat")] {
            a.addTextField { $0.placeholder = hint; $0.isSecureTextEntry = true; $0.accessibilityIdentifier = id }
        }
        let encrypt = UIAlertAction(title: L("backup.password.encrypt"), style: .default) { [weak self] _ in
            let typed = (a.textFields ?? []).map { $0.text ?? "" }
            if typed.first?.isEmpty != false { self?.askNewBackupPassword(problem: L("backup.password.empty"), done: done) }
            else if typed.first != typed.last { self?.askNewBackupPassword(problem: L("backup.password.mismatch"), done: done) }
            else { done(typed[0]) }
        }
        a.addAction(encrypt)
        a.addAction(UIAlertAction(title: L("backup.password.none"), style: .default) { _ in done(nil) })
        a.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel))
        a.preferredAction = encrypt
        present(a, animated: true)
    }

    /// Hands on the password that opens this backup ("" when it has none), asking until it is right.
    /// `cancelled`: given up, or the file cannot be read.
    func unlockBackup(_ url: URL, password: String = "", done: @escaping (String) -> Void, cancelled: @escaping (Error?) -> Void) {
        Task { @MainActor [weak self] in
            do {
                let lock = try await Task.detached(priority: .userInitiated) { try Core.packLock(url, password: password) }.value
                if lock.opens { return done(password) }
                let a = UIAlertController(title: L("backup.unlock.title"), message: password.isEmpty ? L("backup.unlock.message") : L("backup.unlock.wrong"), preferredStyle: .alert)
                a.addTextField { $0.placeholder = L("backup.password.field"); $0.isSecureTextEntry = true; $0.accessibilityIdentifier = "unlockPassword" }
                a.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel) { _ in cancelled(nil) })
                a.addAction(UIAlertAction(title: L("common.ok"), style: .default) { _ in
                    self?.unlockBackup(url, password: a.textFields?.first?.text ?? "", done: done, cancelled: cancelled)
                })
                self?.present(a, animated: true)
            } catch { cancelled(error) }
        }
    }
}
