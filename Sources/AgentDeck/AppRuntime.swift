import AgentDeckDomain
import AgentDeckRuntime
import AgentDeckUI
import AppKit
import Darwin

enum AgentDeckApp {
    @MainActor
    static func runMain(arguments: [String] = CommandLine.arguments) {
        switch AgentDeckCLI.parseAction(arguments: arguments) {
        case .ambientCheck(let options):
            Task { exit(await Made90AmbientCheck.run(options)) }
            RunLoop.main.run()

        case .made90Doctor:
            do {
                FileHandle.standardOutput.write(try AgentDeckCLI.diagnoseMade90JSON())
                print()
            } catch {
                print("MADE90 diagnostic failed: \(error.localizedDescription)")
                exit(1)
            }

        case .listHID:
            do {
                FileHandle.standardOutput.write(try AgentDeckCLI.listHIDInterfacesJSON())
                print()
            } catch {
                print("HID inventory failed: \(error.localizedDescription)")
                exit(1)
            }

        case .invalidUsage(let usage):
            print(usage)
            exit(1)

        case .launchApp(let options):
            let launchContext: AppLaunchContext
            do {
                launchContext = try AppLaunchContext.prepare(options: options)
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(1)
            }
            let app = NSApplication.shared
            let delegate = DeckAppDelegate(dependencies: .live(launchContext: launchContext))
            delegate.installTerminationSignalHandlers()
            app.delegate = delegate
            app.run()
            withExtendedLifetime(delegate) {}
        }
    }
}
