import Foundation
import Metal
import PrismFlow

/// The host supplies a pipeline. One dispatch produces a highlight mask and darkened image for the next composite step.
struct HighlightMask: MavCustomOperation, @unchecked Sendable {
    struct Parameters: Codable, Sendable { let threshold: Float }
    static let id = "example.highlightMask"
    static let inputs: [String: MavRecipeValueType] = ["input": .image]
    static let outputs: [String: MavRecipeValueType] = ["output": .image, "mask": .mask]
    private let state: MTLComputePipelineState

    init(device: MTLDevice) throws {
        let code = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void highlight(texture2d<float, access::read> image [[texture(0)]],
                              texture2d<float, access::write> result [[texture(1)]],
                              texture2d<float, access::write> mask [[texture(2)]],
                              constant float& threshold [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
            if (p.x >= image.get_width() || p.y >= image.get_height()) return;
            float4 c = image.read(p);
            float y = dot(c.rgb, float3(0.2126, 0.7152, 0.0722)) / max(c.a, 0.00001f);
            mask.write(float4(smoothstep(threshold, 1.0f, y)), p);
            result.write(float4(c.rgb * 0.75f, c.a), p);
        }
        """
        let library = try device.makeLibrary(source: code, options: nil)
        guard let kernel = library.makeFunction(name: "highlight") else { throw MavError.functionNotFound("highlight") }
        state = try device.makeComputePipelineState(function: kernel)
    }

    func layout(inputs: [String: MavResourceDescriptor], parameters: Parameters) throws -> MavOperationLayout {
        guard case .texture(let image) = inputs["input"] else { throw MavError.render("A working image is required.") }
        let result = try MavTextureDescriptor(width: image.width, height: image.height)
        let mask = try MavTextureDescriptor(width: image.width, height: image.height, pixelFormat: .r8Unorm, content: .mask)
        return .init(outputs: ["output": .texture(result), "mask": .texture(mask)])
    }

    func passes(parameters: Parameters) throws -> [MavComputePass] {
        guard (0..<1).contains(parameters.threshold) else { throw MavError.render("Highlight threshold must be in [0, 1).") }
        let data = withUnsafeBytes(of: parameters.threshold) { Data($0) }
        return [.init(name: "highlight", pipeline: state, grid: .texture(.input("input")), bindings: [
            .init(.input("input"), index: 0, access: .read),
            .init(.output("output"), index: 1, access: .write),
            .init(.output("mask"), index: 2, access: .write)
        ], constants: [0: data])]
    }

    static func recipe() throws -> MavRenderRecipe {
        let operation = try MavFilterStep.operation(Self.self, parameters: .init(threshold: 0.7),
                                                    id: "highlights", inputs: ["input": .source])
        let mix = MavFilterStep.composite().identified("mix", inputs: [
            "background": .source, "foreground": .image(stepID: "highlights"), "mask": .mask(stepID: "highlights")
        ])
        return MavRenderRecipe(effects: [operation, mix], primaryResult: .image(stepID: "mix"),
                               outputs: ["mask": .value(.mask(stepID: "highlights"))])
    }
}
