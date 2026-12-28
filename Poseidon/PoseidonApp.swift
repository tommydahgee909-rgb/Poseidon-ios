import SwiftUI
import CoreBluetooth
import CoreLocation

@main
struct PoseidonApp: App {
    @StateObject private var bluetoothManager = PoseidonBluetoothManager()
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(bluetoothManager)
        }
    }
}

struct DiscoveredDevice: Identifiable {
    let id: UUID
    let name: String
    let rssi: Int
    let lastSeen: Date
}

class PoseidonBluetoothManager: NSObject, ObservableObject, CBCentralManagerDelegate {
    @Published var devices: [DiscoveredDevice] = []
    @Published var isScanning = false
    @Published var bluetoothState: CBManagerState = .unknown

    private var centralManager: CBCentralManager!

    override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: nil)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bluetoothState = central.state
        if central.state == .poweredOn { startScanning() }
    }

    func startScanning() {
        guard centralManager.state == .poweredOn else { return }
        isScanning = true
        centralManager.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func stopScanning() {
        centralManager.stopScan()
        isScanning = false
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        let entry = DiscoveredDevice(id: peripheral.identifier, name: peripheral.name ?? "Unknown BLE Device", rssi: RSSI.intValue, lastSeen: Date())
        if let idx = devices.firstIndex(where: { $0.id == entry.id }) {
            devices[idx] = entry
        } else {
            devices.append(entry)
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var ble: PoseidonBluetoothManager

    var body: some View {
        NavigationView {
            VStack(spacing: 16) {
                WaveHeaderView()
                RadarCompassView(devices: ble.devices)
                List(ble.devices) { device in
                    PortholeCard(device: device)
                }
                .listStyle(.plain)
            }
            .navigationTitle("Poseidon")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(ble.isScanning ? "Stop" : "Scan") {
                        ble.isScanning ? ble.stopScanning() : ble.startScanning()
                    }
                }
            }
        }
    }
}

struct WaveHeaderView: View {
    var body: some View {
        HStack {
            Image("poseidon_trident").resizable().scaledToFit().frame(width: 40, height: 40)
            Text("Poseidon BLE Radar").font(.headline)
            Spacer()
        }
        .padding(.horizontal)
    }
}

struct RadarCompassView: View {
    let devices: [DiscoveredDevice]
    var body: some View {
        ZStack {
            Circle().stroke(Color.blue.opacity(0.3), lineWidth: 2).frame(width: 180, height: 180)
            Circle().stroke(Color.blue.opacity(0.2), lineWidth: 1).frame(width: 120, height: 120)
            Circle().fill(Color.blue.opacity(0.1)).frame(width: 60, height: 60)
            Text("\(devices.count) nearby").font(.caption).foregroundColor(.blue)
        }
    }
}

struct PortholeCard: View {
    let device: DiscoveredDevice
    var body: some View {
        HStack {
            Image(systemName: "antenna.radiowaves.left.and.right").foregroundColor(.blue)
            VStack(alignment: .leading) {
                Text(device.name).font(.headline)
                Text(device.id.uuidString.prefix(8)).font(.caption2).foregroundColor(.secondary)
            }
            Spacer()
            Text("\(device.rssi) dBm").font(.subheadline).monospacedDigit()
        }
    }
}
