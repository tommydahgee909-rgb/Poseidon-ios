import SwiftUI
import CoreBluetooth
import UIKit

@main
struct PoseidonApp: App {
    @StateObject private var bluetoothManager = PoseidonBluetoothManager()
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(bluetoothManager)
                .preferredColorScheme(.dark)
        }
    }
}

enum PoseidonTab: String {
    case live = "LIVE"
    case history = "HISTORY"
}

enum DeviceFilter: String, CaseIterable {
    case all = "All"
    case named = "Named Only"
    case close = "Close (<8m)"
}

enum DeviceSort: String, CaseIterable {
    case strongest = "Strongest"
    case recent = "Recent"
    case name = "Name"
}

enum ManufacturerLookup {
    static let companies: [UInt16: String] = [
        0x0002: "Intel",
        0x0006: "Microsoft",
        0x000D: "Texas Instruments",
        0x000F: "Broadcom",
        0x001D: "Qualcomm",
        0x004C: "Apple",
        0x0057: "Harman/JBL",
        0x0059: "Nordic Semiconductor",
        0x005D: "Realtek",
        0x0075: "Samsung",
        0x0087: "Garmin",
        0x009E: "Bose",
        0x00C4: "LG Electronics",
        0x00E0: "Google",
        0x012D: "Sony",
        0x0171: "Amazon",
        0x01AB: "Meta",
        0x01B5: "Fitbit",
        0x01DA: "Logitech",
        0x02E5: "Espressif",
        0x038F: "Xiaomi",
        0x0351: "Anker"
    ]

    static func parse(_ data: Data) -> (companyID: UInt16?, companyIDHex: String?, name: String?, hex: String) {
        let hexString = data.map { String(format: "%02X", $0) }.joined(separator: " ")
        guard data.count >= 2 else { return (nil, nil, nil, hexString) }
        let bytes = Array(data)
        let id = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        return (id, String(format: "0x%04X", id), companies[id], hexString)
    }
}

struct DiscoveredDevice: Identifiable, Codable, Equatable {
    let id: UUID
    let name: String
    let localName: String?
    let rssi: Int
    let txPowerLevel: Int?
    let isConnectable: Bool?
    let serviceUUIDs: [String]
    let manufacturerCompanyID: String?
    let manufacturerName: String?
    let manufacturerDataHex: String?
    let firstSeen: Date
    let lastSeen: Date

    var shortID: String { String(id.uuidString.prefix(8)) }
    var isNamed: Bool { name != "Unknown Vessel" && !name.isEmpty }

    var estimatedMeters: Double {
        let tx = Double(txPowerLevel ?? -59)
        let raw = pow(10.0, (tx - Double(rssi)) / 22.0)
        return min(max(raw, 0.5), 25.0)
    }

    var stableAngleRadians: Double {
        var hash: UInt64 = 5381
        for b in id.uuidString.utf8 { hash = ((hash << 5) &+ hash) &+ UInt64(b) }
        return Double(hash % 360) * .pi / 180.0
    }
}

struct HistoryRecord: Identifiable, Codable {
    let id: UUID
    let deviceID: UUID
    let name: String
    let localName: String?
    let rssi: Int
    let txPowerLevel: Int?
    let isConnectable: Bool?
    let serviceUUIDs: [String]?
    let manufacturerCompanyID: String?
    let manufacturerName: String?
    let manufacturerDataHex: String?
    let estimatedMeters: Double
    let firstSeen: Date?
    let timestamp: Date

    var shortID: String { String(deviceID.uuidString.prefix(8)) }
}

final class PoseidonBluetoothManager: NSObject, ObservableObject, CBCentralManagerDelegate {
    @Published var devices: [DiscoveredDevice] = []
    @Published var history: [HistoryRecord] = []
    @Published var isScanning = false
    @Published var bluetoothState: CBManagerState = .unknown

