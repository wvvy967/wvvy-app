import UIKit

/// UIScene lifecycle adoption. Required on multi-display devices — the iPhone
/// Duo traps any app that hasn't adopted it (EXC_BREAKPOINT in
/// UIApplicationEvaluateRuntimeIssueForNoSceneLifecycleAdoption).
///
/// Intentionally empty since Capacitor 9: the SwiftUI App struct (App.swift) owns
/// the window, and URL opens / Universal Links / Handoff reach Capacitor through
/// .onOpenURL / .onContinueUserActivity there, via SceneDelegateProxy.
class SceneDelegate: UIResponder, UIWindowSceneDelegate {}
