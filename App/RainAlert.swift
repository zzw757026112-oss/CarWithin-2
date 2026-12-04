import CoreLocation
import Foundation
import Security
import UIKit

/// 下雨天气提醒（1.0.70）：高德天气 API，每 5 分钟查一次，预报有雨时仪表顶部弹提示。
/// 需要用户去高德开放平台注册免费 Key 填进来；没 Key 或开关关着就不查。
/// 定位用自带的 CLLocationManager（App 已为读 Wi-Fi SSID 要过定位权限），
/// 拿不到定位时用驻马店兜底。
enum RainSettings {
    static let apiKeyKey = "rainAlertGaodeKey"
    static let enabledKey = "rainAlertEnabled"

    /// 高德开放平台免费 Key：存在本机钥匙串（加密），不进仓库。
    /// 旧版存在 UserDefaults 的 Key 首次读取时自动迁进钥匙串并删掉明文。
    static var apiKey: String {
        get {
            if let key = keychainLoad(), !key.isEmpty { return key }
            let legacy = UserDefaults.standard.string(forKey: apiKeyKey) ?? ""
            if !legacy.isEmpty {
                keychainSave(legacy)
                UserDefaults.standard.removeObject(forKey: apiKeyKey)
                return legacy
            }
            return ""
        }
        set {
            if newValue.isEmpty { keychainDelete() } else { keychainSave(newValue) }
            UserDefaults.standard.removeObject(forKey: apiKeyKey)
        }
    }

    /// 钥匙串条目：锁屏后首次解锁前仍可读（AfterFirstUnlock），锁屏回来继续查天气不受影响。
    private static let keychainService = "carwithin.gaode"
    private static let keychainAccount = "amapKey"

    private static func keychainQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: keychainService,
         kSecAttrAccount as String: keychainAccount]
    }

    private static func keychainLoad() -> String? {
        var query = keychainQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let key = String(data: data, encoding: .utf8) else { return nil }
        return key
    }

    private static func keychainSave(_ key: String) {
        guard let data = key.data(using: .utf8) else { return }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        if SecItemUpdate(keychainQuery() as CFDictionary, attributes as CFDictionary) == errSecItemNotFound {
            var add = keychainQuery()
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    private static func keychainDelete() {
        SecItemDelete(keychainQuery() as CFDictionary)
    }

    /// 下雨提醒开关，默认关（要填 Key 才有用）。
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    /// 拿不到定位时的兜底城市（用户在河南驻马店）。
    static let fallbackCity = "驻马店"
}

/// 下雨提示横幅：顶部横条，避开右上角灰色卡片（x=620–848、y=0–100）。
/// 卡片 x=180–600、y=20–100（420×80），右沿 600 < 620，不碰灰卡片。
enum RainDialog {
    static let frameSize = CGSize(width: 848, height: 480)

    static func render(weather: String) -> CGImage? {
        let size = frameSize
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            // 顶部横幅：420x80，x=180-600、y=20-100。
            let card = CGRect(x: 180, y: 20, width: 420, height: 80)
            UIColor.black.withAlphaComponent(0.92).setFill()
            UIBezierPath(roundedRect: card, cornerRadius: 16).fill()
            // 左侧蓝色竖条（8 宽）。
            UIColor.systemBlue.setFill()
            UIBezierPath(roundedRect: CGRect(x: card.minX, y: card.minY, width: 8, height: card.height), cornerRadius: 4).fill()
            // 蓝色圆标 + 白色“雨”字。
            let badge = CGRect(x: 200, y: 32, width: 56, height: 56)
            UIColor.systemBlue.setFill()
            UIBezierPath(ovalIn: badge).fill()
            let rainFont = UIFont.systemFont(ofSize: 32, weight: .bold)
            ("雨" as NSString).draw(in: CGRect(x: badge.minX, y: badge.minY + 6, width: badge.width, height: badge.height),
                withAttributes: [.font: rainFont, .foregroundColor: UIColor.white,
                                 .paragraphStyle: centeredParagraph()])
            // 第一行：今日有雨 + 天气（如 小雨）。
            let title = NSMutableAttributedString(string: "今日有雨", attributes: [.font: UIFont.systemFont(ofSize: 30, weight: .bold), .foregroundColor: UIColor.white])
            title.append(NSAttributedString(string: " · \(weather)", attributes: [.font: UIFont.systemFont(ofSize: 30, weight: .bold), .foregroundColor: UIColor.systemBlue]))
            title.draw(in: CGRect(x: 272, y: 30, width: 320, height: 36))
            // 第二行：出门注意安全。
            let hintFont = UIFont.systemFont(ofSize: 20, weight: .regular)
            ("出门注意安全" as NSString).draw(in: CGRect(x: 272, y: 68, width: 320, height: 26),
                withAttributes: [.font: hintFont, .foregroundColor: UIColor.lightGray,
                                 .paragraphStyle: leftParagraph()])
        }.cgImage
    }

    private static func centeredParagraph() -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail
        return paragraph
    }

    private static func leftParagraph() -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineBreakMode = .byTruncatingTail
        return paragraph
    }
}

