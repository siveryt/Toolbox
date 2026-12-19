//
//  ToolboxApp.swift
//  Toolbox
//
//  Created by Christian Nagel on 08.03.22.
//

import SwiftUI
import WhatsNewKit
import TipKit
import SwiftData

// MARK: - App
/// The App
@main
struct App {
    @StateObject private var sbDataController = SBDataController()
    @Environment(\.scenePhase) private var scenePhase
    
    /// Set by "Delete Data": TipKit's datastore can only be reset before `Tips.configure`.
    static let resetTipsOnLaunchKey = "resetTipsOnLaunch"
    
    init() {
        if UserDefaults.standard.bool(forKey: Self.resetTipsOnLaunchKey) {
            try? Tips.resetDatastore()
            UserDefaults.standard.removeObject(forKey: Self.resetTipsOnLaunchKey)
        }
        // Configure TipKit before any view appears, so events donated on launch are recorded
        try? Tips.configure([
            .displayFrequency(.immediate),
            .datastoreLocation(.applicationDefault)
        ])
        ToolboxShortcuts.updateAppShortcutParameters()
    }
    
}

// MARK: - SwiftUI.App
extension App: SwiftUI.App {
    
    
    
    /// The content and behavior of the app.
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(\.managedObjectContext, sbDataController.container.viewContext)
                .environment(
                    \.whatsNew,
                     .init(
                        versionStore: UserDefaultsWhatsNewVersionStore(),
                        // fastlane snapshot launches the app with -FASTLANE_SNAPSHOT; keep the sheet out of the screenshots
                        whatsNewCollection: UserDefaults.standard.bool(forKey: "FASTLANE_SNAPSHOT") ? [] : self.whatsNewCollection
                     )
                )
                .environmentObject(SelectedItemIndex())
                .task { IconNames.migrateRemovedIcon() }
                // iOS only keeps the soonest 64 reminders, so Birthday Buddy schedules the next ones whenever the app opens.
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active { Task { await BirthdayReminders.reschedule() } }
                }

                // Shared with the App Intents, so a device woken by Siri updates the list right away
                .modelContainer(WOLDevice.container)

        }
    }
    
}

// MARK: - App+WhatsNewCollectionProvider
extension App: WhatsNewCollectionProvider {
    
