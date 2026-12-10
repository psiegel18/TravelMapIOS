import Foundation
import CoreLocation

/// Matches GPS coordinates to TravelMapping route segments using a spatial grid index.
class SegmentMatcher {

    // MARK: - Spatial Grid

    private struct GridCell: Hashable {
        let latBucket: Int
        let lngBucket: Int
    }

    private static let cellSize: Double = 0.01 // ~1.1 km

    private var segmentCache: [String: TravelMappingAPI.MapSegment] = [:]
    private var spatialGrid: [GridCell: [String]] = [:]  // cell -> segment IDs
    private var rootToListName: [String: String] = [:]   // root -> "FL I-95" style list name
    private var currentBBox: (minLat: Double, maxLat: Double, minLng: Double, maxLng: Double)?

    // MARK: - Tracking State

    private var currentSegmentID: String?
    private var currentSegmentEntryTime: Date?
    private var pendingSegmentID: String?
    private var pendingMatchCount: Int = 0
    private var pendingFirstMatchTime: Date?
    private(set) var matchedSegments: [MatchedSegment] = []

    private static let matchThreshold: CLLocationDistance = 60   // meters, perpendicular projection
    private static let endpointMatchThreshold: CLLocationDistance = 25  // tighter when projection clamps to a segment endpoint
    private static let minConsecutiveMatches = 3
    private static let bboxPadding: Double = 0.5  // ~35 miles
    private static let refetchThreshold: Double = 0.125 // ~25% of bbox
    private static let bearingTolerance: Double = 30  // degrees — heading must align with segment direction (or its 180° complement)
    private static let minSpeedForBearingCheck: Double = 2.235  // ~5 mph; CLLocation.course is unreliable below this

    // MARK: - Public API

    /// Process a GPS point and return the matched segment (if any).
    func processPoint(_ point: GPSPoint) -> TravelMappingAPI.MapSegment? {
        // Negative horizontalAccuracy means the fix is invalid, not "very accurate"
        guard point.horizontalAccuracy >= 0 && point.horizontalAccuracy < 200 else { return nil } // filter bad fixes

        let cell = gridCell(for: point.coordinate)
        let neighborCells = neighbors(of: cell)

        var bestSegment: TravelMappingAPI.MapSegment?
        var bestDistance: CLLocationDistance = .greatestFiniteMagnitude
        let useBearingFilter = point.course >= 0 && point.speed >= Self.minSpeedForBearingCheck

        var visited = Set<String>()
        for neighborCell in neighborCells {
            guard let segmentIDs = spatialGrid[neighborCell] else { continue }
            for segID in segmentIDs {
                guard !visited.contains(segID), let seg = segmentCache[segID] else { continue }
                visited.insert(segID)

                // Bearing filter — drop segments perpendicular to (or otherwise misaligned with)
                // the user's actual direction of travel. Kills overpass / cross-street false positives.
                if useBearingFilter && !bearingMatches(course: point.course, segStart: seg.start, segEnd: seg.end) {
                    continue
                }

                let result = perpendicularDistance(
                    point: point.coordinate,
                    segStart: seg.start,
                    segEnd: seg.end
                )

                // Endpoint-clamped projections mean the GPS point is past the segment, not perpendicular
                // to it — those need a much tighter threshold or touching/intersecting roads pull matches.
                let threshold = result.isClamped ? Self.endpointMatchThreshold : Self.matchThreshold
                if result.distance > threshold { continue }

                if result.distance < bestDistance {
                    bestDistance = result.distance
                    bestSegment = seg
                }
            }
        }

        guard let matched = bestSegment else {
            // No match — if we were tracking a segment, finalize it
            if currentSegmentID != nil {
                finalizeCurrentSegment(at: point.timestamp)
            }
            clearPendingCandidate()
            return nil
        }

        // Same segment as before — any pending switch candidate was jitter
        if matched.id == currentSegmentID {
            clearPendingCandidate()
            return matched
        }

        // Different segment — require minConsecutiveMatches consecutive hits on the
        // SAME candidate before committing, so one noisy overpass/cross-street point
        // can't hijack the track.
        if matched.id == pendingSegmentID {
            pendingMatchCount += 1
        } else {
            pendingSegmentID = matched.id
            pendingMatchCount = 1
            pendingFirstMatchTime = point.timestamp
        }

        guard pendingMatchCount >= Self.minConsecutiveMatches else {
            return currentSegmentID.flatMap { segmentCache[$0] }
        }

        // Commit to new segment
        if currentSegmentID != nil {
            finalizeCurrentSegment(at: pendingFirstMatchTime ?? point.timestamp)
        }

        currentSegmentID = matched.id
        currentSegmentEntryTime = pendingFirstMatchTime ?? point.timestamp
        clearPendingCandidate()

        return matched
    }

