import os

/// The app's unified-log channels, under the bundle ID as subsystem (`log show --predicate
/// 'subsystem == "com.lockyc.linkboy"'`). Nothing logged carries the API key or a URL's path or query.
public enum Log {
    /// Sync outcomes, changes the server refused for good, and entries that couldn't be decoded.
    public static let sync = Logger(subsystem: subsystem, category: "sync")
    /// Each reading key acted on, with the route it came by, each Next/Previous sent by a control or menu item, and
    /// each row the user selects in the list.
    public static let keys = Logger(subsystem: subsystem, category: "keys")
    /// Web-view load failures and content-rule compile or save failures.
    public static let web = Logger(subsystem: subsystem, category: "web")
    /// Local cache reads that failed (`ReadingSession.cacheReadFailed`).
    public static let store = Logger(subsystem: subsystem, category: "store")

    private static let subsystem = LinkboyCore.bundleID
}
