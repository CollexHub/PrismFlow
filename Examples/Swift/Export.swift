import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PrismFlow

/// A macOS command-line host. Pass an image, a new output directory, a mode and an optional .cube file.
@main
enum Export {
    static func main() async throws {
        let args = CommandLine.arguments
        guard (4...5).contains(args.count) else {
            throw MavError.render("Export input-image new-directory linear|branch|compare|mask|adjust|blc|dcp|hlc|hlc-tiles|recipe.json [film.cube]")
        }
        let sourceURL = URL(fileURLWithPath: args[1])
        let folder = URL(fileURLWithPath: args[2], isDirectory: true)
        guard !FileManager.default.fileExists(atPath: folder.path),
              let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw MavError.render("Specify a readable image and a directory that does not yet exist.")
        }
        let fields = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let raw = (fields?[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value ?? 1
        let frame = MavImageFrame(cgImage: image, orientation: .init(rawValue: raw) ?? .up)
        let renderer = try MavRenderer()
        let cube = args.count == 5 ? try String(contentsOfFile: args[4], encoding: .utf8) : nil
        try RecipeWorkflow.configure(renderer, cube: cube)
        let recipe: MavRenderRecipe
        switch args[3] {
        case "linear": recipe = RecipeWorkflow.linear
        case "branch", "compare": recipe = try RecipeWorkflow.branch(useFilm: cube != nil)
        case "mask": recipe = try HighlightMask.recipe()
        case "adjust":
            recipe = try .init(effects: [.custom(MavColorAdjustmentPass.self, parameters: .init(saturation: 1.1))])
        case "blc": recipe = .init(effects: [.blc()])
        case "dcp": recipe = .init(effects: [.dcp()])
        case "hlc", "hlc-tiles": recipe = .init(effects: [.hlc()])
        default: recipe = try JSONDecoder().decode(MavRenderRecipe.self, from: Data(contentsOf: URL(fileURLWithPath: args[3])))
        }
        let archive = try JSONEncoder().encode(recipe)
        let restored = try JSONDecoder().decode(MavRenderRecipe.self, from: archive)
        let output: CGImage
        if args[3] == "hlc-tiles" {
            guard frame.orientation == .up else { throw MavError.render("Normalize the image orientation before tiling.") }
            output = try await RecipeWorkflow.tiledHLC(image, renderer: renderer)
        } else {
            let plan = try renderer.prepare(frame, recipe: restored, outputs: ["photo": .init(.image)])
            print(plan.snapshot)
            print("Compute passes", plan.computeCount, "Readbacks", plan.readbackCount, "Estimated bytes", plan.estimatedBytes)
            output = try await renderer.renderImage(frame, recipe: restored)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try archive.write(to: folder.appendingPathComponent("recipe.json"))
        try write(output, name: "render.png", folder: folder)
        if args[3] == "compare" {
            let comparison = try await RecipeWorkflow.compare(frame, renderer: renderer, useFilm: cube != nil)
            for id in ["original", "processed"] {
                if case .image(let value) = try comparison.output(id) {
                    try write(value, name: id + ".png", folder: folder)
                }
            }
        }
    }

    private static func write(_ image: CGImage, name: String, folder: URL) throws {
        let url = folder.appendingPathComponent(name)
        guard let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw MavError.render("Cannot create PNG.")
        }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw MavError.render("Cannot save PNG.") }
    }
}
