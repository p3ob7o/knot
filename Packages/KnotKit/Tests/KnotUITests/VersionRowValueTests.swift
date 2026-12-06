import KnotUI
import Testing

@Test private func versionRowShowsTheVersionAndBuild() {
    #expect(versionRowValue(version: "0.3.0", build: "214") == "0.3.0 (214)")
}

@Test private func versionRowShowsTheVersionWhenTheBuildIsMissing() {
    #expect(versionRowValue(version: "0.3.0", build: nil) == "0.3.0")
}

@Test private func versionRowShowsTheVersionWhenTheBuildIsEmpty() {
    #expect(versionRowValue(version: "0.3.0", build: "") == "0.3.0")
}

@Test private func versionRowIsBlankWhenTheVersionIsMissing() {
    #expect(versionRowValue(version: nil, build: "214") == "")
}
