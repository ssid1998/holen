import Foundation
import MDMCore

@main
struct StowCLI {
    static func main() async {
        do {
            let options = try StowCLIParser.parse(arguments: Array(CommandLine.arguments.dropFirst()))
            let output = try await StowCLIRunner.execute(options: options)
            if !output.isEmpty {
                FileHandle.standardOutput.write(output)
                FileHandle.standardOutput.write(Data("\n".utf8))
            }
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            FileHandle.standardError.write(Data((message + "\n").utf8))
            Foundation.exit(1)
        }
    }
}
