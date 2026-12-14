import Foundation
import XCTest
@testable import MapConductorGeoPackage

/**
 The tiler's transcendental functions give fdlibm's bits -- Java's
 StrictMath, which android-geopackage uses -- so a file gives the same tiles
 on iOS as on Android and the web. Apple's libm differs in the last bit for a
 fifth to a third of these arguments, which was enough to move vertices.

 The expected values are StrictMath's for the same arguments, as bit patterns;
 the port also matched StrictMath on 200,000 random arguments per function.
 */
final class FdlibmTests: XCTestCase {
    func testTheSameBitsAsJavasStrictMath() {
        let cases: [(String, (Double) -> Double, [(UInt64, UInt64)])] = [
            ("log", Fdlibm.log, [(0x4021E9BE77A725C1, 0x40018A001B88B4CA), (0x402BB7F96A476973, 0x4005081B468D9FDD), (0x403315E8B88C670E, 0x4007976A49983D08), (0x4019A269BF5AA406, 0x3FFDB8E6AA9C1102), (0x4023DF446EBCA439, 0x40025E8F256628AD), (0x3FF947CCCB80648B, 0x3FDD46C09FCD3278), (0x402B3C28455585BF, 0x4004E40E454B48D1), (0x40299864FA09B7AB, 0x400464E30E5E2DEC)]),
            ("tan", Fdlibm.tan, [(0xBFF8716291E94A2F, 0xC0372E01DF9483F8), (0x3FC0854C8756C2AA, 0x3FC09CF0EE5798A5), (0xBFCB7311CEEE2B52, 0xBFCBE0CF5E7F67D2), (0x400159015A6D79FC, 0xBFF7813AE6BCE5ED), (0x3FE53462AFD37F83, 0x3FE8F8A36DD47314), (0xBFFA3C7955464475, 0x402CF3FA414891E4), (0xBFCC600931DE769B, 0xBFCCD969BC1ED22B), (0xBFF61DD37EC8B80E, 0xC014F7713198807A)]),
            ("cos", Fdlibm.cos, [(0xBFF8716291E94A2F, 0x3FA611582431EFE9), (0x3FC0854C8756C2AA, 0x3FEFBBDC7DE5AC52), (0xBFCB7311CEEE2B52, 0x3FEF445A27319D53), (0x400159015A6D79FC, 0xBFE201BD59E0D74A), (0x3FE53462AFD37F83, 0x3FE93A4F6D60451D), (0xBFFA3C7955464475, 0xBFB1A44AFCE6A529), (0xBFCC600931DE769B, 0x3FEF37892B27823D), (0xBFF61DD37EC8B80E, 0x3FC7FCB8E340FAF7)]),
            ("atan", Fdlibm.atan, [(0xC022DFC49442567E, 0xBFF7718FB41DC11C), (0x4034FDB10A01270E, 0x3FF85EFF6D7A157A), (0x40321174D2172892, 0x3FF83F841AB0FE68), (0x404CCCD506B8C4B4, 0x3FF8DAE0CAEE43D2), (0xC00098038D61AB14, 0xBFF1F1EDE8C74032), (0xC046F9833924F91C, 0xBFF8C8DAA8379301), (0x40435D75FDB15C2A, 0x3FF8B83F752ED399), (0xC04BE9EA2C1DC627, 0xBFF8D89EE54DDE42)]),
            ("sinh", Fdlibm.sinh, [(0xC001B02589645105, 0xC01207D949FD4BA7), (0x4005561D0A72E3BD, 0x401CA7E80A465499), (0x3FF0A42096E4C2A0, 0x3FF3CED186D9C2A8), (0x3FC044DD7CC6F333, 0x3FC05016886263A1), (0x3FEFE4BAA24DF140, 0x3FF2B89C2E009DF8), (0xBFE86ADCFA9F5814, 0xBFEADB5989B2D182), (0xBFDEF8FBB0016000, 0xBFE019106A886B36), (0xC0065E251583C260, 0xC0205143AD86D5B5)]),        ]
        for (name, function, pairs) in cases {
            for (argument, expected) in pairs {
                let x = Double(bitPattern: argument)
                XCTAssertEqual(function(x).bitPattern, expected, "\(name)(\(x))")
            }
        }
    }

    func testTheMercatorOfEveryLatitudeTheMapShows() {
        // log(tan + sec) at the two ends and on the way: finite, odd, monotonic.
        var previous = -Double.infinity
        for i in -850 ... 850 {
            let r = Double(i) / 10 * Double.pi / 180
            let y = Fdlibm.log(Fdlibm.tan(r) + 1 / Fdlibm.cos(r))
            XCTAssertTrue(y.isFinite)
            XCTAssertGreaterThan(y, previous)
            previous = y
        }
    }
}
