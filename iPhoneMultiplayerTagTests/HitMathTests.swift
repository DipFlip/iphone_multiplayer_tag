import simd
import XCTest
@testable import iPhoneMultiplayerTag

final class HitMathTests: XCTestCase {
    func testSegmentSphereHitReturnsNearestDistance() {
        let distance = HitMath.intersectionDistance(
            origin: SIMD3<Float>(0, 0, 0),
            direction: SIMD3<Float>(0, 0, -1),
            maxDistance: 10,
            targetCenter: SIMD3<Float>(0, 0, -2),
            radius: 0.35
        )

        XCTAssertEqual(distance!, 1.65, accuracy: 0.001)
    }

    func testSegmentSphereMissReturnsNil() {
        let distance = HitMath.intersectionDistance(
            origin: SIMD3<Float>(0, 0, 0),
            direction: SIMD3<Float>(0, 0, -1),
            maxDistance: 10,
            targetCenter: SIMD3<Float>(2, 0, -2),
            radius: 0.35
        )

        XCTAssertNil(distance)
    }
}
