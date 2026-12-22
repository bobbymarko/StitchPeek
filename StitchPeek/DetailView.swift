import StitchKit
import SwiftUI

/// The viewer for one design: canvas, inspector, scrubber. Always a tab of its own.
struct DetailView: View {
    let openDesign: OpenDesign
    @State private var showsInspector = true

    /// 60 Hz drive for the stitch scrubber's playback.
    private let tick = Timer.publish(every: 1.0 / 60.0, on: .main, in: .common).autoconnect()

    private var model: ViewerModel { openDesign.model }

    var body: some View {
        DesignCanvasView(model: model)
            .frame(minWidth: 320, minHeight: 240)
            .safeAreaInset(edge: .bottom, spacing: 0) { scrubber }
            .toolbar { toolbarContent }
            .inspector(isPresented: $showsInspector) {
                InspectorView(model: model, fileURL: openDesign.url)
                    .inspectorColumnWidth(min: 240, ideal: 280, max: 380)
            }
            .navigationTitle(openDesign.displayName)
            .navigationSubtitle("\(model.design.stitchCount.formatted()) stitches")
            // Nothing to go back to: the batch's index, if there is one, is its own tab.
            .navigationBarBackButtonHidden()
            .onReceive(tick) { _ in model.advancePlayback() }
            .onChange(of: model.isMarkingUp) { _, on in if on { showsInspector = true } }
            .background(hiddenShortcuts)
    }

    // MARK: - Scrubber

    private var scrubber: some View {
        HStack(spacing: 12) {
            Button {
                model.togglePlayback()
            } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 14)
            }
            .help(model.isPlaying ? "Pause" : "Watch the design stitch out")

            Slider(
                value: Binding(
                    get: { Double(model.stitchesShown) },
                    set: { model.stitchesShown = Int($0) }
                ),
                in: 0...Double(max(model.design.stitchCount, 1))
            )

            Text("\(model.stitchesShown.formatted()) / \(model.design.stitchCount.formatted())")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 130, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup {
            Button("Zoom Out", systemImage: "minus.magnifyingglass") { model.zoomOut() }
                .help("Zoom out (⌘−)")

            Button("Zoom In", systemImage: "plus.magnifyingglass") { model.zoomIn() }
                .help("Zoom in (⌘+)")

            Button("Fit", systemImage: "arrow.up.left.and.arrow.down.right") { model.fit() }
                .help("Fit to window (⌘0)")

            Button("100%", systemImage: "1.magnifyingglass") { model.actualSize() }
                .help("Actual size — one point per 0.1 mm (⌘1)")

            Text("\(model.zoomPercent)%")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 52)

            Toggle(isOn: Bindable(ThreadLookSetting.shared).isRealistic) {
                Label("3D Thread", systemImage: "cube")
            }
            .help("Draw stitches as thread, or as thin lines (⌘3)")

            Toggle(isOn: Binding(get: { model.showsJumps }, set: { model.showsJumps = $0 })) {
                Label("Jumps", systemImage: "arrow.triangle.branch")
            }
            .help("Show jump stitches (J)")

            Menu {
                Button("Export Report as PDF…") { export(.pdf) }
                Button("Export View as PNG…") { export(.png) }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .help("Export this design (⌘E)")

            Toggle(isOn: Binding(
                get: { model.isMarkingUp },
                set: { model.isMarkingUp = $0; if $0 { showsInspector = true } }
            )) {
                Label("Markup", systemImage: "mappin.and.ellipse")
            }
            .help("Mark up the design for the embroidery agent: click to pin a spot, drag to box an area (⇧⌘M)")
        }
    }

    private func export(_ format: Exporter.Format) {
        Exporter.export(
            model: model,
            suggestedName: openDesign.displayName + (format == .pdf ? ".pdf" : ".png"),
            documentName: openDesign.filename,
            format: format
        )
    }

    /// Keyboard shortcuts, parked on zero-sized buttons so they work whenever this window is
    /// key without needing focused-value plumbing up into the app's command menus.
    private var hiddenShortcuts: some View {
        ZStack {
            // ⌘0 / ⌘1 / ⌘+ / ⌘− live in the View menu (AppCommands.swift). J stays here,
            // scoped to this window, so it never fires while typing into a sheet.
            Button("") { model.showsJumps.toggle() }
                .keyboardShortcut("j", modifiers: [])
            Button("") { export(.pdf) }
                .keyboardShortcut("e", modifiers: .command)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
    }
}
