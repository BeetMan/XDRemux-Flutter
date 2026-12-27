import Testing
import UIKit

struct RunnerTests {
  @Test func supportsHighRefreshDisplays() {
    let highRefresh = Bundle.main.object(forInfoDictionaryKey: "CADisableMinimumFrameDurationOnPhone")
    #expect(highRefresh as? Bool == true)
  }
}
