//
//  Pro.swift
//  TripperDashPP
//
//  TripperDash++ Pro (#316): an auto-renewable subscription whose only
//  perk is the Google Maps engine, plus a fair-use allowance per rider.
//  The app counts the list price of every Google call it makes and falls
//  back to Apple Maps when the period's allowance is spent. No server: the
//  count lives in the Keychain, so a reinstall doesn't reset it. The
//  monthly plan's period is the one Apple signed (it starts at the renewal
//  date), so changing the phone's clock doesn't reset it; the yearly plan
//  counts calendar months but is also capped for the whole signed year.
//

import Security
import StoreKit
import SwiftUI
import os

@MainActor @Observable
final class Pro {
    static let shared = Pro()

    /// Auto-renewable subscriptions of the "TripperDash++ Pro" group in
    /// App Store Connect (and `Tips.storekit` for local runs).
    static let productIDs = ["eu.kolaczek.TripperDashPP.pro.monthly", "eu.kolaczek.TripperDashPP.pro.yearly"]

    enum Plan: String {
        case monthly, yearly
        /// TestFlight / Xcode: the subscription is free there, so the
        /// allowance is the smallest.
        case beta

        /// Allowance in USD of Google list prices per period, one for both
        /// plans (the yearly plan must not get fewer rides). Change with
        /// the prices.
        nonisolated static let paidAllowance = 1.25

        nonisolated var allowance: Double {
            switch self {
            case .monthly, .yearly: Self.paidAllowance
            case .beta: 0.45
            }
        }

        /// Weekly for TestFlight, else monthly (also for the yearly plan,
        /// so a year's allowance can't go in its first month).
        nonisolated var weekly: Bool { self == .beta }
    }

    /// A yearly subscription gets this many monthly allowances in total.
    nonisolated static let yearlyMonths = 12.0

    private(set) var plan: Plan?
    private(set) var expiration: Date?
    /// Start of the current signed period (the transaction's purchase date).
    private(set) var anchor: Date?
    /// USD of Google calls in the current period.
    private(set) var spent: Double = 0
    private var yearSpent: Double = 0
    private var yearPeriod = ""
    /// Set when a charge spends the allowance: the home screen tells the
    /// rider they're back on Apple Maps and when Google returns.
    var exhaustedNotice = false
    private var period = ""

    var isActive: Bool { plan != nil && (expiration ?? .distantFuture) > .now }
    // The Google choice stays stored while the allowance is spent, so
    // `MapProvider.current` returns to Google on its own when the next
    // period starts; only the rider picking Apple changes it.
    /// A count of an earlier period no longer counts (the app can stay
    /// alive across the reset).
    private var spentNow: Double { period == currentKey ? spent : 0 }
    private var yearSpentNow: Double {
        plan == .yearly && yearPeriod == Self.yearKey(anchor) ? yearSpent : 0
    }
    private var allowance: Double { plan?.allowance ?? 0 }
    private var yearSpentUp: Bool { plan == .yearly && yearSpentNow >= allowance * Self.yearlyMonths }
    var exhausted: Bool { spentNow >= allowance || yearSpentUp }
    var googleAllowed: Bool { isActive && !exhausted }
    var usedFraction: Double {
        guard allowance > 0 else { return 1 }
        return min(1, max(spentNow / allowance, yearSpentNow / (allowance * Self.yearlyMonths)))
    }
    /// The monthly plan renews (and resets) on its signed expiry; the yearly
    /// one on the 1st, or on its expiry once the whole year is spent.
    var resetDate: Date {
        let calendarReset = Self.periodStart(after: .now, weekly: plan?.weekly ?? false)
        switch plan {
        case .monthly: return expiration ?? calendarReset
        case .yearly where yearSpentUp: return expiration ?? calendarReset
        default: return calendarReset
        }
    }

    private var currentKey: String { Self.key(plan, anchor: anchor, now: .now) }

    private let log = Logger(subsystem: "eu.kolaczek.tripperdashpp", category: "Pro")

    /// Reads the active subscription. At launch, after every transaction
    /// update and after a purchase.
    func refresh() async {
        var found: (Plan, Date?, Date)?
        for await result in Transaction.currentEntitlements {
            guard case .verified(let t) = result, Self.productIDs.contains(t.productID),
                  t.revocationDate == nil else { continue }
            let plan: Plan = t.environment != .production ? .beta
                : t.productID.hasSuffix(".yearly") ? .yearly : .monthly
            found = (plan, t.expirationDate, t.purchaseDate)
        }
        plan = found?.0
        expiration = found?.1
        anchor = found?.2
        loadSpent()
        log.info("Pro plan=\(self.plan?.rawValue ?? "none", privacy: .public) spent=\(self.spent, privacy: .public)")
    }

