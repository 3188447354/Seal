import SwiftUI
import Testing
@testable import Seal

struct SealAdaptiveLayoutTests {
    @Test func onlyDuoKeepsItsOriginalTabColors() {
        #expect(SealTabBackground.preservesDuoPalette(model: "iPhone19,4"))
        #expect(SealTabBackground.preservesDuoPalette(model: "iPhone Duo"))
        for model in ["iPhone19,1", "iPhone19,2", "iPhone18,1", "iPad16,3", ""] {
            #expect(!SealTabBackground.preservesDuoPalette(model: model))
        }
    }

    @Test func connectionHintsRequireVisibleDevicePage() {
        for active in [true, false] {
            for visible in [true, false] {
                for foreground in [true, false] {
                    let allowed = PairingHintPolicy.shouldPresent(tabActive: active, pageVisible: visible, foreground: foreground)
                    #expect(allowed == (active && visible && foreground))
                }
            }
        }
    }

    @Test func flatWindows() {
        for size in [CGSize(width: 466, height: 678), CGSize(width: 678, height: 466),
                     CGSize(width: 669, height: 951), CGSize(width: 320, height: 620)] {
            let panes = SealLayoutMetrics.panes(size: size, division: nil, largeText: false)
            #expect(panes.primary.size == size)
            #expect(panes.secondary == nil)
        }
        for width in [760, 951, 1024, 1366] {
            let size = CGSize(width: width, height: 669)
            let panes = SealLayoutMetrics.panes(size: size, division: nil, largeText: false)
            #expect(panes.primary.width >= 360)
            #expect(panes.secondary?.minX == panes.primary.maxX)
            #expect(panes.secondary?.maxX == size.width)
        }
    }

    @Test func iPadWindowResizingAndRotation() throws {
        let windows: [CGSize] = [
            .init(width: 744, height: 1133), .init(width: 820, height: 1180),
            .init(width: 1024, height: 1366), .init(width: 507, height: 768),
            .init(width: 320, height: 1024), .init(width: 760, height: 680),
            .init(width: 860, height: 640), .init(width: 877.5, height: 660)
        ]
        for portrait in windows {
            for size in [portrait, CGSize(width: portrait.height, height: portrait.width)] {
                for largeText in [false, true] {
                    for map in [false, true] {
                        let result = SealLayoutMetrics.panes(size: size, division: nil, largeText: largeText, map: map)
                        let bounds = CGRect(origin: .zero, size: size)
                        let minimum: CGFloat = largeText ? 430 : (map ? 300 : 360)
                        let wide = size.width >= max(map ? 620 : 760, 2 * minimum)
                        if !wide || (map && size.width <= size.height && size.width < 900) {
                            #expect(result.primary == bounds)
                            #expect(result.secondary == nil)
                        } else {
                            let second = try #require(result.secondary)
                            #expect(result.primary.width >= minimum && second.width >= minimum)
                            #expect(result.primary.maxX == second.minX)
                            #expect(result.primary.union(second) == bounds)
                        }
                    }
                }
            }
        }
    }

    @Test func foldClearance() throws {
        let size = CGSize(width: 951, height: 669)
        for hinge in [CGRect(x: 467, y: 0, width: 17, height: 669),
                      CGRect(x: 0, y: 326, width: 951, height: 17)] {
            for map in [false, true] {
                let result = SealLayoutMetrics.panes(size: size, division: hinge, largeText: false, map: map)
                let second = try #require(result.secondary)
                #expect(!result.primary.intersects(hinge))
                #expect(!second.intersects(hinge))
                #expect(!result.primary.intersects(second))
                #expect(result.primary.union(second) == CGRect(origin: .zero, size: size))
            }
        }
    }

    @Test func narrowPaneKeepsActionsOnLargerSide() {
        let hinge = CGRect(x: 210, y: 0, width: 12, height: 600)
        let result = SealLayoutMetrics.panes(size: CGSize(width: 900, height: 600), division: hinge, largeText: false)
        #expect(result.secondary == nil)
        #expect(result.primary.minX == hinge.maxX)
    }

    @Test func accessibleTextAndMap() {
        let size = CGSize(width: 678, height: 466)
        #expect(SealLayoutMetrics.panes(size: size, division: nil, largeText: false, map: true).secondary != nil)
        #expect(SealLayoutMetrics.panes(size: size, division: nil, largeText: true, map: true).secondary == nil)
        #expect(!SealLayoutMetrics.columns(width: 900, minimum: 280, gap: 16, largeText: true))
        #expect(!SealLayoutMetrics.columns(width: 575, minimum: 280, gap: 16, largeText: false))
        #expect(SealLayoutMetrics.columns(width: 576, minimum: 280, gap: 16, largeText: false))
    }

    @Test @MainActor func cardReflow() throws {
        let cases: [(CGFloat, DynamicTypeSize, Int)] = [
            (320, .large, 136), (575, .large, 136), (576, .large, 80),
            (680, .large, 80), (760, .accessibility1, 136),
            (507, .large, 136), (820, .large, 80), (1180, .accessibility1, 136)
        ]
        for (width, text, height) in cases {
            let pair = SealAdaptivePair(spacing: 16, minimum: 280) {
                Color.blue.frame(height: 80)
            } secondary: {
                Color.green.frame(height: 40)
            }
            .environment(\.dynamicTypeSize, text)
            .frame(width: width)
            let renderer = ImageRenderer(content: pair)
            let result = try #require(renderer.cgImage)
            #expect(result.width == Int(width))
            #expect(result.height == height)
        }
    }
}
