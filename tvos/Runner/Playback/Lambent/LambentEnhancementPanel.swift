import UIKit

/// The enhancement chip's panel over the native player: Android TV's `showEnhancementPanel` (lib/ui/widgets/playback/enhancement_panel.dart)
/// in UIKit, since Flutter's view lies under this player. Same rows, order, words and steps; its sizes times 5/3, as the stream info panel's.
///
/// An on/off row applies when it is pressed. HDR strength, saturation and contrast change while the stream plays. The quality and the peak
/// brightness wait for Apply: each reopens the stream. A setting the stream does not carry has no row. What a change means is the Dart
/// side's (`enhancementFromPanel`): this sends the values that changed.
final class LambentEnhancementPanelViewController: UIViewController, RemotePlayerNavigable, UIGestureRecognizerDelegate {
    struct Setting {
        let key: String, label: String, step: Int, range: ClosedRange<Int>, unit: String
        let needsHDR: Bool, live: Bool
    }

    static let picture = [
        Setting(key: "hdrStrength", label: "HDR strength", step: 10, range: 0...100, unit: "%", needsHDR: true, live: true),
        Setting(key: "saturation", label: "Saturation", step: 10, range: 0...200, unit: "", needsHDR: false, live: true),
        Setting(key: "contrast", label: "Contrast", step: 10, range: 0...200, unit: "", needsHDR: true, live: true),
        Setting(key: "peakNits", label: "Peak brightness", step: 50, range: 400...1400, unit: " nits", needsHDR: true, live: false),
    ]
    static let quality = Setting(
        key: "quality", label: "Upscaling quality", step: 1, range: 1...4, unit: "", needsHDR: false, live: false)
    private static let qualityNames = [1: "1 · Fastest", 2: "2", 3: "3", 4: "4 · Best"]

    private static let width: CGFloat = 800
    private static let margin: CGFloat = 20

    /// The stream's settings when the panel opened, and as they stand now.
    private let info: [String: Any]
    private var numbers: [String: Int] = [:]
    private let showsStreamInfo: Bool
    private let send: ([String: Any]) -> Void
    private let onStreamInfo: () -> Void
    /// Tells the seconds until what the player gets next is on screen.
    private let liveDelay: (@escaping (TimeInterval) -> Void) -> Void
    private var liveDue: Date?
    private var liveTimer: Timer?

    private let scrollView = UIScrollView()
    private var rows: [LambentPanelRow] = []
    private var settingRows: [(Setting, LambentPanelRow)] = []
    private var deviceRow: LambentPanelRow?
    private var liveRow: LambentPanelRow?
    private var applyRow: LambentPanelRow?
    private var closing = false

