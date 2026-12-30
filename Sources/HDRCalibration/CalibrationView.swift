import SwiftUI

private func decimal(_ value: Double, _ digits: Int = 1) -> String {
    String(format: "%.*f", digits, value)
}

private struct GroupPanel<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(.horizontal, 15).frame(maxWidth: .infinity, alignment: .leading)
            .background(.background, in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).stroke(.primary.opacity(0.12), lineWidth: 1))
    }
}

private struct FieldRow<Value: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var value: Value
    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                if let subtitle { Text(subtitle).font(.callout).foregroundStyle(.secondary) }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 2)
            value
        }.padding(.vertical, 11).frame(minHeight: 43)
    }
}

private struct LevelBar: View {
    let label: String
    let value: Double?
    let color: Color
    var reference: Double?
    var target: Double { reference == nil ? 0.50 : 0.9 }
    var ratio: Double {
        guard let value else { return 0 }
        let part = reference.map { target * value / max(1, $0) } ?? (0.5 + value / 40)
        return min(1, max(0, part))
    }
    var text: String {
        guard let value else { return "—" }
        if reference != nil { return decimal(value) + " nits" }
        return abs(value) < 0.05 ? "0.0%" : String(format: "%+.1f%%", value)
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(label).frame(width: 73, alignment: .leading)
            GeometryReader { box in
                let w = box.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(.primary.opacity(0.08))
                    if value != nil {
                        Capsule().fill(color).frame(width: w * ratio)
                        Circle().fill(color)
                            .overlay(Circle().stroke(.background, lineWidth: 2))
                            .frame(width: 12, height: 12).offset(x: w * ratio - 6)
                    }
                    Rectangle().fill(.primary).frame(width: 1.5, height: 19)
                        .offset(x: w * target)
                }
                .frame(height: 10)
                .animation(.easeOut(duration: 0.16), value: ratio)
            }.frame(height: 10)
            Text(text).monospacedDigit().frame(width: 83, alignment: .trailing)
        }
        .frame(height: 22)
        .accessibilityElement(children: .combine)
    }
}