    private var centralManager: CBCentralManager!
    private let historyKey = "poseidon_ble_history_v1"
    private let maxHistory = 500
    private var lastLogged: [UUID: Date] = [:]

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: historyKey),
           let decoded = try? JSONDecoder().decode([HistoryRecord].self, from: data) {
            history = decoded
        }
        centralManager = CBCentralManager(delegate: self, queue: nil)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bluetoothState = central.state
        if central.state != .poweredOn { isScanning = false }
    }

    func toggleScan() { isScanning ? stopScanning() : startScanning() }

    func startScanning() {
        guard centralManager.state == .poweredOn else { return }
        devices.removeAll()
        isScanning = true
        centralManager.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func stopScanning() {
        centralManager.stopScan()
        isScanning = false
    }

    func clearHistory() {
        history.removeAll()
        lastLogged.removeAll()
        UserDefaults.standard.removeObject(forKey: historyKey)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let rssiVal = RSSI.intValue
        guard rssiVal < 0 && rssiVal > -127 else { return }
        let now = Date()
        let existing = devices.first(where: { $0.id == peripheral.identifier })

        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let resolvedName = peripheral.name ?? localName ?? existing?.name ?? "Unknown Vessel"
        let txPower = (advertisementData[CBAdvertisementDataTxPowerLevelKey] as? NSNumber)?.intValue ?? existing?.txPowerLevel
        let connectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue ?? existing?.isConnectable

        let advUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.map { $0.uuidString } ?? []
        let mergedUUIDs = advUUIDs.isEmpty ? (existing?.serviceUUIDs ?? []) : Array(Set(advUUIDs + (existing?.serviceUUIDs ?? []))).sorted()

        var mfgID = existing?.manufacturerCompanyID
        var mfgName = existing?.manufacturerName
        var mfgHex = existing?.manufacturerDataHex
        if let mfgData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data {
            let parsed = ManufacturerLookup.parse(mfgData)
            mfgID = parsed.companyIDHex
            mfgName = parsed.name
            mfgHex = parsed.hex
        }

        let entry = DiscoveredDevice(
            id: peripheral.identifier,
            name: resolvedName,
            localName: localName ?? existing?.localName,
            rssi: rssiVal,
            txPowerLevel: txPower,
            isConnectable: connectable,
            serviceUUIDs: mergedUUIDs,
            manufacturerCompanyID: mfgID,
            manufacturerName: mfgName,
            manufacturerDataHex: mfgHex,
            firstSeen: existing?.firstSeen ?? now,
            lastSeen: now
        )

        if let idx = devices.firstIndex(where: { $0.id == entry.id }) {
            devices[idx] = entry
        } else {
            devices.append(entry)
        }

        if lastLogged[entry.id] == nil || now.timeIntervalSince(lastLogged[entry.id]!) >= 10.0 {
            lastLogged[entry.id] = now
            let record = HistoryRecord(
                id: UUID(),
                deviceID: entry.id,
                name: entry.name,
                localName: entry.localName,
                rssi: entry.rssi,
                txPowerLevel: entry.txPowerLevel,
                isConnectable: entry.isConnectable,
                serviceUUIDs: entry.serviceUUIDs,
                manufacturerCompanyID: entry.manufacturerCompanyID,
                manufacturerName: entry.manufacturerName,
                manufacturerDataHex: entry.manufacturerDataHex,
                estimatedMeters: entry.estimatedMeters,
                firstSeen: entry.firstSeen,
                timestamp: now
            )
            history.insert(record, at: 0)
            if history.count > maxHistory { history = Array(history.prefix(maxHistory)) }
            if let encoded = try? JSONEncoder().encode(history) {
                UserDefaults.standard.set(encoded, forKey: historyKey)
            }
        }
    }

    var statusLineText: String {
        switch bluetoothState {
        case .poweredOff: return "Bluetooth is off"
        case .unauthorized: return "Bluetooth permission denied"
        case .unsupported: return "BLE unsupported on device"
        default: break
        }
        let word = devices.count == 1 ? "vessel" : "vessels"
        if isScanning {
            return devices.isEmpty ? "scanning - listening for vessels" : "scanning - \(devices.count) \(word) detected"
        }
        return devices.isEmpty ? "ready - tap SCAN NOW" : "stopped - \(devices.count) \(word) logged"
    }

    private func csvEscape(_ value: String) -> String {
        "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    func makeExportFile(asJSON: Bool, tab: PoseidonTab) -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("poseidon_ble_\(tab.rawValue.lowercased()).\(asJSON ? "json" : "csv")")
        do {
            if asJSON {
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                enc.dateEncodingStrategy = .iso8601
                let data = tab == .live ? try enc.encode(devices) : try enc.encode(history)
                try data.write(to: url, options: .atomic)
            } else {
                let fmt = ISO8601DateFormatter()
                var rows = ["first_seen,last_seen,id,name,local_name,manufacturer,company_id,manufacturer_hex,service_uuids,tx_power_dbm,is_connectable,rssi_dbm,estimated_meters"]
                if tab == .live {
                    for d in devices {
                        rows.append([
                            fmt.string(from: d.firstSeen), fmt.string(from: d.lastSeen), d.id.uuidString,
                            csvEscape(d.name), csvEscape(d.localName ?? ""), csvEscape(d.manufacturerName ?? ""),
                            d.manufacturerCompanyID ?? "", csvEscape(d.manufacturerDataHex ?? ""),
                            csvEscape(d.serviceUUIDs.joined(separator: ";")),
                            d.txPowerLevel.map(String.init) ?? "",
                            d.isConnectable.map { $0 ? "true" : "false" } ?? "",
                            String(d.rssi), String(format: "%.1f", d.estimatedMeters)
                        ].joined(separator: ","))
                    }
                } else {
                    for h in history {
                        rows.append([
                            fmt.string(from: h.firstSeen ?? h.timestamp), fmt.string(from: h.timestamp), h.deviceID.uuidString,
                            csvEscape(h.name), csvEscape(h.localName ?? ""), csvEscape(h.manufacturerName ?? ""),
                            h.manufacturerCompanyID ?? "", csvEscape(h.manufacturerDataHex ?? ""),
                            csvEscape((h.serviceUUIDs ?? []).joined(separator: ";")),
                            h.txPowerLevel.map(String.init) ?? "",
                            h.isConnectable.map { $0 ? "true" : "false" } ?? "",
                            String(h.rssi), String(format: "%.1f", h.estimatedMeters)
                        ].joined(separator: ","))
                    }
                }
                try rows.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
            }
            return url
        } catch { return nil }
    }
}

