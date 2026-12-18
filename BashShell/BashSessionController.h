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

#import "TermDevice.h"

@class BashHostBridge;

NS_ASSUME_NONNULL_BEGIN

@interface BashSessionController : NSObject <TermDeviceReadlineListener>

@property (nonatomic, weak, nullable) TermDevice *device;

/// Invoked (on the execute thread) after an interactive shell ends normally,
/// so swap-mode callers can finish their session. Not invoked on start failure.
@property (nonatomic, copy, nullable) void (^onExit)(void);

/// YES when runInteractive failed to create the bash handle. Callers decide
/// whether to fall back to the blink> prompt (swap mode) or return an error
/// (nested `bash` command).
@property (nonatomic, readonly) BOOL startupFailed;

/// Internal host bridge (used by the C host callback to resolve its owner).
@property (nonatomic, readonly, nullable) BashHostBridge *hostBridge;

- (instancetype)initWithDevice:(nullable TermDevice *)device;
- (instancetype)initWithDevice:(nullable TermDevice *)device interactive:(BOOL)interactive;

/// Runs the interactive REPL (loads the rc script, queries PS1, reads whole
/// lines from the device) until `exit`/EOF. Returns when the shell exits.
- (void)runInteractive;

/// Cancels any running command/prompt and causes the interactive loop to
/// unwind. Called by MCPSession.kill on teardown.
- (void)terminate;

/// Runs a single script (non-interactive, no rc script) streaming output to
/// the device. Returns the script's exit code. Positional arguments are
/// injected via `set --` and exported as BLINK_BASH_ARGS.
- (int)runScript:(NSString *)script arguments:(nullable NSArray<NSString *> *)arguments;

/// Reads a script file from Blink's filesystem and runs it non-interactively.
- (int)runScriptFile:(NSString *)path arguments:(nullable NSArray<NSString *> *)arguments;

@end

NS_ASSUME_NONNULL_END
