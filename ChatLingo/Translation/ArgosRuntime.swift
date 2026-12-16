import Foundation
import ChatLingoShared

/// macOS 默认使用应用内或本机配置的 Argos 运行时。
public extension ArgosTranslateProvider {
    convenience init() {
        self.init(runtimeResolver: { RuntimeManager.resolveRuntime() })
    }
}
