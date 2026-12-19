//
//  NetworkSpeedTest.swift
//  Toolbox
//
//  Measures the speed between this device and an iperf3 server, or is such a server itself.
//  The main screen is kept simple, everything technical is in the settings.
//

import SwiftUI
import Charts

struct NetworkSpeedTest: View {
    private let options = SpeedTestOptions()
    @State private var client = SpeedTestClientModel()
    @State private var server = SpeedTestServerModel()
    @State private var resumeServer = false
    @State private var showsSettings = false
    @State private var showsDetails = false
    @Environment(\.scenePhase) private var scenePhase

    private var isRunning: Bool { client.phase != .idle }
    private var isBusy: Bool { isRunning || server.isRunning }
    private var hasResult: Bool { !isRunning && (client.measurement.download != nil || client.measurement.upload != nil) }

    private var series: [SpeedTestSeries] {
        switch options.direction {
        case .downloadThenUpload, .simultaneous: [.download, .upload]
        case .download: [.download]
        case .upload: [.upload]
        }
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 40) {
                    ForEach(series, id: \.self) { series in
                        SpeedTestResult(series: series, measurement: client.measurement, duration: client.duration)
                    }
                    Button(NSLocalizedString("Details", comment: "Title of the sheet with a scanned code's details (Barcode Scanner), and button and title of the sheet with more values of the result (Network Speed Test)")) { showsDetails = true }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        // Keeps its place, so that nothing moves when the test is finished
                        .opacity(hasResult ? 1 : 0)
                        .disabled(!hasResult)
                        .accessibilityHidden(!hasResult)
                }
                .padding(24)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .safeAreaInset(edge: .bottom) { controls }
        .navigationTitle(NSLocalizedString("Network Speed Test", comment: "Menu item"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showsSettings = true
                } label: {
                    Image(systemName: "gear")
                }
                .accessibilityLabel(NSLocalizedString("Settings", comment: "Title/accessibility label of a tool's settings (Live Clock, Dice, Apple Watch Dice and Random Number)"))
                .disabled(isRunning)
            }
        }
        .sheet(isPresented: $showsSettings) {
            SpeedTestSettings(server: server)
        }
        .sheet(isPresented: $showsDetails) {
            SpeedTestDetails(measurement: client.measurement)
        }
        .onChange(of: isBusy) {
            // iOS would cut the connections when the screen locks
            UIApplication.shared.isIdleTimerDisabled = isBusy
        }
        .onChange(of: scenePhase) {
            if scenePhase == .background {
                client.stop()
                resumeServer = server.isRunning
                server.stop()
            } else if scenePhase == .active && resumeServer {
                resumeServer = false
                server.start(port: options.serverPort.orDefault(IperfSettings.defaultPort))
            }
        }
        .onDisappear {
            client.stop()
            server.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private var controls: some View {
        VStack(spacing: 16) {
            Group {
                if let error = client.error {
                    SpeedTestErrorLabel(error: error)
                } else {
                    Text(status)
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            Button(action: isRunning ? client.stop : start) {
                Group {
                    if isRunning {
                        Text(NSLocalizedString("Stop", comment: "Metronome: button that stops the metronome"))
                    } else {
                        Text(NSLocalizedString("Start Test", comment: "Network Speed Test: button that starts measuring"))
                    }
                }
                .fontWeight(.semibold)
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
        }
        .frame(maxWidth: 500)
        .padding(.horizontal, 24)
        .padding(.bottom, 16)
    }

    /// Says what happens, or what the test does before the first one.
    private var status: String {
        if client.phase == .findingServer {
            return NSLocalizedString("Finding the fastest server…", comment: "Network Speed Test: shown below the button while the response times of the public servers are measured")
        }
        if let host = client.host {
            let name = PublicSpeedTestServer.with(host: host).map { "\($0.city) (\(PublicSpeedTestServer.provider))" } ?? host
            return String(format: NSLocalizedString("Server: %@", comment: "Network Speed Test: shown below the button, the placeholder is the city or address of the server of the test"), name)
        }
        if options.server == SpeedTestOptions.ownServer {
            return NSLocalizedString("Measures the speed between this device and your own server.", comment: "Network Speed Test: explanation below the button when the user's own server is selected in the settings")
        }
        return String(format: NSLocalizedString("Measures how fast your internet connection is, with a server from %@. This can use a lot of mobile data.", comment: "Network Speed Test: explanation below the button. The placeholder is the company that runs the public servers."), PublicSpeedTestServer.provider)
    }

    private func start() {
        if options.server == SpeedTestOptions.ownServer && options.serverHost == nil {
            // The address is missing
            showsSettings = true
            return
        }
        client.start(host: options.serverHost, port: options.actualPort, directions: options.direction.steps, settings: options.settings)
    }
}

// MARK: - Settings

/// The stored settings, for the test and the settings sheet.
private struct SpeedTestOptions: DynamicProperty {
    enum Direction: String, CaseIterable {
        case downloadThenUpload, download, upload, simultaneous

        var title: String {
            switch self {
            case .downloadThenUpload: NSLocalizedString("Download, then Upload", comment: "Network Speed Test: direction option, one test after the other")
            case .download: NSLocalizedString("Download", comment: "Network Speed Test: data sent from the other device to this one")
            case .upload: NSLocalizedString("Upload", comment: "Network Speed Test: data sent from this device to the other one")
            case .simultaneous: NSLocalizedString("Both at Once", comment: "Network Speed Test: direction option, download and upload at the same time")
            }
        }

        var steps: [IperfSettings.Direction] {
            switch self {
            case .downloadThenUpload: [.download, .upload]
            case .download: [.download]
            case .upload: [.upload]
            case .simultaneous: [.bidirectional]
            }
        }
    }

    enum Limit: String {
        case time, data
    }

    static let ownServer = "own"
    static let defaultDuration = 10
    static let defaultStreams = 4
    static let defaultMegabytes = 100
    static let defaultUDPBitrate = 10

    // In the number settings, 0 stands for the default, which the empty field shows as placeholder
    /// Empty for the fastest public server, the host of a public one or `ownServer`.
    @AppStorage("speedTestServer") var server = ""
    @AppStorage("speedTestHost") var host = ""
    @AppStorage("speedTestPort") var port = 0
    @AppStorage("speedTestDirection") var direction = Direction.downloadThenUpload
    @AppStorage("speedTestTransport") var transport = IperfSettings.Transport.tcp
    @AppStorage("speedTestLimit") var limit = Limit.time
    @AppStorage("speedTestDuration") var duration = 0
    @AppStorage("speedTestMegabytes") var megabytes = 0
    @AppStorage("speedTestStreams") var streams = 0
    @AppStorage("speedTestBitrate") var bitrate = 0
    @AppStorage("speedTestUDPBitrate") var udpBitrate = 0
    @AppStorage("speedTestOmit") var omit = 0
    @AppStorage("speedTestBlockSize") var blockSize = 0
    @AppStorage("speedTestPacketSize") var packetSize = 0
    @AppStorage("speedTestWindow") var window = 0
    @AppStorage("speedTestNoDelay") var noDelay = false
    @AppStorage("speedTestIPVersion") var ipVersion = IperfSettings.IPVersion.automatic
    /// The port when this device is the server.
    @AppStorage("speedTestServerPort") var serverPort = 0

    /// nil for the fastest public server, or if the address of the own server is missing.
    var serverHost: String? {
        let host = server == Self.ownServer ? host.trimmingCharacters(in: .whitespacesAndNewlines) : server
        return host.isEmpty ? nil : host
    }

    var actualPort: Int {
        server == Self.ownServer ? port.orDefault(IperfSettings.defaultPort) : PublicSpeedTestServer.ports.randomElement()!
    }

    var settings: IperfSettings {
        var settings = IperfSettings()
        settings.transport = transport
        settings.duration = min(duration.orDefault(Self.defaultDuration), 86400)
        settings.byteLimit = limit == .data ? megabytes.orDefault(Self.defaultMegabytes) * 1024 * 1024 : 0
        settings.omit = min(omit, 60)
        settings.streams = min(streams.orDefault(Self.defaultStreams), IperfSettings.maxStreams)
        settings.bitrate = (transport == .tcp ? bitrate : udpBitrate.orDefault(Self.defaultUDPBitrate)) * 1_000_000
        switch transport {
        case .tcp: settings.blockSize = min(blockSize * 1024, IperfProtocol.maxBlockSize)
        case .udp: settings.blockSize = packetSize == 0 ? 0 : min(max(packetSize, 16), IperfProtocol.maxUDPBlockSize)
        }
        settings.window = window * 1024
        settings.noDelay = noDelay
        settings.ipVersion = ipVersion
        return settings
    }

    /// The same test with iperf3.
    var commands: String {
        let settings = settings
        var options: [String] = []
        if server == Self.ownServer && port != 0 && port != IperfSettings.defaultPort { options.append("-p \(port)") }
        if settings.transport == .udp { options.append("-u") }
        if settings.byteLimit > 0 {
            options.append("-n \(settings.byteLimit / 1024 / 1024)M")
        } else if settings.duration != 10 {
            options.append("-t \(settings.duration)")
        }
        if settings.streams > 1 { options.append("-P \(settings.streams)") }
        if settings.bitrate > 0 { options.append("-b \(settings.bitrate / 1_000_000)M") }
        if settings.blockSize > 0 { options.append(settings.transport == .tcp ? "-l \(settings.blockSize / 1024)K" : "-l \(settings.blockSize)") }
        if settings.window > 0 { options.append("-w \(settings.window / 1024)K") }
        if settings.omit > 0 { options.append("-O \(settings.omit)") }
        if settings.transport == .tcp && settings.noDelay { options.append("-N") }
        switch settings.ipVersion {
        case .automatic: break
        case .v4: options.append("-4")
        case .v6: options.append("-6")
        }
        return direction.steps.map { step in
            let flag = switch step {
            case .upload: [String]()
            case .download: ["-R"]
            case .bidirectional: ["--bidir"]
            }
            return (["iperf3 -c \(serverHost ?? "…")"] + flag + options).joined(separator: " ")
        }.joined(separator: "\n")
    }

    func restoreDefaults() {
        transport = .tcp
        limit = .time
        duration = 0
        megabytes = 0
        streams = 0
        bitrate = 0
        udpBitrate = 0
        omit = 0
        blockSize = 0
        packetSize = 0
        window = 0
        noDelay = false
        ipVersion = .automatic
    }
}

private struct SpeedTestSettings: View {
    let server: SpeedTestServerModel
    private let options = SpeedTestOptions()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(NSLocalizedString("Server", comment: "Network Speed Test: label of the choice of the server"), selection: options.$server) {
                        Text(NSLocalizedString("Automatic", comment: "Network Speed Test: the app or the system chooses the value")).tag("")
                        Divider()
                        ForEach(PublicSpeedTestServer.all) { Text(verbatim: $0.city).tag($0.host) }
                        Divider()
                        Text(NSLocalizedString("Own Server", comment: "Network Speed Test: option in the list of servers to enter an address")).tag(SpeedTestOptions.ownServer)
                    }
                    if options.server == SpeedTestOptions.ownServer {
                        HStack {
                            Text(NSLocalizedString("Address", comment: "Network Speed Test: label of the server address field"))
                            TextField(NSLocalizedString("Name or IP address", comment: "Network Speed Test: placeholder of the server address field"), text: options.$host)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .multilineTextAlignment(.trailing)
                                .submitLabel(.done)
                                .accessibilityLabel(NSLocalizedString("Address", comment: "Network Speed Test: label of the server address field"))
                        }
                        NumberRow(title: NSLocalizedString("Port", comment: "Wake On Lan form: label of the UDP port field"), value: options.$port, placeholder: String(IperfSettings.defaultPort), maximum: 65535)
                    }
                } footer: {
                    if options.server == SpeedTestOptions.ownServer {
                        Text(NSLocalizedString("To test your own network, open “This Device as Server” in these settings on a second device with Toolbox, or run “iperf3 -s” on a computer.", comment: "Network Speed Test: explanation below the address of the user's own server"))
                    } else {
                        Text(String(format: NSLocalizedString("“Automatic” uses the public server from %@ that answers fastest.", comment: "Network Speed Test: explanation below the choice of the server. The placeholder is the company that runs the public servers."), PublicSpeedTestServer.provider))
                    }
                }
                Section {
                    Picker(NSLocalizedString("Direction", comment: "Network Speed Test: label of the choice between download and upload"), selection: options.$direction) {
                        ForEach(SpeedTestOptions.Direction.allCases, id: \.self) { Text($0.title) }
                    }
                }
                Section {
                    NavigationLink(NSLocalizedString("Advanced Options", comment: "Network Speed Test: row that shows more settings")) {
                        SpeedTestAdvancedOptions()
                    }
                    NavigationLink(NSLocalizedString("This Device as Server", comment: "Network Speed Test: row and title of the page where other devices can test the speed to this one")) {
                        SpeedTestServerPage(model: server, port: options.$serverPort)
                    }
                }
            }
            .numberPadDoneButton()
            .navigationTitle(NSLocalizedString("Settings", comment: "Title/accessibility label of a tool's settings (Live Clock, Dice, Apple Watch Dice and Random Number)"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button(role: .close) { dismiss() }
            }
        }
        .interactiveDismissDisabled(server.isRunning)
    }
}

