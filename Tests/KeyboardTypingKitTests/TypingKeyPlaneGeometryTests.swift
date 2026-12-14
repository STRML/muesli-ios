import CoreGraphics
import XCTest
@testable import KeyboardTypingKit

final class TypingKeyPlaneGeometryTests: XCTestCase {
    private let size = CGSize(
        width: 390,
        height: CGFloat(TypingMetrics.rowCount) * CGFloat(TypingMetrics.keyHeight + TypingMetrics.rowSpacing)
    )

    func testHitTestMatchesTopRowAndSpacebar() throws {
        let rows = TypingLayout.rows(page: .letters, uppercase: false, traits: TypingTraits(), showsGlobe: false)

        let qHit = try XCTUnwrap(TypingKeyPlaneGeometry.hitTest(point: CGPoint(x: 10, y: 20), in: size, rows: rows))
        XCTAssertEqual(qHit.key.action, .character("q"))
        XCTAssertEqual(qHit.row, 0)
        XCTAssertEqual(qHit.faceRect.height, CGFloat(TypingMetrics.keyHeight), accuracy: 0.5)

        let pHit = try XCTUnwrap(TypingKeyPlaneGeometry.hitTest(point: CGPoint(x: 380, y: 20), in: size, rows: rows))
        XCTAssertEqual(pHit.key.action, .character("p"))

        let spaceHit = try XCTUnwrap(TypingKeyPlaneGeometry.hitTest(point: CGPoint(x: 200, y: size.height - 20), in: size, rows: rows))
        XCTAssertEqual(spaceHit.key.action, .space)
        XCTAssertEqual(spaceHit.row, 3)

        let upperRows = TypingLayout.rows(page: .letters, uppercase: true, traits: TypingTraits(), showsGlobe: false)
        let eHit = try XCTUnwrap(TypingKeyPlaneGeometry.hit(forLetter: "e", in: size, rows: upperRows))
        XCTAssertEqual(eHit.key.action, .character("E"))
        XCTAssertEqual(eHit.row, 0)
    }

    func testMiddleRowEdgeSpacersSnapToAdjacentLetters() throws {
        let rows = TypingLayout.rows(page: .letters, uppercase: false, traits: TypingTraits(), showsGlobe: false)

        let leftEdge = try XCTUnwrap(TypingKeyPlaneGeometry.hitTest(point: CGPoint(x: 2, y: 80), in: size, rows: rows))
        XCTAssertEqual(leftEdge.key.action, .character("a"), "left edge margin on middle row snaps to 'a'")

        let rightEdge = try XCTUnwrap(TypingKeyPlaneGeometry.hitTest(point: CGPoint(x: 388, y: 80), in: size, rows: rows))
        XCTAssertEqual(rightEdge.key.action, .character("l"), "right edge margin on middle row snaps to 'l'")
    }
}
