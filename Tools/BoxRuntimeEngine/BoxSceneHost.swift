import SwiftUI
import UIKit

/// Uses real UIKit child-controller containment, not a reconstructed Guest UI.
/// UIKit delivers appearance transitions through the native parent controller.
struct BoxSceneHost: UIViewControllerRepresentable {
    let controller: UIViewController
    var didAppear: (() -> Void)? = nil

    private final class ContainerController: UIViewController {
        var didAppear: (() -> Void)?
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            didAppear?()
        }
    }

    func makeUIViewController(context: Context) -> UIViewController {
        let host = ContainerController()
        host.didAppear = didAppear
        host.addChild(controller)
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.addSubview(controller.view)
        NSLayoutConstraint.activate([
            controller.view.leadingAnchor.constraint(equalTo: host.view.leadingAnchor),
            controller.view.trailingAnchor.constraint(equalTo: host.view.trailingAnchor),
            controller.view.topAnchor.constraint(equalTo: host.view.topAnchor),
            controller.view.bottomAnchor.constraint(equalTo: host.view.bottomAnchor)
        ])
        controller.didMove(toParent: host)
        return host
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        (uiViewController as? ContainerController)?.didAppear = didAppear
    }

    static func dismantleUIViewController(_ uiViewController: UIViewController, coordinator: ()) {
        for child in uiViewController.children {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
    }
}