private enum OceanTheme {
    static let bgTop = Color(red: 0.02, green: 0.21, blue: 0.38)
    static let bgMid = Color(red: 0.02, green: 0.14, blue: 0.30)
    static let bgBottom = Color(red: 0.02, green: 0.07, blue: 0.22)
    static let barDark = Color(red: 0.02, green: 0.16, blue: 0.31)
    static let pillActive = Color(red: 0.02, green: 0.13, blue: 0.25)
    static let cyanBright = Color(red: 0.00, green: 0.90, blue: 0.98)
    static let aquaGlow = Color(red: 0.00, green: 0.96, blue: 0.74)
    static let tealText = Color(red: 0.04, green: 0.94, blue: 0.78)
    static let subtleText = Color(red: 0.74, green: 0.85, blue: 0.94)
    static let yellowNorth = Color(red: 1.00, green: 0.85, blue: 0.22)
    static let stopCoral = Color(red: 0.98, green: 0.36, blue: 0.36)
    static let batteryGreen = Color(red: 0.35, green: 0.92, blue: 0.42)
}

struct ContentView: View {
    @EnvironmentObject var ble: PoseidonBluetoothManager
    @State private var selectedTab: PoseidonTab = .live
    @State private var isIndividualMode = false
    @State private var searchText = ""
    @State private var selectedFilter: DeviceFilter = .all
    @State private var selectedSort: DeviceSort = .strongest
    @State private var inspectedDevice: DiscoveredDevice?
    @State private var showExportDialog = false
    @State private var exportURL: URL?
    @State private var showShareSheet = false
    @State private var showPermissionAlert = false

    private var filteredDevices: [DiscoveredDevice] {
        var list = ble.devices
        switch selectedFilter {
        case .all: break
        case .named: list = list.filter { $0.isNamed }
        case .close: list = list.filter { $0.estimatedMeters < 8.0 }
        }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            list = list.filter { d in
                d.name.lowercased().contains(q)
                || (d.localName?.lowercased().contains(q) ?? false)
                || (d.manufacturerName?.lowercased().contains(q) ?? false)
                || d.id.uuidString.lowercased().contains(q)
                || d.serviceUUIDs.contains(where: { $0.lowercased().contains(q) })
            }
        }
        switch selectedSort {
        case .strongest: list.sort { $0.rssi > $1.rssi }
        case .recent: list.sort { $0.lastSeen > $1.lastSeen }
        case .name: list.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        return list
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: [OceanTheme.bgTop, OceanTheme.bgMid, OceanTheme.bgBottom], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            VStack(spacing: 8) {
                WaveBannerView().frame(height: 62)
                topHeaderBar
                tabSwitcher
                modeToggleStrip
                scanButton
                statusLine
                if selectedTab == .live { liveContent } else { historyContent }
                Spacer(minLength: 2)
                backgroundPermissionBar
            }
            .padding(.bottom, 8)
        }
        .ignoresSafeArea(edges: .top)
        .sheet(item: $inspectedDevice) { device in DeviceDetailSheet(device: device) }
        .confirmationDialog("Export BLE Sightings", isPresented: $showExportDialog, titleVisibility: .visible) {
            Button("Export CSV") {
                if let url = ble.makeExportFile(asJSON: false, tab: selectedTab) { exportURL = url; showShareSheet = true }
            }
            Button("Export JSON") {
                if let url = ble.makeExportFile(asJSON: true, tab: selectedTab) { exportURL = url; showShareSheet = true }
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $showShareSheet) {
            if let url = exportURL { ShareSheet(items: [url]) }
        }
        .alert("Background Scan Settings", isPresented: $showPermissionAlert) {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Enable Bluetooth and Background App Refresh in iOS Settings so Poseidon can scan in the background.")
        }
    }

