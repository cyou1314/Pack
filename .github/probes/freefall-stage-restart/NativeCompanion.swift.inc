
// Append only to the pinned native driver in a disposable test build.
#if PACK_FREEFALL_STAGE_RESTART_FIXTURE
func packFixtureCheckPreviousFreefallStage(
    home: URL, seed: Bool, onEvent: @escaping (FreefallNativeInstallEvent) -> Void
) throws {
    guard !FreefallDeploymentPin.ReleaseGate.isEnabled,
          home.lastPathComponent == "fake-home",
          home.deletingLastPathComponent().path == FileManager.default.currentDirectoryPath
    else { throw FreefallDeploymentError.invalidConsent }
    let io = FreefallNativeDeployment(
        scope: .init(home: home, inspectStandardInstall: false, report: onEvent),
        cancelled: { false }
    )
    try io.checkDestinationIsAbsent()
    if seed { _ = try io.makePrivateSameVolumeStage() }
}
#endif
