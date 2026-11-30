// Minimal SwiftUI stand-in for type-checking the app on Linux.
// Signatures follow the real framework closely; bodies do nothing.
@_exported import Foundation
@_exported import UIKit
@_exported import Combine
@_exported import UniformTypeIdentifiers

public protocol View {
    associatedtype Body: View
    @ViewBuilder var body: Self.Body { get }
}
extension Never: View { public var body: Never { fatalError() } }
public struct EmptyView: View { public init() {}; public var body: Never { fatalError() } }
public struct TupleView<T>: View { public init(_ v: T) {}; public var body: Never { fatalError() } }
public struct AnyView: View { public init<V: View>(_ v: V) {}; public var body: Never { fatalError() } }
public struct ConditionalView<A: View, B: View>: View { public var body: Never { fatalError() } }
public struct OptionalView<A: View>: View { public var body: Never { fatalError() } }
public struct Modified<C: View>: View { public var body: Never { fatalError() } }

@resultBuilder public struct ViewBuilder {
    public static func buildBlock() -> EmptyView { EmptyView() }
    public static func buildBlock<C: View>(_ c: C) -> C { c }
    public static func buildBlock<C0: View, C1: View>(_ c0: C0, _ c1: C1) -> TupleView<(C0, C1)> { TupleView((c0, c1)) }
    public static func buildBlock<C0: View, C1: View, C2: View>(_ c0: C0, _ c1: C1, _ c2: C2) -> TupleView<(C0, C1, C2)> { TupleView((c0, c1, c2)) }
    public static func buildBlock<C0: View, C1: View, C2: View, C3: View>(_ c0: C0, _ c1: C1, _ c2: C2, _ c3: C3) -> TupleView<(C0, C1, C2, C3)> { TupleView((c0, c1, c2, c3)) }
    public static func buildBlock<C0: View, C1: View, C2: View, C3: View, C4: View>(_ c0: C0, _ c1: C1, _ c2: C2, _ c3: C3, _ c4: C4) -> TupleView<(C0, C1, C2, C3, C4)> { TupleView((c0, c1, c2, c3, c4)) }
    public static func buildBlock<C0: View, C1: View, C2: View, C3: View, C4: View, C5: View>(_ c0: C0, _ c1: C1, _ c2: C2, _ c3: C3, _ c4: C4, _ c5: C5) -> TupleView<(C0, C1, C2, C3, C4, C5)> { TupleView((c0, c1, c2, c3, c4, c5)) }
    public static func buildBlock<C0: View, C1: View, C2: View, C3: View, C4: View, C5: View, C6: View>(_ c0: C0, _ c1: C1, _ c2: C2, _ c3: C3, _ c4: C4, _ c5: C5, _ c6: C6) -> TupleView<(C0, C1, C2, C3, C4, C5, C6)> { TupleView((c0, c1, c2, c3, c4, c5, c6)) }
    public static func buildBlock<C0: View, C1: View, C2: View, C3: View, C4: View, C5: View, C6: View, C7: View>(_ c0: C0, _ c1: C1, _ c2: C2, _ c3: C3, _ c4: C4, _ c5: C5, _ c6: C6, _ c7: C7) -> TupleView<(C0, C1, C2, C3, C4, C5, C6, C7)> { TupleView((c0, c1, c2, c3, c4, c5, c6, c7)) }
    public static func buildBlock<C0: View, C1: View, C2: View, C3: View, C4: View, C5: View, C6: View, C7: View, C8: View>(_ c0: C0, _ c1: C1, _ c2: C2, _ c3: C3, _ c4: C4, _ c5: C5, _ c6: C6, _ c7: C7, _ c8: C8) -> TupleView<(C0, C1, C2, C3, C4, C5, C6, C7, C8)> { TupleView((c0, c1, c2, c3, c4, c5, c6, c7, c8)) }
    public static func buildBlock<C0: View, C1: View, C2: View, C3: View, C4: View, C5: View, C6: View, C7: View, C8: View, C9: View>(_ c0: C0, _ c1: C1, _ c2: C2, _ c3: C3, _ c4: C4, _ c5: C5, _ c6: C6, _ c7: C7, _ c8: C8, _ c9: C9) -> TupleView<(C0, C1, C2, C3, C4, C5, C6, C7, C8, C9)> { TupleView((c0, c1, c2, c3, c4, c5, c6, c7, c8, c9)) }
    public static func buildIf<C: View>(_ c: C?) -> OptionalView<C> { OptionalView() }
    public static func buildEither<A: View, B: View>(first: A) -> ConditionalView<A, B> { ConditionalView() }
    public static func buildEither<A: View, B: View>(second: B) -> ConditionalView<A, B> { ConditionalView() }
    public static func buildLimitedAvailability<C: View>(_ c: C) -> AnyView { AnyView(c) }
}

