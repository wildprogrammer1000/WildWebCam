import Foundation

/// Exercise gravity vs. window rotation without cameras or Core Motion hardware.
@main
struct OrientationTest {
    static func main() {
        let gravity: [(Double, Double)] = [(0, -1), (-1, 0), (0, 1), (1, 0)]
        var orientation = CameraOrientation()

        func sample(_ pose: Int, scene: Int, count: Int = 4) {
            let (x, y) = gravity[pose]
            for _ in 0..<count { orientation.update(x: x, y: y, interfaceTurns: scene) }
        }

        for scene in 0..<4 {
            for pose in 0..<4 {
                sample(pose, scene: scene)
                let expected = (pose - scene + 4) % 4
                precondition(orientation.turns == expected)
                // Flat, diagonal, and short-lived readings cannot flip the controls.
                for _ in 0..<8 {
                    orientation.update(x: 0.12, y: -0.04, interfaceTurns: scene)
                    orientation.update(x: 0.69, y: 0.72, interfaceTurns: scene)
                }
                sample((pose + 1) % 4, scene: scene, count: 3)
                precondition(orientation.turns == expected)
            }
        }
        sample(0, scene: 0)
        sample(1, scene: 0, count: 2)
        sample(1, scene: 1, count: 1)
        precondition(orientation.turns == 0)
        sample(3, scene: 1)
        precondition(orientation.turns == 2)
        sample(3, scene: 3, count: 1)
        precondition(orientation.turns == 0)
        print("PASS: 16 physical/interface combinations, flat/diagonal stability and native rotation handoff.")
    }
}
