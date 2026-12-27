import AppKit
import SwiftUI

enum EditorTool: String, CaseIterable, Identifiable {
    case select
    case arrow
    case line
    case rectangle
    case ellipse
    case text
    case highlight
    case counter
    case redaction
    case crop

    var id: String { rawValue }

    var title: String {
        switch self {
        case .select: return "Select"
        case .arrow: return "Arrow"
        case .line: return "Line"
        case .rectangle: return "Rect"
        case .ellipse: return "Ellipse"
        case .text: return "Text"
        case .highlight: return "Highlight"
        case .counter: return "Step"
        case .redaction: return "Redact"
        case .crop: return "Crop"
        }
    }

    var symbol: String {
        switch self {
        case .select: return "cursorarrow"
        case .arrow: return "arrow.up.right"
        case .line: return "line.diagonal"
        case .rectangle: return "rectangle"
        case .ellipse: return "circle"
        case .text: return "textformat"
        case .highlight: return "highlighter"
        case .counter: return "1.circle"
        case .redaction: return "eye.slash"
        case .crop: return "crop"
        }
    }

    var shortcutKey: KeyEquivalent {
        switch self {
        case .select: return "v"
        case .arrow: return "a"
        case .line: return "l"
        case .rectangle: return "r"
        case .ellipse: return "o"
        case .text: return "t"
        case .highlight: return "h"
        case .counter: return "n"
        case .redaction: return "b"
        case .crop: return "c"
        }
    }
}

@MainActor
final class EditorViewModel: ObservableObject {
    @Published var baseImage: CGImage
    @Published var document: AnnotationDocument
    @Published var activeTool: EditorTool = .arrow
    @Published var selectedElementID: UUID?
    @Published var strokeColor: Color = Color(red: 0.96, green: 0.26, blue: 0.21)
    @Published var lineWidth: CGFloat = 4
    @Published var isFilled: Bool = false
    @Published var redactionMode: RedactionMode = .solid
    @Published var redactionIntensity: CGFloat = 0.65
    @Published var textFontSize: CGFloat = 28
    @Published var textHasBackground: Bool = true
    @Published var showBackgroundInspector: Bool = false

    let undoManager = UndoManager()
    private var dragSnapshot: AnnotationDocument?

    var hasRedactions: Bool {
        document.elements.contains {
            if case .redaction = $0.kind { return true }
            return false
        }
    }

    init(baseImage: CGImage, document: AnnotationDocument) {
        self.baseImage = baseImage
        self.document = document
        self.undoManager.groupsByEvent = false
    }

    var currentStyle: AnnotationStyle {
        AnnotationStyle(
            color: CodableColor(nsColor: NSColor(strokeColor)),
            lineWidth: lineWidth,
            isFilled: isFilled,
            opacity: activeTool == .highlight ? 0.55 : 1.0
        )
    }

    var backgroundStyleBinding: Binding<BackgroundStyle> {
        Binding(
            get: { self.document.background ?? .defaultPreset },
            set: { newValue in
                self.document.background = newValue
            }
        )
    }

    func renderedPreview() -> CGImage {
        ImageCompositor.render(baseImage: baseImage, document: document)
    }

    /// Snapshots document state before a continuous drag so one drag = one undo step.
    func beginDragTransaction() {
        if dragSnapshot == nil {
            dragSnapshot = document
        }
    }

    func endDragTransaction(actionName: String) {
        guard let before = dragSnapshot else { return }
        dragSnapshot = nil
        guard before != document else { return }
        registerUndo(from: before, to: document, actionName: actionName)
    }

    /// Removes a just-drawn element when the drag was too small to be on purpose, such as a click.
    func discardIfTooSmall(elementID: UUID, minimumSize: CGFloat) {
        guard let element = document.elements.first(where: { $0.id == elementID }),
              max(element.frame.width, element.frame.height) < minimumSize else { return }
        document.elements.removeAll { $0.id == elementID }
        if selectedElementID == elementID {
            selectedElementID = nil
        }
    }