struct CalibrationView: View {
    @ObservedObject var model: CalibrationModel

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    switch model.step {
                    case .equipment: equipment
                    case .adjust: adjustment
                    case .targets: targets
                    case .running: running
                    case .review: review
                    case .done: done
                    }
                    if !model.message.isEmpty {
                        Label(model.message, systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        if let url = model.diagnostics {
                            Button("Show in Folder") { model.reveal(url) }.buttonStyle(.link)
                        }
                    }
                }
                .padding(.horizontal, 24).padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            Divider()
            footer.padding(.horizontal, 21).frame(height: 60)
        }
        .frame(minWidth: 380, idealWidth: 564, maxWidth: 564, minHeight: 300, idealHeight: 514, maxHeight: 514)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func header(_ phase: String, _ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(model.step == .done ? "Calibration complete" : "\(model.step.rawValue + 1) of 5   ·   \(phase)")
                    .fontWeight(.medium)
                Spacer()
                if model.step != .equipment, let screen = model.screen {
                    Text(screen.name).lineLimit(1)
                }
            }.font(.callout).foregroundStyle(.secondary)
            Text(title).font(.system(size: 23, weight: .bold)).tracking(-0.45)
            Text(detail).foregroundStyle(.secondary).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var equipment: some View {
        let reason: String = {
            guard let screen = model.screen else {
                return model.screens.isEmpty ? "Connect an external display." : "Select the display to measure."
            }
            if screen.mirrored { return "Turn off display mirroring." }
            switch screen.range {
            case .hdr: return "HDR enabled"
            case .sdr: return "Enable HDR in macOS Displays."
            case .unknown: return "Checking HDR mode…"
            }
        }()
        return Group {
            header("Equipment", "Prepare the display", "Warm up the display, choose its HDR picture mode and turn off automatic brightness changes.")
            GroupPanel {
                FieldRow(title: "Display", subtitle: reason) {
                    if model.screens.count > 1 {
                        Picker("Display", selection: $model.displayID) {
                            if model.displayID.isEmpty { Text("Choose a display…").tag("") }
                            ForEach(model.screens) { d in Text(d.name).tag(d.id) }
                        }.frame(width: 241).labelsHidden()
                    } else { Text(model.screen?.name ?? "None detected") }
                }
                Divider()
                FieldRow(title: "Colorimeter") {
                    if model.meters.count > 1 {
                        Picker("Colorimeter", selection: $model.meterID) {
                            Text("Choose a meter…").tag("")
                            ForEach(model.meters) { meter in Text(meter.id).tag(meter.id) }
                        }.frame(width: 241).labelsHidden()
                    } else {
                        Text(model.meter?.name ?? (model.busy ? "Searching…" : model.tools == nil ? "Requires ArgyllCMS" : "No compatible meter"))
                    }
                }
                Divider()
                FieldRow(title: "Meter correction", subtitle: "Match the panel or backlight") {
                    Picker("Meter correction", selection: $model.technology) {
                        Text("Choose a correction…").tag("")
                        ForEach(groups, id: \.self) { group in
                            Section(group) {
                                ForEach(model.choices.filter { $0.group == group }) { item in
                                    Text(item.title).tag(item.key)
                                }
                            }
                        }
                    }.frame(width: 241).labelsHidden().disabled(model.meter == nil)
                }
                Divider()
                FieldRow(title: "ArgyllCMS") {
                    if let tool = model.tools {
                        Label(tool.version, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green).help(tool.executable.path)
                    } else { Text(model.busy ? "Checking…" : "Required") }
                }
            }.disabled(model.busy)
            if model.screen?.range == .sdr || model.screen?.mirrored == true {
                Button("Open Displays Settings…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }.buttonStyle(.link)
            } else if model.tools != nil && model.meters.isEmpty && !model.busy {
                hint("Connect a compatible colorimeter, close other meter software, then click Refresh.")
            } else {
                hint("Place the exposed lens flat against the center of the display with the diffuser moved aside.")
            }
        }
    }

    private var groups: [String] {
        model.choices.reduce(into: [String]()) { if !$0.contains($1.group) { $0.append($1.group) } }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
    }

    private var adjustment: some View {
        let r = model.reading
        let xyz = r?.xy ?? []
        let deltas = r?.rgb ?? []
        let names = ["Red", "Green", "Blue"]
        let colors = [Color(red: 0.81, green: 0.28, blue: 0.25),
                      Color(red: 0.12, green: 0.58, blue: 0.34),
                      Color(red: 0.2, green: 0.46, blue: 0.82)]
        return Group {
            header("Monitor adjustment", "Adjust brightness and white point",
                   "Use the monitor’s controls to center the RGB bars near D65. Keep brightness high while preserving detail in the brightest steps.")
            GroupPanel {
                VStack(spacing: 9) {
                    HStack {
                        Text("Low")
                        Spacer()
                        Text("Target")
                        Spacer()
                        Text("High")
                    }.padding(.leading, 83).padding(.trailing, 93).font(.caption).foregroundStyle(.secondary)
                    ForEach(0..<3, id: \.self) { i in
                        LevelBar(label: names[i], value: deltas.count == 3 ? deltas[i] : nil, color: colors[i])
                    }
                    Divider().padding(.vertical, 1)
                    LevelBar(label: "Brightness", value: r?.nits, color: .secondary, reference: r?.reference ?? 1)
                    HStack {
                        if xyz.count == 2 {
                            Text("White xy  \(decimal(xyz[0], 4)) / \(decimal(xyz[1], 4))")
                            Spacer()
                            Text("Scan peak  \(decimal(r?.reference ?? 0)) nits")
                        } else {
                            ProgressView().controlSize(.small)
                            Text("Scanning brightness… \(model.scanCount) of \(model.scanTotal)")
                            Spacer()
                        }
                    }.font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }.padding(.vertical, 14)
            }
            HStack {
                hint("If the controls are locked, continue as is.")
                Spacer()
                Button("Recheck Peak") { model.recheck() }.buttonStyle(.link).disabled(!model.canAdvance)
            }
            if let r {
                Text(advice(r)).font(.callout).padding(.horizontal, 12).padding(.vertical, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background((r.clipped == true ? Color.orange : .accentColor).opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func advice(_ r: EngineEvent) -> String {
        if r.clipped == true { return "The brightest steps look alike. Try lowering contrast and recheck the peak." }
        if let rgb = r.rgb, let i = rgb.indices.max(by: { abs(rgb[$0]) < abs(rgb[$1]) }), abs(rgb[i]) > 3 {
            let name = ["red", "green", "blue"][i]
            return "White is \(rgb[i] > 0 ? "high" : "low") in \(name). Adjust that channel slightly and watch the balance."
        }
        return "White is close to D65. The software will refine it during calibration."
    }


    private func input(_ title: String, _ subtitle: String, _ placeholder: String, _ text: Binding<String>) -> some View {
        FieldRow(title: title, subtitle: subtitle) {
            HStack(spacing: 8) {
                TextField(placeholder, text: text)
                    .multilineTextAlignment(.trailing).textFieldStyle(.roundedBorder)
                    .frame(width: 89).accessibilityLabel(title)
                Text("nits").foregroundStyle(.secondary)
            }
        }
    }

    private var targets: some View {
        Group {
            header("Luminance", "Set paper white and peak",
                   "Paper white sets the brightness of normal desktop white. Leave the peak on Auto to use the available range for HDR highlights.")
            GroupPanel {
                FieldRow(title: "Measured brightness", subtitle: "Before software correction") {
                    Text("\(decimal(model.reading?.nits ?? 0)) nits").monospacedDigit()
                }
                Divider()
                input("Paper white", "SDR white on the HDR desktop", "105", $model.paper)
                Divider()
                input("Peak limit", "Leave blank for Auto", "Auto", $model.peak)
            }
            if let error = model.targetError { Label(error, systemImage: "exclamationmark.triangle").font(.callout) }
            else { hint(model.targetDescription) }
            hint("Allow about 12 minutes. Keep the meter in place, leave the monitor controls unchanged and avoid moving content near the patch.")
        }
    }

    private var running: some View {
        let n = model.progress
        let description = n < 344 ? "The meter is reading an uncorrected patch above the desktop filter." :
            n < 432 ? "The app builds a preview and refines the gray and color response." :
            "The meter checks 24 patches through the finished correction. These readings are separate from the fit."
        return Group {
            header("Calibration", model.progressText, description)
            VStack(spacing: 8) {
                ProgressView(value: Double(n), total: 456)
                HStack {
                    Text("\(n) of 456 readings").monospacedDigit()
                    Spacer()
                    Text(n < 156 ? "Initial readings" : n < 344 ? "Adaptive readings" : n < 432 ? "Fit and feedback" : "Verification")
                }.font(.callout).foregroundStyle(.secondary)
            }.padding(.vertical, 8)
            GroupPanel {
                FieldRow(title: "Paper white") { Text("\(model.paper) nits") }
                Divider()
                FieldRow(title: "Peak limit") { Text(model.peak.isEmpty ? "Auto" : "\(model.peak) nits") }
            }
            hint("Keep the meter still. If another window covers the center, the app waits for it to clear and repeats the reading.")
        }
    }

    private func metric(_ label: String, _ value: Double?, _ unit: String, _ places: Int = 1) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).foregroundStyle(.secondary).font(.callout)
            Text(decimal(value ?? 0, places)).font(.title.bold()).monospacedDigit()
            Text(unit).font(.callout)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var review: some View {
        let result = model.result
        let xy = result?.xy ?? []
        return Group {
            header("Review", "Review the correction", "The corrected display passed the 24-patch check. Save this result to use it for the HDR desktop.")
            GroupPanel {
                HStack {
                    metric("Paper white", result?.nits, "nits")
                    Divider()
                    metric("Peak white", result?.peak, "nits")
                    Divider()
                    metric("Median error", result?.median, "ΔEITP", 2)
                }.padding(.vertical, 13).frame(height: 100)
                Divider()
                FieldRow(title: "White point", subtitle: "Measured xy") {
                    if xy.count == 2 { Text("\(decimal(xy[0], 4)) / \(decimal(xy[1], 4))").monospacedDigit() }
                }
                Divider()
                FieldRow(title: "Black") { Text("\(decimal(result?.black ?? 0, 3)) nits") }
            }
            hint("The preset, measurement data and verification report will stay together in Application Support. The SDR profile is kept separately.")
        }
    }

    private var done: some View {
        Group {
            header("Complete", "HDR correction applied", "The menu app remembers this correction for this display in HDR mode. You can disconnect the meter and quit HDR Calibration.")
            GroupPanel {
                FieldRow(title: model.saved?.lastPathComponent ?? "Saved preset") {
                    Button("Show in Folder") { model.reveal(model.saved) }
                }
            }
            hint("The measurements and verification report are in the same folder. Keep the original file in place while the menu app is using it.")
            Button("Open Verification Report") {
                if let file = model.saved { NSWorkspace.shared.open(file.deletingLastPathComponent().appendingPathComponent("Verification.html")) }
            }.buttonStyle(.link)
        }
    }

    private var footer: some View {
        HStack {
            switch model.step {
            case .equipment:
                Button("Refresh") { model.refreshEquipment() }.disabled(model.busy)
            case .adjust:
                Button("Back") { model.abort() }.keyboardShortcut(.cancelAction)
            case .targets:
                Button("Back") { model.startAdjustment() }.disabled(model.busy)
            case .running, .review:
                Button("Cancel") { if model.confirmStop() { model.abort() } }
                    .disabled(model.busy).keyboardShortcut(.cancelAction)
            case .done:
                Button("New Calibration") { model.newCalibration() }
            }
            Spacer()
            if model.busy {
                ProgressView().controlSize(.small)
                Text(model.activity).font(.callout).foregroundStyle(.secondary)
            }
            Group {
                switch model.step {
                case .equipment:
                    if model.tools == nil && !model.busy && !model.choices.isEmpty {
                        Button("Get ArgyllCMS…") { model.getTools() }
                    } else { Button("Check Display") { model.prepare() }.disabled(!model.canBegin) }
                case .adjust:
                    Button("Continue") { model.finishAdjustment() }.disabled(!model.canAdvance)
                case .targets:
                    Button("Start Calibration") { model.measure() }.disabled(model.targetError != nil)
                case .running: EmptyView()
                case .review: Button("Save and Apply") { model.save() }
                case .done: Button("Done") { NSApp.terminate(nil) }
                }
            }.disabled(model.busy).keyboardShortcut(.defaultAction)
        }
    }
}
