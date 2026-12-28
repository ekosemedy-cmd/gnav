import SwiftUI
import MapKit
import CoreLocation
import UserNotifications

@main
struct GNavApp: App {
    @StateObject private var nav = Navigator()
    var body: some Scene {
        WindowGroup { ContentView().environmentObject(nav) }
    }
}

enum Mode: String, CaseIterable, Identifiable {
    case motor = "Motor", mobil = "Mobil", jalan = "Jalan kaki"
    var id: String { rawValue }
}

final class Navigator: NSObject, ObservableObject, CLLocationManagerDelegate, UNUserNotificationCenterDelegate {
    @Published var mode = Mode.motor
    @Published var results: [MKMapItem] = []
    @Published var destination: MKMapItem?
    @Published var route: MKRoute?
    @Published var status = "Cari tujuan"
    @Published var running = false
    private let manager = CLLocationManager()
    private var steps: [MKRoute.Step] = []
    private var index = 0
    private var warned = false
    private var lastReroute = Date.distantPast

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.pausesLocationUpdatesAutomatically = false
        manager.requestWhenInUseAuthorization()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    var summary: String {
        guard let route else { return "" }
        return String(format: "%.1f km, sekitar %.0f menit", route.distance / 1000, route.expectedTravelTime / 60)
    }

    @MainActor
    func search(_ text: String) async {
        stop()
        route = nil
        destination = nil
        let query = MKLocalSearch.Request()
        query.naturalLanguageQuery = text
        if let here = manager.location {
            query.region = MKCoordinateRegion(center: here.coordinate,
                latitudinalMeters: 30000, longitudinalMeters: 30000)
        }
        let found = try? await MKLocalSearch(request: query).start()
        results = Array((found?.mapItems ?? []).prefix(5))
        status = results.isEmpty ? "Tujuan tidak ditemukan" : "Pilih tujuan"
    }

    @MainActor
    func select(_ place: MKMapItem) async {
        destination = place
        results = []
        await calculate()
    }

    @MainActor
    func calculate() async {
        guard let destination else { return }
        let request = MKDirections.Request()
        request.source = MKMapItem.forCurrentLocation()
        request.destination = destination
        request.transportType = mode == .jalan ? .walking : .automobile
        // Apple tidak punya rute motor: pakai rute mobil tanpa tol
        if mode == .motor {
            request.tollPreference = .avoid
            request.highwayPreference = .avoid
        }
        guard let new = try? await MKDirections(request: request).calculate().routes.first else {
            status = "Rute tidak ditemukan"
            return
        }
        route = new
        steps = new.steps.filter { !$0.instructions.isEmpty }
        index = 0
        warned = false
        status = destination.name ?? "Rute siap"
        if running { announce() }
    }

    func start() {
        guard route != nil, !steps.isEmpty else { return }
        index = 0
        warned = false
        running = true
        manager.allowsBackgroundLocationUpdates = true
        manager.startUpdatingLocation()
        announce()
    }

    func stop() {
        running = false
        manager.allowsBackgroundLocationUpdates = false
    }

    private func announce() {
        guard index < steps.count else { return }
        notify("Berikutnya", steps[index].instructions)
    }

    private func notify(_ title: String, _ body: String) {
        status = body
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    private func distance(_ here: CLLocation, to step: MKRoute.Step) -> Double {
        MKMapPoint(here.coordinate).distance(to: step.polyline.points()[0])
    }

    private func offRoute(_ here: CLLocation, limit: Double) -> Bool {
        guard let line = route?.polyline, line.pointCount > 1 else { return false }
        let p = MKMapPoint(here.coordinate)
        let pts = line.points()
        for i in 0..<(line.pointCount - 1) {
            let a = pts[i], b = pts[i + 1]
            let dx = b.x - a.x, dy = b.y - a.y
            let length = dx * dx + dy * dy
            let t = length == 0 ? 0 : max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / length))
            if p.distance(to: MKMapPoint(x: a.x + t * dx, y: a.y + t * dy)) < limit { return false }
        }
        return true
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        manager.startUpdatingLocation()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard running, let here = locations.last,
              here.horizontalAccuracy >= 0, here.horizontalAccuracy < 50 else { return }
        if offRoute(here, limit: 60) {
            if Date().timeIntervalSince(lastReroute) > 15 {
                lastReroute = Date()
                notify("Keluar rute", "Menghitung ulang rute")
                Task { @MainActor in await self.calculate() }
            }
            return
        }
        let walking = mode == .jalan
        let near: Double = walking ? 20 : 35
        let early: Double = walking ? 60 : 200
        // Jika satu belokan terlewat, lompat ke langkah sesudahnya
        if let j = (index..<min(index + 2, steps.count)).first(where: { distance(here, to: steps[$0]) < near }) {
            notify("Sekarang", steps[j].instructions)
            index = j + 1
            warned = false
            if index == steps.count {
                notify("GNav", "Sampai di tujuan")
                stop()
            }
        } else if index < steps.count, !warned {
            let d = distance(here, to: steps[index])
            if d < early {
                warned = true
                notify("\(Int(d)) m lagi", steps[index].instructions)
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

struct ContentView: View {
    @EnvironmentObject var nav: Navigator
    @State private var text = ""
    @State private var camera: MapCameraPosition = .userLocation(fallback: .automatic)

    var body: some View {
        Map(position: $camera) {
            UserAnnotation()
            if let place = nav.destination { Marker(item: place) }
            if let route = nav.route { MapPolyline(route).stroke(.blue, lineWidth: 7) }
        }
        .mapControls { MapUserLocationButton() }
        .safeAreaInset(edge: .top) {
            VStack(spacing: 8) {
                TextField("Cari di sini", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.search)
                    .onSubmit { Task { await nav.search(text) } }
                Picker("Mode", selection: $nav.mode) {
                    ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                ForEach(nav.results, id: \.self) { place in
                    Button {
                        Task {
                            await nav.select(place)
                            camera = .automatic
                        }
                    } label: {
                        VStack(alignment: .leading) {
                            Text(place.name ?? "Tanpa nama")
                            Text(place.placemark.title ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding()
            .background(.regularMaterial)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                Text(nav.status).font(.headline).multilineTextAlignment(.center)
                if nav.route != nil {
                    Text(nav.summary).foregroundStyle(.secondary)
                    Button(nav.running ? "Berhenti" : "Mulai") {
                        if nav.running {
                            nav.stop()
                            camera = .automatic
                        } else {
                            nav.start()
                            camera = .userLocation(followsHeading: true, fallback: .automatic)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
            }
            .frame(maxWidth: .infinity)
            .padding()
            .background(.regularMaterial)
        }
        .onChange(of: nav.mode) { Task { await nav.calculate() } }
    }
}
