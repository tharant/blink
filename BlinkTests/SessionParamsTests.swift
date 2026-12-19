//////////////////////////////////////////////////////////////////////////////////
//
// B L I N K
//
// Copyright (C) 2016-2019 Blink Mobile Shell Project
//
// This file is part of Blink.
//
// Blink is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// Blink is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with Blink. If not, see <http://www.gnu.org/licenses/>.
//
// In addition, Blink is also subject to certain additional terms under
// GNU GPL version 3 section 7.
//
// You should have received a copy of these additional terms immediately
// following the terms and conditions of the GNU General Public License
// which accompanied the Blink Source Code. If not, see
// <http://www.github.com/blinksh/blink>.
//
////////////////////////////////////////////////////////////////////////////////


import XCTest
@testable import Blink

class SessionParamsTests: XCTestCase {

  // Secure coding persists the config fields, but the snapshot storage is
  // runtime-only transport and must not be written into the archive.
  func testSecureCodingPersistsConfigButNotSnapshot() {
    let mosh = MoshParams()
    mosh.ip = "192.168.1.1"
    mosh.port = "22"
    mosh.key = "id_ed25519"
    mosh.putEncodedState(Data([0x01, 0x02, 0x03]))

    let params = MCPParams()
    params.childSessionType = "mosh"
    params.childSessionParams = mosh

    let restored = secureRoundTrip(params)
    XCTAssertEqual(restored?.childSessionType, "mosh")

    let restoredMosh = restored?.childSessionParams as? MoshParams
    XCTAssertEqual(restoredMosh?.ip, "192.168.1.1")
    XCTAssertEqual(restoredMosh?.port, "22")
    XCTAssertEqual(restoredMosh?.key, "id_ed25519")
    XCTAssertNil(restoredMosh?.encodedStateStorage, "Snapshot must not be persisted")
  }

  // The snapshot passes through once: put makes it available, take returns and
  // drains it. MCPParams forwards to its child, so this also covers composition.
  func testSnapshotTransportDrainsOnce() {
    let params = MCPParams()
    params.childSessionParams = MoshParams()

    XCTAssertFalse(params.hasEncodedState())

    let snapshot = Data([0xAA, 0xBB])
    params.putEncodedState(snapshot)
    XCTAssertTrue(params.hasEncodedState())

    XCTAssertEqual(params.takeEncodedState(), snapshot)
    XCTAssertFalse(params.hasEncodedState(), "take must drain the snapshot")
    XCTAssertNil(params.takeEncodedState())
  }

  private func secureRoundTrip(_ params: MCPParams) -> MCPParams? {
    let archiver = NSKeyedArchiver(requiringSecureCoding: true)
    archiver.encode(params, forKey: "params")
    let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: archiver.encodedData)
    return unarchiver?.decodeObject(of: MCPParams.self, forKey: "params")
  }
}

// GeoAutoTests drives the GeoAutomation state machine co-located in GeoManager
// (design: docs/superpowers/specs/2026-12-11-geo-auto-track-design.md §1/§2/§8).
// Not runnable locally (no Xcode); CI gate at Task 5.
final class GeoAutoTests: XCTestCase {

  override func setUp() {
    super.setUp()
    // Master ON is the precondition of the state machine tests; the one test
    // that needs it off flips it explicitly in its body.
    BKUserConfigurationManager.setUserSettingsValue(true, forKey: BKUserConfigAutoGeoTrack)
  }

  override func tearDown() {
    // GeoManager is a singleton and the master switch persists in defaults:
    // restore master OFF, stop, and drop automation ownership per the design.
    // The test-hook count reset keeps the suite order-independent (the counter
    // intentionally survives a feature toggle, so it must be forced here).
    BKUserConfigurationManager.setUserSettingsValue(false, forKey: BKUserConfigAutoGeoTrack)
    GeoManager.shared()._geoAutoTestSetSessionCount(0)
    GeoManager.shared().geoUserStop()
    GeoManager.shared().geoAutoFeatureToggledOff()
    super.tearDown()
  }

  func testPolicyMasterOffAlwaysNo() {
    BKUserConfigurationManager.setUserSettingsValue(false, forKey: BKUserConfigAutoGeoTrack)
    XCTAssertFalse(GeoManager.geoAutoPolicy(forHostAlias: nil))
    XCTAssertFalse(GeoManager.geoAutoPolicy(forHostAlias: "x"))
    XCTAssertFalse(GeoManager.geoAutoPolicyForLongLivedCommand())
  }

  func testPolicyNilAliasFollowsMaster() {
    XCTAssertTrue(GeoManager.geoAutoPolicy(forHostAlias: nil))
    XCTAssertTrue(GeoManager.geoAutoPolicyForLongLivedCommand())
  }

  func testAcquireStartsReleaseStops() {
    GeoManager.shared().geoAutoAcquire()
    XCTAssertTrue(GeoManager.shared().traking)

    GeoManager.shared().geoAutoRelease()
    XCTAssertFalse(GeoManager.shared().traking)
  }

