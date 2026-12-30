import AppKit
import Darwin
import Dispatch
import Foundation

// MARK: - sysctl helpers

private func sysctlString(_ name: String) -> String? {
    var size = 0
    if sysctlbyname(name, nil, &size, nil, 0) != 0 || size <= 0 { return nil }
    var buffer = [CChar](repeating: 0, count: size + 1)
    if sysctlbyname(name, &buffer, &size, nil, 0) != 0 { return nil }
    return String(cString: buffer)
}

private func sysctlInt(_ name: String) -> Int? {
    var value: Int32 = 0
    var size = MemoryLayout<Int32>.size
    if sysctlbyname(name, &value, &size, nil, 0) != 0 { return nil }
    return Int(value)
}

private func expandCPUList(_ spec: String) -> [Int] {
    var result: [Int] = []
    for part in spec.split(separator: ",") {
        let pieces = part.split(separator: "-")
        if pieces.count == 2, let first = Int(pieces[0]), let last = Int(pieces[1]), first <= last {
            result.append(contentsOf: first...last)
        } else if let value = Int(part) {
            result.append(value)
        }
    }
    return result
}

private struct ClusterReading {
    let label: String
    let cores: String
    var usage: Double
    let frequencyGHz: Double
}

private struct BatteryReading {
    let percent: Int?
    let temperatureC: Double?
    let chargeText: String
    let charging: Bool
    let healthPercent: Int?
    let cycleCount: Int?
}

private func parseCPUFreq(_ text: String) -> (clusters: [ClusterReading], total: Double)? {
    let lines = text.split(separator: "\n").map(String.init)
    var busy: [Double] = []
    var clusters: [ClusterReading] = []

    for line in lines {
        if let range = line.range(of: "cpu_busy_pm=") {
            busy = line[range.upperBound...].split(separator: ",").compactMap { Double($0) }
        }
        guard line.hasPrefix("d") else { continue }
        let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 3 else { continue }
        var coresSpec = ""
        var coreName = ""
        var stateKHz = 0.0
        for part in parts {
            if part.hasPrefix("cpus=") {
                coresSpec = String(part.dropFirst(5))
            } else if part.hasPrefix("cores=") {
                coreName = String(part.dropFirst(6))
            } else if part.hasPrefix("state_khz=") {
                stateKHz = Double(part.dropFirst(10)) ?? 0
            }
        }
        guard !coresSpec.isEmpty else { continue }
        let indices = expandCPUList(coresSpec)
        var label = "C"
        if coreName.contains("A510") {
            label = "E"
        } else if coreName.contains("X3") {
            label = "P"
        } else if coreName.contains("A715") || coreName.contains("A710") {
            label = "M"
        }
        var usage = 0.0
        if !indices.isEmpty && !busy.isEmpty {
            let values = indices.compactMap { index -> Double? in
                guard index >= 0, index < busy.count else { return nil }
                return busy[index]
            }
            if !values.isEmpty {
                usage = values.reduce(0, +) / Double(values.count) / 10.0
            }
        }
        clusters.append(ClusterReading(label: label, cores: coresSpec, usage: usage,
                                       frequencyGHz: stateKHz / 1_000_000.0))
    }

    guard !clusters.isEmpty else { return nil }
    let total: Double
    if !busy.isEmpty {
        total = busy.reduce(0, +) / Double(busy.count) / 10.0
    } else {
        total = clusters.map(\.usage).reduce(0, +) / Double(clusters.count)
    }
    return (clusters, total)
}

private func parseThermal(_ text: String) -> [String: Double] {
    var result: [String: Double] = [:]
    for line in text.split(separator: "\n") {
        guard line.hasPrefix("[thermal] ") else { continue }
        let tokens = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        var index = 2
        while index + 1 < tokens.count {
            let name = tokens[index]
            let pair = tokens[index + 1].split(separator: "/")
            if let first = pair.first, let value = Double(first) {
                result[name] = value
            }
            index += 2
        }
    }
    return result
}

private func parseBattery(_ text: String) -> BatteryReading? {
    guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix("battery:") }) else {
        return nil
    }
    var fields: [String: String] = [:]
    for token in line.split(separator: " ", omittingEmptySubsequences: true) {
        let parts = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2 {
            fields[String(parts[0])] = String(parts[1])
        }
    }
    let percent = fields["pct"].flatMap { Int($0) }
    let temperature = fields["temp"].flatMap { Double($0) }.map { $0 / 100.0 }
    let millivolts = fields["mv"].flatMap { Double($0) } ?? 0
    let milliamps = fields["ma"].flatMap { Double($0) } ?? 0
    let watts = abs(millivolts * milliamps) / 1_000_000.0
    let charging = milliamps > 20
    let chargeText: String
    if milliamps > 20 {
        chargeText = String(format: "充电 %.1f W", watts)
    } else if milliamps < -20 {
        chargeText = String(format: "放电 %.1f W", watts)
    } else {
        chargeText = "未充电"
    }
    let cycleCount = fields["cycles"].flatMap { Int($0) }
    let fullCapacity = fields["full"].flatMap { Double($0) } ?? 0
    let designCapacity = fields["design"].flatMap { Double($0) } ?? 0
    let healthPercent: Int?
    if designCapacity > 0 && fullCapacity > 0 {
        healthPercent = max(0, min(100, Int((fullCapacity / designCapacity * 100.0).rounded())))
    } else {
        healthPercent = nil
    }
    return BatteryReading(percent: percent, temperatureC: temperature,
                          chargeText: chargeText, charging: charging,
                          healthPercent: healthPercent, cycleCount: cycleCount)
}

// MARK: - custom drawn widget view