    private func clearPendingCandidate() {
        pendingSegmentID = nil
        pendingMatchCount = 0
        pendingFirstMatchTime = nil
    }

    /// Check if we need to fetch new segment data from the API.
    func needsRefetch(for coordinate: CLLocationCoordinate2D) -> Bool {
        guard let bbox = currentBBox else { return true }

        let latMargin = (bbox.maxLat - bbox.minLat) * Self.refetchThreshold
        let lngMargin = (bbox.maxLng - bbox.minLng) * Self.refetchThreshold

        return coordinate.latitude < bbox.minLat + latMargin ||
               coordinate.latitude > bbox.maxLat - latMargin ||
               coordinate.longitude < bbox.minLng + lngMargin ||
               coordinate.longitude > bbox.maxLng - lngMargin
    }

    /// Compute the bounding box to fetch for a given center point.
    func boundingBox(for coordinate: CLLocationCoordinate2D) -> (minLat: Double, maxLat: Double, minLng: Double, maxLng: Double) {
        let pad = Self.bboxPadding
        return (
            coordinate.latitude - pad,
            coordinate.latitude + pad,
            coordinate.longitude - pad,
            coordinate.longitude + pad
        )
    }

    /// "FL I-95" for "fl.i095", once the route's metadata has been fetched
    func listName(forRoot root: String) -> String? {
        rootToListName[root]
    }

    /// Update the segment cache with new data from the API. `routes` supplies the
    /// root → listName mapping (e.g. "fl.i095" → "FL I-95") that MatchedSegment and
    /// the .list export need — segments alone only carry the root.
    func updateCache(
        segments: [TravelMappingAPI.MapSegment],
        routes: [TravelMappingAPI.RouteMetadata],
        bbox: (minLat: Double, maxLat: Double, minLng: Double, maxLng: Double)
    ) {
        currentBBox = bbox

        for route in routes where !route.listName.isEmpty {
            rootToListName[route.root] = route.listName
        }

        for seg in segments {
            if segmentCache[seg.id] == nil {
                segmentCache[seg.id] = seg
                indexSegment(seg)
            }
        }
    }

    /// Returns coordinates for all segments that have been matched during this trip.
    var matchedSegmentCoordinates: [(start: CLLocationCoordinate2D, end: CLLocationCoordinate2D)] {
        var coords: [(CLLocationCoordinate2D, CLLocationCoordinate2D)] = []
        var seen = Set<String>()
        for seg in matchedSegments {
            let key = "\(seg.root)|\(seg.startWaypoint)|\(seg.endWaypoint)"
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            // Find the cached segment with matching root and waypoints
            if let cached = segmentCache.values.first(where: {
                $0.root == seg.root && $0.startName == seg.startWaypoint && $0.endName == seg.endWaypoint
            }) {
                coords.append((cached.start, cached.end))
            }
        }
        // Also include the currently active segment
        if let currentID = currentSegmentID, let seg = segmentCache[currentID] {
            coords.append((seg.start, seg.end))
        }
        return coords
    }

    /// Finalize tracking — flush any in-progress segment.
    func finalizeTrip(at exitTime: Date = Date()) -> [MatchedSegment] {
        if currentSegmentID != nil {
            finalizeCurrentSegment(at: exitTime)
        }
        return matchedSegments
    }

