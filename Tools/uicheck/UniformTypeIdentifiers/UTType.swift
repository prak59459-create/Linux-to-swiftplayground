public struct UTType: Hashable {
    public let identifier: String
    public init(_ id: String) { identifier = id }
    public static let item = UTType("public.item")
    public static let folder = UTType("public.folder")
    public static let diskImage = UTType("public.disk-image")
}
