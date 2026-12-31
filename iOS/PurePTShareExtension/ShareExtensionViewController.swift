import Foundation
import PurePTCore
import SwiftUI
import UIKit

/// Principal view controller for the PurePT iOS/iPadOS Safari and Files Share Extension.
@objc(ShareExtensionViewController)
final class ShareExtensionViewController: UIViewController {
  private var coordinator: MobileShareExtensionCoordinator?
  private var hostingController: UIHostingController<ShareExtensionRootView>?
  private nonisolated(unsafe) var lifecycleObservers: [NSObjectProtocol] = []

  override func viewDidLoad() {
    super.viewDidLoad()

    let groupID = PurePTStore.resolveAppGroupIdentifier()
    let hasGroupContainer =
      FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) != nil
    let stateMirror: MobileShareExtensionSharedStateMirror =
      hasGroupContainer ? .suite(groupID) : .disabled
    let entitlementMirror: MobileProEntitlementMirror =
      hasGroupContainer ? .suite(groupID) : .disabled

    let coordinator = MobileShareExtensionCoordinator(
      appGroupAccessible: hasGroupContainer,
      sharedStateMirror: stateMirror,
      entitlementMirror: entitlementMirror,
      proStoreClient: StoreKitMobileProClient(),
      credentialStore: KeychainCredentialStore(),
      backendFactory: { profile in TorrentBackendFactory.makeBackend(profile: profile) },
      inputLoader: { [weak self] in
        await self?.loadAttachments() ?? MobileShareLoadBatch(candidates: [], loadErrors: [])
      },
      onLanguageModeChanged: { mode in
        L10n.setLanguageMode(mode)
      }
    )
    self.coordinator = coordinator

    let rootView = ShareExtensionRootView(
      coordinator: coordinator,
      onCancel: { [weak self] in
        self?.cancelRequest()
      },
      onComplete: { [weak self] in
        self?.completeRequest()
      }
    )
    let hosting = UIHostingController(rootView: rootView)
    addChild(hosting)
    hosting.view.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(hosting.view)
    NSLayoutConstraint.activate([
      hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
      hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
    ])
    hosting.didMove(toParent: self)
    hostingController = hosting

    registerLifecycleObservers()
  }

  deinit {
    let center = NotificationCenter.default
    for observer in lifecycleObservers {
      center.removeObserver(observer)
    }
  }

  private func loadAttachments() async -> MobileShareLoadBatch {
    await ShareExtensionAttachmentLoader.load(from: extensionContext)
  }

  private func registerLifecycleObservers() {
    let center = NotificationCenter.default
    let names: [Notification.Name] = [
      NSNotification.Name.NSExtensionHostWillResignActive,
      NSNotification.Name.NSExtensionHostDidEnterBackground,
    ]
    for name in names {
      let observer = center.addObserver(forName: name, object: nil, queue: .main) {
        [weak self] _ in
        Task { @MainActor in
          guard let self, let coordinator = self.coordinator else { return }
          if coordinator.isCompleted {
            coordinator.finish()
          }
        }
      }
      lifecycleObservers.append(observer)
    }
  }

  private func cancelRequest() {
    coordinator?.cancel()
    let cancelError = NSError(
      domain: NSCocoaErrorDomain,
      code: NSUserCancelledError,
      userInfo: nil
    )
    extensionContext?.cancelRequest(withError: cancelError)
  }

  private func completeRequest() {
    coordinator?.finish()
    extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
  }
}
