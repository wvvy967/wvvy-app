import SwiftUI
import Capacitor

/// Hosts the Capacitor bridge inside the SwiftUI scene. Returns MainViewController
/// (not a bare CAPBridgeViewController) because that subclass registers the
/// app-local WvvyPlayerPlugin in capacitorDidLoad() — without it the native audio
/// engine never reaches the web layer.
public struct CapacitorView: UIViewControllerRepresentable {
    public func makeUIViewController(context: Context) -> CAPBridgeViewController {
        MainViewController()
    }

    public func updateUIViewController(_ vc: CAPBridgeViewController, context: Context) {}
}