    /// A WhatsNewCollection
    var whatsNewCollection: WhatsNewCollection {
        WhatsNew(
            version: "1.4.0",
            title: .init(stringLiteral: NSLocalizedString("What's New in Toolbox", comment: "WhatsNewKit item")),
            features: [
                .init(
                    image: .init(
                        systemName: "sparkles",
                        foregroundColor: .accentColor
                    ),
                    title: .init(stringLiteral: NSLocalizedString("New Look", comment: "WhatsNewKit item")),
                    subtitle: .init(stringLiteral: NSLocalizedString("Redesigned with Liquid Glass and a fresh app icon", comment: "WhatsNewKit item"))
                ),
                .init(
                    image: .init(
                        systemName: "app.badge",
                        foregroundColor: .accentColor
                    ),
                    title: .init(stringLiteral: NSLocalizedString("App Icons", comment: "WhatsNewKit item")),
                    subtitle: .init(stringLiteral: NSLocalizedString("Pick one of ten app icons in Settings, including a Pride icon", comment: "WhatsNewKit item"))
                ),
                .init(
                    image: .init(
                        systemName: "ruler",
                        foregroundColor: .accentColor
                    ),
                    title: .init(stringLiteral: NSLocalizedString("Distance", comment: "WhatsNewKit item")),
                    subtitle: .init(stringLiteral: NSLocalizedString("Measure the distance between two places on a map", comment: "WhatsNewKit item"))
                ),
                .init(
                    image: .init(
                        systemName: "metronome",
                        foregroundColor: .accentColor
                    ),
                    title: .init(stringLiteral: NSLocalizedString("Metronome", comment: "WhatsNewKit item")),
                    subtitle: .init(stringLiteral: NSLocalizedString("Keep perfect time with adjustable BPM and various time signatures", comment: "WhatsNewKit item"))
                ),
                .init(
                    image: .init(
                        systemName: "speaker",
                        foregroundColor: .accentColor
                    ),
                    title: .init(stringLiteral: NSLocalizedString("Decibel Meter", comment: "WhatsNewKit item")),
                    subtitle: .init(stringLiteral: NSLocalizedString("Measure sound levels in dB(A) and see their frequencies in a spectrogram", comment: "WhatsNewKit item"))
                ),
                .init(
                    image: .init(
                        systemName: "eyedropper",
                        foregroundColor: .accentColor
                    ),
                    title: .init(stringLiteral: NSLocalizedString("Color Picker", comment: "Menu item")),
                    subtitle: .init(stringLiteral: NSLocalizedString("Pick colors from photos, type in color codes and check the contrast", comment: "WhatsNewKit item"))
                ),
                .init(
                    image: .init(
                        systemName: "flashlight.off.fill",
                        foregroundColor: .accentColor
                    ),
                    title: .init(stringLiteral: NSLocalizedString("Pulsing Flashlight", comment: "WhatsNewKit item")),
                    subtitle: .init(stringLiteral: NSLocalizedString("Emit light pulses for enhanced visibility", comment: "WhatsNewKit item"))
                ),
                .init(
                    image: .init(
                        systemName: "character.magnify",
                        foregroundColor: .accentColor
                    ),
                    title: .init(stringLiteral: NSLocalizedString("Font Installer", comment: "WhatsNewKit item")),
                    subtitle: .init(stringLiteral: NSLocalizedString("Use custom fonts in other apps", comment: "WhatsNewKit item"))
                ),
                .init(
                    image: .init(
                        systemName: "textformat.abc",
                        foregroundColor: .accentColor
                    ),
                    title: .init(stringLiteral: NSLocalizedString("Scrolling Text", comment: "WhatsNewKit item")),
                    subtitle: .init(stringLiteral: NSLocalizedString("Display text banners to share important messages", comment: "WhatsNewKit item"))
                ),
                .init(
                    image: .init(
                        systemName: "power",
                        foregroundColor: .accentColor
                    ),
                    title: .init(stringLiteral: NSLocalizedString("Wake On Lan", comment: "WhatsNewKit item")),
                    subtitle: .init(stringLiteral: NSLocalizedString("Remotely power on your devices, also with Siri and Shortcuts", comment: "WhatsNewKit item"))
                ),
                .init(
                    image: .init(
                        systemName: "arrow.up.arrow.down",
                        foregroundColor: .accentColor
                    ),
                    title: .init(stringLiteral: NSLocalizedString("Network Speed Test", comment: "WhatsNewKit item")),
                    subtitle: .init(stringLiteral: NSLocalizedString("Measure your network and internet speed, compatible with iperf3", comment: "WhatsNewKit item"))
                ),
                .init(
                    image: .init(
                        systemName: "camera.viewfinder",
                        foregroundColor: .accentColor
                    ),
                    title: .init(stringLiteral: NSLocalizedString("Fullscreen Camera", comment: "WhatsNewKit item")),
                    subtitle: .init(stringLiteral: NSLocalizedString("Show the camera full screen on a TV or projector, freeze or mute the picture", comment: "WhatsNewKit item"))
                ),
                .init(
                    image: .init(
                        systemName: "gift",
                        foregroundColor: .accentColor
                    ),
                    title: .init(stringLiteral: NSLocalizedString("Birthday Buddy", comment: "WhatsNewKit item")),
                    subtitle: .init(stringLiteral: NSLocalizedString("See your contacts' birthdays, get a reminder days before and add a widget", comment: "WhatsNewKit item"))
                ),
                .init(
                    image: .init(
                        systemName: "network",
                        foregroundColor: .accentColor
                    ),
                    title: .init(stringLiteral: NSLocalizedString("Domain Resolver", comment: "WhatsNewKit item")),
                    subtitle: .init(stringLiteral: NSLocalizedString("See mail servers, name servers and more DNS records, ask the DNS server of your choice", comment: "WhatsNewKit item"))
                ),
                .init(
                    image: .init(
                        systemName: "bolt.horizontal",
                        foregroundColor: .accentColor
                    ),
                    title: .init(stringLiteral: NSLocalizedString("Ping & Traceroute", comment: "WhatsNewKit item")),
                    subtitle: .init(stringLiteral: NSLocalizedString("See response times at a glance and trace the route to any host", comment: "WhatsNewKit item"))
                ),
                .init(
                    image: .init(
                        systemName: "applewatch",
                        foregroundColor: .accentColor
                    ),
                    title: .init(stringLiteral: NSLocalizedString("Apple Watch", comment: "WhatsNewKit item")),
                    subtitle: .init(stringLiteral: NSLocalizedString("Redesigned with Roman Numbers and Digital Crown controls", comment: "WhatsNewKit item"))
                ),
                .init(
                    image: .init(
                        systemName: "widget.small",
                        foregroundColor: .accentColor
                    ),
                    title: .init(stringLiteral: NSLocalizedString("Dice Widget", comment: "WhatsNewKit item")),
                    subtitle: .init(stringLiteral: NSLocalizedString("Roll a die right on your Home Screen", comment: "WhatsNewKit item"))
                ),
                .init(
                    image: .init(
                        systemName: "list.bullet.indent",
                        foregroundColor: .accentColor
                    ),
                    title: .init(stringLiteral: NSLocalizedString("Your Tools, Your Order", comment: "WhatsNewKit item")),
                    subtitle: .init(stringLiteral: NSLocalizedString("Search your tools, hide the ones you don't use and move your favorites to the top", comment: "WhatsNewKit item"))
                ),
            ],
            primaryAction: .init(
                title: .init(stringLiteral:NSLocalizedString("Continue", comment: "WhatsNewKit item")),
                hapticFeedback: {
                    #if os(iOS)
                    .notification(.success)
                    #else
                    nil
                    #endif
                }()
            )
            ,
            secondaryAction: .init(
                title: .init(stringLiteral:NSLocalizedString("Learn more", comment: "WhatsNewKit item")),
                action: .openURL(.init(string: "https://toolbox.sivery.de/#version1.4"))
            )
        )
    }
    

}
