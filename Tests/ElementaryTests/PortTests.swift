import XCTest
@testable import Elementary

final class PortTests: XCTestCase {
    private let blockSize = 512
    private let blocksUntilFadedIn = 4
    private var runtime: Runtime!
    private var renderer: Renderer!

    override func setUp() {
        runtime = Runtime(sampleRate: 44100, blockSize: Int32(blockSize))
        renderer = Renderer(runtime)
    }

    /// Plays some blocks and returns the last one.
    private func play(blocks: Int) -> [Float] {
        var samples = [Float](repeating: 0, count: blockSize)
        samples.withUnsafeMutableBufferPointer { buffer in
            var channels: [UnsafeMutablePointer<Float>?] = [buffer.baseAddress]
            channels.withUnsafeMutableBufferPointer { channels in
                for _ in 0..<blocks {
                    runtime.process(outputChannelData: channels.baseAddress!, numChannels: 1, numFrames: blockSize)
                }
            }
        }
        return samples
    }

    private func level(_ value: Double) -> NodeRepr {
        El.constant(value, key: nil)
    }

    private func port(_ name: String, _ input: NodeRepr) -> NodeRepr {
        El.port(PortProps(name: name), x: input)
    }

    private func sum(of input: NodeRepr) -> NodeRepr {
        El.accum(xn: input, reset: level(0))
    }

    func testPassesItsInputThrough() {
        XCTAssertTrue(renderer.renderGraph(graphs: [port("p", level(0.5))]).isOk)

        XCTAssertEqual(play(blocks: blocksUntilFadedIn).last, 0.5)
    }

    func testKeepsStateWhenItsInputIsReplaced() throws {
        renderer.renderGraph(graphs: [sum(of: port("p", level(1)))])
        let before = try XCTUnwrap(play(blocks: blocksUntilFadedIn).last)

        XCTAssertTrue(renderer.renderGraph(graphs: [sum(of: port("p", El.add([level(1), level(1)])))]).isOk)
        let after = play(blocks: 1)

        XCTAssertEqual(before, Float(blocksUntilFadedIn * blockSize))
        XCTAssertEqual(after.first, before + 2)
        XCTAssertEqual(after.last, before + 2 * Float(blockSize))
    }

    func testRejectsPortsWithTheSameNameAndDifferentInputs() {
        renderer.renderGraph(graphs: [port("p", level(0.5))])
        _ = play(blocks: blocksUntilFadedIn)

        let result = renderer.renderGraph(graphs: [El.add([port("p", level(0.1)), port("p", level(0.2))])])

        XCTAssertEqual(result.returnCode, .duplicatePort)
        XCTAssertEqual(result.returnCode.description, "Two ports have the same name but different inputs")
        XCTAssertEqual(play(blocks: blocksUntilFadedIn).last, 0.5)
    }
}