  func testReleaseWithoutAcquireIsClamped() {
    GeoManager.shared().geoAutoAcquire()
    GeoManager.shared().geoAutoRelease()
    GeoManager.shared().geoAutoRelease() // imbalance: clamped at zero
    GeoManager.shared().geoAutoAcquire()
    XCTAssertTrue(GeoManager.shared().traking,
                  "the clamp must not poison the counter")
  }

  func testUserTrackSurvivesSessionRelease() {
    GeoManager.shared().geoUserStart()
    GeoManager.shared().geoAutoAcquire()
    GeoManager.shared().geoAutoRelease()
    XCTAssertTrue(GeoManager.shared().traking,
                  "automation must never cancel user-initiated tracking (G4)")

    GeoManager.shared().geoUserStop()
    XCTAssertFalse(GeoManager.shared().traking)
  }

  func testAcquireWhileUserOwned() {
    GeoManager.shared().geoUserStart()
    GeoManager.shared().geoAutoAcquire()
    GeoManager.shared().geoAutoRelease()
    XCTAssertTrue(GeoManager.shared().traking,
                  "acquire/release while user-owned must not change state (E8)")
  }

  func testToggleOffStopsOnlyAutoTrack() {
    GeoManager.shared().geoAutoAcquire()
    GeoManager.shared().geoAutoFeatureToggledOff()
    XCTAssertFalse(GeoManager.shared().traking)

    GeoManager.shared().geoUserStart()
    GeoManager.shared().geoAutoFeatureToggledOff()
    XCTAssertTrue(GeoManager.shared().traking,
                  "master switch off must not stop user-owned tracking (E6)")
  }

  func testUserStopSuppressesRearmUntilBoundary() {
    GeoManager.shared().geoAutoAcquire()
    GeoManager.shared().geoAutoAcquire()
    GeoManager.shared().geoUserStop()
    XCTAssertFalse(GeoManager.shared().traking)

    GeoManager.shared().geoAutoRelease()
    GeoManager.shared().geoAutoRelease()
    GeoManager.shared().geoAutoAcquire()
    XCTAssertTrue(GeoManager.shared().traking,
                  "the next qualifying session boundary re-arms tracking (E5)")
  }

  func testReconcileDoesNotStopWhileCounted() {
    GeoManager.shared().geoAutoAcquire()
    GeoManager.shared().geoAutoAcquire()
    GeoManager.shared().geoAutoReconcile()
    XCTAssertTrue(GeoManager.shared().traking,
                  "reconcile must not stop while sessions are counted")

    GeoManager.shared()._geoAutoTestSetSessionCount(0)
    GeoManager.shared().geoAutoReconcile()
    XCTAssertFalse(GeoManager.shared().traking)
  }

  // Per-host mode matrix. `BKHosts.withHost:` returns nil for an unknown alias
  // (BlinkConfig/BKHosts.m `withHost:` looks up the loaded list only), which
  // certifies the resolver's unknown-alias path and makes a saved-host lookup
  // reliable. There is no host-delete API, so a single temporary host with a
  // unique alias is reused for the whole matrix and the hosts archive file is
  // removed before the test returns.
  func testPolicySavedHostModeMatrix() {
    let unknown = "__geo_auto_test_unknown_host__"
    XCTAssertTrue(GeoManager.geoAutoPolicy(forHostAlias: unknown),
                  "unknown alias falls back to the master switch")

    BKHosts.loadHosts()
    let alias = "__geo_auto_test_host__"
    guard let host = BKHosts.saveHost(
      alias,
      withNewHost: alias,
      hostName: "geo-auto-test.invalid",
      sshPort: "22",
      user: "geoauto",
      password: nil,
      hostKey: "",
      moshServer: "",
      moshPredictOverwrite: nil,
      moshExperimentalIP: BKMoshExperimentalIPNone,
      moshPortRange: "",
      startUpCmd: "",
      prediction: BKMoshPredictionAdaptive,
      proxyCmd: nil,
      proxyJump: nil,
      sshConfigAttachment: "",
      fpDomainsJSON: "",
      agentForwardPrompt: BKAgentForwardNo,
      agentForwardKeys: [],
      geoTrack: BKGeoTrackMode.inherit.rawValue
    ) else {
      XCTFail("the temporary host could not be saved")
      return
    }

    // GeoTrack values are pinned by Task 4 (Inherit = 0, On = 1, Off = 2).
    XCTAssertTrue(GeoManager.geoAutoPolicy(forHostAlias: alias),
                  "Inherit follows the master switch (ON)")
    host.geoTrack = BKGeoTrackMode.off.rawValue
    XCTAssertFalse(GeoManager.geoAutoPolicy(forHostAlias: alias),
                  "hosts forcing Off suppress auto tracking")
    host.geoTrack = BKGeoTrackMode.on.rawValue
    XCTAssertTrue(GeoManager.geoAutoPolicy(forHostAlias: alias),
                  "hosts forcing On keep auto tracking")

    try? FileManager.default.removeItem(
      at: URL(fileURLWithPath: BlinkPaths.blinkHostsFile()))
  }
}