// MARK: - Property wrappers

@propertyWrapper @dynamicMemberLookup public struct Binding<Value> {
    public var wrappedValue: Value { get { fatalError() } nonmutating set {} }
    public init(get: @escaping () -> Value, set: @escaping (Value) -> Void) {}
    public init(projectedValue: Binding<Value>) {}
    public var projectedValue: Binding<Value> { self }
    public subscript<S>(dynamicMember kp: WritableKeyPath<Value, S>) -> Binding<S> { fatalError() }
    public static func constant(_ v: Value) -> Binding<Value> { fatalError() }
}
extension Binding: Identifiable where Value: Identifiable { public var id: Value.ID { fatalError() } }
extension Binding: Sequence where Value: MutableCollection {
    public func makeIterator() -> IndexingIterator<[Binding<Value.Element>]> { fatalError() }
}
extension Binding: Collection where Value: MutableCollection {
    public var startIndex: Value.Index { fatalError() }
    public var endIndex: Value.Index { fatalError() }
    public func index(after i: Value.Index) -> Value.Index { fatalError() }
    public subscript(p: Value.Index) -> Binding<Value.Element> { fatalError() }
}
extension Binding: BidirectionalCollection where Value: MutableCollection & BidirectionalCollection {
    public func index(before i: Value.Index) -> Value.Index { fatalError() }
}
extension Binding: RandomAccessCollection where Value: MutableCollection & RandomAccessCollection {}

@propertyWrapper public struct State<Value> {
    public init(wrappedValue: Value) {}
    public init(initialValue: Value) {}
    public var wrappedValue: Value { get { fatalError() } nonmutating set {} }
    public var projectedValue: Binding<Value> { fatalError() }
}
@propertyWrapper public struct StateObject<O: ObservableObject> {
    public init(wrappedValue: @autoclosure @escaping () -> O) {}
    public var wrappedValue: O { fatalError() }
}
@propertyWrapper public struct ObservedObject<O: ObservableObject> {
    @dynamicMemberLookup public struct Wrapper {
        public subscript<S>(dynamicMember kp: ReferenceWritableKeyPath<O, S>) -> Binding<S> { fatalError() }
    }
    public init(wrappedValue: O) {}
    public var wrappedValue: O { fatalError() }
    public var projectedValue: Wrapper { fatalError() }
}
@propertyWrapper public struct EnvironmentObject<O: ObservableObject> {
    @dynamicMemberLookup public struct Wrapper {
        public subscript<S>(dynamicMember kp: ReferenceWritableKeyPath<O, S>) -> Binding<S> { fatalError() }
    }
    public init() {}
    public var wrappedValue: O { fatalError() }
    public var projectedValue: Wrapper { fatalError() }
}
@propertyWrapper public struct AppStorage<Value> {
    public init(wrappedValue: Value, _ key: String) where Value == Double {}
    public init(wrappedValue: Value, _ key: String) where Value == Bool {}
    public init(wrappedValue: Value, _ key: String) where Value == Int {}
    public var wrappedValue: Value { get { fatalError() } nonmutating set {} }
    public var projectedValue: Binding<Value> { fatalError() }
}
public struct DismissAction { public func callAsFunction() {} }
public struct EnvironmentValues { public var dismiss: DismissAction { fatalError() } }
@propertyWrapper public struct Environment<Value> {
    public init(_ kp: KeyPath<EnvironmentValues, Value>) {}
    public var wrappedValue: Value { fatalError() }
}

