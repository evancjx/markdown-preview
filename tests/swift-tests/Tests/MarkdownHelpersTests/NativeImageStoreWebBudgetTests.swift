import XCTest
@testable import MarkdownHelpers

private actor WebLoadRecorder {
    struct Call: Sendable {
        let address: String
        let maximum: Int
    }

    private var calls: [Call] = []

    func add(_ url: URL, maximum: Int) {
        calls.append(Call(address: url.absoluteString, maximum: maximum))
    }

    func values() -> [Call] {
        calls
    }
}

@MainActor
final class NativeImageStoreWebBudgetTests: XCTestCase {
    private let gif = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==")!

    func testLoadsOnlyTheBudgetedUniqueWebAddresses() async {
        let recorder = WebLoadRecorder()
        let gif = gif
        let store = NativeImageStore(
            assetBase: nil,
            loadsWebImages: true,
            webBudget: .init(addresses: 2, bytes: WebPictureDownload.largest * 2, batchTime: .seconds(30))
        ) { url, _, maximum in
            await recorder.add(url, maximum: maximum)
            return .init(loaded: .init(data: gif, whole: true, isDrawing: false), bytesRead: gif.count)
        }
        let addresses = (1...3).map { "https://example.com/\($0).gif" }
        var answers: [(address: String, size: NativeImageStore.Size?)] = []

        await store.sizes(of: addresses) { answers += $0 }

        let calls = await recorder.values()
        XCTAssertEqual(Set(calls.map(\.address)), Set(addresses.prefix(2)))
        XCTAssertEqual(answers.first { $0.address == addresses[0] }?.size?.width, 1)
        XCTAssertEqual(answers.first { $0.address == addresses[1] }?.size?.height, 1)
        XCTAssertTrue(answers.contains { $0.address == addresses[2] && $0.size == nil })
    }

    func testStopsStartingLoadsAfterTheByteBudgetIsSpent() async {
        let recorder = WebLoadRecorder()
        let store = NativeImageStore(
            assetBase: nil,
            loadsWebImages: true,
            webBudget: .init(addresses: 3, bytes: 7, batchTime: .seconds(30))
        ) { url, _, maximum in
            await recorder.add(url, maximum: maximum)
            return .init(loaded: nil, bytesRead: maximum)
        }
        var answers: [(address: String, size: NativeImageStore.Size?)] = []

        await store.sizes(of: (1...3).map { "https://example.com/\($0).gif" }) { answers += $0 }

        let calls = await recorder.values()
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.maximum, 7)
        XCTAssertEqual(answers.count, 3)
        XCTAssertTrue(answers.allSatisfy { $0.size == nil })
    }

    func testStartsNoLoadWhenTheBatchTimeIsSpent() async {
        let recorder = WebLoadRecorder()
        let store = NativeImageStore(
            assetBase: nil,
            loadsWebImages: true,
            webBudget: .init(addresses: 1, bytes: WebPictureDownload.largest, batchTime: .zero)
        ) { url, _, maximum in
            await recorder.add(url, maximum: maximum)
            return .init(loaded: nil, bytesRead: 0)
        }
        var answers: [(address: String, size: NativeImageStore.Size?)] = []

        await store.sizes(of: ["https://example.com/a.gif"]) { answers += $0 }

        let calls = await recorder.values()
        XCTAssertEqual(calls.count, 0)
        XCTAssertEqual(answers.count, 1)
        XCTAssertNil(answers[0].size)
    }
}