    func commitMutation(actionName: String, _ mutation: () -> Void) {
        let before = document
        mutation()
        guard before != document else { return }
        registerUndo(from: before, to: document, actionName: actionName)
    }

    func deleteSelectedElement() {
        guard let id = selectedElementID else { return }
        commitMutation(actionName: "Delete Annotation") {
            document.elements.removeAll { $0.id == id }
            selectedElementID = nil
        }
    }

    func clearCrop() {
        commitMutation(actionName: "Reset Crop") {
            document.cropRect = nil
        }
    }

    func undo() {
        undoManager.undo()
    }

    func redo() {
        undoManager.redo()
    }

    private func registerUndo(from oldDoc: AnnotationDocument, to newDoc: AnnotationDocument, actionName: String) {
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { target in
            let current = target.document
            target.document = oldDoc
            target.registerUndo(from: current, to: oldDoc, actionName: actionName)
        }
        undoManager.setActionName(actionName)
        undoManager.endUndoGrouping()
    }
}

/// Converts between canvas points and base image pixels, including when the image is cropped.
struct CanvasMapping {
    let visibleRect: CGRect   // part of the base image on screen, in image pixels
    let displaySize: CGSize

    func imagePoint(from location: CGPoint) -> CGPoint {
        CGPoint(
            x: min(max(visibleRect.minX + location.x / max(displaySize.width, 1) * visibleRect.width, visibleRect.minX), visibleRect.maxX),
            y: min(max(visibleRect.minY + location.y / max(displaySize.height, 1) * visibleRect.height, visibleRect.minY), visibleRect.maxY)
        )
    }

    func viewRect(for rect: CGRect) -> CGRect {
        let scaleX = displaySize.width / max(visibleRect.width, 1)
        let scaleY = displaySize.height / max(visibleRect.height, 1)
        return CGRect(
            x: (rect.minX - visibleRect.minX) * scaleX,
            y: (rect.minY - visibleRect.minY) * scaleY,
            width: rect.width * scaleX,
            height: rect.height * scaleY
        )
    }
}

struct AnnotationCanvasView: View {
    @ObservedObject var viewModel: EditorViewModel

    @State private var activeDragStartPixel: CGPoint?
    @State private var activeDragMode: ActiveDragMode = .none
    @State private var draftElementID: UUID?
    @State private var draftHighlightPoints: [CGPoint] = []
    @State private var draftCropRect: CGRect?
    @State private var editingTextElementID: UUID?
    @State private var editingTextValue: String = ""

    private enum ActiveDragMode {
        case none
        case creatingElement
        case movingElement(id: UUID, originalFrame: CGRect)
        case resizingElement(id: UUID, corner: ResizeCorner, originalFrame: CGRect)
        case cropping
    }

    private enum ResizeCorner {
        case topLeft, topRight, bottomLeft, bottomRight
    }