    init(
        info: [String: Any], showsStreamInfo: Bool, liveDelay: @escaping (@escaping (TimeInterval) -> Void) -> Void,
        send: @escaping ([String: Any]) -> Void, onStreamInfo: @escaping () -> Void
    ) {
        self.info = info
        self.showsStreamInfo = showsStreamInfo
        self.liveDelay = liveDelay
        self.send = send
        self.onStreamInfo = onStreamInfo
        super.init(nibName: nil, bundle: nil)
        for setting in [Self.quality] + Self.picture {
            numbers[setting.key] = (info[setting.key] as? NSNumber)?.intValue
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func flag(_ key: String) -> Bool? { (info[key] as? NSNumber)?.boolValue }
    private var enhanced: Bool { flag("enhanced") ?? false }
    private var hdrOn: Bool { flag("hdr") ?? false }

    /// The changes that wait for Apply.
    private var pending: [String: Any] {
        var changes: [String: Any] = [:]
        for (setting, _) in settingRows where !setting.live {
            if let value = numbers[setting.key], value != (info[setting.key] as? NSNumber)?.intValue { changes[setting.key] = value }
        }
        return changes
    }

    // MARK: Building

    override func viewDidLoad() {
        super.viewDidLoad()
        // Nothing dims the picture, so what a control does shows while it is set.
        view.backgroundColor = .clear

        let menuTap = UITapGestureRecognizer(target: self, action: #selector(closePanel))
        menuTap.allowedPressTypes = [NSNumber(value: UIPress.PressType.menu.rawValue)]
        menuTap.allowedTouchTypes = []
        view.addGestureRecognizer(menuTap)
        #if os(tvOS)
        for direction in [UISwipeGestureRecognizer.Direction.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            swipe.direction = direction
            swipe.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
            swipe.delegate = self
            view.addGestureRecognizer(swipe)
        }
        #endif

        let panel = NativeApplePlayerViewController.makeGlass(cornerRadius: 33)
        panel.isUserInteractionEnabled = true
        panel.contentView.backgroundColor = UIColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 0.55)
        view.addSubview(panel)

        let title = Self.text("Lambent enhancement", size: 33, weight: .bold, alpha: 1)
        let status = Self.text(
            !enhanced ? "The original file, without your PC" : (info["status"] as? String) ?? "Made live on your PC while you watch",
            size: 22, weight: .regular, alpha: 0.6)
        let rule = Self.rule()
        let list = UIStackView(arrangedSubviews: buildRows())
        list.axis = .vertical
        list.spacing = 5
        for child in [title, status, rule, scrollView, list] as [UIView] { child.translatesAutoresizingMaskIntoConstraints = false }
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.addSubview(list)
        for child in [title, status, rule, scrollView] as [UIView] { panel.contentView.addSubview(child) }

        let inside = panel.contentView
        let fit = scrollView.frameLayoutGuide.heightAnchor.constraint(equalTo: scrollView.contentLayoutGuide.heightAnchor)
        fit.priority = UILayoutPriority(500)
        NSLayoutConstraint.activate([
            panel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -40),
            panel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            panel.widthAnchor.constraint(equalToConstant: Self.width),
            panel.heightAnchor.constraint(lessThanOrEqualTo: view.heightAnchor, constant: -80),
            title.topAnchor.constraint(equalTo: inside.topAnchor, constant: 33),
            title.leadingAnchor.constraint(equalTo: inside.leadingAnchor, constant: 40),
            title.trailingAnchor.constraint(lessThanOrEqualTo: inside.trailingAnchor, constant: -40),
            status.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 7),
            status.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            status.trailingAnchor.constraint(lessThanOrEqualTo: inside.trailingAnchor, constant: -40),
            rule.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 20),
            rule.leadingAnchor.constraint(equalTo: inside.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: inside.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: rule.bottomAnchor, constant: 13),
            scrollView.leadingAnchor.constraint(equalTo: inside.leadingAnchor, constant: Self.margin),
            scrollView.trailingAnchor.constraint(equalTo: inside.trailingAnchor, constant: -Self.margin),
            scrollView.bottomAnchor.constraint(equalTo: inside.bottomAnchor, constant: -24),
            list.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            list.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            list.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            list.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            fit,
        ])
        refresh()
    }

    private func buildRows() -> [UIView] {
        var views: [UIView] = []
        func add(_ row: LambentPanelRow) {
            rows.append(row)
            views.append(row)
        }
        func toggle(_ key: String, _ label: String, needsHDR: Bool = false, unavailable: String? = nil) {
            guard let on = flag(key) else { return }
            let why = unavailable ?? (needsHDR && !hdrOn ? "Needs Auto HDR" : nil)
            let enabled = why == nil
            let row = LambentPanelRow(label: label, value: why ?? (on ? "On" : "Off"), dimmed: !enabled)
            // Only a press, so that left or right on the way past cannot restart the stream. What waits for Apply goes with it.
            row.onSelect = { [weak self] in
                guard let self, enabled else { return }
                self.finish(self.pending.merging([key: !on]) { $1 })
            }
            add(row)
        }
        func number(_ setting: Setting) {
            guard numbers[setting.key] != nil else { return }
            let row = LambentPanelRow(label: setting.label, value: "", slider: setting.key != "quality", stepper: true)
            row.onStep = { [weak self] direction, wraps in self?.step(setting, direction, wraps: wraps) }
            settingRows.append((setting, row))
            add(row)
        }

        let compareOnly = flag("compareOnly") ?? false
        let main = LambentPanelRow(
            label: compareOnly ? "Compare with original" : "PC enhancement", value: enhanced ? "On" : "Off · original file")
        main.onSelect = { [weak self] in
            guard let self else { return }
            self.finish(["enhancement": !self.enhanced])
        }
        add(main)
        if enhanced {
            number(Self.quality)
            toggle("hdr", "Auto HDR", unavailable: info["hdrUnavailable"] as? String)
            toggle("dolbyVision", "Dolby Vision", needsHDR: true)
            toggle("deepenBlacks", "Deepen blacks")
            if !compareOnly { toggle("compare", "Compare with original") }
        }
        let device = LambentPanelRow(label: "On this device", value: "")
        device.isHidden = true
        deviceRow = device
        add(device)
        updateDeviceWork(info["deviceWork"] as? String)

        if enhanced {
            if Self.picture.contains(where: { numbers[$0.key] != nil }) {
                views.append(Self.section("Picture"))
                Self.picture.forEach(number)
            }
            views.append(Self.spaced(Self.rule()))
            let live = LambentPanelRow(icon: "bolt.fill", label: "")
            live.isHidden = true
            live.onSelect = { [weak self] in self?.finish(["showNow": true]) }
            liveRow = live
            add(live)
            let apply = LambentPanelRow(icon: "checkmark", label: "Apply")
            apply.onSelect = { [weak self] in
                guard let self, !self.pending.isEmpty else { return }
                self.finish(self.pending)
            }
            applyRow = apply
            add(apply)
            let reset = LambentPanelRow(icon: "arrow.counterclockwise", label: "Reset to server settings")
            reset.onSelect = { [weak self] in self?.finish(["reset": true]) }
            add(reset)
        } else {
            views.append(Self.spaced(Self.rule()))
        }
        if showsStreamInfo {
            let stream = LambentPanelRow(icon: "info.circle", label: "Stream info")
            stream.onSelect = { [weak self] in self?.close(then: self?.onStreamInfo) }
            add(stream)
        }
        return views
    }

    private static func text(_ string: String, size: CGFloat, weight: UIFont.Weight, alpha: CGFloat) -> UILabel {
        let label = UILabel()
        label.text = string
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = UIColor(white: 1, alpha: alpha)
        return label
    }

    private static func rule() -> UIView {
        let rule = UIView()
        rule.backgroundColor = UIColor(white: 1, alpha: 0.12)
        rule.heightAnchor.constraint(equalToConstant: 2).isActive = true
        return rule
    }

    private static func spaced(_ child: UIView) -> UIView {
        let stack = UIStackView(arrangedSubviews: [child])
        stack.isLayoutMarginsRelativeArrangement = true
        stack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 13, leading: 0, bottom: 13, trailing: 0)
        return stack
    }

    private static func section(_ title: String) -> UIView {
        let stack = UIStackView(arrangedSubviews: [text(title, size: 22, weight: .semibold, alpha: 0.6)])
        stack.isLayoutMarginsRelativeArrangement = true
        stack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 20, leading: 27, bottom: 5, trailing: 27)
        return stack
    }

    // MARK: Changing

    /// `value` one step on. A select press at the top wraps to the bottom; left and right stop at the ends.
    static func stepped(_ value: Int, _ direction: Int, _ setting: Setting, wraps: Bool) -> Int {
        let next = value + direction * setting.step
        if next > setting.range.upperBound { return wraps ? setting.range.lowerBound : setting.range.upperBound }
        return max(next, setting.range.lowerBound)
    }

    private func step(_ setting: Setting, _ direction: Int, wraps: Bool) {
        guard let value = numbers[setting.key], !setting.needsHDR || hdrOn else { return }
        let next = Self.stepped(value, direction, setting, wraps: wraps)
        guard next != value else { return }
        numbers[setting.key] = next
        if setting.live {
            send(["live": true, setting.key: next])
            liveDelay { [weak self] seconds in
                self?.liveDue = Date().addingTimeInterval(seconds)
                self?.refresh()
            }
            if liveTimer == nil {
                let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in Task { @MainActor in self?.refresh() } }
                RunLoop.main.add(timer, forMode: .common)
                liveTimer = timer
            }
        }
        refresh()
    }

    private func refresh() {
        for (setting, row) in settingRows {
            guard let value = numbers[setting.key] else { continue }
            let enabled = !setting.needsHDR || hdrOn
            row.dimmed = !enabled
            row.value = !enabled ? "Needs Auto HDR" : setting.key == "quality"
                ? Self.qualityNames[value] ?? "\(value)" : "\(value)\(setting.unit)"
            row.fraction = CGFloat(value - setting.range.lowerBound) / CGFloat(setting.range.upperBound - setting.range.lowerBound)
        }
        let changed = !pending.isEmpty
        applyRow?.label = changed ? "Apply and restart stream" : "Apply"
        applyRow?.dimmed = !changed
        let left = Int((liveDue?.timeIntervalSinceNow ?? 0).rounded(.down))
        if left > 0 { liveRow?.label = "Show now, or wait about \(left) s" }
        guard let liveRow, liveRow.isHidden != (left <= 0) else { return }
        if liveRow.isFocused { focus(applyRow) }
        liveRow.isHidden = left <= 0
    }

    /// What runs on this device, as it changes while the panel is open.
    func updateDeviceWork(_ work: String?) {
        deviceRow?.value = work ?? ""
        let hidden = work == nil
        guard let deviceRow, deviceRow.isHidden != hidden else { return }
        if deviceRow.isFocused { focus(rows.first) }
        deviceRow.isHidden = hidden
    }

    /// Closes, then hands the change on: the stream reopens under it.
    private func finish(_ change: [String: Any]) {
        close { [send] in send(change) }
    }

    private func close(then action: (() -> Void)? = nil) {
        guard !closing, !isBeingDismissed else { return }
        closing = true
        dismiss(animated: true, completion: action)
    }

    @objc private func closePanel() { close() }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        liveTimer?.invalidate()
        liveTimer = nil
    }

    // MARK: The remote

    override var preferredFocusEnvironments: [UIFocusEnvironment] { rows.first.map { [$0] } ?? super.preferredFocusEnvironments }

    private var focusedRow: LambentPanelRow? {
        UIFocusSystem.focusSystem(for: view)?.focusedItem as? LambentPanelRow
    }

    private func focus(_ row: LambentPanelRow?) {
        guard let row, let system = UIFocusSystem.focusSystem(for: view) else { return }
        system.requestFocusUpdate(to: row)
        system.updateFocusIfNeeded()
    }

    #if os(tvOS)
    @objc private func swiped(_ recognizer: UISwipeGestureRecognizer) {
        focusedRow?.onStep?(recognizer.direction == .right ? 1 : -1, false)
    }
    #endif

    /// The focus engine reads the same touches.
    func gestureRecognizer(_: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith _: UIGestureRecognizer) -> Bool { true }

    func handleRemoteNavigation(_ command: String) {
        let shown = rows.filter { !$0.isHidden }
        let index = focusedRow.flatMap { row in shown.firstIndex { $0 === row } }
        switch command {
        case "back": close()
        case "moveup": focus(shown[max((index ?? 0) - 1, 0)])
        case "movedown": focus(shown[min((index ?? -1) + 1, shown.count - 1)])
        case "moveleft": focusedRow?.onStep?(-1, false)
        case "moveright": focusedRow?.onStep?(1, false)
        case "select": focusedRow?.select()
        default: break
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        // The recognizer above closes the panel on release; the press must not reach the system meanwhile.
        if presses.contains(where: { $0.type == .menu }) { return }
        super.pressesBegan(presses, with: event)
    }
}