    private var topHeaderBar: some View {
        HStack {
            HStack(spacing: 10) {
                AnchorShape().stroke(Color(red: 0.45, green: 0.85, blue: 1.0), style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                    .frame(width: 24, height: 24)
                Text("POSEIDON").font(.system(size: 21, weight: .heavy, design: .rounded)).tracking(1.0).foregroundColor(.white)
            }
            Spacer()
            Button { showExportDialog = true } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up").font(.system(size: 13, weight: .bold))
                    Text("EXPORT").font(.system(size: 14, weight: .bold, design: .rounded)).tracking(0.5)
                }
                .foregroundColor(OceanTheme.tealText)
                .padding(.vertical, 6).padding(.horizontal, 10)
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 9)
        .background(OceanTheme.barDark.opacity(0.88))
    }

    private var tabSwitcher: some View {
        HStack(spacing: 0) { tabButton(.live); tabButton(.history) }
            .padding(4).background(OceanTheme.barDark.opacity(0.75)).cornerRadius(6).padding(.horizontal, 16)
    }

    private func tabButton(_ tab: PoseidonTab) -> some View {
        let active = selectedTab == tab
        return Button {
            withAnimation(.easeInOut(duration: 0.18)) { selectedTab = tab }
        } label: {
            HStack(spacing: 7) {
                if tab == .live {
                    AnchorShape().stroke(active ? OceanTheme.aquaGlow : OceanTheme.subtleText, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                        .frame(width: 15, height: 15)
                } else {
                    Image(systemName: "doc.text.fill").font(.system(size: 14)).foregroundColor(OceanTheme.yellowNorth)
                }
                Text(tab.rawValue).font(.system(size: 14, weight: .bold, design: .rounded)).tracking(0.6)
                    .foregroundColor(active ? OceanTheme.tealText : OceanTheme.subtleText)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 10)
            .background(active ? OceanTheme.pillActive : Color.clear).cornerRadius(4)
        }
    }

    private var modeToggleStrip: some View {
        HStack(spacing: 12) {
            Text("INDIVIDUAL").font(.system(size: 13, weight: .bold, design: .rounded)).tracking(0.6).foregroundColor(OceanTheme.subtleText)
            Toggle("", isOn: $isIndividualMode).labelsHidden().tint(OceanTheme.cyanBright).scaleEffect(0.85)
            Image(systemName: "water.waves").font(.system(size: 17, weight: .semibold)).foregroundColor(OceanTheme.cyanBright)
            Spacer()
            Text(isIndividualMode ? "Per device" : "Grouped").font(.system(size: 11, weight: .medium)).foregroundColor(OceanTheme.subtleText.opacity(0.75))
        }
        .padding(.horizontal, 16).padding(.vertical, 7)
        .background(OceanTheme.barDark.opacity(0.62)).padding(.horizontal, 16)
    }

    private var scanButton: some View {
        Button { ble.toggleScan() } label: {
            Text(ble.isScanning ? "~~~  STOP SCAN  ~~~" : "~~~  SCAN NOW  ~~~")
                .font(.system(size: 18, weight: .heavy, design: .rounded)).tracking(0.8).foregroundColor(.white)
                .frame(maxWidth: .infinity).padding(.vertical, 14)
                .background(LinearGradient(
                    colors: ble.isScanning ? [OceanTheme.stopCoral, Color(red: 0.85, green: 0.22, blue: 0.32)] : [OceanTheme.cyanBright, OceanTheme.aquaGlow],
                    startPoint: .leading, endPoint: .trailing))
                .cornerRadius(4)
                .shadow(color: (ble.isScanning ? OceanTheme.stopCoral : OceanTheme.aquaGlow).opacity(0.45), radius: 12, x: 0, y: 2)
        }
        .padding(.horizontal, 16)
    }

    private var statusLine: some View {
        HStack(spacing: 8) {
            AnchorShape().stroke(Color(red: 0.45, green: 0.85, blue: 1.0), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)).frame(width: 14, height: 14)
            Text(ble.statusLineText).font(.system(size: 14, weight: .medium, design: .rounded)).foregroundColor(OceanTheme.subtleText)
            AnchorShape().stroke(Color(red: 0.45, green: 0.85, blue: 1.0), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)).frame(width: 14, height: 14)
        }
    }

    private var filterControlsBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundColor(OceanTheme.tealText)
                TextField("Search name, maker, or UUID", text: $searchText)
                    .font(.system(size: 12, design: .rounded)).foregroundColor(.white)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 13)).foregroundColor(OceanTheme.subtleText.opacity(0.7))
                    }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6).background(OceanTheme.pillActive).cornerRadius(6)

            HStack(spacing: 6) {
                ForEach(DeviceFilter.allCases, id: \.self) { f in
                    let active = selectedFilter == f
                    Button { selectedFilter = f } label: {
                        Text(f.rawValue).font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundColor(active ? OceanTheme.bgBottom : OceanTheme.subtleText)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(active ? OceanTheme.aquaGlow : OceanTheme.barDark.opacity(0.85)).cornerRadius(10)
                    }
                }
                Spacer()
                Menu {
                    ForEach(DeviceSort.allCases, id: \.self) { s in
                        Button { selectedSort = s } label: {
                            HStack { Text(s.rawValue); if selectedSort == s { Image(systemName: "checkmark") } }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.up.arrow.down").font(.system(size: 10, weight: .bold))
                        Text(selectedSort.rawValue).font(.system(size: 10, weight: .bold, design: .rounded))
                    }
                    .foregroundColor(OceanTheme.tealText).padding(.horizontal, 8).padding(.vertical, 4)
                    .background(OceanTheme.pillActive).cornerRadius(10)
                }
            }
        }
        .padding(.horizontal, 16)
    }

    private var liveContent: some View {
        let shown = filteredDevices
        return VStack(spacing: 6) {
            SonarRadarView(devices: shown, isScanning: ble.isScanning)
                .frame(width: ble.devices.isEmpty ? 248 : 210, height: ble.devices.isEmpty ? 248 : 210)
            if !ble.devices.isEmpty {
                filterControlsBar
                ScrollView {
                    LazyVStack(spacing: 6) {
                        if shown.isEmpty {
                            Text("No matching devices").font(.system(size: 12, design: .rounded)).foregroundColor(OceanTheme.subtleText.opacity(0.75)).padding(.vertical, 12)
                        } else if isIndividualMode {
                            ForEach(shown) { d in
                                Button { inspectedDevice = d } label: { DeviceRowCard(device: d) }.buttonStyle(.plain)
                            }
                        } else {
                            let groups: [(String, [DiscoveredDevice])] = [
                                ("CLOSE (<= 2m)", shown.filter { $0.estimatedMeters <= 2.0 }),
                                ("NEAR (2–8m)", shown.filter { $0.estimatedMeters > 2.0 && $0.estimatedMeters <= 8.0 }),
                                ("FAR (8–25m)", shown.filter { $0.estimatedMeters > 8.0 })
                            ].filter { !$0.1.isEmpty }
                            ForEach(groups, id: \.0) { title, items in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(title).font(.system(size: 11, weight: .bold, design: .rounded)).foregroundColor(OceanTheme.tealText)
                                        Spacer()
                                        Text("\(items.count)").font(.system(size: 11, weight: .bold)).foregroundColor(OceanTheme.subtleText)
                                    }.padding(.horizontal, 4)
                                    ForEach(items) { d in
                                        Button { inspectedDevice = d } label: { DeviceRowCard(device: d) }.buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16).padding(.bottom, 4)
                }
                .frame(maxHeight: .infinity)
            }
        }
    }

    private var historyContent: some View {
        VStack(spacing: 8) {
            HStack {
                Text("\(ble.history.count) saved sightings").font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundColor(OceanTheme.subtleText)
                Spacer()
                if !ble.history.isEmpty {
                    Button { ble.clearHistory() } label: { Text("Clear").font(.system(size: 12, weight: .bold, design: .rounded)).foregroundColor(OceanTheme.stopCoral) }
                }
            }.padding(.horizontal, 18)
            if ble.history.isEmpty {
                Spacer()
                Image(systemName: "clock.arrow.circlepath").font(.system(size: 28)).foregroundColor(OceanTheme.subtleText.opacity(0.45))
                Text("No history yet — tap SCAN NOW").font(.system(size: 14, weight: .medium, design: .rounded)).foregroundColor(OceanTheme.subtleText.opacity(0.75))
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) { ForEach(ble.history) { HistoryRowCard(record: $0) } }.padding(.horizontal, 16)
                }
            }
        }.frame(maxHeight: .infinity)
    }

    private var backgroundPermissionBar: some View {
        Button { showPermissionAlert = true } label: {
            HStack(spacing: 8) {
                Image(systemName: "battery.100.bolt").font(.system(size: 14, weight: .bold)).foregroundColor(OceanTheme.batteryGreen)
                Text("ALLOW BACKGROUND SCAN (BATTERY)").font(.system(size: 12, weight: .bold, design: .rounded)).tracking(0.4).foregroundColor(OceanTheme.subtleText)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 11).background(OceanTheme.barDark.opacity(0.85)).cornerRadius(4)
        }.padding(.horizontal, 16)
    }
}

