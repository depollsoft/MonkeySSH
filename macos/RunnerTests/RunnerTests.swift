import Cocoa
import FlutterMacOS
import XCTest

class RunnerTests: XCTestCase {

  func testInfoPlistHasMacAppStoreKeysAndUrlSchemes() {
    let info = Bundle.main.infoDictionary ?? [:]

    XCTAssertEqual(
      info["LSApplicationCategoryType"] as? String,
      "public.app-category.developer-tools"
    )
    XCTAssertEqual(info["ITSAppUsesNonExemptEncryption"] as? Bool, false)

    let urlTypes = info["CFBundleURLTypes"] as? [[String: Any]] ?? []
    let schemes = urlTypes.flatMap {
      ($0["CFBundleURLSchemes"] as? [String]) ?? []
    }
    XCTAssertTrue(schemes.contains("monkeyssh"))
    XCTAssertTrue(schemes.contains("ssh"))
  }
}
