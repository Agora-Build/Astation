import Flutter
import UIKit

/// The app's look (mobile/lib/src/theme.dart) for the pages built from UIKit parts. Light only, as the app is.
@MainActor
enum PhonePageStyle {
  static let surface = color(0xFFFEFA)
  static let ink = color(0x252E29)
  static let muted = color(0x777C73)
  static let line = color(0xE3E5DB)
  static let deep = color(0x455C37)
  static let sage = color(0xEDF0E7)
  static let amber = color(0xA77731)

  enum Face: String {
    case sans = "Sans", serif = "Serif", mono = "Mono"
  }

  private static let registered: Void = {
    for face in [Face.sans, .serif, .mono] {
      let asset = FlutterDartProject.lookupKey(forAsset: "assets/fonts/Plex\(face.rawValue).ttf")
      guard let url = Bundle.main.url(forResource: asset, withExtension: nil) else { continue }
      CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
    }
  }()

  private static func color(_ hex: Int) -> UIColor {
    UIColor(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
  }

  /// Follows the phone's text size.
  static func font(_ face: Face = .sans, _ size: CGFloat) -> UIFont {
    _ = registered
    let font = UIFont(name: "IBMPlex\(face.rawValue)-Regular", size: size) ?? .systemFont(ofSize: size)
    return UIFontMetrics.default.scaledFont(for: font)
  }

  static func sheet(_ navigation: UINavigationController) {
    navigation.overrideUserInterfaceStyle = .light
    navigation.view.tintColor = deep
    navigation.sheetPresentationController?.prefersGrabberVisible = true
    let bar = UINavigationBarAppearance()
    bar.configureWithOpaqueBackground()
    bar.backgroundColor = surface
    bar.shadowColor = .clear
    bar.titleTextAttributes = [.font: font(.serif, 18), .foregroundColor: ink]
    bar.largeTitleTextAttributes = [.font: font(.serif, 27), .foregroundColor: ink]
    navigation.navigationBar.standardAppearance = bar
    navigation.navigationBar.scrollEdgeAppearance = bar
    navigation.navigationBar.prefersLargeTitles = true
  }

  /// A page over the device setup page, which only holds it: leaving it closes the sheet.
  static func page(_ controller: UIViewController) {
    controller.view.backgroundColor = surface
    controller.navigationItem.hidesBackButton = true
  }

  static func text(_ label: UILabel) {
    label.font = font(.sans, 15)
    label.textColor = ink
    label.numberOfLines = 0
    label.adjustsFontForContentSizeCategory = true
  }

  static func code(_ label: UILabel, size: CGFloat = 28) {
    label.font = font(.mono, size)
    label.textColor = ink
    label.textAlignment = .center
    label.adjustsFontSizeToFitWidth = true
  }

  static func box(_ view: UIView) {
    view.backgroundColor = surface
    view.layer.borderColor = line.cgColor
    view.layer.borderWidth = 1
    view.layer.cornerRadius = 12
  }

  static func field(_ field: UITextField, face: Face = .sans) {
    box(field)
    field.font = font(face, 17)
    field.textColor = ink
    field.borderStyle = .none
    field.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 14, height: 1))
    field.leftViewMode = .always
    field.heightAnchor.constraint(greaterThanOrEqualToConstant: 50).isActive = true
  }

  static func primary(_ button: UIButton) { fill(button, .filled(), background: deep, title: surface) }
  static func secondary(_ button: UIButton) { fill(button, .plain(), background: .clear, title: deep) }

  /// One of several ways on: its name, and when to choose it.
  static func choice(_ button: UIButton, _ name: String, _ when: String) {
    func text(_ size: CGFloat, _ color: UIColor) -> UIConfigurationTextAttributesTransformer {
      UIConfigurationTextAttributesTransformer { attributes in
        var changed = attributes
        changed.font = font(.sans, size)
        changed.foregroundColor = color
        return changed
      }
    }
    var look = UIButton.Configuration.plain()
    look.title = name
    look.subtitle = when
    look.titleAlignment = .leading
    look.titlePadding = 4
    look.titleTextAttributesTransformer = text(17, ink)
    look.subtitleTextAttributesTransformer = text(14, muted)
    look.contentInsets = NSDirectionalEdgeInsets(top: 14, leading: 16, bottom: 14, trailing: 16)
    look.background.strokeColor = line
    look.background.strokeWidth = 1
    look.background.cornerRadius = 12
    look.cornerStyle = .fixed
    button.configuration = look
    button.contentHorizontalAlignment = .leading
  }

  private static func fill(_ button: UIButton, _ base: UIButton.Configuration, background: UIColor, title: UIColor) {
    var look = base
    look.baseBackgroundColor = background
    look.baseForegroundColor = title
    look.background.cornerRadius = 12
    look.cornerStyle = .fixed
    look.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
      var changed = attributes
      changed.font = font(.sans, 15)
      return changed
    }
    button.configuration = look
    button.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
  }
}