// MARK: - App

public protocol Scene {}
public protocol App { associatedtype Body: Scene; init(); var body: Body { get } }
extension App { public static func main() {} }
@resultBuilder public struct SceneBuilder { public static func buildBlock<S: Scene>(_ s: S) -> S { s } }
public struct WindowGroup<Content: View>: Scene { public init(@ViewBuilder content: () -> Content) {} }

// MARK: - Basic views

public struct Font {
    public enum Weight { case regular, medium, bold, semibold }
    public enum Design { case `default`, monospaced, rounded }
    public enum TextStyle { case body, caption, headline }
    public static let headline = Font(), title = Font(), title2 = Font(), title3 = Font(), caption = Font(),
        caption2 = Font(), footnote = Font(), callout = Font(), largeTitle = Font(), body = Font()
    public static func system(size: CGFloat, weight: Weight = .regular, design: Design = .default) -> Font { Font() }
    public static func system(_ style: TextStyle, design: Design = .default) -> Font { Font() }
    public func bold() -> Font { self }
    public func monospacedDigit() -> Font { self }
}
public struct Color: View {
    public init(_ ui: UIColor) {}
    public static let black = Color(UIColor.black), white = black, green = black, gray = black, primary = black,
        secondary = black, accentColor = black, red = black, blue = black, clear = black
    public func opacity(_ o: Double) -> Color { self }
    public var body: Never { fatalError() }
}
public struct Text: View {
    public init<S: StringProtocol>(_ s: S) {}
    public var body: Never { fatalError() }
}
public struct Image: View {
    public init(systemName: String) {}
    public var body: Never { fatalError() }
}
public enum ButtonRole { case cancel, destructive }
public struct Button<Label: View>: View {
    public init(action: @escaping () -> Void, @ViewBuilder label: () -> Label) {}
    public init(role: ButtonRole?, action: @escaping () -> Void, @ViewBuilder label: () -> Label) {}
    public var body: Never { fatalError() }
}
extension Button where Label == Text {
    public init<S: StringProtocol>(_ title: S, action: @escaping () -> Void) {}
    public init<S: StringProtocol>(_ title: S, role: ButtonRole?, action: @escaping () -> Void) {}
}
public struct Label<T: View, I: View>: View {
    public var body: Never { fatalError() }
}
extension Label where T == Text, I == Image {
    public init<S: StringProtocol>(_ title: S, systemImage: String) {}
}
public enum HorizontalAlignment { case leading, center, trailing }
public enum VerticalAlignment { case top, center, bottom }
public struct Alignment { public static let center = Alignment(), bottom = Alignment(), top = Alignment(), leading = Alignment() }
public struct HStack<C: View>: View { public init(alignment: VerticalAlignment = .center, spacing: CGFloat? = nil, @ViewBuilder content: () -> C) {}; public var body: Never { fatalError() } }
public struct VStack<C: View>: View { public init(alignment: HorizontalAlignment = .center, spacing: CGFloat? = nil, @ViewBuilder content: () -> C) {}; public var body: Never { fatalError() } }
public struct ZStack<C: View>: View { public init(alignment: Alignment = .center, @ViewBuilder content: () -> C) {}; public var body: Never { fatalError() } }
public struct Group<C: View>: View { public init(@ViewBuilder content: () -> C) {}; public var body: Never { fatalError() } }
public struct Spacer: View { public init() {}; public var body: Never { fatalError() } }
public struct Divider: View { public init() {}; public var body: Never { fatalError() } }
public protocol Shape: View {}
extension Shape { public func fill(_ c: Color) -> Modified<Self> { Modified() } }
public struct Circle: Shape { public init() {}; public var body: Never { fatalError() } }
public struct RoundedRectangle: Shape { public init(cornerRadius: CGFloat) {}; public var body: Never { fatalError() } }
public struct ProgressView: View { public init(value: Double) {}; public var body: Never { fatalError() } }
public struct Axis { public struct Set { public static let horizontal = Set(), vertical = Set() } }
public struct ScrollView<C: View>: View { public init(_ axes: Axis.Set = .vertical, showsIndicators: Bool = true, @ViewBuilder content: () -> C) {}; public var body: Never { fatalError() } }

