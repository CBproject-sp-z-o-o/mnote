import Foundation
import Testing

@testable import MnoteEngine

@Test func createsADocument() throws {
    let document = try EngineDocument()
    #expect(!document.handle.sourceFormatVersion().debugDescription.isEmpty)
}