private struct SpeedTestAdvancedOptions: View {
    private let options = SpeedTestOptions()

    var body: some View {
        Form {
            Section {
                Picker(NSLocalizedString("Protocol", comment: "Network Speed Test: label of the choice between TCP and UDP"), selection: options.$transport) {
                    Text(verbatim: "TCP").tag(IperfSettings.Transport.tcp)
                    Text(verbatim: "UDP").tag(IperfSettings.Transport.udp)
                }
                Picker(NSLocalizedString("End Test After", comment: "Network Speed Test: label of the choice whether a time or an amount of data ends the test"), selection: options.$limit) {
                    Text(NSLocalizedString("Time", comment: "Ping tool: label of the last response time")).tag(SpeedTestOptions.Limit.time)
                    Text(NSLocalizedString("Data Amount", comment: "Network Speed Test: option to end the test after an amount of data")).tag(SpeedTestOptions.Limit.data)
                }
                switch options.limit {
                case .time:
                    NumberRow(title: NSLocalizedString("Duration", comment: "Network Speed Test: label of the length of the test"), value: options.$duration, placeholder: String(SpeedTestOptions.defaultDuration), unit: "s", maximum: 86400)
                case .data:
                    NumberRow(title: NSLocalizedString("Data Amount", comment: "Network Speed Test: option to end the test after an amount of data"), value: options.$megabytes, placeholder: String(SpeedTestOptions.defaultMegabytes), unit: "MB", maximum: 1_000_000)
                }
                NumberRow(title: NSLocalizedString("Parallel Streams", comment: "Network Speed Test: label of the number of simultaneous connections"), value: options.$streams, placeholder: String(SpeedTestOptions.defaultStreams), maximum: IperfSettings.maxStreams)
                switch options.transport {
                case .tcp:
                    NumberRow(title: NSLocalizedString("Bitrate per Stream", comment: "Network Speed Test: label of the speed limit for each connection"), value: options.$bitrate, placeholder: NSLocalizedString("Unlimited", comment: "Network Speed Test: placeholder when there is no speed limit"), unit: "Mbit/s", maximum: 100_000)
                    NumberRow(title: NSLocalizedString("Block Size", comment: "Network Speed Test: label of the amount of data written at once"), value: options.$blockSize, placeholder: String(IperfProtocol.defaultTCPBlockSize / 1024), unit: "KB", maximum: 1024)
                case .udp:
                    NumberRow(title: NSLocalizedString("Bitrate per Stream", comment: "Network Speed Test: label of the speed limit for each connection"), value: options.$udpBitrate, placeholder: String(SpeedTestOptions.defaultUDPBitrate), unit: "Mbit/s", maximum: 100_000)
                    NumberRow(title: NSLocalizedString("Packet Size", comment: "Network Speed Test: label of the size of the UDP packets"), value: options.$packetSize, placeholder: NSLocalizedString("Automatic", comment: "Network Speed Test: the app or the system chooses the value"), unit: "B", maximum: IperfProtocol.maxUDPBlockSize)
                }
                NumberRow(title: NSLocalizedString("Buffer Size", comment: "Network Speed Test: label of the size of the socket buffer, also known as TCP window"), value: options.$window, placeholder: NSLocalizedString("Automatic", comment: "Network Speed Test: the app or the system chooses the value"), unit: "KB", maximum: 65536)
                NumberRow(title: NSLocalizedString("Ignore at Start", comment: "Network Speed Test: label of the number of seconds at the start that don't count"), value: options.$omit, placeholder: "0", unit: "s", maximum: 60)
                if options.transport == .tcp {
                    Toggle(NSLocalizedString("Send Without Delay (TCP No Delay)", comment: "Network Speed Test: switch for the TCP_NODELAY option"), isOn: options.$noDelay)
                }
                Picker(NSLocalizedString("IP Version", comment: "Network Speed Test: label of the choice between IPv4 and IPv6"), selection: options.$ipVersion) {
                    Text(NSLocalizedString("Automatic", comment: "Network Speed Test: the app or the system chooses the value")).tag(IperfSettings.IPVersion.automatic)
                    Text(verbatim: "IPv4").tag(IperfSettings.IPVersion.v4)
                    Text(verbatim: "IPv6").tag(IperfSettings.IPVersion.v6)
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(NSLocalizedString("Same test with iperf3 on a computer:", comment: "Network Speed Test: shown above the matching command for the Terminal"))
                    Text(options.commands)
                        .monospaced()
                        .textSelection(.enabled)
                }
            }
            Section {
                Button(NSLocalizedString("Restore Defaults", comment: "Network Speed Test: button that resets the advanced options"), action: options.restoreDefaults)
            }
        }
        .numberPadDoneButton()
        .navigationTitle(NSLocalizedString("Advanced Options", comment: "Network Speed Test: row that shows more settings"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Server

/// Other devices can test the speed to this one while this page is open.
private struct SpeedTestServerPage: View {
    let model: SpeedTestServerModel
    @Binding var port: Int
    @State private var addresses: [String] = []
    @FocusState private var isEditing: Bool

    private var actualPort: Int { port.orDefault(IperfSettings.defaultPort) }

    var body: some View {
        Form { sections }
            .numberPadDoneButton()
            .navigationTitle(NSLocalizedString("This Device as Server", comment: "Network Speed Test: row and title of the page where other devices can test the speed to this one"))
            .navigationBarTitleDisplayMode(.inline)
            .onDisappear { model.stop() }
    }

    @ViewBuilder
    private var sections: some View {
        Section {
            Toggle(NSLocalizedString("Run Server", comment: "Network Speed Test: switch that makes this device wait for tests from other devices"), isOn: Binding {
                model.isRunning
            } set: { isOn in
                isEditing = false
                addresses = SpeedTestServerModel.localAddresses
                if isOn { model.start(port: actualPort) } else { model.stop() }
            })
            NumberRow(title: NSLocalizedString("Port", comment: "Wake On Lan form: label of the UDP port field"), value: $port, placeholder: String(IperfSettings.defaultPort), maximum: 65535)
                .focused($isEditing)
                .disabled(model.isRunning)
            ForEach(addresses, id: \.self) { address in
                LabeledContent(NSLocalizedString("IP Address", comment: "Network Speed Test: label of this device's address in the network")) {
                    Text(verbatim: address).textSelection(.enabled)
                }
            }
            if let error = model.error {
                SpeedTestErrorLabel(error: error)
            }
        } footer: {
            if let address = addresses.first {
                Text(String(format: NSLocalizedString("On another device, select “Own Server” in the settings of this tool and enter %1$@, or run “%2$@” on a computer. Keep this page open meanwhile.", comment: "Network Speed Test: explanation for the server. The placeholders are this device's IP address and a command for the Terminal."), address, command(for: address)))
            } else {
                Text(NSLocalizedString("Connect this device to Wi-Fi so that other devices can reach it.", comment: "Network Speed Test: shown for the server when the device has no address in a local network"))
            }
        }
        .onAppear { addresses = SpeedTestServerModel.localAddresses }

        if model.isRunning || !model.entries.isEmpty {
            Section {
                SpeedTestDisplay(measurement: model.measurement)
            } header: {
                if let client = model.client {
                    Text(String(format: NSLocalizedString("Testing with %@", comment: "Network Speed Test: the server is running a test, the placeholder is the IP address of the other device"), client))
                } else if model.isRunning {
                    Text(NSLocalizedString("Waiting for a Test", comment: "Network Speed Test: the server is running and no other device is connected"))
                } else {
                    Text(NSLocalizedString("Last Test", comment: "Network Speed Test: header above the result of the last test"))
                }
            }
        }

        if !model.entries.isEmpty {
            Section(NSLocalizedString("Finished Tests", comment: "Network Speed Test: header of the list of tests the server ran")) {
                ForEach(model.entries) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(verbatim: entry.client)
                            Spacer()
                            Text(entry.date, style: .time).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 16) {
                            ForEach(SpeedTestSeries.allCases, id: \.self) { series in
                                if let transfer = series.transfer(in: entry.result) {
                                    Label(transfer.bitsPerSecond.speedText, systemImage: series.symbol)
                                        .accessibilityLabel(series.title + ", " + transfer.bitsPerSecond.speedText)
                                }
                            }
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func command(for address: String) -> String {
        "iperf3 -c \(address)" + (actualPort == IperfSettings.defaultPort ? "" : " -p \(actualPort)")
    }
}

// MARK: - Shared parts

private enum SpeedTestSeries: CaseIterable {
    case download, upload

    var title: String {
        switch self {
        case .download: NSLocalizedString("Download", comment: "Network Speed Test: data sent from the other device to this one")
        case .upload: NSLocalizedString("Upload", comment: "Network Speed Test: data sent from this device to the other one")
        }
    }

    var symbol: String {
        switch self {
        case .download: "arrow.down.circle.fill"
        case .upload: "arrow.up.circle.fill"
        }
    }

    /// Blue and orange stay distinguishable with every kind of color blindness.
    var color: Color {
        switch self {
        case .download: .blue
        case .upload: .orange
        }
    }

    func transfer(in result: IperfResult) -> IperfTransfer? {
        switch self {
        case .download: result.download
        case .upload: result.upload
        }
    }

    func speed(in measurement: SpeedTestMeasurement) -> Double? {
        switch self {
        case .download: measurement.downloadBitsPerSecond
        case .upload: measurement.uploadBitsPerSecond
        }
    }

    func start(of measurement: SpeedTestMeasurement) -> Date? {
        switch self {
        case .download: measurement.downloadStart
        case .upload: measurement.uploadStart
        }
    }

    func speed(in sample: IperfSample) -> Double? {
        switch self {
        case .download: sample.downloadBitsPerSecond
        case .upload: sample.uploadBitsPerSecond
        }
    }
}

/// One large number with the course of the speed below it.
private struct SpeedTestResult: View {
    let series: SpeedTestSeries
    let measurement: SpeedTestMeasurement
    let duration: Double?
    @ScaledMetric(relativeTo: .largeTitle) private var numberSize = 64

    var body: some View {
        let speed = series.speed(in: measurement)
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: series.symbol)
                    .foregroundStyle(series.color)
                Text(series.title)
            }
            .font(.headline)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(speed?.speedParts.value ?? "–")
                    .font(.system(size: numberSize, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: speed ?? 0))
                    .foregroundStyle(speed == nil ? .tertiary : .primary)
                Text(verbatim: speed?.speedParts.unit ?? "Mbit/s")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            SpeedTestCurve(points: points, start: series.start(of: measurement), duration: duration, color: series.color)
                .frame(maxWidth: 320)
                .frame(height: 56)
        }
        .animation(.snappy(duration: 0.25), value: speed)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(series.title)
        .accessibilityValue(speed?.speedText ?? "–")
    }

    private var points: [CGPoint] {
        measurement.samples.compactMap { sample in series.speed(in: sample).map { CGPoint(x: sample.time, y: $0) } }
    }
}

/// A line that grows evenly with every frame instead of jumping from sample to sample.
private struct SpeedTestCurve: View {
    /// Shows the samples a little later, so that the next one has arrived when the line gets there.
    private static let delay = 0.25
    /// In longer tests, the line always fills the width, otherwise it would hardly move.
    private static let longDuration = 60.0

    /// x is the time, y the speed.
    let points: [CGPoint]
    let start: Date?
    let duration: Double?
    let color: Color
    @State private var isMoving = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: !isMoving)) { timeline in
            Canvas { context, size in
                draw(visiblePoints(at: timeline.date), in: &context, size: size)
            }
        }
        .task(id: points.count) {
            guard !points.isEmpty, !reduceMotion else { return }
            isMoving = true
            // Stops after the last sample. The next one cancels this.
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { isMoving = false }
        }
    }

    /// The samples up to now and the interpolated end of the line.
    private func visiblePoints(at date: Date) -> [CGPoint] {
        guard isMoving, let start, let last = points.last else { return points }
        let time = date.timeIntervalSince(start) - Self.delay
        guard time < last.x else { return points }
        guard let next = points.firstIndex(where: { $0.x > time }), next > 0 else { return [] }
        let (from, to) = (points[next - 1], points[next])
        let progress = (time - from.x) / (to.x - from.x)
        return points[..<next] + [CGPoint(x: time, y: from.y + (to.y - from.y) * progress)]
    }

    private func draw(_ points: [CGPoint], in context: inout GraphicsContext, size: CGSize) {
        guard points.count > 1, let first = points.first, let last = points.last else { return }
        let end = if let duration, duration <= Self.longDuration { max(duration, last.x) } else { last.x }
        let maximum = max(points.map(\.y).max() ?? 0, 1)
        // Room for the dot at the end of the line
        let area = CGRect(origin: .zero, size: size).insetBy(dx: 4, dy: 4)
        let positions = points.map { point in
            CGPoint(x: area.minX + (point.x - first.x) / (end - first.x) * area.width,
                    y: area.maxY - point.y / maximum * area.height)
        }

        var line = Path()
        line.move(to: positions[0])
        for (point, next) in zip(positions.dropFirst(), positions.dropFirst(2)) {
            line.addQuadCurve(to: CGPoint(x: (point.x + next.x) / 2, y: (point.y + next.y) / 2), control: point)
        }
        let tip = positions[positions.count - 1]
        line.addLine(to: tip)

        var fill = line
        fill.addLine(to: CGPoint(x: tip.x, y: area.maxY))
        fill.addLine(to: CGPoint(x: positions[0].x, y: area.maxY))
        context.fill(fill, with: .linearGradient(Gradient(colors: [color.opacity(0.3), color.opacity(0)]), startPoint: CGPoint(x: 0, y: area.minY), endPoint: CGPoint(x: 0, y: area.maxY)))
        context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
        if isMoving {
            context.fill(Path(ellipseIn: CGRect(x: tip.x - 4, y: tip.y - 4, width: 8, height: 8)), with: .color(color))
        }
    }
}

/// The two numbers and the chart with axes.
private struct SpeedTestDisplay: View {
    let measurement: SpeedTestMeasurement
    @State private var selectedTime: Double?

