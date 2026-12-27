import SwiftUI

/// What to do when there is no phone to show. It follows the phone's state as it is plugged in.
struct WelcomeView: View {
    private enum Situation {
        case none, charging(String), locked(String), inUse(Phone, String?), failed(Phone, String), opening
    }

    @State private var situation = Situation.none
    private let changes = NotificationCenter.default.publisher(for: .phonesChanged)

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: symbol)
                .font(.system(size: 54, weight: .light)).foregroundStyle(.tint).frame(height: 64)
            VStack(spacing: 6) {
                Text(title).font(.title2.weight(.semibold))
                Text(summary).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            if !steps.isEmpty {
                VStack(alignment: .leading, spacing: 11) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text("\(index + 1)").font(.callout.weight(.semibold)).monospacedDigit()
                                .foregroundStyle(.tint).frame(width: 16)
                            Text(.init(step)).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(maxWidth: 400, alignment: .leading)
            }
            if let phone = retry {
                Button("Try Again") { PhoneStore.shared.reconnect(phone) }.controlSize(.large)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
        .onAppear(perform: update)
        .onReceive(changes) { _ in update() }
    }

    private func update() {
        let store = PhoneStore.shared
        if let phone = store.phones.first(where: { $0.state != .ready }) {
            switch phone.state {
            case .inUse(let app): situation = .inUse(phone, app)
            case .failed(let message): situation = .failed(phone, message)
            default: situation = .locked(phone.name)
            }
        } else if !store.phones.isEmpty {
            situation = .opening
        } else if let maker = store.charging.first {
            situation = .charging(maker)
        } else {
            situation = .none
        }
    }

    private var retry: Phone? {
        switch situation {
        case .inUse(let phone, _), .failed(let phone, _): return phone
        default: return nil
        }
    }

    private var symbol: String {
        switch situation {
        case .none: return "cable.connector"
        case .charging: return "bolt.fill"
        case .locked: return "lock.fill"
        case .inUse, .failed: return "exclamationmark.triangle"
        case .opening: return "smartphone"
        }
    }

    private var title: String {
        switch situation {
        case .none: return "Connect your Android phone"
        case .charging(let maker): return "Your \(maker) phone is only charging"
        case .locked(let name): return "Unlock \(name)"
        case .inUse(let phone, _): return "Another app is using \(phone.name)"
        case .failed(let phone, _): return "\(phone.name) couldn’t be opened"
        case .opening: return "Opening your phone…"
        }
    }

    private var summary: String {
        switch situation {
        case .none: return "Its files appear here as soon as it is ready."
        case .charging: return "It’s connected, but it isn’t sharing its files yet."
        case .locked: return "It’s connected and waiting for you to allow access to its files."
        case .inUse(_, let app):
            return app.map { "Quit \($0), then try again." }
                ?? "Quit Image Capture, Photos, Android Studio or other apps that use phones, then try again."
        case .failed(_, let message): return message
        case .opening: return ""
        }
    }

    private var steps: [String] {
        let transfer = "Swipe down, tap the **USB** notification, and choose **File transfer**. Some phones call it **Manage files** or **MTP**."
        switch situation {
        case .none:
            return ["Plug the phone into this Mac with a cable that carries data. Some cables only charge.",
                    "Unlock the phone.", transfer]
        case .charging:
            return ["Unlock the phone.", transfer]
        case .locked:
            return ["Unlock the phone and keep it unlocked while you copy.",
                    "If the phone asks to allow access to its data, tap **Allow**."]
        case .failed:
            return ["Unlock the phone.", "Unplug the cable and plug it in again.", transfer]
        default:
            return []
        }
    }
}