    /// One Google call's list price, counted against the allowance.
    func charge(_ usd: Double) {
        guard usd > 0 else { return }
        loadSpent()
        let wasExhausted = exhausted
        spent += usd
        Self.keychainWrite("\(period)|\(spent)", account: Self.monthAccount)
        if plan == .yearly {
            yearSpent = yearSpentNow + usd
            yearPeriod = Self.yearKey(anchor)
            Self.keychainWrite("\(yearPeriod)|\(yearSpent)", account: Self.yearAccount)
        }
        if exhausted, !wasExhausted {
            exhaustedNotice = true
            log.notice("Google allowance spent for \(self.period, privacy: .public): back on Apple Maps")
        }
    }

    /// The stored count, reset when a new period (or plan cadence) starts.
    private func loadSpent() {
        let key = currentKey
        // A synced copy can be older than what this device already counted:
        // never go back (a lost update would let more Google requests through).
        let localSpent = spentNow, localYear = yearSpentNow
        let stored = Self.keychainRead(account: Self.monthAccount)?.split(separator: "|")
        period = key
        spent = max(localSpent, stored?.first.map(String.init) == key ? Double(stored?.last ?? "") ?? 0 : 0)
        let year = Self.keychainRead(account: Self.yearAccount)?.split(separator: "|")
        yearPeriod = year?.first.map(String.init) ?? ""
        yearSpent = Double(year?.last ?? "") ?? 0
        if yearPeriod == Self.yearKey(anchor) { yearSpent = max(yearSpent, localYear) }
        else if localYear > 0 { yearPeriod = Self.yearKey(anchor); yearSpent = localYear }
    }

    // MARK: - Periods (pure, tested)

    private nonisolated static let calendar = Calendar(identifier: .iso8601)

    /// The period a count belongs to. Monthly: Apple's signed period (its
    /// start), so the phone's clock can't move it; yearly: the calendar
    /// month; TestFlight: the ISO week.
    nonisolated static func key(_ plan: Plan?, anchor: Date?, now: Date) -> String {
        if plan == .monthly { return "S\(Int(anchor?.timeIntervalSince1970 ?? 0))" }
        return periodKey(now, weekly: plan?.weekly ?? false)
    }

    nonisolated static func yearKey(_ anchor: Date?) -> String { "Y\(Int(anchor?.timeIntervalSince1970 ?? 0))" }

    nonisolated static func periodKey(_ date: Date, weekly: Bool) -> String {
        let c = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear, .year, .month], from: date)
        return weekly ? "W\(c.yearForWeekOfYear!)-\(c.weekOfYear!)" : "M\(c.year!)-\(c.month!)"
    }

    nonisolated static func periodStart(after date: Date, weekly: Bool) -> Date {
        let unit: Calendar.Component = weekly ? .weekOfYear : .month
        let start = calendar.dateInterval(of: unit, for: date)!.start
        return calendar.date(byAdding: unit, value: 1, to: start)!
    }

    // MARK: - Keychain (survives a reinstall)

    private nonisolated static let monthAccount = "googleAllowance"
    private nonisolated static let yearAccount = "googleAllowanceYear"

    /// Any = also finds an item an earlier build stored without sync.
    private nonisolated static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: kSecAttrSynchronizableAny]
    }

    private nonisolated static func keychainRead(account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private nonisolated static func keychainWrite(_ value: String, account: String) {
        let data = Data(value.utf8)
        let synced = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: account,
                      kSecAttrSynchronizable as String: true] as CFDictionary
        var status = SecItemUpdate(synced, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(account)
            add[kSecValueData as String] = data
            // Leg advances charge with the phone locked mid-ride.
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            // iCloud Keychain: the subscription is per Apple ID, so a second
            // phone on it shares the count (partial: needs iCloud Keychain on).
            add[kSecAttrSynchronizable as String] = true
            status = SecItemAdd(add as CFDictionary, nil)
        }
        // An item an earlier build stored without sync goes only once the synced
        // one is safe (two items would be read at random; a failed add keeps it).
        if status == errSecSuccess {
            SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: account,
                           kSecAttrSynchronizable as String: false] as CFDictionary)
        }
    }
}

// MARK: - UI