    private struct Point: Identifiable {
        let id: String
        let time: Double
        let series: SpeedTestSeries
        let megabits: Double
    }

    private var points: [Point] {
        SpeedTestSeries.allCases.flatMap { series in
            measurement.samples.enumerated().compactMap { index, sample in
                series.speed(in: sample).map { Point(id: "\(series)\(index)", time: sample.time, series: series, megabits: $0 / 1_000_000) }
            }
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            HStack(alignment: .top) {
                ForEach(SpeedTestSeries.allCases, id: \.self) { series in
                    VStack(spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: series.symbol)
                                .foregroundStyle(series.color)
                                .accessibilityHidden(true)
                            Text(series.title)
                        }
                        .font(.subheadline)
                        Text(series.speed(in: measurement)?.speedText ?? "–")
                            .font(.title2.bold())
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .combine)
                }
            }
            if measurement.samples.count > 1 {
                chart
            }
        }
        .padding(.vertical, 8)
    }

    private var chart: some View {
        let points = points
        let selected = selectedPoints(in: points)
        return Chart {
            ForEach(points) { point in
                LineMark(
                    x: .value(NSLocalizedString("Time", comment: "Ping tool: label of the last response time"), point.time),
                    y: .value(String("Mbit/s"), point.megabits),
                    series: .value(String("Series"), point.series.title)
                )
                .foregroundStyle(point.series.color)
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
            if let time = selected.first?.time {
                RuleMark(x: .value(NSLocalizedString("Time", comment: "Ping tool: label of the last response time"), time))
                    .foregroundStyle(.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        VStack(alignment: .leading) {
                            ForEach(selected) { point in
                                Label((point.megabits * 1_000_000).speedText, systemImage: point.series.symbol)
                            }
                        }
                        .font(.caption)
                        .padding(6)
                        .background(.thickMaterial, in: RoundedRectangle(cornerRadius: 8))
                    }
            }
        }
        .chartXSelection(value: $selectedTime)
        .chartXScale(domain: 0...max(points.map(\.time).max() ?? 1, 1))
        .chartYScale(domain: .automatic(includesZero: true))
        .chartXAxis {
            AxisMarks(preset: .aligned, values: .automatic(desiredCount: 5)) { value in
                AxisGridLine()
                if let time = value.as(Double.self) {
                    AxisValueLabel { Text(verbatim: "\(time.formatted()) s") }
                }
            }
        }
        .chartYAxisLabel("Mbit/s")
        .frame(height: 160)
    }

    private func selectedPoints(in points: [Point]) -> [Point] {
        guard let selectedTime else { return [] }
        return SpeedTestSeries.allCases.compactMap { series in
            points.filter { $0.series == series }.min { abs($0.time - selectedTime) < abs($1.time - selectedTime) }
        }
    }
}

