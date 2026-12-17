//
//  MWebViewPool.swift
//  minip
//
//  Created by LZY on 2023/11/1.
//

import UIKit
import WebKit

@MainActor
final class MWebViewPool: NSObject {
    static let shared = MWebViewPool()

    // Custom scheme handlers perform requests outside WebKit's data store.
    @MainActor
    private struct Profile {
        let store: WKWebsiteDataStore
        let requests = MinipRequest()
        let images: MinipImage

        init(identifier: UUID) {
            store = WKWebsiteDataStore(forIdentifier: identifier)
            images = MinipImage(profileID: identifier)
        }
    }

    private(set) var visibleWebViewSet = Set<MWebView>()
    private var reusableWebViews = [MWebView]()
    private var activeProfile: Profile?

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(clearAllReusableWebViews),
            name: UIApplication.didReceiveMemoryWarningNotification, object: nil
        )
    }

    // The app presents one project at a time. Keep idle views only for its profile.
    private func activateProfile(for identifier: UUID) -> Profile {
        if let activeProfile, activeProfile.store.identifier == identifier { return activeProfile }
        clearAllReusableWebViews()
        let profile = Profile(identifier: identifier)
        activeProfile = profile
        return profile
    }

    private func createWebView(profile: Profile) -> MWebView {
        let cfg = MWebView.configuration(for: profile.store)
        cfg.setURLSchemeHandler(profile.requests, forURLScheme: "miniphttp")
        cfg.setURLSchemeHandler(profile.requests, forURLScheme: "miniphttps")
        cfg.setURLSchemeHandler(profile.images, forURLScheme: "minipimghttp")
        cfg.setURLSchemeHandler(profile.images, forURLScheme: "minipimghttps")
        cfg.setURLSchemeHandler(MinipURLSchemePing(), forURLScheme: "minipping")
        cfg.userContentController.addScriptMessageHandler(MinipNativeInteraction(), contentWorld: .page, name: MinipNativeInteraction.name)
        // LEGACY_BRIDGE_COMPAT: Remove this registration when retiring SDK 1.x.
        cfg.userContentController.addScriptMessageHandler(LegacyNativeInteraction(), contentWorld: .page, name: LegacyNativeInteraction.name)

        let webView = MWebView(frame: .zero, configuration: cfg)
        webView.isOpaque = false
        webView.scrollView.contentInsetAdjustmentBehavior = .always
        return webView
    }

    func getReusedWebView(forHolder holder: MiniPageViewController) -> MWebView {
        let profile = activateProfile(for: holder.app.websiteDataStoreIdentifier)
        let webView = reusableWebViews.popLast() ?? createWebView(profile: profile)
        visibleWebViewSet.insert(webView)
        webView.holderObject = holder
        MWebView.setHighRefreshRate(webView.configuration.preferences, enabled: Preferences.enableWebView120FPS)
        return webView
    }

    func recycleReusedWebView(_ webView: MWebView) {
        guard visibleWebViewSet.remove(webView) != nil else { return }
        webView.prepareForReuse()
        // A dismissed controller may be released after the next project has opened.
        guard let activeProfile, webView.configuration.websiteDataStore.identifier == activeProfile.store.identifier else { return }
        reusableWebViews.append(webView)
    }

    @objc private func clearAllReusableWebViews() {
        reusableWebViews.removeAll()
    }

    static func clearCaches() async {
        let types: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
        await WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast)
        for identifier in await WKWebsiteDataStore.allDataStoreIdentifiers {
            await WKWebsiteDataStore(forIdentifier: identifier).removeData(ofTypes: types, modifiedSince: .distantPast)
        }
    }
}
