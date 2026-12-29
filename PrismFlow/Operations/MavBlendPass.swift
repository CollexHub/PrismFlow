import Foundation

public enum MavBlendMode: String, Codable, Sendable { case normal }

public extension MavFilterStep {
    static func blend(mode: MavBlendMode = .normal, opacity: Float = 1) -> Self {
        .init(kind: .blend(mode: mode, opacity: opacity))
    }
}

enum MavBlendPass {
    static func operation(_ step: MavRecipeCompiler.Step) throws -> MavOperationDescriptor {
        try MavOperationDescriptor(
            typeID: "mav_blend", version: step.version, stepID: step.id, nodeIndex: step.nodeIndex,
            inputs: ["background": .init(.image), "foreground": .init(.image)],
            outputs: ["output": .init(.image, bypassInput: "background")],
            parameters: (), validate: { _ in }, inferLayout: { _, inputs in
                guard case .texture(let bg) = inputs["background"], case .texture(let fg) = inputs["foreground"],
                      bg.width == fg.width, bg.height == fg.height else {
                    throw MavError.recipe(.typeMismatch, "Blending requires two images of equal size.")
                }
                let output = try MavTextureDescriptor(width: bg.width, height: bg.height)
                return .init(outputs: ["output": .texture(output)])
            }, makePasses: { _, e in
                guard case .texture(let dst) = e.outputs["output"]?.descriptor else {
                    throw MavError.recipe(.outputNotFound, "Missing blend output.")
                }
                try e.compute("mav_blend", dispatch: .image2D(width: dst.width, height: dst.height), [
                    .texture(try e.inputID("background"), index: 0, access: .read),
                    .texture(try e.outputID(), index: 1, access: .write),
                    .texture(try e.inputID("foreground"), index: 2, access: .read),
                    .parameter(slot: 0, index: 0, length: 4, alignment: 4)
                ])
            }
        )
    }
}