struct DeviceDetailSheet: View {
    let device: DiscoveredDevice
    @Environment(\.dismiss) private var dismiss
    @State private var copiedLabel: String?
    private static let timeFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f }()

    var body: some View {
        ZStack {
            LinearGradient(colors: [OceanTheme.bgTop, OceanTheme.bgBottom], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            VStack(spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name).font(.system(size: 19, weight: .heavy, design: .rounded)).foregroundColor(.white)
                        Text(device.manufacturerName ?? (device.manufacturerCompanyID != nil ? "Company \(device.manufacturerCompanyID!)" : "Unknown manufacturer"))
                            .font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundColor(OceanTheme.tealText)
                    }
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 24)).foregroundColor(OceanTheme.subtleText.opacity(0.8))
                    }
                }
                if let msg = copiedLabel {
                    Text("Copied \(msg)").font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundColor(OceanTheme.bgBottom).padding(.horizontal, 12).padding(.vertical, 4)
                        .background(OceanTheme.aquaGlow).cornerRadius(12)
                }
                ScrollView {
                    VStack(spacing: 8) {
                        detailRow("RSSI", "\(device.rssi) dBm")
                        detailRow("Est. Distance", String(format: "~%.1f m", device.estimatedMeters))
                        detailRow("TX Power", device.txPowerLevel.map { "\($0) dBm" } ?? "Not advertised")
                        detailRow("Local Name", device.localName ?? "Not advertised")
                        detailRow("Connectable", device.isConnectable.map { $0 ? "Yes" : "No" } ?? "Unknown")
                        detailRow("First Seen", Self.timeFmt.string(from: device.firstSeen))
                        detailRow("Last Seen", Self.timeFmt.string(from: device.lastSeen))
                        copyableBlock("Peripheral UUID", value: device.id.uuidString)
                        if let mfgHex = device.manufacturerDataHex {
                            copyableBlock(device.manufacturerCompanyID.map { "Manufacturer Data (\($0))" } ?? "Manufacturer Data", value: mfgHex)
                        } else { detailRow("Manufacturer Data", "None advertised") }
                        if !device.serviceUUIDs.isEmpty {
                            copyableBlock("Service UUIDs (\(device.serviceUUIDs.count))", value: device.serviceUUIDs.joined(separator: "\n"))
                        } else { detailRow("Service UUIDs", "None advertised") }
                    }
                }
            }.padding(18)
        }
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundColor(OceanTheme.subtleText)
            Spacer()
            Text(value).font(.system(size: 12, weight: .bold, design: .monospaced)).foregroundColor(.white).multilineTextAlignment(.trailing)
        }.padding(.horizontal, 12).padding(.vertical, 9).background(OceanTheme.barDark.opacity(0.82)).cornerRadius(6)
    }

    private func copyableBlock(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundColor(OceanTheme.subtleText)
                Spacer()
                Button {
                    UIPasteboard.general.string = value
                    copiedLabel = title
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if copiedLabel == title { copiedLabel = nil } }
                } label: {
                    HStack(spacing: 4) { Image(systemName: "doc.on.doc").font(.system(size: 10)); Text("Copy").font(.system(size: 10, weight: .bold, design: .rounded)) }
                        .foregroundColor(OceanTheme.tealText)
                }
            }
            Text(value).font(.system(size: 11, design: .monospaced)).foregroundColor(.white.opacity(0.95)).textSelection(.enabled)
        }.padding(12).background(OceanTheme.barDark.opacity(0.82)).cornerRadius(6)
    }
}

