import UIKit
import Social
import UniformTypeIdentifiers

class ShareViewController: SLComposeServiceViewController {

    private let appGroupID = Constants.AppGroup.identifier
    private let pendingURLKey = Constants.AppGroup.pendingSharedURLsKey

    /// beads_mobilemusic-uxb.6: attachments from every input item, flattened.
    /// Both isContentValid() and didSelectPost() need this same set.
    private var allAttachments: [NSItemProvider] {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else { return [] }
        return items.flatMap { $0.attachments ?? [] }
    }

    /// The shared address, once loaded: the compose box's text is checked against it.
    private var sharedURL: URL?

    /// The sending app's text, as shared: the words around the link become the name once it has loaded (ndfg).
    private var sharedText = ""

    /// More than one link in the share: nothing says which was meant (parity-2gs).
    private var hasSeveralLinks = false

    private var urlProviders: [NSItemProvider] {
        allAttachments.filter { $0.hasItemConformingToTypeIdentifier(UTType.url.identifier) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        placeholder = "Name"
    }

    /// The sending app's text shows in the compose box and can be the address, login included (3ifs).
    /// Clear it before it's on screen; once the address has loaded, the words around it become the name.
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        sharedText = textView?.text ?? ""
        guard !urlProviders.isEmpty else {
            // Text alone (9pfm, as Android): its one link, the words around it the name; several, the alert on screen.
            if ShareURLValidation.links(text: sharedText, urls: []).count > 1 {
                hasSeveralLinks = true
                return
            }
            if let url = ShareURLValidation.textLink(sharedText) {
                sharedURL = url
                textView.text = ShareURLValidation.sharedName(sharedText, url: url) ?? ""
                validateContent()
                return
            }
            // No link, nothing to save: Post stays off and says why (parity-2gs, Android's copy).
            textView.text = ""
            textView.isEditable = false
            placeholder = "No stream link found. Share a link to a stream to save it."
            return
        }
        clearTextThatIsNotAName()
    }

    /// Loaded once on screen, so the several-links alert has a view to show on.
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        let providers = urlProviders
        if providers.isEmpty, hasSeveralLinks {
            showSeveralLinksAlert()
            return
        }
        guard !providers.isEmpty, sharedURL == nil else { return }
        let shown = textView.text
        var urls = [URL?](repeating: nil, count: providers.count)
        let group = DispatchGroup()
        for (i, provider) in providers.enumerated() {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.url.identifier) { data, _ in
                let url = (data as? URL) ?? (data as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                DispatchQueue.main.async { urls[i] = url; group.leave() }
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            let loaded = urls.compactMap { $0 }
            if ShareURLValidation.links(text: sharedText, urls: loaded).count > 1 {
                hasSeveralLinks = true
                validateContent()
                showSeveralLinksAlert()
                return
            }
            sharedURL = loaded.first
            // Not over what the user has typed since.
            if let url = sharedURL, textView.text == shown {
                textView.text = ShareURLValidation.sharedName(sharedText, url: url) ?? ""
                validateContent()
            }
            clearTextThatIsNotAName()
        }
    }

    private func clearTextThatIsNotAName() {
        guard let text = textView?.text, !text.isEmpty,
              ShareURLValidation.usableName(text, url: sharedURL) == nil else { return }
        textView.text = ""
        validateContent()
    }

    override func isContentValid() -> Bool {
        (ShareURLValidation.hasURLAttachment(in: allAttachments) || sharedURL != nil) && !hasSeveralLinks
    }

    override func didSelectPost() {
        if hasSeveralLinks {
            showSeveralLinksAlert()
            return
        }
        guard let provider = allAttachments.first(
            where: { $0.hasItemConformingToTypeIdentifier(UTType.url.identifier) }
        ) else {
            // A text-only share's link was read on appear.
            if let sharedURL {
                saveSharedURL(sharedURL)
                extensionContext?.completeRequest(returningItems: nil)
            } else {
                showNothingFoundAlert()
            }
            return
        }

        provider.loadItem(forTypeIdentifier: UTType.url.identifier) { [weak self] data, _ in
            var url: URL?
            if let sharedURL = data as? URL {
                url = sharedURL
            } else if let data = data as? Data {
                url = URL(dataRepresentation: data, relativeTo: nil)
            }

            DispatchQueue.main.async {
                if let url {
                    self?.saveSharedURL(url)
                    self?.extensionContext?.completeRequest(returningItems: nil)
                } else {
                    // Conformed to the URL UTI but failed to load as one —
                    // surface it instead of silently completing (uxb.6).
                    self?.showNothingFoundAlert()
                }
            }
        }
    }

    override func configurationItems() -> [Any]! {
        return []
    }

    /// beads_mobilemusic-uxb.6: visible feedback when nothing shareable was
    /// found, instead of completing the request silently either way.
    private func showNothingFoundAlert() {
        let alert = UIAlertController(
            title: "Nothing to Save",
            message: "Couldn't find a link in what you shared.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak self] _ in
            self?.extensionContext?.completeRequest(returningItems: nil)
        })
        present(alert, animated: true)
    }

    /// parity-2gs / parity-gan: a share with more than one link saves none.
    private func showSeveralLinksAlert() {
        let alert = UIAlertController(
            title: "More than one link",
            message: "Share one stream link at a time.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak self] _ in
            self?.extensionContext?.completeRequest(returningItems: nil)
        })
        present(alert, animated: true)
    }

    private func saveSharedURL(_ url: URL) {
        guard let defaults = UserDefaults(suiteName: appGroupID) else { return }

        var pending = defaults.array(forKey: pendingURLKey) as? [[String: String]] ?? []
        pending.append(ShareURLValidation.pendingEntry(url: url, typedName: contentText))
        defaults.set(pending, forKey: pendingURLKey)
    }
}