    /// Runs matching again over a saved GPS track, downloading segments along the way —
    /// for a trip whose live matching came up empty because segment downloads failed on
    /// the road. Same thresholds as recording, so the result is what live matching would
    /// have found. Throws if a download fails, rather than returning a partial match.
    static func rematch(points: [GPSPoint], tripType: TripType) async throws -> [MatchedSegment] {
        let matcher = SegmentMatcher()
        let api = tripType == .rail ? TravelMappingAPI.rail : TravelMappingAPI.shared
        let track = points.sorted { $0.timestamp < $1.timestamp }
        // Same filter as processPoint, so a wild fix doesn't trigger a download
        for point in track where point.horizontalAccuracy >= 0 && point.horizontalAccuracy < 200 {
            if matcher.needsRefetch(for: point.coordinate) {
                let bbox = matcher.boundingBox(for: point.coordinate)
                let result = try await api.getVisibleSegments(
                    traveler: "", minLat: bbox.minLat, maxLat: bbox.maxLat, minLng: bbox.minLng, maxLng: bbox.maxLng)
                matcher.updateCache(segments: result.segments, routes: result.routes, bbox: bbox)
            }
            _ = matcher.processPoint(point)
        }
        return matcher.finalizeTrip(at: track.last?.timestamp ?? Date())
    }

    /// Re-seed previously matched segments after the app was killed mid-trip.
    /// Called from the resume path so finalizeTrip() returns the full set, not just the post-resume tail.
    func restoreMatchedSegments(_ segments: [MatchedSegment]) {
        matchedSegments = segments
        currentSegmentID = nil
        currentSegmentEntryTime = nil
        clearPendingCandidate()
    }

    /// Clear all per-trip tracking state. Must be called when a new trip starts —
    /// otherwise the previous trip's matched segments leak into the next trip's
    /// finalizeTrip() output and exported .list file. The spatial segment cache is
    /// kept: it's keyed by location, not by trip.
    func reset() {
        matchedSegments = []
        currentSegmentID = nil
        currentSegmentEntryTime = nil
        clearPendingCandidate()
    }

    /// Drops downloaded segments too — needed when switching between road and rail, whose
    /// segments come from different databases
    func clearCache() {
        segmentCache = [:]
        spatialGrid = [:]
        rootToListName = [:]
        currentBBox = nil
    }

    // MARK: - Private

    private func finalizeCurrentSegment(at exitTime: Date) {
        guard let segID = currentSegmentID,
              let seg = segmentCache[segID],
              let entryTime = currentSegmentEntryTime else { return }

        let matched = MatchedSegment(
            id: UUID(),
            root: seg.root,
            listName: rootToListName[seg.root] ?? seg.root,
            startWaypoint: seg.startName,
            endWaypoint: seg.endName,
            entryTime: entryTime,
            exitTime: exitTime,
            direction: .forward, // simplified — could detect from GPS course
            confidence: 0.8
        )

        // Avoid duplicate consecutive segments
        if let last = matchedSegments.last,
           last.root == matched.root &&
           last.startWaypoint == matched.startWaypoint &&
           last.endWaypoint == matched.endWaypoint {
            // Update exit time of existing
            matchedSegments[matchedSegments.count - 1].exitTime = exitTime
        } else {
            matchedSegments.append(matched)
        }

        currentSegmentID = nil
        currentSegmentEntryTime = nil
    }

    private func gridCell(for coord: CLLocationCoordinate2D) -> GridCell {
        GridCell(
            latBucket: Int(floor(coord.latitude / Self.cellSize)),
            lngBucket: Int(floor(coord.longitude / Self.cellSize))
        )
    }

    private func neighbors(of cell: GridCell) -> [GridCell] {
        var cells: [GridCell] = []
        for dLat in -1...1 {
            for dLng in -1...1 {
                cells.append(GridCell(latBucket: cell.latBucket + dLat, lngBucket: cell.lngBucket + dLng))
            }
        }
        return cells
    }

