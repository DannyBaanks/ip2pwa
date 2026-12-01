// Minimal app target for the IPWA host (CODE_WRITTEN, not compiled).
// The verified package is expected at <bundle>/ISyMusic.ipwa.d/ — produced by
// `node tools/ipwa/ipwa.mjs extract ISyMusic.ipwa App/Resources/ISyMusic.ipwa.d`.
#if canImport(SwiftUI) && canImport(UIKit)
import IPWAHostKit
import SwiftUI
import UIKit

@main
struct IPWAHostApp: App {
    var body: some Scene {
        WindowGroup { HostView().ignoresSafeArea() }
    }
}

struct HostView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        guard let dir = Bundle.main.url(forResource: "ISyMusic.ipwa", withExtension: "d") else {
            return FailureViewController(message: "package not bundled")
        }
        let pin = Bundle.main.object(forInfoDictionaryKey: "IPWAExpectedDigest") as? String
        do {
            return IPWAWebViewController(package: try IPWAPackage(root: dir, expectedDigest: pin))
        } catch {
            // Never fall back to loading anything remote.
            return FailureViewController(message: String(describing: error))
        }
    }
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
