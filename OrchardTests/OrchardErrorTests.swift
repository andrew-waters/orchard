import Testing
import Foundation
@testable import Orchard

private func error(_ message: String) -> NSError {
    NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

@Test("Start error: 'not found' classifies as containerNotFound")
func startErrorNotFound() {
    #expect(OrchardError.classifyStartError(error("container xyz not found"), id: "xyz") == .containerNotFound(id: "xyz"))
}

@Test("Start error: transition messages classify as containerInTransition")
func startErrorTransition() {
    for message in ["state is shuttingDown", "invalidState", "expected to be in created state"] {
        #expect(OrchardError.classifyStartError(error(message), id: "abc") == .containerInTransition(id: "abc"))
    }
}

@Test("Start error: anything else is generic and preserves the message")
func startErrorGeneric() {
    #expect(OrchardError.classifyStartError(error("disk full"), id: "abc") == .generic("disk full"))
}

@Test("Clean error: the nested trim failure classifies as trimUnsupported")
func cleanErrorTrimUnsupported() {
    // The exact chain container 1.4.1 returns for a running container, daemon wrapping
    // included.
    let nested = "failed to clean container (cause: \"failed to clean container db "
        + "(cause: \"failed to clean mounts in db: / (internalError: "
        + "\"filesystemOperation trim failed\")\")\")"
    #expect(OrchardError.classifyCleanError(error(nested), id: "db") == .trimUnsupported(id: "db"))
    #expect(OrchardError.classifyCleanError(error("filesystemOperation"), id: "db") == .trimUnsupported(id: "db"))
    // A multi-selection reclaim alerts per container, so the copy has to name which one.
    #expect(OrchardError.trimUnsupported(id: "db").errorDescription?.contains("db") == true)
}

@Test("Clean error: a stopped container classifies as containerNotRunning")
func cleanErrorNotRunning() {
    #expect(OrchardError.classifyCleanError(error("container is not running"), id: "db")
        == .containerNotRunning(id: "db"))
}

@Test("Clean error: anything else is generic and preserves the message")
func cleanErrorGeneric() {
    #expect(OrchardError.classifyCleanError(error("disk full"), id: "db") == .generic("disk full"))
}

@Test("Clean error: 'clean already in progress' maps to cleanAlreadyInProgress on 1.8.0+ only")
func cleanErrorAlreadyInProgress() {
    let raw = error("failed to clean container (invalidState: \"clean already in progress\")")
    #expect(OrchardError.classifyCleanError(raw, id: "db", containerVersion: "1.8.0")
        == .cleanAlreadyInProgress(id: "db"))
    #expect(OrchardError.cleanAlreadyInProgress(id: "db").errorDescription?.contains("db") == true)
    #expect(OrchardError.cleanAlreadyInProgress(id: "db").errorDescription?.contains("hourly") == true)

    // Pre-1.8 keeps existing behavior.
    #expect(OrchardError.classifyCleanError(raw, id: "db", containerVersion: "1.7.1")
        == .generic(raw.localizedDescription))
    #expect(OrchardError.classifyCleanError(raw, id: "db", containerVersion: nil)
        == .generic(raw.localizedDescription))
}

@Test("isAlreadyExistsError: recognizes the idempotent-install messages")
func alreadyExistsClassifier() {
    #expect(OrchardError.isAlreadyExistsError("item with the same name already exists") == true)
    #expect(OrchardError.isAlreadyExistsError("mkdir: File exists") == true)
    #expect(OrchardError.isAlreadyExistsError("permission denied") == false)
}

@Test("Error copy: cases produce user-facing descriptions")
func errorCopy() {
    #expect(OrchardError.xpcUnavailable.errorDescription?.isEmpty == false)
    #expect(OrchardError.noEntrypoint.errorDescription == "No entrypoint or command specified for the container.")
    #expect(OrchardError.containerNotFound(id: "web").errorDescription?.contains("web") == true)
}

@Test("cliFailed: uses stderr when present, else the exit code")
func cliFailedCopy() {
    let withStderr = OrchardError.cliFailed(command: "builder start", exitCode: 1, stderr: "daemon down")
    #expect(withStderr.errorDescription == "builder start failed: daemon down")

    let noStderr = OrchardError.cliFailed(command: "builder start", exitCode: 2, stderr: nil)
    #expect(noStderr.errorDescription == "builder start failed (exit 2).")
}

@Test("cliFailed: progress lines collapse to the last one, ahead of the error")
func cliFailedDropsProgress() {
    let ticks = (0..<150).map { "[1/4] Starting cluster [\($0)s]" }.joined(separator: "\n")
    let stderr = "[0/4] [0s]\nWaiting for node to boot: [\"node\": k8s-legacy]\n\(ticks)\nError: timed out waiting for node"
    let message = OrchardError.cliFailed(command: "cluster create", exitCode: 1, stderr: stderr).errorDescription
    #expect(message == """
        cluster create failed: Waiting for node to boot: ["node": k8s-legacy]
        [1/4] Starting cluster [149s]
        Error: timed out waiting for node
        """)
}

@Test("cliFailed: long output keeps the last lines and says how many it left out")
func cliFailedCapsLines() {
    let stderr = (1...25).map { "line \($0)" }.joined(separator: "\n")
    let message = OrchardError.condensedCLIOutput(stderr)
    let lines = message.components(separatedBy: "\n")
    #expect(lines.count == OrchardError.maxCLIOutputLines + 1)
    #expect(lines.first == "(15 earlier lines not shown)")
    #expect(lines.last == "line 25")
    #expect(OrchardError.condensedCLIOutput("one\ntwo") == "one\ntwo")
}

@Test("isContainerServiceUnavailable: matches common XPC outage messages")
func containerServiceUnavailableClassifier() {
    for message in [
        "The connection was invalidated.",
        "Connection invalid",
        "XPC connection interrupted",
        "Couldn’t communicate with a helper application.",
        "Couldn't communicate with a helper application.",
        "Could not communicate with the helper",
        "The service could not be opened",
        "No such XPC service",
    ] {
        #expect(isContainerServiceUnavailable(error(message)) == true, "expected match for: \(message)")
    }
    #expect(isContainerServiceUnavailable(error("disk full")) == false)
}

@Test("mapContainerError: rewrites XPC outages to xpcUnavailable, passes others through")
func mapContainerErrorRewritesXPC() {
    let mapped = mapContainerError(error("The connection was invalidated."))
    #expect((mapped as? OrchardError) == .xpcUnavailable)

    let other = mapContainerError(error("disk full"))
    #expect(other.localizedDescription == "disk full")
}

@Test("isContainerVersionMismatch: matches undecodable health-check replies, not outages")
func containerVersionMismatchClassifier() {
    for message in [
        "internalError: \"failed to decode apiServerBuild in health check\"",
        "failed to decode apiServerAppName in health check",
        "Failed to decode appRoot in health check",
    ] {
        #expect(isContainerVersionMismatch(error(message)) == true, "expected match for: \(message)")
    }
    #expect(isContainerVersionMismatch(error("The connection was invalidated.")) == false)
    #expect(isContainerVersionMismatch(error("failed to decode container list")) == false)
    #expect(isContainerVersionMismatch(error("disk full")) == false)
}