struct AnchorShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        var p = Path()
        p.addEllipse(in: CGRect(x: w * 0.36, y: h * 0.05, width: w * 0.28, height: h * 0.22))
        p.move(to: CGPoint(x: w * 0.5, y: h * 0.27)); p.addLine(to: CGPoint(x: w * 0.5, y: h * 0.90))
        p.move(to: CGPoint(x: w * 0.26, y: h * 0.39)); p.addLine(to: CGPoint(x: w * 0.74, y: h * 0.39))
        p.move(to: CGPoint(x: w * 0.14, y: h * 0.62)); p.addQuadCurve(to: CGPoint(x: w * 0.86, y: h * 0.62), control: CGPoint(x: w * 0.5, y: h * 1.05))
        return p
    }
}

struct WaveShape: Shape {
    var amplitude: CGFloat; var frequency: CGFloat; var phase: CGFloat; var baseline: CGFloat
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 0, y: 0)); path.addLine(to: CGPoint(x: rect.width, y: 0))
        for i in stride(from: 60, through: 0, by: -1) {
            let x = rect.width * CGFloat(i) / 60.0
            let y = baseline + sin((x / rect.width) * .pi * 2 * frequency + phase) * amplitude
            path.addLine(to: CGPoint(x: x, y: min(max(y, 0), rect.height)))
        }
        path.closeSubpath(); return path
    }
}