private final class MonitorView: NSView {
    var contextMenu: NSMenu?
    var onToggleCollapse: (() -> Void)?
    var onContentHeightChanged: (() -> Void)?
    var onSelectChargeLimit: ((Int) -> Void)?
    var onSelectOpacity: ((Int) -> Void)?
    var onSelectDockedMode: ((Bool) -> Void)?
    var onResetPosition: (() -> Void)?
    var onQuit: (() -> Void)?
    var isCollapsed = false { didSet { needsDisplay = true } }
    var opacityPercent = 40 { didSet { needsDisplay = true } }
    var isDocked = false
    var isShowingSettings = false { didSet { needsDisplay = true } }

    private var clusters: [ClusterReading] = []
    private var blockUsageSmooth: [Double] = []
    private var haveCPU = false
    private var totalUsage: Double = 0
    private var thermal: [String: Double] = [:]
    private var thermalAvailable = false
    private var battery: BatteryReading?
    private var chargeLimitPercent: Int?
    private var dragStartMouse = NSPoint.zero
    private var dragStartWindowOrigin = NSPoint.zero
    private var dragMoved = false
    private var clickEligible = false
    private var pendingControlAction: (() -> Void)?
    private var headerButtonRect = NSRect.zero
    private var chargeChipRects: [(value: Int, rect: NSRect)] = []
    private var opacityChipRects: [(value: Int, rect: NSRect)] = []
    private var dockChipRect = NSRect.zero
    private var floatChipRect = NSRect.zero
    private var resetRect = NSRect.zero
    private var quitRect = NSRect.zero