/// The "allowance used up" alert. A modifier of its own: inline in
/// `MapPickerView.body` it pushed the type-checker over its limit.
struct AllowanceAlert: ViewModifier {
    func body(content: Content) -> some View {
        content.alert("Google allowance used up", isPresented: Binding(
            get: { Pro.shared.exhaustedNotice },
            set: { Pro.shared.exhaustedNotice = $0 }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("You're back on Apple Maps until \(Pro.shared.resetDate.formatted(date: .abbreviated, time: .omitted)), when Google Maps switches back on by itself. A ride in progress finishes on Google.")
        }
    }
}

/// Why there is a limit, shown before the purchase and on the status page.
private struct FairUseText: View {
    @State private var testFlight = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Fair use").font(.headline)
            Text("Google charges me for every search, route and navigation. As a single developer of a free app I can't pay that out of my own pocket, so each subscription includes a Google allowance:")
            Text("• About 12 rides a month to one destination, or about 4 with three stops. A GPX track counts like a ride with up to 10 stops.")
            if testFlight { Text("• TestFlight: about 5 rides a week.") }
            Text("When it runs out, TripperDash++ tells you and uses Apple Maps until the allowance resets (the date is under the Maps switch in Settings), then switches back to Google by itself. A ride already on Google finishes on Google, but can't be changed once the allowance is used up.")
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .task {
            #if DEBUG
            testFlight = true
            #else
            // Unverified payload is fine: it only shows a line of text.
            testFlight = (try? await AppTransaction.shared)?.unsafePayloadValue.environment == .sandbox
            #endif
        }
    }
}

/// How much of this period's Google allowance is used and when it renews:
/// under the Maps switch on the Settings root and on the Pro page.
struct AllowanceBar: View {
    private var pro: Pro { .shared }

    var body: some View {
        ProgressView(value: pro.usedFraction) {
            Text("Google allowance: \(Int((pro.usedFraction * 100).rounded())) % used")
        } currentValueLabel: {
            Text("Resets \(pro.resetDate.formatted(date: .abbreviated, time: .omitted))")
        }
        .tint(pro.usedFraction >= 0.8 ? .orange : .accentColor)
    }
}

/// The paywall: what Pro is, the fair-use limit, then Apple's subscription
/// store (prices, restore, terms). A purchase switches to Google.
struct ProPaywall: View {
    @Environment(AppStatus.self) private var status
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SubscriptionStoreView(productIDs: Pro.productIDs) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Label("TripperDash++ Pro", systemImage: "star.circle.fill").font(.title2.bold())
                    Text("The Google Maps engine: place search, motorcycle routes where Google has them, traffic-aware routes and turn-by-turn from Google, and Google maps in the app. The dash map stays OpenStreetMap, and everything else in TripperDash++ stays free.")
                    FairUseText()
                }
                .padding()
            }
        }
        .storeButton(.visible, for: .restorePurchases)
        .subscriptionStorePolicyDestination(url: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!,
                                            for: .termsOfService)
        .subscriptionStorePolicyDestination(url: URL(string: "https://tripperdash.kolaczek.cz/privacy.html")!,
                                            for: .privacyPolicy)
        .onInAppPurchaseCompletion { _, result in
            guard case .success(.success(.verified(let transaction))) = result else { return }
            await transaction.finish()
            await Pro.shared.refresh()
            // Bought it to use it: switch to Google (the SDK's terms first).
            if await GoogleMaps.acceptTerms() { status.dashNavSettings.mapProvider = .google }
            dismiss()
        }
    }
}

/// Settings → TripperDash++ Pro: the store without Pro, the plan and the
/// allowance with it.
struct ProSettings: View {
    @State private var manage = false
    private var pro: Pro { .shared }

    var body: some View {
        if pro.isActive {
            Form {
                Section {
                    LabeledContent("Plan", value: pro.plan.map(Self.label) ?? "")
                    if let end = pro.expiration {
                        LabeledContent("Current period ends", value: end.formatted(date: .abbreviated, time: .omitted))
                    }
                    Button("Manage subscription") { manage = true }
                }
                Section {
                    AllowanceBar()
                    FairUseText()
                }
            }
            .navigationTitle("TripperDash++ Pro")
            .manageSubscriptionsSheet(isPresented: $manage)
        } else {
            ProPaywall()
        }
    }

    nonisolated static func label(_ plan: Pro.Plan) -> String {
        switch plan {
        case .monthly: "Monthly"
        case .yearly: "Yearly"
        case .beta: "TestFlight"
        }
    }
}
