import Foundation

/// Stores passwords in the login keychain through `/usr/bin/security`.
///
/// A keychain item trusts the exact signature of the program that created it. This app is ad-hoc signed, so its
/// signature changes with every build and items it created itself asked for the login password after each update;
/// items created by the system tool stay readable through that tool. Any program running as the same user can read
/// them the same way.
public struct SecurityToolKeychain: Sendable {
    private let service: String

    /// `service` and the `account` arguments below must not contain spaces or quotes.
    public init(service: String) {
        self.service = service
    }

    public func load(account: String) -> KeychainLoadResult {
        let (status, output) = Self.run(["find-generic-password", "-a", account, "-s", service, "-w"])
        return .classify(status: status, password: Self.decode(output))
    }

    public func save(_ password: String, account: String) -> Int32 {
        // Goes through standard input so the password never shows up in the process list.
        Self.run(["-i"], input: saveCommand(password, account: account)).status
    }

    @discardableResult
    public func delete(account: String) -> Int32 {
        Self.run(["delete-generic-password", "-a", account, "-s", service]).status
    }

    /// Base64 because the tool prints anything but plain ASCII back as hex, and it needs no quoting.
    func saveCommand(_ password: String, account: String) -> String {
        "add-generic-password -a \(account) -s \(service) -w \(Data(password.utf8).base64EncodedString()) -U\n"
    }

    static func decode(_ output: String) -> String? {
        Data(base64Encoded: output.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { String(data: $0, encoding: .utf8) }
    }

    /// The tool exits with the low byte of the `OSStatus`; restores the ones the app tells apart.
    static func status(fromExitCode code: Int32) -> Int32 {
        let known = [
            KeychainLoadResult.errSecItemNotFoundCode,
            KeychainLoadResult.errSecInteractionNotAllowedCode,
            KeychainLoadResult.errSecInteractionRequiredCode,
            KeychainLoadResult.errSecUserCanceledCode,
            KeychainLoadResult.errSecAuthFailedCode,
            KeychainLoadResult.cssmErrCSPInDarkWake
        ]
        return known.first { $0 & 0xFF == code } ?? code
    }

    private static func run(_ arguments: [String], input: String? = nil) -> (status: Int32, output: String) {
        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/security")
        process.arguments = arguments
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let stdin = input.map { _ in Pipe() }
        process.standardInput = stdin ?? FileHandle.nullDevice
        // Not `waitUntilExit()`: it spins the run loop, which would let other main-actor work in mid-read.
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
            if let input, let stdin {
                try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
                try stdin.fileHandleForWriting.close()
            }
            let output = try stdout.fileHandleForReading.readToEnd() ?? Data()
            exited.wait()
            return (status(fromExitCode: process.terminationStatus), String(decoding: output, as: UTF8.self))
        } catch {
            return (KeychainLoadResult.errSecNotAvailableCode, "")
        }
    }
}