    var body: some View {
        GeometryReader { geo in
            let rendered = viewModel.renderedPreview()
            let imageW = CGFloat(rendered.width)
            let imageH = CGFloat(rendered.height)
            let fitScale = min(
                (geo.size.width - 32) / max(imageW, 1),
                (geo.size.height - 32) / max(imageH, 1)
            )
            let displayW = imageW * fitScale
            let displayH = imageH * fitScale

            // Interactive editing coordinates map onto the visible (cropped) part of the base image
            let mapping = CanvasMapping(
                visibleRect: ImageCompositor.visibleRect(
                    imageWidth: viewModel.baseImage.width,
                    imageHeight: viewModel.baseImage.height,
                    cropRect: viewModel.document.cropRect
                ),
                displaySize: CGSize(width: displayW, height: displayH)
            )
            let isBackgroundActive = viewModel.document.background?.isEnabled == true

            ZStack {
                Color(nsColor: .windowBackgroundColor)

                ZStack(alignment: .topLeading) {
                    Image(decorative: rendered, scale: 1.0)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: displayW, height: displayH)

                    // Selection handles & crop overlay (shown when editing directly on the base image)
                    if !isBackgroundActive {
                        if let selectedID = viewModel.selectedElementID,
                           let element = viewModel.document.elements.first(where: { $0.id == selectedID }) {
                            let viewRect = mapping.viewRect(for: element.frame)
                            Rectangle()
                                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                                .frame(width: viewRect.width, height: viewRect.height)
                                .offset(x: viewRect.minX, y: viewRect.minY)

                            ForEach(cornerHandles(for: viewRect), id: \.label) { handle in
                                Circle()
                                    .fill(Color.white)
                                    .overlay(Circle().stroke(Color.accentColor, lineWidth: 1.5))
                                    .frame(width: 10, height: 10)
                                    .offset(x: handle.point.x - 5, y: handle.point.y - 5)
                            }
                        }

                        if let crop = draftCropRect ?? (viewModel.activeTool == .crop ? viewModel.document.cropRect : nil) {
                            let cropView = mapping.viewRect(for: crop)
                            Rectangle()
                                .stroke(Color.yellow, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                                .frame(width: cropView.width, height: cropView.height)
                                .offset(x: cropView.minX, y: cropView.minY)
                        }
                    }
                }
                .frame(width: displayW, height: displayH)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { location in
                    guard !isBackgroundActive else { return }
                    let pixelPoint = mapping.imagePoint(from: location)
                    if let hit = viewModel.document.elements.reversed().first(where: { $0.frame.insetBy(dx: -8, dy: -8).contains(pixelPoint) }),
                       case .text(let content, _, _) = hit.kind {
                        viewModel.selectedElementID = hit.id
                        editingTextValue = content
                        editingTextElementID = hit.id
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard !isBackgroundActive else { return }
                            let pixelPoint = mapping.imagePoint(from: value.location)
                            handleDragChanged(at: pixelPoint)
                        }
                        .onEnded { value in
                            guard !isBackgroundActive else { return }
                            let pixelPoint = mapping.imagePoint(from: value.location)
                            // 4 points on screen, in image pixels
                            let minimumSize = 4 * mapping.visibleRect.width / max(displayW, 1)
                            handleDragEnded(at: pixelPoint, minimumSize: minimumSize)
                        }
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(isPresented: Binding(
            get: { editingTextElementID != nil },
            set: { if !$0 { editingTextElementID = nil } }
        )) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Edit Text Annotation")
                    .font(.headline)
                TextField("Annotation text", text: $editingTextValue)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 300)
                HStack {
                    Spacer()
                    Button("Cancel") {
                        editingTextElementID = nil
                    }
                    Button("Apply") {
                        applyTextEdit()
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
        }
    }

    private func cornerHandles(for rect: CGRect) -> [(label: String, point: CGPoint)] {
        [
            ("tl", CGPoint(x: rect.minX, y: rect.minY)),
            ("tr", CGPoint(x: rect.maxX, y: rect.minY)),
            ("bl", CGPoint(x: rect.minX, y: rect.maxY)),
            ("br", CGPoint(x: rect.maxX, y: rect.maxY))
        ]
    }

    private func handleDragChanged(at point: CGPoint) {
        if activeDragStartPixel == nil {
            activeDragStartPixel = point
            beginDrag(at: point)
            return
        }

        guard let start = activeDragStartPixel else { return }

        switch activeDragMode {
        case .none:
            break

        case .movingElement(let id, let originalFrame):
            let dx = point.x - start.x
            let dy = point.y - start.y
            if let idx = viewModel.document.elements.firstIndex(where: { $0.id == id }) {
                viewModel.document.elements[idx].frame = originalFrame.offsetBy(dx: dx, dy: dy)
            }

        case .resizingElement(let id, let corner, let originalFrame):
            if let idx = viewModel.document.elements.firstIndex(where: { $0.id == id }) {
                viewModel.document.elements[idx].frame = resizedFrame(
                    original: originalFrame,
                    corner: corner,
                    to: point
                )
            }

        case .cropping:
            draftCropRect = CGRect(
                x: min(start.x, point.x),
                y: min(start.y, point.y),
                width: abs(point.x - start.x),
                height: abs(point.y - start.y)
            )

        case .creatingElement:
            updateDraftElement(from: start, to: point)
        }
    }

    private func beginDrag(at point: CGPoint) {
        switch viewModel.activeTool {
        case .select:
            if let selectedID = viewModel.selectedElementID,
               let element = viewModel.document.elements.first(where: { $0.id == selectedID }),
               let corner = hitTestCorner(point, in: element.frame) {
                viewModel.beginDragTransaction()
                activeDragMode = .resizingElement(id: selectedID, corner: corner, originalFrame: element.frame)
                return
            }

            if let hit = viewModel.document.elements.reversed().first(where: { $0.frame.insetBy(dx: -12, dy: -12).contains(point) }) {
                viewModel.selectedElementID = hit.id
                viewModel.beginDragTransaction()
                activeDragMode = .movingElement(id: hit.id, originalFrame: hit.frame)
            } else {
                viewModel.selectedElementID = nil
                activeDragMode = .none
            }

        case .crop:
            viewModel.beginDragTransaction()
            activeDragMode = .cropping
            draftCropRect = CGRect(origin: point, size: .zero)

        case .counter:
            viewModel.commitMutation(actionName: "Add Step Counter") {
                let size: CGFloat = 44
                let element = AnnotationElement(
                    frame: CGRect(x: point.x - size / 2, y: point.y - size / 2, width: size, height: size),
                    style: viewModel.currentStyle,
                    kind: .counter
                )
                viewModel.document.elements.append(element)
                viewModel.selectedElementID = element.id
            }
            activeDragMode = .none

        case .text:
            let newID = UUID()
            viewModel.commitMutation(actionName: "Add Text") {
                let element = AnnotationElement(
                    id: newID,
                    frame: CGRect(x: point.x, y: point.y, width: 220, height: 48),
                    style: viewModel.currentStyle,
                    kind: .text(
                        content: "Label",
                        fontSize: viewModel.textFontSize,
                        hasBackground: viewModel.textHasBackground
                    )
                )
                viewModel.document.elements.append(element)
                viewModel.selectedElementID = newID
            }
            editingTextValue = "Label"
            editingTextElementID = newID
            activeDragMode = .none

        case .arrow, .line, .rectangle, .ellipse, .highlight, .redaction:
            viewModel.beginDragTransaction()
            activeDragMode = .creatingElement
            let newID = UUID()
            draftElementID = newID
            draftHighlightPoints = [point]

            let initialKind: AnnotationKind
            var style = viewModel.currentStyle
            switch viewModel.activeTool {
            case .arrow:
                initialKind = .arrow(start: .zero, end: CGPoint(x: 1, y: 1))
            case .line:
                initialKind = .line(start: .zero, end: CGPoint(x: 1, y: 1))
            case .rectangle:
                initialKind = .rectangle
            case .ellipse:
                initialKind = .ellipse
            case .highlight:
                initialKind = .highlight(points: [CGPoint(x: 0.5, y: 0.5)])
                style.color = CodableColor(red: 1.0, green: 0.92, blue: 0.23, alpha: 1.0)
                style.opacity = 0.65
            case .redaction:
                initialKind = .redaction(mode: viewModel.redactionMode, intensity: viewModel.redactionIntensity)
                if viewModel.redactionMode == .solid {
                    style.color = CodableColor(red: 0.08, green: 0.08, blue: 0.1, alpha: 1.0)
                }
                style.opacity = 1.0
            default:
                initialKind = .rectangle
            }

            let element = AnnotationElement(
                id: newID,
                frame: CGRect(origin: point, size: CGSize(width: 2, height: 2)),
                style: style,
                kind: initialKind
            )
            viewModel.document.elements.append(element)
            viewModel.selectedElementID = newID
        }
    }

    private func updateDraftElement(from start: CGPoint, to current: CGPoint) {
        guard let draftID = draftElementID,
              let idx = viewModel.document.elements.firstIndex(where: { $0.id == draftID }) else {
            return
        }

        if viewModel.activeTool == .highlight {
            draftHighlightPoints.append(current)
            let xs = draftHighlightPoints.map(\.x)
            let ys = draftHighlightPoints.map(\.y)
            let minX = xs.min() ?? start.x
            let maxX = xs.max() ?? start.x
            let minY = ys.min() ?? start.y
            let maxY = ys.max() ?? start.y
            let frame = CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
            let normalized = draftHighlightPoints.map { pt in
                CGPoint(
                    x: (pt.x - frame.minX) / frame.width,
                    y: (pt.y - frame.minY) / frame.height
                )
            }
            viewModel.document.elements[idx].frame = frame
            viewModel.document.elements[idx].kind = .highlight(points: normalized)
            return
        }

        let frame = CGRect(
            x: min(start.x, current.x),
            y: min(start.y, current.y),
            width: max(2, abs(current.x - start.x)),
            height: max(2, abs(current.y - start.y))
        )
        viewModel.document.elements[idx].frame = frame

        if viewModel.activeTool == .arrow || viewModel.activeTool == .line {
            let normStart = CGPoint(
                x: (start.x - frame.minX) / frame.width,
                y: (start.y - frame.minY) / frame.height
            )
            let normEnd = CGPoint(
                x: (current.x - frame.minX) / frame.width,
                y: (current.y - frame.minY) / frame.height
            )
            viewModel.document.elements[idx].kind = (viewModel.activeTool == .arrow)
                ? .arrow(start: normStart, end: normEnd)
                : .line(start: normStart, end: normEnd)
        }
    }

    private func handleDragEnded(at point: CGPoint, minimumSize: CGFloat) {
        switch activeDragMode {
        case .movingElement:
            viewModel.endDragTransaction(actionName: "Move Annotation")
        case .resizingElement:
            viewModel.endDragTransaction(actionName: "Resize Annotation")
        case .creatingElement:
            if let draftElementID {
                viewModel.discardIfTooSmall(elementID: draftElementID, minimumSize: minimumSize)
            }
            viewModel.endDragTransaction(actionName: "Add Annotation")
        case .cropping:
            if let crop = draftCropRect, crop.width >= 10, crop.height >= 10 {
                viewModel.document.cropRect = crop.integral
            }
            draftCropRect = nil
            viewModel.endDragTransaction(actionName: "Crop Image")
        case .none:
            break
        }

        activeDragStartPixel = nil
        activeDragMode = .none
        draftElementID = nil
        draftHighlightPoints.removeAll()
    }

    private func hitTestCorner(_ point: CGPoint, in frame: CGRect) -> ResizeCorner? {
        let tolerance: CGFloat = 18
        if hypot(point.x - frame.minX, point.y - frame.minY) <= tolerance { return .topLeft }
        if hypot(point.x - frame.maxX, point.y - frame.minY) <= tolerance { return .topRight }
        if hypot(point.x - frame.minX, point.y - frame.maxY) <= tolerance { return .bottomLeft }
        if hypot(point.x - frame.maxX, point.y - frame.maxY) <= tolerance { return .bottomRight }
        return nil
    }

    private func resizedFrame(original: CGRect, corner: ResizeCorner, to point: CGPoint) -> CGRect {
        var minX = original.minX
        var maxX = original.maxX
        var minY = original.minY
        var maxY = original.maxY

        switch corner {
        case .topLeft:
            minX = point.x; minY = point.y
        case .topRight:
            maxX = point.x; minY = point.y
        case .bottomLeft:
            minX = point.x; maxY = point.y
        case .bottomRight:
            maxX = point.x; maxY = point.y
        }

        return CGRect(
            x: min(minX, maxX),
            y: min(minY, maxY),
            width: max(8, abs(maxX - minX)),
            height: max(8, abs(maxY - minY))
        )
    }

    private func applyTextEdit() {
        guard let id = editingTextElementID,
              let idx = viewModel.document.elements.firstIndex(where: { $0.id == id }) else {
            editingTextElementID = nil
            return
        }
        viewModel.commitMutation(actionName: "Edit Text") {
            viewModel.document.elements[idx].kind = .text(
                content: editingTextValue,
                fontSize: viewModel.textFontSize,
                hasBackground: viewModel.textHasBackground
            )
        }
        editingTextElementID = nil
    }
}
