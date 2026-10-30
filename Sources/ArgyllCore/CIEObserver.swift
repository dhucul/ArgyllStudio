public enum CIEObserver: String, CaseIterable, Identifiable {
    case cie1931 = "1931_2"
    case cie1964 = "1964_10"
    case cie2015Two = "2015_2"
    case cie2015Ten = "2015_10"
    case stilesBurch = "1955_2"
    case shawFairchild = "shaw"
    case juddVos = "1978_2"
    case corrected1964 = "1964_10c"

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .cie1931: return "CIE 1931 · 2° (standard)"
        case .cie1964: return "CIE 1964 · 10°"
        case .cie2015Two: return "CIE 2015 · 2°"
        case .cie2015Ten: return "CIE 2015 · 10°"
        case .stilesBurch: return "Stiles–Burch 1955 · 2°"
        case .shawFairchild: return "Shaw–Fairchild 1997 · 2°"
        case .juddVos: return "Judd–Vos 1978 · 2°"
        case .corrected1964: return "CIE 1964 · corrected 10°"
        }
    }

    /// Older app releases accidentally saved two explanatory help labels as argv.
    /// Preserve custom CMF paths and valid command values unchanged.
    public static func commandValue(_ saved: String) -> String {
        switch saved {
        case "S&B 1955_2": return stilesBurch.rawValue
        case "J&V 1978_2": return juddVos.rawValue
        default: return saved
        }
    }
}