/// What iperf3 prints at the end of a test.
private struct SpeedTestDetails: View {
    let measurement: SpeedTestMeasurement
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section { SpeedTestDisplay(measurement: measurement) }
                if let download = measurement.download {
                    Section(SpeedTestSeries.download.title) { rows(for: download) }
                }
                if let upload = measurement.upload {
                    Section(SpeedTestSeries.upload.title) { rows(for: upload) }
                }
            }
            .navigationTitle(NSLocalizedString("Details", comment: "Title of the sheet with a scanned code's details (Barcode Scanner), and button and title of the sheet with more values of the result (Network Speed Test)"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button(role: .close) { dismiss() }
            }
        }
    }

    @ViewBuilder
    private func rows(for transfer: IperfTransfer) -> some View {
        LabeledContent(NSLocalizedString("Transferred", comment: "Network Speed Test: label of the amount of data in a test"), value: transfer.receivedBytes.formatted(.byteCount(style: .file)))
        if let retransmits = transfer.retransmits {
            LabeledContent(NSLocalizedString("Retransmitted Packets", comment: "Network Speed Test: label of the number of TCP packets that had to be sent again"), value: retransmits.formatted())
        }
        if let jitter = transfer.jitter {
            LabeledContent(NSLocalizedString("Jitter", comment: "Network Speed Test: label of how much the travel time of the packets varies"), value: (jitter * 1000).formatted(.number.precision(.fractionLength(2))) + " ms")
            LabeledContent(NSLocalizedString("Lost Packets", comment: "Network Speed Test: label of the number of packets that didn't arrive"), value: "\(transfer.lostPackets.formatted()) / \(transfer.packets.formatted()) (\(transfer.lossRatio.formatted(.percent.precision(.fractionLength(0...2)))))")
        }
    }
}

