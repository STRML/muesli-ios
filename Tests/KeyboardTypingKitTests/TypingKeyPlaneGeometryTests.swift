import CoreGraphics
import XCTest
@testable import KeyboardTypingKit

final class TypingKeyPlaneGeometryTests: XCTestCase {
    private let size = CGSize(width: 390, height: 216)

    func testHitTestMatchesTopRowAndSpacebar() throws {
        let rows = TypingLayout.rows(page: .letters, uppercase: false, traits: TypingTraits(), showsGlobe: false)

        let qHit = try XCTUnwrap(TypingKeyPlaneGeometry.hitTest(point: CGPoint(x: 10, y: 20), in: size, rows: rows))
        XCTAssertEqual(qHit.key.action, .character("q"))
        XCTAssertEqual(qHit.row, 0)
        XCTAssertEqual(qHit.faceRect.height, 44, accuracy: 0.5)

        let pHit = try XCTUnwrap(TypingKeyPlaneGeometry.hitTest(point: CGPoint(x: 380, y: 20), in: size, rows: rows))
        XCTAssertEqual(pHit.key.action, .character("p"))

        let spaceHit = try XCTUnwrap(TypingKeyPlaneGeometry.hitTest(point: CGPoint(x: 200, y: 190), in: size, rows: rows))
        XCTAssertEqual(spaceHit.key.action, .space)
        XCTAssertEqual(spaceHit.row, 3)
    }

    func testMiddleRowEdgeSpacersSnapToAdjacentLetters() throws {
        let rows = TypingLayout.rows(page: .letters, uppercase: false, traits: TypingTraits(), showsGlobe: false)

        let leftEdge = try XCTUnwrap(TypingKeyPlaneGeometry.hitTest(point: CGPoint(x: 2, y: 80), in: size, rows: rows))
        XCTAssertEqual(leftEdge.key.action, .character("a"), "left edge margin on middle row snaps to 'a'")

        let rightEdge = try XCTUnwrap(TypingKeyPlaneGeometry.hitTest(point: CGPoint(x: 388, y: 80), in: size, rows: rows))
        XCTAssertEqual(rightEdge.key.action, .character("l"), "right edge margin on middle row snaps to 'l'")
    }
}