    private var isOpaqueWhite: Bool { opacityPercent >= 100 }
    private var primaryText: NSColor {
        isOpaqueWhite
            ? NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 1.0)
            : NSColor(srgbRed: 0.96, green: 0.97, blue: 1.0, alpha: 1.0)
    }
    private var secondaryText: NSColor {
        isOpaqueWhite
            ? NSColor(srgbRed: 0.34, green: 0.36, blue: 0.40, alpha: 1.0)
            : NSColor(srgbRed: 0.78, green: 0.81, blue: 0.87, alpha: 1.0)
    }
    private var accent: NSColor {
        isOpaqueWhite
            ? NSColor(srgbRed: 0.05, green: 0.35, blue: 0.80, alpha: 1.0)
            : NSColor(srgbRed: 0.36, green: 0.64, blue: 1.0, alpha: 1.0)
    }
    private var goodColor: NSColor {
        isOpaqueWhite
            ? NSColor(srgbRed: 0.05, green: 0.50, blue: 0.24, alpha: 1.0)
            : NSColor(srgbRed: 0.40, green: 0.86, blue: 0.60, alpha: 1.0)
    }
    private var warnColor: NSColor {
        isOpaqueWhite
            ? NSColor(srgbRed: 0.72, green: 0.40, blue: 0.00, alpha: 1.0)
            : NSColor(srgbRed: 0.98, green: 0.82, blue: 0.30, alpha: 1.0)
    }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func refresh() {
        let freqText = sysctlString("kern.unixnu_cpufreq") ?? ""
        if let parsed = parseCPUFreq(freqText) {
            if haveCPU, blockUsageSmooth.count == parsed.clusters.count {
                for index in parsed.clusters.indices {
                    blockUsageSmooth[index] += 0.30 * (parsed.clusters[index].usage - blockUsageSmooth[index])
                }
                totalUsage += 0.30 * (parsed.total - totalUsage)
            } else {
                blockUsageSmooth = parsed.clusters.map(\.usage)
                totalUsage = parsed.total
            }
            clusters = zip(parsed.clusters, blockUsageSmooth).map { pair in
                var updated = pair.0
                updated.usage = pair.1
                return updated
            }
            haveCPU = true
        } else {
            clusters = []
            blockUsageSmooth = []
            haveCPU = false
        }

        let displayText = sysctlString("kern.unixnu_disp_diag") ?? ""
        thermal = parseThermal(displayText)
        thermalAvailable = !thermal.isEmpty
        battery = parseBattery(sysctlString("kern.unixnu_charger_diag") ?? "")
        chargeLimitPercent = sysctlInt("kern.unixnu_charge_limit")
        needsDisplay = true
    }

    private func temperatureText(_ value: Double?) -> String {
        guard let value = value else { return "--" }
        return String(format: "%.1f°C", value)
    }

    private func temperatureColor(_ value: Double?) -> NSColor {
        guard let value = value else { return secondaryText }
        if value >= 90 {
            return isOpaqueWhite
                ? NSColor(srgbRed: 0.80, green: 0.15, blue: 0.12, alpha: 1.0)
                : NSColor(srgbRed: 1.0, green: 0.36, blue: 0.30, alpha: 1.0)
        }
        if value >= 80 {
            return isOpaqueWhite
                ? NSColor(srgbRed: 0.83, green: 0.40, blue: 0.00, alpha: 1.0)
                : NSColor(srgbRed: 1.0, green: 0.62, blue: 0.20, alpha: 1.0)
        }
        if value >= 70 {
            return isOpaqueWhite
                ? NSColor(srgbRed: 0.63, green: 0.45, blue: 0.00, alpha: 1.0)
                : NSColor(srgbRed: 0.98, green: 0.82, blue: 0.30, alpha: 1.0)
        }
        return goodColor
    }

    private func maxCPUTemperature() -> Double? {
        ["cpu0-2", "cpu3-6", "cpu7", "cpuss"].compactMap { thermal[$0] }.max()
    }

    func statusBarTitle() -> String {
        let cpuText = haveCPU ? String(format: "CPU %3.0f%%", totalUsage) : "CPU --%"
        let cpuTempText = maxCPUTemperature().map { String(format: "%3.0f°", $0) } ?? " --°"
        let gpuTempText = thermal["gpu"].map { String(format: "%3.0f°", $0) } ?? " --°"
        let percentText = battery?.percent.map { String(format: "%3d%%", $0) } ?? " --%"
        return "\(cpuText) \(cpuTempText) GPU \(gpuTempText) \(percentText)"
    }

    func statusBarToolTip() -> String {
        var parts: [String] = []
        if haveCPU { parts.append(String(format: "CPU %.0f%%", totalUsage)) }
        if let value = maxCPUTemperature() { parts.append(String(format: "CPU 最高 %.1f°C", value)) }
        if let value = thermal["gpu"] { parts.append(String(format: "GPU %.1f°C", value)) }
        if let value = battery?.percent { parts.append("电池 \(value)%") }
        if let limit = chargeLimitPercent, limit > 0 { parts.append("充电上限 \(limit)%") }
        let detail = parts.isEmpty ? "数据读取中" : parts.joined(separator: " · ")
        return "Sheng 系统监控 · \(detail)\n点击展开 / 收起；右键打开菜单"
    }

    private func drawText(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat,
                          font: NSFont, color: NSColor, alignment: NSTextAlignment = .left) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: style,
        ]
        (text as NSString).draw(in: NSRect(x: x, y: y, width: width, height: height),
                                withAttributes: attributes)
    }

    private func drawBar(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat,
                         fraction: Double, color: NSColor) {
        let track = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: width, height: height),
                                 xRadius: height / 2.0, yRadius: height / 2.0)
        let trackColor = isOpaqueWhite
            ? NSColor(calibratedWhite: 0.0, alpha: 0.10)
            : NSColor(calibratedWhite: 1.0, alpha: 0.14)
        trackColor.setFill()
        track.fill()
        let clamped = min(max(fraction, 0.0), 1.0)
        guard clamped > 0.005 else { return }
        let fillWidth = max(height, width * CGFloat(clamped))
        let fill = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: fillWidth, height: height),
                                xRadius: height / 2.0, yRadius: height / 2.0)
        color.setFill()
        fill.fill()
    }

    private func drawHeaderButton(title: String, x: CGFloat, y: CGFloat) -> NSRect {
        let rect = NSRect(x: x, y: y, width: 60, height: 24)
        let path = NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12)
        accent.setFill()
        path.fill()
        drawText(title, x: rect.minX + 4, y: rect.minY + 4, width: rect.width - 8, height: 16,
                 font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                 color: NSColor.white, alignment: .center)
        return rect
    }

    private func drawChip(title: String, rect: NSRect, selected: Bool) {
        let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
        if selected {
            accent.setFill()
            path.fill()
        } else {
            let fill = isOpaqueWhite
                ? NSColor(calibratedWhite: 0.0, alpha: 0.06)
                : NSColor(calibratedWhite: 1.0, alpha: 0.10)
            fill.setFill()
            path.fill()
            let stroke = isOpaqueWhite
                ? NSColor(calibratedWhite: 0.0, alpha: 0.12)
                : NSColor(calibratedWhite: 1.0, alpha: 0.16)
            stroke.setStroke()
            path.lineWidth = 1.0
            path.stroke()
        }
        drawText(title, x: rect.minX + 2, y: rect.minY + 5, width: rect.width - 4, height: 20,
                 font: NSFont.systemFont(ofSize: 12, weight: selected ? .semibold : .medium),
                 color: selected ? NSColor.white : primaryText, alignment: .center)
    }

    private func drawSettings(card: NSRect) {
        let left = card.minX + 14
        let right = card.maxX - 14
        let width = right - left
        let top = card.minY
        let sectionFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let hintFont = NSFont.systemFont(ofSize: 10, weight: .regular)

        drawText("设置", x: left, y: top + 11, width: 160, height: 22,
                 font: NSFont.systemFont(ofSize: 15, weight: .semibold), color: primaryText)
        headerButtonRect = drawHeaderButton(title: "返回", x: right - 60, y: top + 8)

        let currentLimit = chargeLimitPercent ?? 0
        let chargeLabel = currentLimit > 0 ? "充电上限（当前 \(currentLimit)%）" : "充电上限（当前关闭）"
        drawText(chargeLabel, x: left, y: top + 44, width: width, height: 18,
                 font: sectionFont, color: primaryText)
        let chipWidth: CGFloat = 56
        let chipHeight: CGFloat = 28
        let gap: CGFloat = 8
        let chargeValues = [0, 60, 65, 70, 75, 80, 85, 90, 95]
        for (index, value) in chargeValues.enumerated() {
            let row = index / 5
            let col = index % 5
            let rect = NSRect(x: left + CGFloat(col) * (chipWidth + gap),
                              y: top + 68 + CGFloat(row) * (chipHeight + 6),
                              width: chipWidth, height: chipHeight)
            drawChip(title: value == 0 ? "关闭" : "\(value)%", rect: rect, selected: value == currentLimit)
            chargeChipRects.append((value: value, rect: rect))
        }

        drawText("不透明度（100% 白底）", x: left, y: top + 146, width: width, height: 18,
                 font: sectionFont, color: primaryText)
        for (index, value) in stride(from: 10, through: 100, by: 10).enumerated() {
            let row = index / 5
            let col = index % 5
            let rect = NSRect(x: left + CGFloat(col) * (chipWidth + gap),
                              y: top + 170 + CGFloat(row) * (chipHeight + 6),
                              width: chipWidth, height: chipHeight)
            let title = value == 100 ? "白底" : "\(value)%"
            drawChip(title: title, rect: rect, selected: value == opacityPercent)
            opacityChipRects.append((value: value, rect: rect))
        }

        drawText("窗口模式", x: left, y: top + 246, width: width, height: 18,
                 font: sectionFont, color: primaryText)
        let modeWidth = (width - 10) / 2
        dockChipRect = NSRect(x: left, y: top + 266, width: modeWidth, height: 28)
        floatChipRect = NSRect(x: left + modeWidth + 10, y: top + 266, width: modeWidth, height: 28)
        drawChip(title: "停靠到状态栏", rect: dockChipRect, selected: isDocked)
        drawChip(title: "桌面悬浮窗", rect: floatChipRect, selected: !isDocked)

        if !isDocked {
            resetRect = NSRect(x: left, y: top + 310, width: 112, height: 28)
            drawChip(title: "重置位置", rect: resetRect, selected: false)
        } else {
            drawText("点击菜单栏可收起面板", x: left, y: top + 316, width: 160, height: 16,
                     font: hintFont, color: secondaryText)
        }
        quitRect = NSRect(x: right - 92, y: top + 310, width: 92, height: 28)
        drawChip(title: "退出监控", rect: quitRect, selected: false)
    }

    private func drawCollapsed(card: NSRect) {
        let left = card.minX + 16
        let right = card.maxX - 16
        let width = right - left
        let top = card.minY

        let cpuText = haveCPU ? String(format: "CPU %.0f%%", totalUsage) : "CPU --"
        drawText(cpuText, x: left, y: top + 9, width: 180, height: 30,
                 font: NSFont.monospacedDigitSystemFont(ofSize: 22, weight: .bold),
                 color: primaryText)
        let cpuTemp = maxCPUTemperature()
        drawText(temperatureText(cpuTemp), x: right - 104, y: top + 12, width: 104, height: 24,
                 font: NSFont.monospacedDigitSystemFont(ofSize: 17, weight: .semibold),
                 color: temperatureColor(cpuTemp), alignment: .right)

        let gpuText = temperatureText(thermal["gpu"])
        let percentText = battery?.percent.map { "\($0)%" } ?? "--"
        drawText("GPU \(gpuText) · 电池 \(percentText)", x: left, y: top + 44, width: width - 78, height: 18,
                 font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
                 color: secondaryText)
        drawText("点击展开", x: right - 72, y: top + 44, width: 72, height: 18,
                 font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
                 color: accent, alignment: .right)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        headerButtonRect = .zero
        chargeChipRects.removeAll()
        opacityChipRects.removeAll()
        dockChipRect = .zero
        floatChipRect = .zero
        resetRect = .zero
        quitRect = .zero
        let card = bounds.insetBy(dx: 8, dy: 8)
        let cardPath = NSBezierPath(roundedRect: card, xRadius: 18, yRadius: 18)
        let alpha = CGFloat(max(10, min(100, opacityPercent))) / 100.0
        let backgroundColor = isOpaqueWhite
            ? NSColor.white
            : NSColor(srgbRed: 0.07, green: 0.09, blue: 0.13, alpha: alpha)
        backgroundColor.setFill()
        cardPath.fill()
        let borderColor = isOpaqueWhite
            ? NSColor(calibratedWhite: 0.0, alpha: 0.15)
            : NSColor(calibratedWhite: 1.0, alpha: 0.20)
        borderColor.setStroke()
        cardPath.lineWidth = 1.0
        cardPath.stroke()
        if isCollapsed {
            drawCollapsed(card: card)
            return
        }
        if isShowingSettings {
            drawSettings(card: card)
            return
        }

        let left = card.minX + 14
        let right = card.maxX - 14
        let width = right - left
        let top = card.minY

        let titleFont = NSFont.systemFont(ofSize: 15, weight: .semibold)
        let smallFont = NSFont.systemFont(ofSize: 11, weight: .medium)
        let rowFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        let rowMono = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let smallMonoBold = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)

        drawText("系统监控", x: left, y: top + 11, width: 160, height: 22,
                 font: titleFont, color: primaryText)
        headerButtonRect = drawHeaderButton(title: "设置", x: right - 60, y: top + 8)

        let cpuText = haveCPU ? String(format: "%.0f%%", totalUsage) : "--"
        drawText(cpuText, x: left, y: top + 34, width: 140, height: 50,
                 font: NSFont.monospacedDigitSystemFont(ofSize: 38, weight: .bold), color: primaryText)
        drawText("CPU 总占用", x: left + 132, y: top + 51, width: 150, height: 20,
                 font: NSFont.systemFont(ofSize: 12, weight: .medium), color: secondaryText)

        let firstRowY = top + 92
        for (index, cluster) in clusters.prefix(3).enumerated() {
            let y = firstRowY + CGFloat(index) * 23
            drawText("\(cluster.label) \(cluster.cores)", x: left, y: y, width: 50, height: 20,
                     font: rowFont, color: primaryText)
            drawBar(x: left + 52, y: y + 8, width: 64, height: 6,
                    fraction: cluster.usage / 100.0, color: accent)
            drawText(String(format: "%.0f%%", cluster.usage), x: left + 120, y: y,
                     width: 42, height: 20, font: rowMono, color: primaryText, alignment: .right)
            drawText(String(format: "%.2f GHz", cluster.frequencyGHz), x: left + 166, y: y,
                     width: 78, height: 20, font: rowMono, color: secondaryText)
            let value = thermal["cpu\(cluster.cores)"]
            drawText(temperatureText(value), x: right - 64, y: y, width: 64, height: 20,
                     font: smallMonoBold, color: temperatureColor(value), alignment: .right)
        }

        let divider = NSBezierPath()
        divider.move(to: NSPoint(x: left, y: top + 164))
        divider.line(to: NSPoint(x: right, y: top + 164))
        let dividerColor = isOpaqueWhite
            ? NSColor(calibratedWhite: 0.0, alpha: 0.12)
            : NSColor(calibratedWhite: 1.0, alpha: 0.10)
        dividerColor.setStroke()
        divider.lineWidth = 1.0
        divider.stroke()

        let gpuY = top + 173
        drawText("GPU 温度", x: left, y: gpuY, width: 150, height: 20,
                 font: rowFont, color: secondaryText)
        let gpuValue = thermal["gpu"]
        drawText(temperatureText(gpuValue), x: right - 64, y: gpuY, width: 64, height: 20,
                 font: smallMonoBold, color: temperatureColor(gpuValue), alignment: .right)

        let batteryY = top + 197
        if let battery = battery {
            let percentText = battery.percent.map { "\($0)%" } ?? "--"
            let limit = chargeLimitPercent ?? 0
            let atLimit = limit > 0 && (battery.percent ?? 0) >= limit && !battery.charging
            let statusText = atLimit ? "已达上限 \(limit)%" : battery.chargeText
            let leftText = "电池 \(percentText) · \(statusText)"
            drawText(leftText, x: left, y: batteryY, width: 238, height: 20,
                     font: NSFont.systemFont(ofSize: 12, weight: .medium),
                     color: (battery.charging && !atLimit) ? goodColor : primaryText)
            drawText(temperatureText(battery.temperatureC), x: right - 64, y: batteryY,
                     width: 64, height: 20, font: smallMonoBold,
                     color: temperatureColor(battery.temperatureC), alignment: .right)
        } else {
            drawText("电池 --", x: left, y: batteryY, width: 220, height: 20,
                     font: NSFont.systemFont(ofSize: 12, weight: .medium), color: secondaryText)
            drawText("--", x: right - 64, y: batteryY, width: 64, height: 20,
                     font: smallMonoBold, color: secondaryText, alignment: .right)
        }

        let healthY = top + 221
        var healthParts: [String] = []
        if let battery = battery {
            if let health = battery.healthPercent { healthParts.append("健康 \(health)%") }
            if let cycles = battery.cycleCount { healthParts.append("循环 \(cycles) 次") }
        } else {
            healthParts.append("电池健康 --")
        }
        if let limit = chargeLimitPercent {
            healthParts.append(limit > 0 ? "上限 \(limit)%" : "上限关闭")
        } else {
            healthParts.append("上限 --")
        }
        drawText(healthParts.joined(separator: " · "), x: left, y: healthY, width: width - 4, height: 18,
                 font: smallFont, color: secondaryText)

        let footerY = top + 243
        if thermalAvailable {
            drawText("TSENS 实时读数", x: left, y: footerY, width: 180, height: 16,
                     font: smallFont, color: secondaryText)
            let footerHint = isDocked ? "点击菜单栏收起" : "单击折叠 · 拖动移动"
            drawText(footerHint, x: right - 150, y: footerY, width: 150, height: 16,
                     font: NSFont.systemFont(ofSize: 9.5, weight: .regular), color: secondaryText,
                     alignment: .right)
        } else {
            drawText("温度未启用：需要 thermal=1 启动镜像", x: left, y: footerY, width: width, height: 16,
                     font: smallFont, color: warnColor)
        }
    }

    private func toggleSettings() {
        isShowingSettings.toggle()
        onContentHeightChanged?()
    }

    private func controlAction(at point: NSPoint) -> (() -> Void)? {
        guard !isCollapsed else { return nil }
        if headerButtonRect.contains(point) {
            return { [weak self] in self?.toggleSettings() }
        }
        guard isShowingSettings else { return nil }
        for entry in chargeChipRects where entry.rect.contains(point) {
            let value = entry.value
            return { [weak self] in self?.onSelectChargeLimit?(value) }
        }
        for entry in opacityChipRects where entry.rect.contains(point) {
            let value = entry.value
            return { [weak self] in self?.onSelectOpacity?(value) }
        }
        if dockChipRect.contains(point) {
            return { [weak self] in self?.onSelectDockedMode?(true) }
        }
        if floatChipRect.contains(point) {
            return { [weak self] in self?.onSelectDockedMode?(false) }
        }
        if resetRect.contains(point) {
            return { [weak self] in self?.onResetPosition?() }
        }
        if quitRect.contains(point) {
            return { [weak self] in self?.onQuit?() }
        }
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        guard let window = window else { return }
        dragStartMouse = NSEvent.mouseLocation
        dragStartWindowOrigin = window.frame.origin
        dragMoved = false
        clickEligible = event.clickCount == 1
        pendingControlAction = controlAction(at: convert(event.locationInWindow, from: nil))
        if pendingControlAction != nil { clickEligible = false }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window = window else { return }
        guard !isDocked, pendingControlAction == nil else { return }
        let current = NSEvent.mouseLocation
        let dx = current.x - dragStartMouse.x
        let dy = current.y - dragStartMouse.y
        if abs(dx) > 2 || abs(dy) > 2 { dragMoved = true }
        guard dragMoved else { return }
        window.setFrameOrigin(NSPoint(x: dragStartWindowOrigin.x + dx,
                                      y: dragStartWindowOrigin.y + dy))
    }

    override func mouseUp(with event: NSEvent) {
        if let action = pendingControlAction {
            pendingControlAction = nil
            clickEligible = false
            dragMoved = false
            action()
            return
        }
        if clickEligible && !dragMoved {
            onToggleCollapse?()
        }
        clickEligible = false
        dragMoved = false
    }

    override func rightMouseDown(with event: NSEvent) {
        if let menu = contextMenu {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        } else {
            super.rightMouseDown(with: event)
        }
    }
}

