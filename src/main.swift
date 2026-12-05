// DualSense Battery — заряд подключённых геймпадов в строке меню.
//
// Источник — GameController.framework: macOS сам держит DualSense (и по Bluetooth,
// и по USB) и отдаёт батарею через GCController.battery. Сырой HID не нужен,
// и с chiaki/SDL, которые тоже открывают геймпад, это не конфликтует.
//
// Режимы:
//   dualsense-battery           — иконка в строке меню
//   dualsense-battery --once    — напечатать заряд в терминал и выйти
//   dualsense-battery --paired  — список сопряжённых геймпадов (адрес, подпись)

import AppKit
import GameController
import IOBluetooth

// MARK: - Снимок состояния

struct Pad {
    let name: String
    let level: Int?            // 0…100, nil — геймпад ещё не прислал заряд
    let state: GCDeviceBattery.State
    let light: NSColor?        // цвет световой полосы — чтобы отличать два одинаковых

    var stateText: String {
        switch state {
        case .charging:    return "заряжается"
        case .full:        return "заряжен"
        case .discharging: return "от батареи"
        default:           return "—"
        }
    }

    var levelText: String { level.map { "\($0)%" } ?? "—" }
    var isLow: Bool { (level ?? 100) <= 20 && state == .discharging }
}

func snapshot() -> [Pad] {
    let controllers = GCController.controllers()
    // Два DualSense называются одинаково — нумеруем, если имя повторяется.
    var total: [String: Int] = [:]
    for c in controllers { total[baseName(c), default: 0] += 1 }
    var seen: [String: Int] = [:]

    return controllers.map { c in
        let base = baseName(c)
        seen[base, default: 0] += 1
        let name = total[base]! > 1 ? "\(base) \(seen[base]!)" : base

        var level: Int? = nil
        var state = GCDeviceBattery.State.unknown
        if let b = c.battery {
            state = b.batteryState
            // Пока геймпад не прислал первый отчёт, уровень 0 и состояние unknown.
            if !(b.batteryLevel == 0 && state == .unknown) {
                level = Int((b.batteryLevel * 100).rounded())
            }
        }
        let light = c.light.map {
            NSColor(srgbRed: CGFloat($0.color.red), green: CGFloat($0.color.green),
                    blue: CGFloat($0.color.blue), alpha: 1)
        }
        return Pad(name: name, level: level, state: state, light: light)
    }
}

func baseName(_ c: GCController) -> String {
    // productCategory — «DualSense», «DualShock 4», «Xbox One»…; vendorName длиннее.
    let cat = c.productCategory
    if !cat.isEmpty && cat != "Unknown" { return cat }
    return c.vendorName ?? "Геймпад"
}

// MARK: - Сопряжённые геймпады (Bluetooth)
//
// DualSense помнит только один хост. Сходил к PS5 — на Маке осталась мёртвая пара,
// и все пары называются одинаково. Различает их только адрес (он у геймпада
// постоянный), поэтому подписи храним по адресу: после перепривязки они не теряются.

// Один домен настроек и у .app, и у CLI-симлинка. Внутри .app домен = bundle id,
// а UserDefaults(suiteName: свой bundle id) там возвращает nil.
let defaultsID = "com.geforester.dualsense-battery"
let defaults: UserDefaults = Bundle.main.bundleIdentifier == defaultsID
    ? .standard
    : (UserDefaults(suiteName: defaultsID) ?? .standard)

struct PairedPad {
    let device: IOBluetoothDevice
    let address: String        // AA:BB:CC:DD:EE:FF
    let connected: Bool

    var label: String? {
        get { (defaults.dictionary(forKey: "labels") as? [String: String])?[address] }
    }
    static func setLabel(_ label: String?, for address: String) {
        var all = (defaults.dictionary(forKey: "labels") as? [String: String]) ?? [:]
        all[address] = (label?.isEmpty ?? true) ? nil : label
        defaults.set(all, forKey: "labels")
    }

    /// «плойка (…C8:BE)» или «DualSense …C8:BE»
    var title: String {
        let tail = "…" + address.suffix(5)
        if let l = label { return "\(l) (\(tail))" }
        return "\(shortName) \(tail)"
    }
    var shortName: String {
        let n = device.name ?? "Геймпад"
        return n.replacingOccurrences(of: " Wireless Controller", with: "")
    }
}

