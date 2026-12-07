import Foundation

// Lightweight test runner (no XCTest/Swift-Testing — unavailable on Command Line
// Tools). Run with `swift run anfTests`. Exit code 0 = all passed.

// Perf harnesses, not tests: ANF_BENCH=/big/folder, ANF_BENCH_PDF=/pdf/folder
if let benchPath = ProcessInfo.processInfo.environment["ANF_BENCH"] {
    runNavBench(path: benchPath)
    exit(0)
}
if let pdfPath = ProcessInfo.processInfo.environment["ANF_BENCH_PDF"] {
    runPDFBench(path: pdfPath)
    exit(0)
}
if let soakRoot = ProcessInfo.processInfo.environment["ANF_SOAK"] {
    runSoak(root: soakRoot)
    exit(0)
}
if let copySrc = ProcessInfo.processInfo.environment["ANF_BENCH_COPY"] {
    MainActor.assumeIsolated { runCopyBench(src: copySrc) }
    exit(0)
}
if let ocrRoot = ProcessInfo.processInfo.environment["ANF_BENCH_OCR"] {
    runOCRBench(root: ocrRoot)
    exit(0)
}

// Focused AppKit sidebar/resize regressions, without filesystem integration tests.
if ProcessInfo.processInfo.environment["ANF_TEST_SIDEBAR"] == "1" {
    runSidebarTests()
    runEdgeScrollerTests()
    print("Sidebar/resize: \(T.checks) checks, \(T.failures.count) failures")
    T.failures.forEach { print($0) }
    exit(T.failures.isEmpty ? 0 : 1)
}

runFuzzyMatchTests()
runNormalizedRankTests()
runSFTPParseTests()
runDocumentTextTests()
runNormalizationTests()
runSortTests()
runSavedViewTests()
runFastDirReadTests()
runSafetyTests()
runViewModePrefsTests()
runGridSelectionTests()
runTypeaheadTests()
runListingCacheTests()
runListDiffTests()
runTransferTests()
runVolumeDetectionTests()
runL10nTests()
runThumbnailThrottleTests()
// FileTags writes real Finder tags via a synchronous DesktopServices/Metadata XPC
// round-trip. In a headless/sandboxed environment with no responsive metadata
// daemon that call blocks forever, hanging the whole suite. Real CI (a GUI-capable
// macOS runner) leaves ANF_SKIP_TAGS unset and keeps full coverage; headless agent
// runs set ANF_SKIP_TAGS=1 to skip just this test.
if ProcessInfo.processInfo.environment["ANF_SKIP_TAGS"] == nil { runFileTagsTests() }
runVaultTests()
runArchiveTests()
MainActor.assumeIsolated { runWorkspacePinTests() }
runQLPreviewSelectionTests()
MainActor.assumeIsolated { runInspectorTests() }
runKeymapTests()
runDocxStructureTests()
runHwpxStructureTests()
runSidebarTests()
runOCRTests()
runVisualIndexTests()
runLLMTests()
runRenameTests()
runTreeTests()
runFileGroupingTests()
runSmartFolderTests()
runPathProbeTests()
runSSHConfigTests()
runScreenshotOrganizerTests()
runRemoteMountTests()
runAIConsentTests()
runVaultGuardTests()
MainActor.assumeIsolated { runUndoCoalesceTests() }
MainActor.assumeIsolated { runNetworkStallTests() }
MainActor.assumeIsolated { runPathEditTests() }
MainActor.assumeIsolated { runTabTitleTests() }
MainActor.assumeIsolated { runPathBarClickTests() }
runEdgeScrollerTests()
runIconFileTests()
MainActor.assumeIsolated { runParentRowTests() }
MainActor.assumeIsolated { runPostActionFocusTests() }
MainActor.assumeIsolated { runNavHistoryTests() }
MainActor.assumeIsolated { runSelectionSafetyTests() }
MainActor.assumeIsolated { runPaneTabTests() }
MainActor.assumeIsolated { runPaneMouseFocusTests() }
MainActor.assumeIsolated { runListSyncStateTests() }
runFileOpsNamingTests()
runKeybindingMapTests()
runWindowsSystemFilesTests()
MainActor.assumeIsolated { runTerminalLauncherTests() }
runDirectoryWatcherTests()
MainActor.assumeIsolated { runExternalRefreshTests() }
MainActor.assumeIsolated { runWorkspacePersistenceTests() }
MainActor.assumeIsolated { runWorkspaceSplitMemoryTests() }
MainActor.assumeIsolated { runCursorSurvivalTests() }
MainActor.assumeIsolated { runFileOpsEdgeTests() }
MainActor.assumeIsolated { runToolbarDensityTests() }
MainActor.assumeIsolated { runFocusStabilityTests() }
MainActor.assumeIsolated { runTagPipelineTests() }
runNetworkRemountTests()
runAudioPreviewTests()
MainActor.assumeIsolated { runBacklogP1Round2Tests() }
MainActor.assumeIsolated { runMenuValidationTests() }
MainActor.assumeIsolated { runDispatchRoutingTests() }
MainActor.assumeIsolated { runPreviewPopupTests() }
runQLPacingTests()
runUserScriptsTests()
runFTPClientTests()
runFTPLiveCheck()   // no-op unless ANF_FTP_LIVE=1 (hits a real server)
MainActor.assumeIsolated { runRemoteURLTests() }
runFixVerificationTests()
runTerminalStabilityTests()
runViewStabilityTests()
runProcessSafetyTests()
runFileOpsStabilityTests()
runListingStabilityTests()
runDataSafetyTests()

print("")
if T.failures.isEmpty {
    print("✓ all \(T.checks) checks passed")
    exit(0)
} else {
    T.failures.forEach { print($0) }
    print("\n✗ \(T.failures.count) of \(T.checks) checks failed")
    exit(1)
}
