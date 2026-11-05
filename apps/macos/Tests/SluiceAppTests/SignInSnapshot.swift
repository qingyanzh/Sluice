import SwiftUI
import XCTest
@testable import SluiceApp

final class SignInSnapshot: XCTestCase {
    @MainActor func testRenderSignIn() throws {
        guard let out = ProcessInfo.processInfo.environment["SNAPSHOT_OUT"] else { throw XCTSkip("set SNAPSHOT_OUT") }
        let r = ImageRenderer(content: AccountSignInView {}.foregroundStyle(DS.ink))
        r.scale = 2
        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(r.cgImage))
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
    }

    @MainActor func testRenderMenuMark() throws {
        guard let out = ProcessInfo.processInfo.environment["SNAPSHOT_OUT"] else { throw XCTSkip("set SNAPSHOT_OUT") }
        let view = HStack(spacing: 20) {
            SluiceMark().fill(Color.black).frame(width: 15, height: 15)
            SluiceMark().fill(Color.black).frame(width: 60, height: 60)
        }.padding(10).background(Color.white)
        let r = ImageRenderer(content: view)
        r.scale = 4
        let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(r.cgImage))
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out.replacingOccurrences(of: ".png", with: "-mark.png")))
    }
}