private extension View {
    /// The number pad has no return key.
    func numberPadDoneButton() -> some View {
        scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button(NSLocalizedString("Done", comment: "Generic Done button: Wake On Lan keyboard toolbar button that closes the number pad, and the confirm key of the Apple Watch Roman Numbers keypad")) {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
                }
            }
    }
}

/// A number setting. 0 means the default and shows an empty field with the default as placeholder.
private struct NumberRow: View {
    let title: String
    @Binding var value: Int
    let placeholder: String
    var unit: String?
    let maximum: Int

    var body: some View {
        HStack {
            Text(title)
                .layoutPriority(1)
            TextField(placeholder, text: Binding {
                value == 0 ? "" : String(value)
            } set: { text in
                value = min(Int(text.filter { "0123456789".contains($0) }.prefix(9)) ?? 0, maximum)
            })
            .keyboardType(.numberPad)
            .multilineTextAlignment(.trailing)
            .accessibilityLabel(title)
            if let unit {
                Text(verbatim: unit).foregroundStyle(.secondary)
            }
        }
    }
}

private struct SpeedTestErrorLabel: View {
    let error: IperfError

    var body: some View {
        Label(error.message, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.secondary)
    }
}

private extension Int {
    func orDefault(_ value: Int) -> Int { self == 0 ? value : self }
}