func normalize(_ address: String) -> String {
    address.uppercased().replacingOccurrences(of: "-", with: ":")
}

func isGamepad(_ d: IOBluetoothDevice) -> Bool {
    // Peripheral (0x05), младшие 4 бита minor: 0x01 джойстик, 0x02 геймпад.
    let byClass = d.deviceClassMajor == 0x05 && [0x01, 0x02].contains(d.deviceClassMinor & 0x0F)
    let byName = (d.name ?? "").contains("Controller") || (d.name ?? "").contains("DualSense")
    return byClass || byName
}

func pairedPads() -> [PairedPad] {
    let all = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
    return all.filter(isGamepad)
        .map { PairedPad(device: $0, address: normalize($0.addressString ?? "?"), connected: $0.isConnected()) }
        .sorted { ($0.connected ? 0 : 1, $0.address) < ($1.connected ? 0 : 1, $1.address) }
}

/// Удаление пары — закрытый метод IOBluetoothDevice.remove (его же зовёт blueutil --unpair).
/// Если в новой macOS его не станет, вернём false и предложим настройки Bluetooth.
func unpair(_ d: IOBluetoothDevice) -> Bool {
    let sel = Selector(("remove"))
    guard d.responds(to: sel) else { return false }
    d.perform(sel)
    return true
}

/// Перепривязка геймпада, стоящего в режиме сопряжения (PS + Create).
/// address задан — ждём именно его (пару уже удалили снаружи).
/// address = nil — ищем любые геймпады в эфире, choose выбирает один; если у него
/// на Маке осталась старая пара — удаляем её и спариваем заново.
final class Repairer: NSObject, IOBluetoothDeviceInquiryDelegate, IOBluetoothDevicePairDelegate {
    let address: String?
    let deadline: Date
    let choose: ([IOBluetoothDevice]) -> IOBluetoothDevice?
    let done: (Bool, String?) -> Void
    var inquiry: IOBluetoothDeviceInquiry?
    var pair: IOBluetoothDevicePair?
    var found: [String: IOBluetoothDevice] = [:]
    var finished = false

    init(address: String?,
         choose: @escaping ([IOBluetoothDevice]) -> IOBluetoothDevice? = { $0.first },
         done: @escaping (Bool, String?) -> Void) {
        self.address = address
        self.deadline = Date().addingTimeInterval(address == nil ? 40 : 90)
        self.choose = choose
        self.done = done
    }

    func start() {
        let q = IOBluetoothDeviceInquiry(delegate: self)!
        q.inquiryLength = 8
        q.updateNewDeviceNames = false
        inquiry = q
        let r = q.start()
        if r != kIOReturnSuccess { finish(false, "поиск Bluetooth не запустился (0x\(String(r, radix: 16)))") }
    }

    func cancel() {
        inquiry?.stop()
        pair?.stop()
        finish(false, nil)
    }

    func deviceInquiryDeviceFound(_ sender: IOBluetoothDeviceInquiry!, device: IOBluetoothDevice!) {
        guard !finished, pair == nil else { return }
        let addr = normalize(device.addressString ?? "")
        if let address {
            guard addr == address else { return }
            sender.stop()
            beginPair(device)
        } else if isGamepad(device) {
            found[addr] = device   // телевизоры, наушники и пр. в эфире пропускаем
        }
    }

    func deviceInquiryComplete(_ sender: IOBluetoothDeviceInquiry!, error: IOReturn, aborted: Bool) {
        guard !finished, pair == nil else { return }
        if address == nil, !found.isEmpty {
            let list = found.values.sorted { ($0.addressString ?? "") < ($1.addressString ?? "") }
            guard let d = choose(list) else { finish(false, nil); return }
            replace(d)
            return
        }
        if Date() < deadline {
            sender.clearFoundDevices()
            _ = sender.start()         // не нашли за 8 с — ищем дальше
        } else {
            let secs = address == nil ? 40 : 90
            finish(false, "геймпад не появился за \(secs) с — мигала ли полоса быстрыми вспышками (PS + Create)?")
        }
    }