// MARK: - Lists and forms

public struct ForEach<Data: RandomAccessCollection, ID: Hashable, Content: View>: View {
    public var body: Never { fatalError() }
    public func onDelete(perform: ((IndexSet) -> Void)?) -> Modified<Self> { Modified() }
}
extension ForEach where ID == Data.Element.ID, Data.Element: Identifiable {
    public init(_ data: Data, @ViewBuilder content: @escaping (Data.Element) -> Content) {}
}
extension ForEach where Data == Range<Int>, ID == Int {
    public init(_ data: Range<Int>, @ViewBuilder content: @escaping (Int) -> Content) {}
}
extension ForEach {
    public init(_ data: Data, id: KeyPath<Data.Element, ID>, @ViewBuilder content: @escaping (Data.Element) -> Content) {}
    public init<C>(_ data: Binding<C>, @ViewBuilder content: @escaping (Binding<C.Element>) -> Content)
        where Data == Binding<C>, ID == C.Element.ID, C: MutableCollection & RandomAccessCollection, C.Element: Identifiable, C.Index: Hashable {}
}
public struct List<Sel: Hashable, Content: View>: View {
    public init(selection: Binding<Sel?>?, @ViewBuilder content: () -> Content) {}
    public var body: Never { fatalError() }
}
extension List where Sel == Never {
    public init(@ViewBuilder content: () -> Content) {}
    public init<Data: RandomAccessCollection, RowContent: View>(_ data: Data, @ViewBuilder rowContent: @escaping (Data.Element) -> RowContent)
        where Content == ForEach<Data, Data.Element.ID, RowContent>, Data.Element: Identifiable {}
}
public struct Section<Parent: View, Content: View, Footer: View>: View {
    public var body: Never { fatalError() }
}
extension Section where Parent == Text, Footer == EmptyView {
    public init<S: StringProtocol>(_ title: S, @ViewBuilder content: () -> Content) {}
}
extension Section where Parent == EmptyView, Footer == EmptyView {
    public init(@ViewBuilder content: () -> Content) {}
}
extension Section {
    public init(@ViewBuilder content: () -> Content, @ViewBuilder header: () -> Parent, @ViewBuilder footer: () -> Footer) {}
}
extension Section where Footer == EmptyView {
    public init(@ViewBuilder content: () -> Content, @ViewBuilder header: () -> Parent) {}
}
public struct GeometryProxy { public var size: CGSize { return .zero } }
public struct GeometryReader<C: View>: View {
    public init(@ViewBuilder content: @escaping (GeometryProxy) -> C) {}
    public var body: Never { fatalError() }
}
public struct Form<C: View>: View { public init(@ViewBuilder content: () -> C) {}; public var body: Never { fatalError() } }
public struct Picker<L: View, Sel: Hashable, C: View>: View { public var body: Never { fatalError() } }
extension Picker where L == Text {
    public init<S: StringProtocol>(_ title: S, selection: Binding<Sel>, @ViewBuilder content: () -> C) {}
}
public struct Toggle<L: View>: View { public var body: Never { fatalError() } }
extension Toggle where L == Text { public init<S: StringProtocol>(_ title: S, isOn: Binding<Bool>) {} }
public struct Stepper<L: View>: View { public var body: Never { fatalError() } }
extension Stepper where L == Text {
    public init<S: StringProtocol, V: Strideable>(_ title: S, value: Binding<V>, in range: ClosedRange<V>, step: V.Stride = 1) {}
}
public struct IntegerFormat { public static var number: IntegerFormat { IntegerFormat() } }
public struct TextField<L: View>: View { public var body: Never { fatalError() } }
extension TextField where L == Text {
    public init<S: StringProtocol>(_ title: S, text: Binding<String>) {}
    public init<S: StringProtocol>(_ title: S, value: Binding<Int>, format: IntegerFormat) {}
}
public struct Menu<L: View, C: View>: View {
    public init(@ViewBuilder content: () -> C, @ViewBuilder label: () -> L) {}
    public var body: Never { fatalError() }
}

