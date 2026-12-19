//////////////////////////////////////////////////////////////////////////////////
//
// B L I N K
//
// Copyright (C) 2016-2018 Blink Mobile Shell Project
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


#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString * BLGeoLockNotification;
extern NSString * BLGeoTrackStateChangeNotification;

@interface GeoManager : NSObject

@property (readonly) BOOL traking;


+ (GeoManager *)shared;

- (void)start;
- (void)lockInDistance:(NSNumber *)meters;
- (void)stop;
- (void)authorize;
- (NSString *)lastJSONN:(int)n;
- (NSString *)currentJSON;

// GeoAutomation — refcounted keep-alive tracking for live remote sessions.
// State machine rules: docs/superpowers/specs/2026-12-11-geo-auto-track-design.md §1,
// policy: §2.
- (void)geoAutoAcquire;           // +1 qualifying session; start per rules
- (void)geoAutoRelease;           // -1 (clamped); stop per rules
- (void)geoUserStart;             // manual track (geo track / quick action / keybinding)
- (void)geoUserStop;              // manual stop (geo stop / quick action)
- (void)geoAutoFeatureToggledOff; // master switch turned off
- (void)geoAutoReconcile;         // suspend-funnel backstop
+ (BOOL)geoAutoPolicyForHostAlias:(NSString * _Nullable)alias; // nil → master only
+ (BOOL)geoAutoPolicyForLongLivedCommand;                      // master only
// TEST HOOK: forces the automation session counter (state machine tests).
- (void)_geoAutoTestSetSessionCount:(NSInteger)count;

@end

NS_ASSUME_NONNULL_END
