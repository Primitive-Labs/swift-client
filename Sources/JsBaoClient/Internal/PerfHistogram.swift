import Foundation

// The client-timing histogram, version 1: the Swift client's copy of the
// server's bucket bounds (#7028; the JS client's `perfHistogram.ts`).
//
// 43 buckets: index 0 is under 1 ms; indexes 1 to 40 are log-scale from 1 ms
// to 100 s, eight per factor of ten; index 41 is 100 s up to 120 s; index 42 is
// 120 s and over. A value equal to a bound is in the bucket that starts there.
// The bounds are literals, tested against the fixture the server and the JS
// client are tested against, so no two disagree.

/// The histogram layout posted as `histogramVersion`.
let perfHistogramVersion = 1

/// How many buckets a version-1 histogram has.
let perfHistogramBucketCount = 43

/// The lower bound of buckets 1 to 42, in milliseconds; bucket 0 is everything under the first.
let perfHistogramLowerBounds: [Double] = [
    1, 1.334, 1.778, 2.371, 3.162, 4.217, 5.623, 7.499,
    10, 13.34, 17.78, 23.71, 31.62, 42.17, 56.23, 74.99,
    100, 133.4, 177.8, 237.1, 316.2, 421.7, 562.3, 749.9,
    1000, 1334, 1778, 2371, 3162, 4217, 5623, 7499,
    10000, 13340, 17780, 23710, 31620, 42170, 56230, 74990,
    100000, 120000,
]

/// The bucket `ms` falls in: the number of lower bounds at or under it. A
/// value under 1 ms, or one that is not a number, is in bucket 0.
func perfHistogramBucket(_ ms: Double) -> Int {
    guard ms >= perfHistogramLowerBounds[0] else { return 0 }
    var low = 0
    var high = perfHistogramLowerBounds.count
    while low < high {
        let mid = (low + high) / 2
        if ms >= perfHistogramLowerBounds[mid] { low = mid + 1 } else { high = mid }
    }
    return low
}