// MARK: - Navigation

public struct NavigationSplitView<S: View, D: View>: View {
    public init(@ViewBuilder sidebar: () -> S, @ViewBuilder detail: () -> D) {}
    public var body: Never { fatalError() }
}
public struct NavigationStack<R: View>: View {
    public init(@ViewBuilder root: () -> R) {}
    public var body: Never { fatalError() }
}
public struct NavigationBarItem { public enum TitleDisplayMode { case automatic, inline, large } }
public struct ToolbarItemPlacement {
    public static let primaryAction = ToolbarItemPlacement(), cancellationAction = ToolbarItemPlacement(),
        confirmationAction = ToolbarItemPlacement(), navigationBarTrailing = ToolbarItemPlacement()
}
public protocol ToolbarContent {}
public struct ToolbarItem<C: View>: ToolbarContent { public init(placement: ToolbarItemPlacement, @ViewBuilder content: () -> C) {} }
public struct ToolbarItemGroup<C: View>: ToolbarContent { public init(placement: ToolbarItemPlacement, @ViewBuilder content: () -> C) {} }
public struct ToolbarTuple: ToolbarContent {}
@resultBuilder public struct ToolbarContentBuilder {
    public static func buildBlock<C: ToolbarContent>(_ c: C) -> C { c }
    public static func buildBlock<C0: ToolbarContent, C1: ToolbarContent>(_ c0: C0, _ c1: C1) -> ToolbarTuple { ToolbarTuple() }
    public static func buildBlock<C0: ToolbarContent, C1: ToolbarContent, C2: ToolbarContent>(_ c0: C0, _ c1: C1, _ c2: C2) -> ToolbarTuple { ToolbarTuple() }
}

// MARK: - Modifiers

public enum Visibility { case automatic, visible, hidden }
public enum TextAlignment { case leading, center, trailing }
public struct Edge { public struct Set { public static let horizontal = Set(), vertical = Set(), bottom = Set(), top = Set(), all = Set() } }
public struct SegmentedPickerStyle {} ; public struct InlinePickerStyle {}
public protocol PickerStyle {}
extension SegmentedPickerStyle: PickerStyle {}; extension InlinePickerStyle: PickerStyle {}
extension PickerStyle where Self == SegmentedPickerStyle { public static var segmented: SegmentedPickerStyle { .init() } }
extension PickerStyle where Self == InlinePickerStyle { public static var inline: InlinePickerStyle { .init() } }
public protocol PrimitiveButtonStyle {}
public struct PlainButtonStyle: PrimitiveButtonStyle {}; public struct BorderedProminentButtonStyle: PrimitiveButtonStyle {}
extension PrimitiveButtonStyle where Self == PlainButtonStyle { public static var plain: PlainButtonStyle { .init() } }
extension PrimitiveButtonStyle where Self == BorderedProminentButtonStyle { public static var borderedProminent: BorderedProminentButtonStyle { .init() } }
public enum TextInputAutocapitalization { case never, words }
public protocol UIViewRepresentable: View where Body == Never {
    associatedtype UIViewType: UIView
    typealias Context = UIViewRepresentableContext<Self>
    func makeUIView(context: Context) -> UIViewType
    func updateUIView(_ uiView: UIViewType, context: Context)
}
extension UIViewRepresentable { public var body: Never { fatalError() } }
public struct UIViewRepresentableContext<R> {}

