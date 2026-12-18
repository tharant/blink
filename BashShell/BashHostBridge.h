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
//////////////////////////////////////////////////////////////////////////////////

#import <Foundation/Foundation.h>
#include <stddef.h>

#import "blink_bashkit.h"

@class TermDevice;

NS_ASSUME_NONNULL_BEGIN

@interface BashHostBridge : NSObject

- (instancetype)initWithDevice:(nullable TermDevice *)device;

/// Captures the calling thread's ios_system session context so host callbacks
/// that run on a shim worker/blocking thread can attach to a valid session.
- (void)captureCurrentContext;

/// Builds the config JSON consumed by blink_bash_create / the Rust shim,
/// including resolved/standardized `tmp` (NSTemporaryDirectory) and the shared
/// interactive exclusion list.
+ (NSString *)configJSONWithInteractive:(BOOL)interactive
                     extraEnvironment:(nullable NSDictionary<NSString *, NSString *> *)extraEnvironment;

/// Blink-registered command names that should be exposed to bashkit as host
/// commands: the union of the two live dictionaries (commandDictionary.plist
/// and blinkCommandsDictionary.plist; extraCommandsDictionary.plist is not
/// loaded because sideLoading=false) minus bashkit's core utils, the shared
/// interactive exclusions (ssh, mosh, vim, telnet, rlogin, scp, sftp) and
/// `bash` itself. `bash` stays available to bashkit as its virtual builtin and
/// is not in excluded_interactive.
+ (NSArray<NSString *> *)hostCommands;

/// POSIX single-quote escaping; safe to join with spaces for ios_system's
/// command line parser (it understands the '\'' idiom).
+ (NSString *)shellQuoteToken:(NSString *)token;

/// Thread-local active bridge fallback used by the C host callback when the
/// shim's host_cb user_data (the create out_ctx pointer) is NULL or not a
/// BashSessionController. Normal callbacks resolve the owning controller from
/// user_data first, so multiple shells/tabs route to their own bridge.
+ (void)setActiveBridge:(nullable BashHostBridge *)bridge;
+ (nullable BashHostBridge *)activeBridge;

/// Registers/unregisters a live bridge so host callbacks invoked on a shim
/// worker thread (where the controller thread's TLS is unavailable) can find
/// the owning bridge. Registered for the controller's lifetime only.
+ (void)registerBridge:(BashHostBridge *)bridge;
+ (void)unregisterBridge:(BashHostBridge *)bridge;

/// Per-execute lifecycle around blink_bash_execute.
- (void)beginExecute;
- (void)cancelActiveCommand;
- (void)waitForActiveCallbacks;

/// The per-bridge ios_system session record (_hostSessionKey) is retained for
/// the bridge's lifetime. ios_closeSession() is not safe here: it clears the
/// calling thread's TLS currentSession unconditionally and does not free the
/// record, which could clobber an unrelated session on the teardown thread.

@end

/// Implementation of blink_bash_host_cb: runs an ios_system command with
/// captured stdio and returns malloc'd stdout/stderr buffers owned by the shim.
extern int BashHostBridgeCallback(void * _Nullable user_data,
                                  const char *name,
                                  const char *const *argv, int argc,
                                  const char *stdin_bytes, size_t stdin_len,
                                  const char *cwd,
                                  char **out_stdout, size_t *out_stdout_len,
                                  char **out_stderr, size_t *out_stderr_len,
                                  int *out_exit_code);

NS_ASSUME_NONNULL_END
