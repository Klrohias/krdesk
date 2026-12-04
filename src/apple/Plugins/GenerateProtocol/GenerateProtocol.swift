import Foundation
import PackagePlugin

@main
struct GenerateProtocol: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        let schemaDirectory = context.package.directoryURL.deletingLastPathComponent().appending(path: "protocol")
        let names = ["control", "service", "desktop", "files"]
        let schemas = names.map { schemaDirectory.appending(path: "\($0).proto") }
        let outputDirectory = context.pluginWorkDirectoryURL
        let protoc = try context.tool(named: "protoc").url
        let swiftGenerator = try context.tool(named: "protoc-gen-swift").url

        return [.buildCommand(
            displayName: "Generate KRDesk Swift protocol",
            executable: protoc,
            arguments: [
                "--proto_path=\(schemaDirectory.path)",
                "--plugin=protoc-gen-swift=\(swiftGenerator.path)",
                "--swift_out=\(outputDirectory.path)",
                "--swift_opt=Visibility=Public",
            ] + schemas.map(\.path),
            inputFiles: schemas + [protoc, swiftGenerator],
            outputFiles: names.map { outputDirectory.appending(path: "\($0).pb.swift") }
        )]
    }
}