    /// Старая пара мешает: Мак считает, что знает геймпад, а тот уже привязан к PS5.
    func replace(_ d: IOBluetoothDevice) {
        guard d.isPaired() else { beginPair(d); return }
        let addr = d.addressString ?? ""
        guard unpair(d) else {
            finish(false, "macOS не дала удалить старую пару (закрытый метод недоступен) — удалите её в настройках Bluetooth: \(normalize(addr))")
            return
        }
        // Мак отпускает удалённую пару не мгновенно; берём свежий объект устройства.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            guard !self.finished else { return }
            self.beginPair(IOBluetoothDevice(addressString: addr) ?? d)
        }
    }

    func beginPair(_ d: IOBluetoothDevice) {
        let p = IOBluetoothDevicePair(device: d)!
        p.delegate = self
        pair = p
        let r = p.start()
        if r != kIOReturnSuccess { finish(false, "сопряжение не запустилось (0x\(String(r, radix: 16)))") }
    }

    // DualSense сопрягается без PIN; если система всё же спросит — подтверждаем.
    func devicePairingUserConfirmationRequest(_ sender: Any!, numericValue: BluetoothNumericValue) {
        (sender as? IOBluetoothDevicePair)?.replyUserConfirmation(true)
    }

    func devicePairingFinished(_ sender: Any!, error: IOReturn) {
        guard error == kIOReturnSuccess else {
            finish(false, "сопряжение не удалось (0x\(String(error, radix: 16)))")
            return
        }
        // Обычно геймпад подключается сам; на всякий случай открываем соединение.
        _ = (sender as? IOBluetoothDevicePair)?.device()?.openConnection()
        finish(true, nil)
    }

    func finish(_ ok: Bool, _ why: String?) {
        guard !finished else { return }
        finished = true
        DispatchQueue.main.async { self.done(ok, why) }
    }
}

// MARK: - CLI

func runPaired() {
    let pads = pairedPads()
    if pads.isEmpty {
        print("Сопряжённых геймпадов нет")
        exit(1)
    }
    for p in pads {
        let label = p.label ?? "—"
        print("\(p.address)  \(p.connected ? "подключён   " : "не подключён")  \(label)")
    }
    exit(0)
}

func runOnce() {
    // Как и в строке меню: без флага процесс из терминала считается фоновым
    // и GameController отдаёт пустой список (проверено 2026-12-05 на живом DualSense).
    GCController.shouldMonitorBackgroundEvents = true
    // Геймпады появляются в GCController.controllers() не мгновенно —
    // даём фреймворку время на перечисление.
    RunLoop.main.run(until: Date().addingTimeInterval(1.5))

    let pads = snapshot()
    if pads.isEmpty {
        print("Геймпады не подключены")
        exit(1)
    }
    let width = pads.map(\.name.count).max()!
    for p in pads {
        let pad = p.name.padding(toLength: width, withPad: " ", startingAt: 0)
        let lvl = p.levelText.padding(toLength: 5, withPad: " ", startingAt: 0)
        print("\(pad)  \(lvl) \(p.stateText)")
    }
    exit(0)
}