struct WaveBannerView: View {
    var body: some View {
        GeometryReader { geo in
            let h = geo.size.height
            ZStack {
                LinearGradient(colors: [Color(red: 0.00, green: 0.68, blue: 0.96), Color(red: 0.00, green: 0.85, blue: 0.95)], startPoint: .top, endPoint: .bottom)
                WaveShape(amplitude: 11, frequency: 1.5, phase: 0.4, baseline: h * 0.45).fill(Color(red: 0.00, green: 0.94, blue: 0.82).opacity(0.65))
                WaveShape(amplitude: 9, frequency: 2.0, phase: 1.8, baseline: h * 0.62).fill(Color(red: 0.00, green: 0.78, blue: 0.98).opacity(0.70))
                WaveShape(amplitude: 8, frequency: 1.2, phase: 3.1, baseline: h * 0.80).fill(Color(red: 0.00, green: 0.62, blue: 0.88).opacity(0.55))
            }
        }
    }
}

struct SonarRadarView: View {
    let devices: [DiscoveredDevice]; let isScanning: Bool; @State private var pulse = false
    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            let c = CGPoint(x: size / 2, y: size / 2)
            let outerR = size * 0.39; let midR = outerR * 0.66; let innerR = outerR * 0.33
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: c.x - outerR - 10, y: c.y)); p.addLine(to: CGPoint(x: c.x + outerR + 10, y: c.y))
                    p.move(to: CGPoint(x: c.x, y: c.y - outerR - 10)); p.addLine(to: CGPoint(x: c.x, y: c.y + outerR + 10))
                }.stroke(Color.white.opacity(0.32), lineWidth: 1)
                Circle().stroke(Color.white.opacity(0.55), lineWidth: 1.2).frame(width: outerR * 2, height: outerR * 2)
                Circle().stroke(Color.white.opacity(0.42), lineWidth: 1.0).frame(width: midR * 2, height: midR * 2)
                Circle().stroke(Color.white.opacity(0.38), lineWidth: 1.0).frame(width: innerR * 2, height: innerR * 2)
                if isScanning {
                    Circle().stroke(OceanTheme.aquaGlow.opacity(pulse ? 0.0 : 0.65), lineWidth: 2)
                        .frame(width: pulse ? outerR * 2 : 12, height: pulse ? outerR * 2 : 12)
                        .animation(.easeOut(duration: 1.8).repeatForever(autoreverses: false), value: pulse)
                }
                Text("25m").font(.system(size: 11, weight: .semibold, design: .rounded)).foregroundColor(.white.opacity(0.92)).position(x: c.x, y: c.y - outerR - 10)
                Text("8m").font(.system(size: 11, weight: .semibold, design: .rounded)).foregroundColor(.white.opacity(0.90)).position(x: c.x, y: c.y - midR - 9)
                Text("2m").font(.system(size: 11, weight: .semibold, design: .rounded)).foregroundColor(.white.opacity(0.90)).position(x: c.x, y: c.y - innerR - 9)
                Text("N").font(.system(size: 12, weight: .heavy, design: .rounded)).foregroundColor(OceanTheme.yellowNorth).position(x: c.x, y: c.y - outerR - 23)
                Text("S").font(.system(size: 11, weight: .bold, design: .rounded)).foregroundColor(OceanTheme.subtleText).position(x: c.x, y: c.y + outerR + 16)
                Text("W").font(.system(size: 11, weight: .bold, design: .rounded)).foregroundColor(OceanTheme.subtleText).position(x: c.x - outerR - 16, y: c.y)
                Text("E").font(.system(size: 11, weight: .bold, design: .rounded)).foregroundColor(OceanTheme.subtleText).position(x: c.x + outerR + 16, y: c.y)
                Circle().fill(OceanTheme.aquaGlow).frame(width: 9, height: 9).shadow(color: OceanTheme.aquaGlow.opacity(0.8), radius: 5).position(c)
                if devices.isEmpty {
                    Text("no vessels").font(.system(size: 12, weight: .medium, design: .rounded)).foregroundColor(.white.opacity(0.88)).position(x: c.x, y: c.y + 1)
                } else {
                    ForEach(devices) { d in
                        let r = mappedRadius(for: d.estimatedMeters, innerR: innerR, midR: midR, outerR: outerR)
                        Circle().fill(OceanTheme.cyanBright).frame(width: 8, height: 8).shadow(color: OceanTheme.aquaGlow, radius: 5)
                            .position(x: c.x + r * CGFloat(cos(d.stableAngleRadians)), y: c.y + r * CGFloat(sin(d.stableAngleRadians)))
                    }
                }
            }.onAppear { pulse = true }
        }
    }
    private func mappedRadius(for meters: Double, innerR: CGFloat, midR: CGFloat, outerR: CGFloat) -> CGFloat {
        if meters <= 2.0 { return CGFloat(meters / 2.0) * innerR }
        if meters <= 8.0 { return innerR + CGFloat((meters - 2.0) / 6.0) * (midR - innerR) }
        return midR + CGFloat((min(meters, 25.0) - 8.0) / 17.0) * (outerR - midR)
    }
}

