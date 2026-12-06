// SPDX-License-Identifier: Apache-2.0
import Testing
@testable import SafeSightMacTestingEdition

/// The Testing edition's own names keep the exact values they had before they moved into TestingIdentifiers.
@Test func testingIdentifiersKeepTheirValues() {
    #expect(TestingIdentifiers.watchdogQueue == "safesightmac.testing.watchdog")
    #expect(TestingIdentifiers.stallNoteFile == "ended-itself.txt")
    #expect(StallNote.fileName == TestingIdentifiers.stallNoteFile)
    #expect(TestingIdentifiers.runningFile == "running.txt")
    #expect(StallNote.runningFileName == TestingIdentifiers.runningFile)
    #expect(TestingIdentifiers.startedAgainFlag == "--started-again-after-stall")
    #expect(ComebackRule.flag == TestingIdentifiers.startedAgainFlag)
}