private extension Double {
    /// Bits per second with a fitting unit.
    var speedText: String { speedParts.value + " " + speedParts.unit }

    var speedParts: (value: String, unit: String) {
        let (value, unit) = self < 1_000_000_000 ? (self / 1_000_000, "Mbit/s") : (self / 1_000_000_000, "Gbit/s")
        let digits = value < 10 ? 2 : value < 100 ? 1 : 0
        return (value.formatted(.number.precision(.fractionLength(digits))), unit)
    }
}

private extension IperfError {
    var message: String {
        switch self {
        case .hostNotFound:
            NSLocalizedString("Couldn't find this host. Check the address and your internet connection.", comment: "Ping tool: error shown when the host name couldn't be resolved")
        case .connectionFailed:
            NSLocalizedString("Couldn't connect to the server. Check that it's running and that Toolbox can access your local network in Settings.", comment: "Network Speed Test: error when the server didn't answer")
        case .listenFailed(EADDRINUSE):
            NSLocalizedString("Another app is already using this port. Choose a different one.", comment: "Network Speed Test: error when the server can't start")
        case .listenFailed:
            NSLocalizedString("Couldn't start the server. Try a port above 1023.", comment: "Network Speed Test: error when the server can't start")
        case .busy:
            NSLocalizedString("The server is busy with another test. Try again in a moment.", comment: "Network Speed Test: error when the server already runs a test with another device")
        case .refused:
            NSLocalizedString("The server doesn't allow a test with these options.", comment: "Network Speed Test: error when the server refuses the test")
        case .timedOut:
            NSLocalizedString("The other device stopped responding.", comment: "Network Speed Test: error when no more data arrives")
        case .noPublicServer:
            NSLocalizedString("Couldn't reach the test server. Check your internet connection.", comment: "Network Speed Test: error when the public servers can't be reached")
        case .cancelled, .connectionClosed, .terminated, .unexpectedMessage:
            NSLocalizedString("The other device ended the test early.", comment: "Network Speed Test: error when the connection was closed during a test")
        }
    }
}

#Preview {
    NavigationStack {
        NetworkSpeedTest()
    }
}
