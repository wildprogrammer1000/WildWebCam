import Foundation

/// Clockwise quarter turns from the phone's natural portrait UI. UIKit normally
/// does all the work. Only compensate for a turn the window didn't perform.
struct CameraOrientation {
    private var candidate: Int?
    private var samples = 0
    private var interface: Int?
    private(set) var turns = 0

    mutating func update(x: Double, y: Double, interfaceTurns: Int) {
        // Native autorotation takes priority. Do not briefly apply both rotations.
        if interface != interfaceTurns {
            interface = interfaceTurns
            turns = 0
            candidate = nil
            samples = 0
        }
        let horizontal = abs(x), vertical = abs(y)
        // Flat on a table or near the diagonal: hold the last stable direction.
        guard max(horizontal, vertical) >= 0.58, abs(horizontal - vertical) >= 0.16 else {
            candidate = nil
            samples = 0
            return
        }
        let physical = horizontal > vertical ? (x < 0 ? 1 : 3) : (y < 0 ? 0 : 2)
        if candidate != physical {
            candidate = physical
            samples = 1
        } else if samples < 4 {
            samples += 1
        }
        guard samples == 4 else { return }
        turns = (physical - interfaceTurns + 4) % 4
    }
}

#if os(iOS)
import CoreMotion
import SwiftUI

/// Observe only the camera's own scene; a different iPad window can be in
/// another orientation. No system orientation lock or device settings change.
@MainActor
final class CameraRotation: ObservableObject {
    @Published private(set) var turns = 0
    weak var window: UIWindow?
    private let motion = CMMotionManager()
    private var direction = CameraOrientation()

    func start() {
        guard motion.isAccelerometerAvailable, !motion.isAccelerometerActive else { return }
        motion.accelerometerUpdateInterval = 0.1
        motion.startAccelerometerUpdates(to: .main) { [weak self] reading, _ in
            guard let self, let reading, self.motion.isAccelerometerActive,
                  let scene = self.window?.windowScene, scene.activationState == .foregroundActive else { return }
            let system: Int
            switch scene.effectiveGeometry.interfaceOrientation {
            case .portrait: system = 0
            case .landscapeRight: system = 1
            case .portraitUpsideDown: system = 2
            case .landscapeLeft: system = 3
            default: return
            }
            let g = reading.acceleration
            self.direction.update(x: g.x, y: g.y, interfaceTurns: system)
            if self.turns != self.direction.turns { self.turns = self.direction.turns }
        }
    }

    func stop() {
        motion.stopAccelerometerUpdates()
        direction = CameraOrientation()
        turns = 0
    }
}

struct CameraWindow: UIViewRepresentable {
    let orientation: CameraRotation

    final class Anchor: UIView {
        weak var orientation: CameraRotation?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            orientation?.window = window
        }
    }

    func makeUIView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.isUserInteractionEnabled = false
        anchor.orientation = orientation
        return anchor
    }
    func updateUIView(_ uiView: Anchor, context: Context) {}
}
#endif