extension View {
    public func font(_ f: Font?) -> Modified<Self> { Modified() }
    public func foregroundColor(_ c: Color?) -> Modified<Self> { Modified() }
    public func frame(width: CGFloat? = nil, height: CGFloat? = nil, alignment: Alignment = .center) -> Modified<Self> { Modified() }
    public func frame(minWidth: CGFloat? = nil, idealWidth: CGFloat? = nil, maxWidth: CGFloat? = nil, minHeight: CGFloat? = nil, idealHeight: CGFloat? = nil, maxHeight: CGFloat? = nil, alignment: Alignment = .center) -> Modified<Self> { Modified() }
    public func padding(_ edges: Edge.Set = .all, _ length: CGFloat? = nil) -> Modified<Self> { Modified() }
    public func padding(_ length: CGFloat) -> Modified<Self> { Modified() }
    public func background<B: View>(_ b: B, alignment: Alignment = .center) -> Modified<Self> { Modified() }
    public func overlay<V: View>(alignment: Alignment = .center, @ViewBuilder content: () -> V) -> Modified<Self> { Modified() }
    public func opacity(_ o: Double) -> Modified<Self> { Modified() }
    public func shadow(radius: CGFloat) -> Modified<Self> { Modified() }
    public func ignoresSafeArea() -> Modified<Self> { Modified() }
    public func multilineTextAlignment(_ a: TextAlignment) -> Modified<Self> { Modified() }
    public func lineLimit(_ n: Int?) -> Modified<Self> { Modified() }
    public func id<H: Hashable>(_ id: H) -> Modified<Self> { Modified() }
    public func tag<V: Hashable>(_ v: V) -> Modified<Self> { Modified() }
    public func onAppear(perform: (() -> Void)? = nil) -> Modified<Self> { Modified() }
    public func onChange<V: Equatable>(of value: V, perform: @escaping (V) -> Void) -> Modified<Self> { Modified() }
    public func navigationTitle<S: StringProtocol>(_ t: S) -> Modified<Self> { Modified() }
    public func navigationBarTitleDisplayMode(_ m: NavigationBarItem.TitleDisplayMode) -> Modified<Self> { Modified() }
    public func toolbar<C: ToolbarContent>(@ToolbarContentBuilder content: () -> C) -> Modified<Self> { Modified() }
    public func sheet<C: View>(isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping () -> C) -> Modified<Self> { Modified() }
    public func sheet<Item: Identifiable, C: View>(item: Binding<Item?>, onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping (Item) -> C) -> Modified<Self> { Modified() }
    public func disabled(_ d: Bool) -> Modified<Self> { Modified() }
    public func alert<S: StringProtocol, A: View, M: View>(_ title: S, isPresented: Binding<Bool>, @ViewBuilder actions: () -> A, @ViewBuilder message: () -> M) -> Modified<Self> { Modified() }
    public func confirmationDialog<S: StringProtocol, A: View>(_ title: S, isPresented: Binding<Bool>, titleVisibility: Visibility = .automatic, @ViewBuilder actions: () -> A) -> Modified<Self> { Modified() }
    public func fileImporter(isPresented: Binding<Bool>, allowedContentTypes: [UTType], allowsMultipleSelection: Bool, onCompletion: @escaping (Result<[URL], Error>) -> Void) -> Modified<Self> { Modified() }
    public func pickerStyle<S: PickerStyle>(_ s: S) -> Modified<Self> { Modified() }
    public func buttonStyle<S: PrimitiveButtonStyle>(_ s: S) -> Modified<Self> { Modified() }
    public func labelsHidden() -> Modified<Self> { Modified() }
    public func accessibilityLabel(_ t: Text) -> Modified<Self> { Modified() }
    public func swipeActions<C: View>(@ViewBuilder content: () -> C) -> Modified<Self> { Modified() }
    public func contextMenu<C: View>(@ViewBuilder menuItems: () -> C) -> Modified<Self> { Modified() }
    public func keyboardType(_ t: UIKeyboardType) -> Modified<Self> { Modified() }
    public func autocorrectionDisabled(_ d: Bool = true) -> Modified<Self> { Modified() }
    public func textInputAutocapitalization(_ a: TextInputAutocapitalization?) -> Modified<Self> { Modified() }
    public func environmentObject<O: ObservableObject>(_ o: O) -> Modified<Self> { Modified() }
}
extension WindowGroup { public func environmentObject<O: ObservableObject>(_ o: O) -> Self { self } }
extension RangeReplaceableCollection where Self: MutableCollection {
    public mutating func remove(atOffsets offsets: IndexSet) {}
}
