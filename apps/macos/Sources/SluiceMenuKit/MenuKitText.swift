/// Translation supplied by the host before creating menu views. Defaults to the source text.
public enum MenuKitText {
    nonisolated(unsafe) public static var translate: (String) -> String = { $0 }
}