// MARK: - Строка меню

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var timer: Timer?

    static let agentLabel = "com.geforester.dualsense-battery"
    static var agentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(agentLabel).plist")
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        // Без этого фоновое приложение (LSUIElement) не получает события геймпада.
        GCController.shouldMonitorBackgroundEvents = true

        menu.delegate = self
        item.menu = menu
        item.button?.imagePosition = .imageLeading

        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(refresh), name: .GCControllerDidConnect, object: nil)
        nc.addObserver(self, selector: #selector(refresh), name: .GCControllerDidDisconnect, object: nil)

        // Заряд DualSense меняется медленно и шагами по 10% — раз в 30 с за глаза.
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.refresh() }
        // Сразу после подключения батарея приходит с задержкой — догоняем.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.refresh() }
        refresh()
    }

    func menuWillOpen(_ menu: NSMenu) { refresh() }

    @objc func refresh() {
        let pads = snapshot()
        renderButton(pads)
        renderMenu(pads)
    }

    func renderButton(_ pads: [Pad]) {
        guard let button = item.button else { return }
        let symbol = NSImage(systemSymbolName: "gamecontroller.fill", accessibilityDescription: "Геймпады")
        symbol?.isTemplate = true
        button.image = symbol

        if repairer != nil {
            button.attributedTitle = NSAttributedString(string: " ⏳")
            button.toolTip = repairStatus
            return
        }
        if pads.isEmpty {
            button.attributedTitle = NSAttributedString(string: "")
            button.toolTip = "Геймпады не подключены"
            return
        }
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let title = NSMutableAttributedString(string: " ")
        for (i, p) in pads.enumerated() {
            if i > 0 { title.append(NSAttributedString(string: "  ", attributes: [.font: font])) }
            var text = p.levelText
            if p.state == .charging { text += "⚡︎" }
            var attrs: [NSAttributedString.Key: Any] = [.font: font]
            if p.isLow { attrs[.foregroundColor] = NSColor.systemRed }
            title.append(NSAttributedString(string: text, attributes: attrs))
        }
        button.attributedTitle = title
        button.toolTip = pads.map { "\($0.name): \($0.levelText), \($0.stateText)" }.joined(separator: "\n")
    }

    func renderMenu(_ pads: [Pad]) {
        menu.removeAllItems()
        if pads.isEmpty {
            menu.addItem(disabled("Геймпады не подключены"))
        }
        for p in pads {
            let mi = disabled("\(p.name) — \(p.levelText), \(p.stateText)")
            if let c = p.light { mi.image = dot(c) }
            menu.addItem(mi)
        }
        menu.addItem(.separator())
        renderPaired()
        menu.addItem(.separator())

        let login = NSMenuItem(title: "Запускать при входе", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = FileManager.default.fileExists(atPath: App.agentURL.path) ? .on : .off
        menu.addItem(login)

        let quit = NSMenuItem(title: "Выход", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    // MARK: Сопряжённые

    var repairer: Repairer?
    var repairStatus = ""

    func renderPaired() {
        if repairer != nil {
            menu.addItem(disabled("⏳ \(repairStatus)"))
            let c = NSMenuItem(title: "Отменить сопряжение", action: #selector(cancelRepair), keyEquivalent: "")
            c.target = self
            menu.addItem(c)
            return
        }

        let scan = NSMenuItem(title: "Спарить геймпад в режиме сопряжения…", action: #selector(pairFromAir), keyEquivalent: "")
        scan.target = self
        scan.toolTip = "Зажмите на геймпаде PS + Create до частых вспышек, потом выберите этот пункт"
        menu.addItem(scan)

        // Список пар с подписями и «Забыть и спарить заново» — скрыт из меню
        // (2026-12-05): поиск в эфире выше покрывает задачу. Код действий оставлен.
        /*
        menu.addItem(disabled("Сопряжённые"))
        let pads = pairedPads()
        if pads.isEmpty { menu.addItem(disabled("нет")) }
        for p in pads {
            let mi = NSMenuItem(title: "\(p.title) — \(p.connected ? "подключён" : "не подключён")",
                                action: nil, keyEquivalent: "")
            mi.image = NSImage(systemSymbolName: p.connected ? "circle.fill" : "circle",
                               accessibilityDescription: nil)
            let sub = NSMenu()
            let rename = NSMenuItem(title: "Подписать…", action: #selector(renamePad(_:)), keyEquivalent: "")
            rename.target = self
            rename.representedObject = p.address
            sub.addItem(rename)

            let repair = NSMenuItem(title: "Забыть и спарить заново…", action: #selector(repairPad(_:)), keyEquivalent: "")
            repair.target = self
            repair.representedObject = p.address
            // Подключённый трогать незачем — так случайно не разорвать рабочий.
            repair.isEnabled = !p.connected
            if p.connected { repair.toolTip = "Геймпад подключён к Маку — пара рабочая" }
            sub.addItem(repair)

            mi.submenu = sub
            menu.addItem(mi)
        }
        */
    }

    // Зажали PS + Create → ищем геймпады в эфире → старая пара удаляется, новая создаётся.
    @objc func pairFromAir() {
        guard repairer == nil else { return }
        repairStatus = "Ищу геймпад в режиме сопряжения (PS + Create)…"
        let r = Repairer(address: nil, choose: { [weak self] list in
            self?.choosePad(list)
        }, done: { [weak self] ok, why in
            self?.repairFinished(ok, why)
        })
        repairer = r
        r.start()
        refresh()
    }

    func choosePad(_ list: [IOBluetoothDevice]) -> IOBluetoothDevice? {
        func title(_ d: IOBluetoothDevice) -> String {
            let addr = normalize(d.addressString ?? "?")
            let name = (d.name ?? "Геймпад").replacingOccurrences(of: " Wireless Controller", with: "")
            return "\(name) …\(addr.suffix(5))" + (d.isPaired() ? " — была пара, перепривяжу" : " — новый")
        }
        if list.count == 1 {
            repairStatus = "Спариваю \(title(list[0]))…"
            refresh()
            return list[0]
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "В режиме сопряжения несколько геймпадов"
        alert.informativeText = "Какой спарить с Маком?"
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 26))
        popup.addItems(withTitles: list.map(title))
        alert.accessoryView = popup
        alert.addButton(withTitle: "Спарить")
        alert.addButton(withTitle: "Отмена")
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let d = list[popup.indexOfSelectedItem]
        repairStatus = "Спариваю \(title(d))…"
        refresh()
        return d
    }

    func repairFinished(_ ok: Bool, _ why: String?) {
        repairer = nil
        if !ok, let why { failRepair("Не получилось: \(why).") }
        // После сопряжения геймпад доезжает до GameController не сразу.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.refresh() }
        refresh()
    }

    func pad(_ sender: NSMenuItem) -> PairedPad? {
        guard let addr = sender.representedObject as? String else { return nil }
        return pairedPads().first { $0.address == addr }
    }

    @objc func renamePad(_ sender: NSMenuItem) {
        guard let p = pad(sender) else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Подпись для \(p.address)"
        alert.informativeText = p.connected
            ? "Геймпад подключён. Чтобы понять, какой это, — выключите его (зажать PS 10 с): строка станет «не подключён»."
            : "Например: «плойка», «белый», «с наклейкой»."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = p.label ?? ""
        field.placeholderString = "без подписи"
        alert.accessoryView = field
        alert.addButton(withTitle: "Сохранить")
        alert.addButton(withTitle: "Отмена")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        PairedPad.setLabel(field.stringValue.trimmingCharacters(in: .whitespaces), for: p.address)
        refresh()
    }

    @objc func repairPad(_ sender: NSMenuItem) {
        guard let p = pad(sender), repairer == nil else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Забыть \(p.title) и спарить заново?"
        alert.informativeText = """
            Пара \(p.address) будет удалена с Мака.
            После «Начать» зажмите на этом геймпаде PS + Create, пока полоса не замигает часто, \
            — Мак найдёт его по адресу и спарит (ждём до 90 с).
            Если это геймпад плойки, он отвяжется от неё — к PS5 потом подключать кабелем.
            """
        alert.addButton(withTitle: "Начать")
        alert.addButton(withTitle: "Отмена")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        guard unpair(p.device) else {
            failRepair("macOS не дала удалить пару (закрытый метод недоступен). Удалите её в настройках Bluetooth: \(p.address).")
            return
        }
        repairStatus = "\(p.title): зажмите PS + Create до частых вспышек"
        let r = Repairer(address: p.address, done: { [weak self] ok, why in
            self?.repairFinished(ok, why)
        })
        repairer = r
        // Мак отпускает удалённую пару не мгновенно — даём секунду.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { r.start() }
        refresh()
    }

    @objc func cancelRepair() {
        repairer?.cancel()
    }

    func failRepair(_ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Сопряжение"
        alert.informativeText = text
        alert.addButton(withTitle: "Настройки Bluetooth")
        alert.addButton(withTitle: "Закрыть")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") {
            NSWorkspace.shared.open(url)
        }
    }

    func disabled(_ title: String) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        mi.isEnabled = false
        return mi
    }

    func dot(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 10, height: 10), flipped: false) { r in
            color.setFill()
            NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
    }

    // Автозапуск — обычный LaunchAgent, как у adaptive-brightness:
    // SMAppService с ad-hoc подписью ведёт себя непредсказуемо.
    @objc func toggleLogin() {
        let fm = FileManager.default
        let url = App.agentURL
        if fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: url)
        } else {
            let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
            let plist: [String: Any] = [
                "Label": App.agentLabel,
                "ProgramArguments": [exe],
                "RunAtLoad": true,
                "ProcessType": "Interactive",
            ]
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: url)
            }
        }
        refresh()
    }
}

// MARK: - Вход

if CommandLine.arguments.contains("--once") || CommandLine.arguments.contains("-1") {
    runOnce()
}
if CommandLine.arguments.contains("--paired") {
    runPaired()
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
