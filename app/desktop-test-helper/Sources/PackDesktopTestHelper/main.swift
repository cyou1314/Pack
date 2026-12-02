import DesktopReadOnlyCore
import Foundation
import Darwin

// No arbitrary action, target argument, socket, script or desktop IPC entry.
// The only public command in this slice is the non-prompting TCC preflight.
guard CommandLine.arguments == [CommandLine.arguments[0], "--preflight"] else {
    FileHandle.standardError.write(Data("desktop_test_helper_disabled\n".utf8))
    exit(2)
}
do {
    let bytes = try JSONEncoder().encode(DesktopPermissionSnapshot.preflight())
    FileHandle.standardOutput.write(bytes + Data([10]))
} catch {
    FileHandle.standardError.write(Data("desktop_test_helper_unavailable\n".utf8))
    exit(1)
}