struct DeviceRowCard: View {
    let device: DiscoveredDevice
    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(OceanTheme.aquaGlow).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name).font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundColor(.white).lineLimit(1)
                Text(device.manufacturerName ?? device.shortID).font(.system(size: 10, design: .monospaced))
                    .foregroundColor(device.manufacturerName != nil ? OceanTheme.cyanBright.opacity(0.9) : OceanTheme.subtleText.opacity(0.7)).lineLimit(1)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(device.rssi) dBm").font(.system(size: 12, weight: .bold, design: .monospaced)).foregroundColor(OceanTheme.tealText)
                Text(String(format: "~%.1fm", device.estimatedMeters)).font(.system(size: 10, design: .rounded)).foregroundColor(OceanTheme.subtleText.opacity(0.85))
            }
            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundColor(OceanTheme.subtleText.opacity(0.45))
        }.padding(.horizontal, 12).padding(.vertical, 8).background(OceanTheme.barDark.opacity(0.78)).cornerRadius(6)
    }
}

struct HistoryRowCard: View {
    let record: HistoryRecord
    private static let fmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "MMM d, HH:mm:ss"; return f }()
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "clock").font(.system(size: 12)).foregroundColor(OceanTheme.cyanBright)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.name).font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundColor(.white).lineLimit(1)
                Text([record.manufacturerName ?? record.shortID, Self.fmt.string(from: record.timestamp)].joined(separator: " • "))
                    .font(.system(size: 10, design: .monospaced)).foregroundColor(OceanTheme.subtleText.opacity(0.72)).lineLimit(1)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(record.rssi) dBm").font(.system(size: 12, weight: .bold, design: .monospaced)).foregroundColor(OceanTheme.tealText)
                Text(String(format: "~%.1fm", record.estimatedMeters)).font(.system(size: 10, design: .rounded)).foregroundColor(OceanTheme.subtleText.opacity(0.85))
            }
        }.padding(.horizontal, 12).padding(.vertical, 8).background(OceanTheme.barDark.opacity(0.78)).cornerRadius(6)
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: items, applicationActivities: nil) }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