// MARK: - application delegate

private final class KeyableWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let windowWidth: CGFloat = 360
    private let expandedHeight: CGFloat = 280
    private let settingsHeight: CGFloat = 372
    private let collapsedHeight: CGFloat = 92
    private let defaultsKey = "ShengMonitor.WindowFrame"
    private let collapsedKey = "ShengMonitor.Collapsed"
    private let opacityKey = "ShengMonitor.Opacity"
    private let dockedKey = "ShengMonitor.StatusBarDocked"

    private var window: NSWindow!
    private var monitorView: MonitorView!
    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private var collapsed = false
    private var opacityPercent = 40
    private var docked = true
    private var cpuSymbolImage: NSImage?
    private var outsideClickMonitor: Any?
    private var resignActiveObserver: NSObjectProtocol?
    private var statusRightClickMonitor: Any?
    private var lastStatusMenuPresentedAt = Date.distantPast

    private var currentExpandedHeight: CGFloat {
        if monitorView != nil && monitorView.isShowingSettings { return settingsHeight }
        return expandedHeight
    }

    private var currentHeight: CGFloat {
        if docked { return currentExpandedHeight }
        return collapsed ? collapsedHeight : currentExpandedHeight
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        collapsed = UserDefaults.standard.bool(forKey: collapsedKey)
        if UserDefaults.standard.object(forKey: dockedKey) != nil {
            docked = UserDefaults.standard.bool(forKey: dockedKey)
        }
        if let savedOpacity = UserDefaults.standard.object(forKey: opacityKey) as? Int {
            opacityPercent = max(10, min(100, savedOpacity))
        }
        monitorView = MonitorView(frame: NSRect(x: 0, y: 0, width: windowWidth, height: currentHeight))
        monitorView.isCollapsed = docked ? false : collapsed
        monitorView.isDocked = docked
        monitorView.opacityPercent = opacityPercent
        monitorView.onContentHeightChanged = { [weak self] in self?.contentHeightDidChange() }
        monitorView.onSelectChargeLimit = { [weak self] value in self?.selectChargeLimitValue(value) }
        monitorView.onSelectOpacity = { [weak self] value in self?.setOpacityValue(value) }
        monitorView.onSelectDockedMode = { [weak self] value in self?.setDockedMode(value) }
        monitorView.onResetPosition = { [weak self] in self?.resetPosition(nil) }
        monitorView.onQuit = { [weak self] in self?.quitApp(nil) }
        if docked {
            monitorView.onToggleCollapse = nil
        } else {
            monitorView.onToggleCollapse = { [weak self] in self?.toggleCollapsed(nil) }
        }
        monitorView.contextMenu = makeMenu()

        window = KeyableWindow(contentRect: NSRect(x: 0, y: 0, width: windowWidth, height: currentHeight),
                               styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = monitorView
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces]
        window.isReleasedWhenClosed = false
        window.delegate = self

        restorePosition()
        monitorView.refresh()

        let timer = Timer(timeInterval: 1.0, target: self, selector: #selector(tick),
                          userInfo: nil, repeats: true)
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        setupStatusItem()
        monitorView.refresh()
        updateStatusItem()
        if !docked {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            window.orderFrontRegardless()
        }
    }

    @objc private func tick() {
        monitorView.refresh()
        if docked { updateStatusItem() }
    }

    private func contentHeightDidChange() {
        guard let window = window else { return }
        let newSize = NSSize(width: windowWidth, height: currentHeight)
        let oldFrame = window.frame
        if docked {
            guard window.isVisible else { return }
            var origin = NSPoint(x: oldFrame.minX, y: oldFrame.maxY - newSize.height)
            if let visible = (window.screen ?? NSScreen.main)?.visibleFrame,
               origin.y < visible.minY + 8 {
                origin.y = visible.minY + 8
            }
            window.setFrame(NSRect(origin: origin, size: newSize), display: true, animate: false)
        } else {
            guard !collapsed else { return }
            var origin = NSPoint(x: oldFrame.maxX - newSize.width, y: oldFrame.maxY - newSize.height)
            var newFrame = NSRect(origin: origin, size: newSize)
            if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(newFrame) }) {
                origin = defaultWindowOrigin()
                newFrame.origin = origin
            }
            window.setFrame(newFrame, display: true, animate: false)
            savePosition()
        }
        monitorView.needsDisplay = true
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if let image = NSImage(systemSymbolName: "cpu", accessibilityDescription: "Sheng 监控") {
                cpuSymbolImage = image
                button.image = image
                button.imagePosition = .imageLeading
            } else {
                button.title = "SYS"
            }
            button.toolTip = "Sheng 系统监控"
        }
        configureStatusItem()
        updateStatusItem()
    }

    private func configureStatusItem() {
        guard let button = statusItem.button else { return }
        if docked {
            statusItem.menu = nil
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            installStatusRightClickMonitor()
        } else {
            removeStatusRightClickMonitor()
            button.target = nil
            button.action = nil
            statusItem.menu = makeMenu()
        }
    }

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }
        if docked {
            button.imagePosition = .imageLeading
            if let image = cpuSymbolImage {
                button.image = image
                button.title = " " + monitorView.statusBarTitle()
            } else {
                button.image = nil
                button.title = "SYS " + monitorView.statusBarTitle()
            }
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            button.toolTip = monitorView.statusBarToolTip()
        } else {
            if let image = cpuSymbolImage {
                button.image = image
                button.imagePosition = .imageOnly
                button.title = ""
            } else {
                button.image = nil
                button.imagePosition = .imageLeading
                button.title = "SYS"
            }
            button.toolTip = "Sheng 系统监控 · 点击打开菜单"
        }
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp
            || (event?.modifierFlags.contains(.control) ?? false)
        if isRightClick {
            if let button = statusItem.button {
                showStatusMenu(from: button)
            }
        } else {
            toggleDockedPanel()
        }
    }

    private func installStatusRightClickMonitor() {
        removeStatusRightClickMonitor()
        statusRightClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.rightMouseDown]) { [weak self] _ in
            let location = NSEvent.mouseLocation
            DispatchQueue.main.async {
                guard let strongSelf = self,
                      strongSelf.docked,
                      let button = strongSelf.statusItem.button,
                      let window = button.window,
                      window.frame.contains(location) else { return }
                strongSelf.showStatusMenu(from: button)
            }
        }
    }

    private func removeStatusRightClickMonitor() {
        if let monitor = statusRightClickMonitor {
            NSEvent.removeMonitor(monitor)
            statusRightClickMonitor = nil
        }
    }

    private func showStatusMenu(from button: NSStatusBarButton) {
        let now = Date()
        guard now.timeIntervalSince(lastStatusMenuPresentedAt) > 0.3 else { return }
        lastStatusMenuPresentedAt = now
        let menu = makeMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        if docked {
            let panelItem = NSMenuItem(title: "展开 / 收起状态栏面板", action: #selector(toggleDockedPanelAction(_:)), keyEquivalent: "")
            panelItem.target = self
            menu.addItem(panelItem)
        } else {
            let toggle = NSMenuItem(title: "显示 / 隐藏监控窗口", action: #selector(toggleWindow(_:)), keyEquivalent: "")
            toggle.target = self
            menu.addItem(toggle)
            let reset = NSMenuItem(title: "重置窗口位置", action: #selector(resetPosition(_:)), keyEquivalent: "")
            reset.target = self
            menu.addItem(reset)
            let collapseItem = NSMenuItem(title: "折叠 / 展开小窗", action: #selector(toggleCollapsed(_:)), keyEquivalent: "")
            collapseItem.target = self
            menu.addItem(collapseItem)
        }
        let dockItem = NSMenuItem(title: "停靠到状态栏（点击展开）", action: #selector(toggleDockedMode(_:)), keyEquivalent: "")
        dockItem.target = self
        dockItem.state = docked ? .on : .off
        menu.addItem(dockItem)
        let opacityItem = NSMenuItem(title: "不透明度（越高越实）", action: nil, keyEquivalent: "")
        let opacityMenu = NSMenu(title: "不透明度")
        for value in stride(from: 10, through: 100, by: 10) {
            let title = value == 100 ? "100%（白底）" : "\(value)%"
            let item = NSMenuItem(title: title, action: #selector(selectOpacity(_:)), keyEquivalent: "")
            item.target = self
            item.tag = value
            item.state = (value == opacityPercent) ? .on : .off
            opacityMenu.addItem(item)
        }
        opacityItem.submenu = opacityMenu
        menu.addItem(opacityItem)
        menu.addItem(NSMenuItem.separator())
        let currentLimit = sysctlInt("kern.unixnu_charge_limit") ?? 0
        let chargeTitle = currentLimit > 0 ? "充电上限（当前 \(currentLimit)%）" : "充电上限（当前关闭）"
        let chargeItem = NSMenuItem(title: chargeTitle, action: nil, keyEquivalent: "")
        let chargeMenu = NSMenu(title: "充电上限")
        let offItem = NSMenuItem(title: "关闭（恢复满充）", action: #selector(selectChargeLimit(_:)), keyEquivalent: "")
        offItem.target = self
        offItem.tag = 0
        offItem.state = currentLimit == 0 ? .on : .off
        chargeMenu.addItem(offItem)
        chargeMenu.addItem(NSMenuItem.separator())
        for value in stride(from: 60, through: 95, by: 5) {
            let item = NSMenuItem(title: "\(value)%", action: #selector(selectChargeLimit(_:)), keyEquivalent: "")
            item.target = self
            item.tag = value
            item.state = currentLimit == value ? .on : .off
            chargeMenu.addItem(item)
        }
        chargeItem.submenu = chargeMenu
        menu.addItem(chargeItem)
        menu.addItem(NSMenuItem.separator())
        let quit = NSMenuItem(title: "退出监控", action: #selector(quitApp(_:)), keyEquivalent: "")
        quit.target = self
        menu.addItem(quit)
        return menu
    }

    private func defaultWindowOrigin() -> NSPoint {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            return NSPoint(x: 80, y: 80)
        }
        let visible = screen.visibleFrame
        return NSPoint(x: visible.maxX - windowWidth - 24, y: visible.maxY - currentHeight - 24)
    }

    private func restorePosition() {
        let size = NSSize(width: windowWidth, height: currentHeight)
        if let saved = UserDefaults.standard.string(forKey: defaultsKey) {
            let oldFrame = NSRectFromString(saved)
            if oldFrame.size.width > 0 && oldFrame.size.height > 0 {
                let anchored = NSRect(x: oldFrame.maxX - size.width,
                                      y: oldFrame.maxY - size.height,
                                      width: size.width, height: size.height)
                if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(anchored) }) {
                    window.setFrame(anchored, display: false)
                    return
                }
            }
        }
        window.setFrame(NSRect(origin: defaultWindowOrigin(), size: size), display: false)
    }

    @objc private func toggleWindow(_ sender: Any?) {
        guard let window = window else { return }
        guard !docked else {
            toggleDockedPanel()
            return
        }
        if window.isVisible {
            window.orderOut(nil)
        } else {
            if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(window.frame) }) {
                window.setFrameOrigin(defaultWindowOrigin())
            }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            window.orderFrontRegardless()
        }
    }

    @objc private func toggleCollapsed(_ sender: Any?) {
        guard let window = window else { return }
        guard !docked else { return }
        monitorView.isShowingSettings = false
        collapsed.toggle()
        UserDefaults.standard.set(collapsed, forKey: collapsedKey)
        monitorView.isCollapsed = collapsed
        let newSize = NSSize(width: windowWidth, height: currentHeight)
        let oldFrame = window.frame
        var origin = NSPoint(x: oldFrame.maxX - newSize.width,
                             y: oldFrame.maxY - newSize.height)
        var newFrame = NSRect(origin: origin, size: newSize)
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(newFrame) }) {
            origin = defaultWindowOrigin()
            newFrame.origin = origin
        }
        window.setFrame(newFrame, display: true, animate: true)
        monitorView.refresh()
        savePosition()
        window.orderFrontRegardless()
    }

    @objc private func toggleDockedMode(_ sender: Any?) {
        setDockedMode(!docked)
    }

    @objc private func toggleDockedPanelAction(_ sender: Any?) {
        toggleDockedPanel()
    }

    private func setDockedMode(_ value: Bool) {
        guard value != docked else { return }
        if value {
            savePosition()
            hideDockedPanel()
            docked = true
            UserDefaults.standard.set(true, forKey: dockedKey)
            monitorView.isDocked = true
            monitorView.isCollapsed = false
            monitorView.isShowingSettings = false
            monitorView.onToggleCollapse = nil
            window.orderOut(nil)
            configureStatusItem()
            updateStatusItem()
            monitorView.refresh()
        } else {
            hideDockedPanel()
            docked = false
            UserDefaults.standard.set(false, forKey: dockedKey)
            monitorView.isDocked = false
            monitorView.isShowingSettings = false
            monitorView.isCollapsed = collapsed
            monitorView.onToggleCollapse = { [weak self] in self?.toggleCollapsed(nil) }
            configureStatusItem()
            updateStatusItem()
            let size = NSSize(width: windowWidth, height: currentHeight)
            window.setFrame(NSRect(origin: window.frame.origin, size: size), display: false)
            restorePosition()
            monitorView.refresh()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            window.orderFrontRegardless()
        }
    }

    private func toggleDockedPanel() {
        guard docked else { return }
        if window.isVisible {
            hideDockedPanel()
        } else {
            showDockedPanel()
        }
    }

    private func showDockedPanel() {
        guard docked, let button = statusItem.button else { return }
        let buttonWindow = button.window
        let rectInWindow = button.convert(button.bounds, to: nil)
        let buttonRect = buttonWindow?.convertToScreen(rectInWindow) ?? NSRect.zero
        let screen = buttonWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 720)
        let width = windowWidth
        monitorView.isDocked = true
        monitorView.onToggleCollapse = nil
        monitorView.isCollapsed = false
        monitorView.isShowingSettings = false
        let height = currentHeight
        var x = visible.maxX - width - 8
        if buttonRect.width > 0 {
            x = buttonRect.maxX - width
        }
        x = min(max(x, visible.minX + 8), visible.maxX - width - 8)
        let y = visible.maxY - height - 6
        window.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
        monitorView.refresh()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        installDockedDismissObservers()
        updateStatusItem()
    }

    private func hideDockedPanel() {
        removeDockedDismissObservers()
        if let window = window, window.isVisible {
            window.orderOut(nil)
        }
    }

    private func installDockedDismissObservers() {
        removeDockedDismissObservers()
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let strongSelf = self, strongSelf.docked else { return }
            strongSelf.hideDockedPanel()
        }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            DispatchQueue.main.async {
                self?.hideDockedPanel()
            }
        }
    }

    private func removeDockedDismissObservers() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
        if let observer = resignActiveObserver {
            NotificationCenter.default.removeObserver(observer)
            resignActiveObserver = nil
        }
    }

    @objc private func selectOpacity(_ sender: Any?) {
        guard let item = sender as? NSMenuItem else { return }
        setOpacityValue(item.tag)
    }

    private func setOpacityValue(_ value: Int) {
        opacityPercent = max(10, min(100, value))
        UserDefaults.standard.set(opacityPercent, forKey: opacityKey)
        monitorView.opacityPercent = opacityPercent
        DispatchQueue.main.async { [weak self] in
            self?.refreshMenus()
        }
    }

    private func refreshMenus() {
        monitorView.contextMenu = makeMenu()
        if statusItem != nil && !docked {
            statusItem.menu = makeMenu()
        }
    }

    @objc private func resetPosition(_ sender: Any?) {
        guard let window = window else { return }
        window.setFrameOrigin(defaultWindowOrigin())
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
    }

    private func showAlert(_ title: String, _ detail: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = .informational
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    @objc private func selectChargeLimit(_ sender: Any?) {
        guard let item = sender as? NSMenuItem else { return }
        selectChargeLimitValue(item.tag)
    }

    private func selectChargeLimitValue(_ value: Int) {
        let current = sysctlInt("kern.unixnu_charge_limit") ?? 0
        if value == current {
            monitorView.refresh()
            return
        }
        applyChargeLimit(value)
    }

    private func applyChargeLimit(_ value: Int) {
        let helperPath = "/usr/local/libexec/sheng-charge-limit"
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            showAlert("尚未安装充电控制组件", "请重新运行 monitor-install 安装脚本；它会安装辅助程序并启用开机自动应用。")
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        let source = "do shell script \"/usr/local/libexec/sheng-charge-limit set \(value)\" with administrator privileges"
        guard let script = NSAppleScript(source: source) else {
            showAlert("无法启动授权", "系统无法创建 AppleScript。")
            return
        }
        var errorInfo: NSDictionary?
        _ = script.executeAndReturnError(&errorInfo)
        if let errorInfo = errorInfo {
            let number = (errorInfo["NSAppleScriptErrorNumber"] as? Int) ?? 0
            if number != -128 {
                let detail = (errorInfo["NSAppleScriptErrorMessage"] as? String) ?? "未知错误"
                showAlert("设置充电上限失败", detail)
            }
            return
        }
        monitorView.refresh()
        if docked { updateStatusItem() }
        if value == 0 {
            showAlert("已恢复满充", "充电上限已关闭，后台配置也已更新；重启后仍保持满充。")
        } else {
            showAlert("已启用 \(value)% 充电上限", "充电上限已写入后台配置；重启后会由 launchd 自动应用。")
        }
    }

    @objc private func quitApp(_ sender: Any?) {
        NSApp.terminate(nil)
    }

    func windowDidMove(_ notification: Notification) {
        savePosition()
    }

    private func savePosition() {
        guard !docked, let window = window else { return }
        UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: defaultsKey)
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        removeDockedDismissObservers()
        removeStatusRightClickMonitor()
        UserDefaults.standard.set(collapsed, forKey: collapsedKey)
        UserDefaults.standard.set(opacityPercent, forKey: opacityKey)
        savePosition()
    }
}

private let app = NSApplication.shared
private let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