    private func indexSegment(_ seg: TravelMappingAPI.MapSegment) {
        // Add segment to all grid cells it touches
        let startCell = gridCell(for: seg.start)
        let endCell = gridCell(for: seg.end)

        let minLat = min(startCell.latBucket, endCell.latBucket)
        let maxLat = max(startCell.latBucket, endCell.latBucket)
        let minLng = min(startCell.lngBucket, endCell.lngBucket)
        let maxLng = max(startCell.lngBucket, endCell.lngBucket)

        for lat in minLat...maxLat {
            for lng in minLng...maxLng {
                let cell = GridCell(latBucket: lat, lngBucket: lng)
                spatialGrid[cell, default: []].append(seg.id)
            }
        }
    }

    /// Distance from a point to a line segment plus whether the perpendicular projection
    /// fell outside the segment (and was clamped to an endpoint). Clamped matches are
    /// "near the segment's endpoint" rather than "perpendicular to it" — useful to flag
    /// because they're the source of intersection / overpass false positives.
    private struct DistanceResult {
        let distance: CLLocationDistance
        let isClamped: Bool
    }

    private func perpendicularDistance(
        point: CLLocationCoordinate2D,
        segStart: CLLocationCoordinate2D,
        segEnd: CLLocationCoordinate2D
    ) -> DistanceResult {
        // Use equirectangular projection (fast, accurate for short distances)
        let cosLat = cos(point.latitude * .pi / 180)

        let px = (point.longitude - segStart.longitude) * cosLat
        let py = point.latitude - segStart.latitude
        let dx = (segEnd.longitude - segStart.longitude) * cosLat
        let dy = segEnd.latitude - segStart.latitude

        let segLenSq = dx * dx + dy * dy
        guard segLenSq > 0 else {
            // Degenerate segment (start == end) — treat as a point, always "clamped"
            let dLat = point.latitude - segStart.latitude
            let dLng = (point.longitude - segStart.longitude) * cosLat
            let dist = sqrt(dLat * dLat + dLng * dLng) * 111_320
            return DistanceResult(distance: dist, isClamped: true)
        }

        // Project point onto segment line, clamped to [0,1]
        let rawT = (px * dx + py * dy) / segLenSq
        let t = max(0, min(1, rawT))
        let isClamped = (rawT < 0 || rawT > 1)

        let closestX = segStart.longitude * cosLat + t * dx
        let closestY = segStart.latitude + t * dy

        let distX = point.longitude * cosLat - closestX
        let distY = point.latitude - closestY

        let dist = sqrt(distX * distX + distY * distY) * 111_320 // degrees to meters
        return DistanceResult(distance: dist, isClamped: isClamped)
    }

    /// Heading match: GPS course must be within `bearingTolerance` of the segment's bearing
    /// or its 180° complement (handles driving the segment in either direction).
    private func bearingMatches(
        course: Double,
        segStart: CLLocationCoordinate2D,
        segEnd: CLLocationCoordinate2D
    ) -> Bool {
        let segBearing = bearing(from: segStart, to: segEnd)
        let forwardDiff = angleDifference(course, segBearing)
        let reverseDiff = angleDifference(course, (segBearing + 180).truncatingRemainder(dividingBy: 360))
        return min(forwardDiff, reverseDiff) <= Self.bearingTolerance
    }

    /// Compass bearing from one coordinate to another, 0..<360 degrees.
    private func bearing(from start: CLLocationCoordinate2D, to end: CLLocationCoordinate2D) -> Double {
        let lat1 = start.latitude * .pi / 180
        let lat2 = end.latitude * .pi / 180
        let dLng = (end.longitude - start.longitude) * .pi / 180
        let y = sin(dLng) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLng)
        let degrees = atan2(y, x) * 180 / .pi
        return (degrees + 360).truncatingRemainder(dividingBy: 360)
    }

    /// Smallest absolute difference between two compass angles, in degrees (0...180).
    private func angleDifference(_ a: Double, _ b: Double) -> Double {
        let diff = abs(a - b).truncatingRemainder(dividingBy: 360)
        return min(diff, 360 - diff)
    }
}
