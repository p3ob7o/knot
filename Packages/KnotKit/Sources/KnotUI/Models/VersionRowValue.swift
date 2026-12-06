/// Formats the value of the About screen's Version row.
public func versionRowValue(version: String?, build: String?) -> String {
    guard let version, !version.isEmpty else { return "" }
    guard let build, !build.isEmpty else { return version }
    return "\(version) (\(build))"
}
