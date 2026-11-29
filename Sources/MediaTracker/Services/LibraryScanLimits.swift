import Foundation

/// Shared scan-limit constants for full-library fetches that intentionally
/// approximate a surface. Correctness-sensitive queries drain completely in
/// batches instead of using a candidate cap.
enum LibraryScanLimits {
    /// Batch size for complete, cancellable library scans.
    static let refinementBatchSize = 500
    /// Broad facet sets use the lean sequential path; large ID IN-lists are slower.
    static let indexedFacetCandidateLimit = 500
    /// Calendar view: max items scanned when the indexed-facet path is unavailable.
    static let calendarScanCap = 2000
    /// Stats surfaces (year in review, scoped stats): max items aggregated.
    static let statsScanCap = 2000
    /// Smart-collection counting: max items fetched for Swift-level rule evaluation.
    static let smartCollectionCountCap = 2000
    /// Metadata-only scans (distinct years, release-date windows): max items fetched.
    static let metadataScanCap = 2000
}