/// A row: its name on the left, its value on the right, and for a number a track under them. The focused row fills white.
final class LambentPanelRow: UIControl {
    var onSelect: (() -> Void)?
    /// Left or right (-1, 1), or a select press (1, wrapping at the top), of a number.
    var onStep: ((Int, Bool) -> Void)?
    var label: String { didSet { nameLabel.text = label } }
    var value: String { didSet { valueLabel.text = value } }
    var dimmed: Bool { didSet { recolour() } }
    var fraction: CGFloat = 0 { didSet { setNeedsLayout() } }

    private let nameLabel = UILabel()
    private let valueLabel = UILabel()
    private let iconView = UIImageView()
    private let track = UIView()
    private let fill = CALayer()
    private let rest = CALayer()
    private let thumb = CALayer()
    private var steps: [UIButton] = []
    private var hold: Timer?
    private static let thumbSize: CGFloat = 20

    init(icon: String? = nil, label: String, value: String = "", dimmed: Bool = false, slider: Bool = false, stepper: Bool = false) {
        self.label = label
        self.value = value
        self.dimmed = dimmed
        super.init(frame: .zero)
        layer.cornerRadius = 33
        layer.cornerCurve = .continuous
        nameLabel.text = label
        nameLabel.font = .systemFont(ofSize: 27, weight: .semibold)
        nameLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        valueLabel.text = value
        valueLabel.font = .systemFont(ofSize: 25)
        valueLabel.textAlignment = .right
        valueLabel.adjustsFontSizeToFitWidth = true
        valueLabel.minimumScaleFactor = 0.7

        let line = UIStackView(arrangedSubviews: [nameLabel, valueLabel])
        line.spacing = 20
        line.alignment = .center
        nameLabel.setContentHuggingPriority(.required, for: .horizontal)
        if let icon {
            iconView.image = UIImage(systemName: icon, withConfiguration: UIImage.SymbolConfiguration(pointSize: 26, weight: .semibold))
            iconView.contentMode = .center
            iconView.widthAnchor.constraint(equalToConstant: 34).isActive = true
            line.insertArrangedSubview(iconView, at: 0)
        }
        #if os(iOS)
        // A finger has no left and right: minus and plus, and a tap on the row changes nothing by accident.
        if stepper {
            for (symbol, direction, at) in [("minus", -1, 1), ("plus", 1, 3)] {
                let button = UIButton(type: .system)
                button.setImage(UIImage(systemName: symbol), for: .normal)
                button.widthAnchor.constraint(equalToConstant: 72).isActive = true
                button.heightAnchor.constraint(equalToConstant: 60).isActive = true
                button.addAction(UIAction { [weak self] _ in self?.onStep?(direction, false) }, for: .primaryActionTriggered)
                line.insertArrangedSubview(button, at: at)
                steps.append(button)
            }
        }
        addAction(UIAction { [weak self] _ in self?.onSelect?() }, for: .touchUpInside)
        #endif

        let content = UIStackView(arrangedSubviews: slider ? [line, track] : [line])
        content.axis = .vertical
        content.spacing = 14
        content.translatesAutoresizingMaskIntoConstraints = false
        #if os(tvOS)
        content.isUserInteractionEnabled = false
        #else
        content.isUserInteractionEnabled = stepper
        #endif
        addSubview(content)
        track.heightAnchor.constraint(equalToConstant: Self.thumbSize).isActive = true
        for layer in [rest, fill, thumb] { track.layer.addSublayer(layer) }
        rest.cornerRadius = 3
        fill.cornerRadius = 3
        thumb.cornerRadius = Self.thumbSize / 2
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 27),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -27),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 64),
        ])
        recolour()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var canBecomeFocused: Bool { !isHidden }

    override func layoutSubviews() {
        super.layoutSubviews()
        track.layoutIfNeeded()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let size = Self.thumbSize, travel = track.bounds.width - size, at = travel * min(max(fraction, 0), 1)
        rest.frame = CGRect(x: size / 2, y: size / 2 - 3, width: max(travel, 0), height: 6)
        fill.frame = CGRect(x: size / 2, y: size / 2 - 3, width: max(at, 0), height: 6)
        thumb.frame = CGRect(x: max(at, 0), y: 0, width: size, height: size)
        CATransaction.commit()
    }

    private func recolour() {
        let ink = isFocused ? UIColor(white: 0, alpha: 0.87) : UIColor(white: 1, alpha: dimmed ? 0.5 : 0.92)
        backgroundColor = isFocused ? .white : .clear
        nameLabel.textColor = ink
        iconView.tintColor = ink
        valueLabel.textColor = ink.withAlphaComponent(isFocused ? 0.7 : dimmed ? 0.4 : 0.7)
        steps.forEach { $0.tintColor = ink }
        rest.backgroundColor = ink.withAlphaComponent(0.2).cgColor
        fill.backgroundColor = ink.withAlphaComponent(dimmed ? 0.3 : 0.8).cgColor
        thumb.backgroundColor = ink.withAlphaComponent(dimmed ? 0.35 : 1).cgColor
    }

    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        if !isFocused { endHold() }
        coordinator.addCoordinatedAnimations { self.recolour() }
    }

    func select() {
        if let onSelect { onSelect() } else { onStep?(1, true) }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            switch press.type {
            case .select:
                select()
                return
            case .leftArrow, .rightArrow:
                guard onStep != nil else { return }
                beginHold(press.type == .rightArrow ? 1 : -1)
                return
            default: break
            }
        }
        super.pressesBegan(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        endHold()
        super.pressesEnded(presses, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        endHold()
        super.pressesCancelled(presses, with: event)
    }

    /// One step a press, then more while it is held.
    private func beginHold(_ direction: Int) {
        endHold()
        onStep?(direction, false)
        let timer = Timer(fire: Date().addingTimeInterval(0.45), interval: 0.14, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.onStep?(direction, false) }
        }
        RunLoop.main.add(timer, forMode: .common)
        hold = timer
    }

    private func endHold() {
        hold?.invalidate()
        hold = nil
    }
}
