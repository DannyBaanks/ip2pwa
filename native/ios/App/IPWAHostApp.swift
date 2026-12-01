// App target for the IPWA host. Project: native/ios/project.yml (XcodeGen).
// The verified package is bundled at <bundle>/ISyMusic.ipwa.d/, produced by
// `node tools/ipwa/ipwa.mjs extract ISyMusic.ipwa native/ios/App/Resources/ISyMusic.ipwa.d`.
#if canImport(SwiftUI) && canImport(UIKit)
import IPWAHostKit
import SwiftUI
import UIKit

@main
struct IPWAHostApp: App {
    @StateObject private var host = HostModel()
    var body: some Scene {
        WindowGroup {
            HostView(host: host)
                .ignoresSafeArea()
                // "Open in IPWAHost" from Files: the user chose this file; hand it to files.import.
                .onOpenURL { url in try? host.controller?.importUserFile(at: url) }
        }
    }
}

@MainActor
final class HostModel: ObservableObject {
    private(set) var controller: IPWAWebViewController?
    private(set) var packageRoot: URL?
    private(set) var pin: String?

    func makeRoot() -> UIViewController {
        guard let dir = Bundle.main.url(forResource: "ISyMusic.ipwa", withExtension: "d") else {
            return FailureViewController(message: "package not bundled")
        }
        // An empty build setting means "no pin", never "pin to the empty string".
        let raw = (Bundle.main.object(forInfoDictionaryKey: "IPWAExpectedDigest") as? String)?.trimmingCharacters(in: .whitespaces)
        pin = (raw?.isEmpty ?? true) ? nil : raw
        packageRoot = dir
        do {
            let vc = IPWAWebViewController(package: try IPWAPackage(root: dir, expectedDigest: pin))
            controller = vc
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-IPWASelfTest") {
                SelfTest.start(controller: vc, packageRoot: dir, pin: pin)
            }
            #endif
            return vc
        } catch {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-IPWASelfTest") {
                SelfTest.reportLaunchFailure(String(describing: error))
            }
            #endif
            // Never fall back to loading anything remote.
            return FailureViewController(message: String(describing: error))
        }
    }
}

struct HostView: UIViewControllerRepresentable {
    let host: HostModel
    func makeUIViewController(context: Context) -> UIViewController { host.makeRoot() }
    func updateUIViewController(_ vc: UIViewController, context: Context) {}
}

final class FailureViewController: UIViewController {
    private let message: String
    init(message: String) { self.message = message; super.init(nibName: nil, bundle: nil) }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let l = UILabel()
        l.numberOfLines = 0
        l.text = "IPWA package refused:\n\(message)"
        l.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(l)
        NSLayoutConstraint.activate([l.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                                     l.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
                                     l.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24)])
    }
}
#endif