/// 天气检查器：每 5 分钟查一次高德天气预报（预报接口，extensions=all）。
/// 流程：定位 → 逆地理编码拿城市名 → 调高德天气接口 → 看今天白天/夜里天气含不含“雨”。
/// 定位拿不到（没权限/超时 10 秒）就用驻马店兜底。结果经 onResult 回主线程。
final class RainChecker: NSObject, CLLocationManagerDelegate {
    /// (有雨, 天气文案)。有雨时文案是当天的雨型（如“小雨”），无雨时是当天白天天气。
    var onResult: ((Bool, String) -> Void)?

    private let locationManager = CLLocationManager()
    private let geocoder = CLGeocoder()
    private var timer: Timer?
    private var inFlight = false

    override init() {
        super.init()
        locationManager.delegate = self
    }

    /// 开始：立刻查一次，之后每 5 分钟查一次。
    func start() {
        stop()
        check()
        timer = Timer.scheduledTimer(withTimeInterval: 5 * 60, repeats: true) { [weak self] _ in
            self?.check()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// 验证一个 Key 是否有效（1.0.77，供设置页“保存并验证 Key”用）：用该 Key 调一次
    /// 高德天气预报（驻马店），status == "1" 即有效。回调在主线程：(有效, 网络是否通)；
    /// 网络不通时 valid 为 false、reachable 为 false，别当成 Key 无效。
    static func validateKey(_ key: String, completion: @escaping (_ valid: Bool, _ reachable: Bool) -> Void) {
        let city = RainSettings.fallbackCity
        guard let encodedCity = city.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://restapi.amap.com/v3/weather/weatherInfo?key=\(key)&city=\(encodedCity)&extensions=all&output=json") else {
            completion(false, true)
            return
        }
        URLSession.shared.dataTask(with: url) { data, _, error in
            let reachable = error == nil
            let valid: Bool = {
                guard let data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (json["status"] as? String) == "1" else { return false }
                return true
            }()
            DispatchQueue.main.async { completion(valid, reachable) }
        }.resume()
    }

    func check() {
        guard RainSettings.enabled, !RainSettings.apiKey.isEmpty, !inFlight else { return }
        inFlight = true
        // 没定位权限就不请求定位，直接用兜底城市查（不弹权限框）。
        let status = locationManager.authorizationStatus
        guard status == .authorizedWhenInUse || status == .authorizedAlways else {
            fetchWeather(city: RainSettings.fallbackCity)
            return
        }
        locationManager.requestLocation()
        // 10 秒拿不到定位就用兜底城市查（inFlight 守卫防重复查）。
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.inFlight else { return }
            self.fetchWeather(city: RainSettings.fallbackCity)
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard inFlight, let location = locations.last else { return }
        geocoder.reverseGeocodeLocation(location) { [weak self] placemarks, _ in
            guard let self, self.inFlight else { return }
            let city = placemarks?.first?.locality ?? RainSettings.fallbackCity
            self.fetchWeather(city: city)
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard inFlight else { return }
        fetchWeather(city: RainSettings.fallbackCity)
    }

    private func fetchWeather(city: String) {
        guard inFlight else { return }
        inFlight = false
        let key = RainSettings.apiKey
        guard let encodedCity = city.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://restapi.amap.com/v3/weather/weatherInfo?key=\(key)&city=\(encodedCity)&extensions=all&output=json") else { return }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["status"] as? String) == "1",
                  let forecasts = json["forecasts"] as? [[String: Any]],
                  let first = forecasts.first,
                  let casts = first["casts"] as? [[String: Any]],
                  let today = casts.first else { return }
            let day = today["dayweather"] as? String ?? ""
            let night = today["nightweather"] as? String ?? ""
            let hasRain = day.contains("雨") || night.contains("雨")
            let weather = day.contains("雨") ? day : (night.contains("雨") ? night : day)
            DispatchQueue.main.async {
                self?.onResult?(hasRain, weather)
            }
        }.resume()
    }
}
