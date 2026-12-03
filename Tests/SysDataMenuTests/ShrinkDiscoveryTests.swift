import Foundation
import Testing
@testable import SysDataMenu

/// Shrink sits on rows that start folded away; the list can be narrowed to
/// the items it is offered for, opening their categories on the way.
@MainActor
@Suite(.serialized) struct ShrinkDiscoveryTests {
    private func archives(at folder: URL) -> StorageItem {
        StorageItem(
            id: "xcode-Archives", category: .xcode, name: "Archives", detail: "detail",
            sizeBytes: 200 * 1_048_576, safety: .review, action: .removePaths([folder])
        )
    }

    private func cache() -> StorageItem {
        StorageItem(
            id: "cache-other", category: .tools, name: "Other cache", detail: "detail",
            sizeBytes: 200 * 1_048_576, safety: .safe, action: .manual("by hand")
        )
    }

    @Test func narrowingListsOnlyWhatCanBeShrunkAndOpensItsCategory() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sysdata-shrinkable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let model = ScanModel(scansAutomatically: false, items: [archives(at: folder), cache()])
        model.collapseAllCategories()
        #expect(model.shrinkableItems.map(\.id) == ["xcode-Archives"])

        model.showsOnlyShrinkable = true

        #expect(model.listedItems.map(\.id) == ["xcode-Archives"])
        #expect(!model.collapsedCategories.contains(.xcode))
        #expect(model.collapsedCategories.contains(.tools))

        model.showsOnlyShrinkable = false
        #expect(model.listedItems.count == 2)
    }
}
