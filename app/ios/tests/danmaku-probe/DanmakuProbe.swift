import UIKit
import DanmakuProbeUI

@main
final class DanmakuProbeApp: UIResponder, UIApplicationDelegate {}

final class DanmakuProbeScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = DanmakuProbeController()
        window.makeKeyAndVisible()
        self.window = window
    }
}

private final class DanmakuProbeController: UIViewController {
    private let modes = UISegmentedControl(items: ["Parallel + ASS", "Main + ASS", "Parallel only"])
    private let status = UILabel()
    private var player: MpvPlayer?
    private var content: UIViewController?
    private var statusTimer: Timer?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        modes.selectedSegmentIndex = 0
        modes.addTarget(self, action: #selector(replay), for: .valueChanged)
        let replayButton = UIButton(type: .system)
        replayButton.setTitle("Replay", for: .normal)
        replayButton.addTarget(self, action: #selector(replay), for: .touchUpInside)
        status.textColor = .white
        status.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        let bar = UIStackView(arrangedSubviews: [modes, replayButton, status])
        bar.spacing = 12
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            bar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if player == nil { replay() }
    }

    @objc private func replay() {
        statusTimer?.invalidate()
        content?.willMove(toParent: nil)
        content?.view.removeFromSuperview()
        content?.removeFromParent()
        player?.stop()
        guard let source = Bundle.main.url(forResource: "probe", withExtension: "mkv") else {
            status.text = "Fixture missing"
            return
        }
        let player = MpvPlayer()
        self.player = player
        let parallel = modes.selectedSegmentIndex != 1
        let showAss = modes.selectedSegmentIndex != 2
        let content = ProbeUiKt.makeDanmakuProbeViewController(video: player.view, parallel: parallel)
        self.content = content
        addChild(content)
        content.view.frame = view.bounds
        content.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.insertSubview(content.view, at: 0)
        content.didMove(toParent: self)
        player.open(source, headers: [:], playWhenReady: true)
        player.setVolume(0, muted: true)
        var selected = false
        var activeAss = false
        statusTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self, weak player] _ in
            guard let self, let player else { return }
            if player.state.status == .ready && !selected {
                selected = true
                let track = player.state.tracks.first(where: { $0.type == "sub" })?.id ?? -1
                player.selectSubtitle(showAss ? track : -1)
                activeAss = player.primarySubtitleId() >= 0
            }
            let output = player.supportsPictureInPicture ? "AVFoundation" : "Metal"
            let ass = activeAss ? "ASS" : "no ASS"
            self.status.text = "\(output) · \(ass) · \(Int(player.state.position)) s"
        }
    }

    deinit { statusTimer?.invalidate() }
}
