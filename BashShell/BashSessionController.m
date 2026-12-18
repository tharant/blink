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

#import "BashSessionController.h"
#import "BashHostBridge.h"
#import "BlinkPaths.h"

#include <dispatch/dispatch.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#import "blink_bashkit.h"

typedef NS_ENUM(NSInteger, BashLineResult) {
  BashLineResultLine,
  BashLineResultInterrupted,
  BashLineResultEOF,
};

@interface BashSessionController ()
- (void)writeOutputBytes:(const char *)bytes length:(size_t)len stream:(int)stream;
- (void)writeErrorString:(NSString *)text;
- (BOOL)ensureHandleWithInteractive:(BOOL)interactive
                   extraEnvironment:(nullable NSDictionary<NSString *, NSString *> *)extraEnvironment
                       errorMessage:(NSString * _Nullable * _Nullable)errorMessage;
- (void)cleanupHandle;
- (nullable blink_bash *)acquireHandle;
- (void)relinquishHandle;
- (void)beginListener;
- (void)endListener;
- (int)executeScript:(NSString *)script;
- (nullable NSString *)captureCommand:(NSString *)command;
- (NSString *)displayCwdForCwd:(NSString *)cwd;
- (NSString *)expandPrompt:(NSString *)ps1 cwd:(nullable NSString *)cwd;
- (void)loadInitialPromptSettings;
- (NSString *)currentPrompt;
- (BOOL)isExitCommand:(NSString *)line;
- (BOOL)deviceInputHungUp;
- (BashLineResult)waitForLineWithPrompt:(NSString *)prompt line:(NSString * _Nullable * _Nullable)outLine;
@end

static NSString *BashCharacterString(unichar c) {
  return [NSString stringWithCharacters:&c length:1];
}

static void BashOutputCallback(void *ctx, int stream, const char *bytes, size_t len) {
  if (!ctx || !bytes || len == 0) {
    return;
  }
  BashSessionController *controller = (__bridge BashSessionController *)ctx;
  [controller writeOutputBytes:bytes length:len stream:stream];
}

@implementation BashSessionController {
  blink_bash *_handle;
  NSCondition *_handleCondition;
  NSUInteger _handleUseCount;
  BOOL _handleClosing;
  BashHostBridge *_bridge;
  id<TermDeviceReadlineListener> _previousListener;
  BOOL _interactive;
  BOOL _running;
  BOOL _executing;
  BOOL _terminated;
  BOOL _startupFailed;
  BOOL _bridgeRegistered;
  BOOL _capturingOutput;
  NSMutableData *_capturedOutput;
  NSString *_interactivePS1;
  NSString *_interactiveCwd;
  BOOL _interactivePS1Loaded;
  dispatch_semaphore_t _lineSema;
  BOOL _waitingForLine;
  BOOL _lineWasSubmitted;
  NSString *_pendingLine;
  BOOL _promptInterrupted;
  BOOL _promptEof;
}

- (instancetype)initWithDevice:(TermDevice *)device {
  return [self initWithDevice:device interactive:YES];
}

- (instancetype)initWithDevice:(TermDevice *)device interactive:(BOOL)interactive {
  if (self = [super init]) {
    _device = device;
    _interactive = interactive;
    _bridge = [[BashHostBridge alloc] initWithDevice:device];
    _handleCondition = [[NSCondition alloc] init];
    _handleUseCount = 0;
    _handleClosing = NO;
  }
  return self;
}

- (void)dealloc {
  [self cleanupHandle];
}

- (BOOL)startupFailed {
  return _startupFailed;
}

- (BashHostBridge *)hostBridge {
  return _bridge;
}

#pragma mark - Output

- (void)writeOutputBytes:(const char *)bytes length:(size_t)len stream:(int)stream {
  if (!bytes || len == 0) {
    return;
  }
  if (_capturingOutput && stream == 1) {
    [_capturedOutput appendBytes:bytes length:len];
    return;
  }
  TermDevice *device = self.device;
  if (device) {
    TermStream *streams = device.stream;
    FILE *out = (stream == 2) ? streams.err : streams.out;
    if (!out) {
      out = streams.out;
    }
    if (out) {
      fwrite(bytes, 1, len, out);
      fflush(out);
    }
  } else {
    FILE *out = (stream == 2) ? stderr : stdout;
    fwrite(bytes, 1, len, out);
    fflush(out);
  }
}

- (void)writeErrorString:(NSString *)text {
  if (text.length == 0) {
    return;
  }
  NSString *line = [text hasSuffix:@"\n"] ? text : [text stringByAppendingString:@"\n"];
  NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
  if (data.length > 0) {
    [self writeOutputBytes:data.bytes length:data.length stream:2];
  }
}

#pragma mark - Handle lifecycle

- (blink_bash *)acquireHandle {
  [_handleCondition lock];
  blink_bash *handle = nil;
  if (_handle && !_handleClosing) {
    handle = _handle;
    _handleUseCount += 1;
  }
  [_handleCondition unlock];
  return handle;
}

- (void)relinquishHandle {
  [_handleCondition lock];
  if (_handleUseCount > 0) {
    _handleUseCount -= 1;
  }
  if (_handleUseCount == 0) {
    [_handleCondition broadcast];
  }
  [_handleCondition unlock];
}

- (BOOL)ensureHandleWithInteractive:(BOOL)interactive
                   extraEnvironment:(NSDictionary<NSString *, NSString *> *)extraEnvironment
                       errorMessage:(NSString **)errorMessage {
  [_handleCondition lock];
  BOOL hasHandle = (_handle != NULL && !_handleClosing);
  [_handleCondition unlock];
  if (hasHandle) {
    return YES;
  }
  [_bridge captureCurrentContext];
  NSString *config = [BashHostBridge configJSONWithInteractive:interactive
                                              extraEnvironment:extraEnvironment];
  char *error = NULL;
  [BashHostBridge registerBridge:_bridge];
  _bridgeRegistered = YES;
  [BashHostBridge setActiveBridge:_bridge];
  blink_bash *handle = blink_bash_create(config.UTF8String,
                                         BashHostBridgeCallback,
                                         BashOutputCallback,
                                         (__bridge void *)self,
                                         &error);
  [BashHostBridge setActiveBridge:nil];
  if (!handle) {
    [BashHostBridge unregisterBridge:_bridge];
    _bridgeRegistered = NO;
    NSString *message = nil;
    if (error) {
      message = [NSString stringWithUTF8String:error];
      blink_bash_free_string(error);
    }
    _startupFailed = YES;
    if (errorMessage) {
      *errorMessage = message ?: @"blink-bash: failed to start";
    }
    return NO;
  }
  [_handleCondition lock];
  _handle = handle;
  _handleClosing = NO;
  _handleUseCount = 0;
  [_handleCondition unlock];
  return YES;
}

- (void)cleanupHandle {
  BashHostBridge *bridge = _bridge;
  blink_bash *handle = NULL;
  [_handleCondition lock];
  handle = _handle;
  _handle = NULL;
  _handleClosing = YES;
  // Wait for any concurrent execute/cancel holder to leave the shim before
  // reclaiming the handle; new holders are refused while closing.
  while (_handleUseCount > 0) {
    [_handleCondition wait];
  }
  [_handleCondition unlock];
  if (handle) {
    blink_bash_cancel(handle);
  }
  [bridge cancelActiveCommand];
  if (handle) {
    // blink_bash_free waits for any abandoned host-callback task; the bridge
    // remains registered and alive until that completes.
    blink_bash_free(handle);
  }
  [bridge waitForActiveCallbacks];
  if (_bridgeRegistered) {
    [BashHostBridge unregisterBridge:bridge];
    _bridgeRegistered = NO;
  }
}

- (void)beginListener {
  TermDevice *device = self.device;
  if (!device) {
    return;
  }
  _previousListener = device.readlineListener;
  device.readlineListener = self;
}

- (void)endListener {
  TermDevice *device = self.device;
  if (device && device.readlineListener == self) {
    device.readlineListener = _previousListener;
  }
  _previousListener = nil;
}

#pragma mark - Execution

- (int)executeScript:(NSString *)script {
  blink_bash *handle = [self acquireHandle];
  if (!handle) {
    return 1;
  }
  NSString *body = script ?: @"";
  int exitCode = 0;
  char *error = NULL;
  [_bridge beginExecute];
  @synchronized(self) {
    _executing = YES;
  }
  [BashHostBridge setActiveBridge:_bridge];
  int rc = blink_bash_execute(handle,
                              body.UTF8String,
                              strlen(body.UTF8String),
                              &exitCode,
                              &error);
  [BashHostBridge setActiveBridge:nil];
  @synchronized(self) {
    _executing = NO;
  }
  if (rc != 0 || error) {
    // A cancel/timeout may have abandoned an in-flight blocking host callback.
    blink_bash_cancel(handle);
    [_bridge cancelActiveCommand];
  }
  [self relinquishHandle];
  if (error) {
    NSString *message = [NSString stringWithUTF8String:error];
    if (message.length > 0) {
      [self writeErrorString:message];
    } else if (rc != 0) {
      [self writeErrorString:@"blink-bash: execution failed"];
    }
    blink_bash_free_string(error);
  } else if (rc != 0 && exitCode == 0) {
    exitCode = 1;
  }
  if (rc != 0 && exitCode == 0) {
    exitCode = 1;
  }
  return exitCode;
}

- (NSString *)captureCommand:(NSString *)command {
  blink_bash *handle = [self acquireHandle];
  if (!handle) {
    return nil;
  }
  _capturingOutput = YES;
  _capturedOutput = [NSMutableData data];
  int exitCode = 0;
  char *error = NULL;
  @synchronized(self) {
    _executing = YES;
  }
  [BashHostBridge setActiveBridge:_bridge];
  int rc = blink_bash_execute(handle,
                              command.UTF8String,
                              strlen(command.UTF8String),
                              &exitCode,
                              &error);
  [BashHostBridge setActiveBridge:nil];
  @synchronized(self) {
    _executing = NO;
  }
  [self relinquishHandle];
  _capturingOutput = NO;
  if (error) {
    blink_bash_free_string(error);
  }
  NSString *result = [[NSString alloc] initWithData:_capturedOutput encoding:NSUTF8StringEncoding] ?: @"";
  _capturedOutput = nil;
  return (rc == 0) ? result : nil;
}

#pragma mark - Prompt

- (NSString *)displayCwdForCwd:(NSString *)cwd {
  NSString *home = [BlinkPaths homePath] ?: NSHomeDirectory();
  if (cwd.length == 0) {
    return @"~";
  }
  if (home.length > 0 && [cwd isEqualToString:home]) {
    return @"~";
  }
  NSString *homePrefix = [home stringByAppendingString:@"/"];
  if (home.length > 0 && [cwd hasPrefix:homePrefix]) {
    return [@"~" stringByAppendingString:[cwd substringFromIndex:home.length]];
  }
  return cwd;
}

- (NSString *)expandPrompt:(NSString *)ps1 cwd:(NSString *)cwd {
  NSString *raw = ps1.length > 0 ? ps1 : @"\\w\\$ ";
  NSString *displayCwd = [self displayCwdForCwd:cwd];
  NSString *baseName = nil;
  if ([displayCwd isEqualToString:@"~"]) {
    baseName = @"~";
  } else if ([displayCwd isEqualToString:@"/"]) {
    baseName = @"/";
  } else {
    baseName = displayCwd.lastPathComponent;
    if (baseName.length == 0) {
      baseName = @"/";
    }
  }
  NSMutableString *out = [NSMutableString string];
  NSUInteger length = raw.length;
  for (NSUInteger i = 0; i < length; i++) {
    unichar c = [raw characterAtIndex:i];
    if (c == '\\' && i + 1 < length) {
      unichar next = [raw characterAtIndex:i + 1];
      switch (next) {
        case 'w':
          [out appendString:displayCwd];
          i++;
          break;
        case 'W':
          [out appendString:baseName];
          i++;
          break;
        case 'u':
          [out appendString:@"blink"];
          i++;
          break;
        case 'h':
          [out appendString:@"blink"];
          i++;
          break;
        case '$':
          [out appendString:(geteuid() == 0 ? @"#" : @"$")];
          i++;
          break;
        case 'n':
          [out appendString:@"\n"];
          i++;
          break;
        case '\\':
          [out appendString:@"\\"];
          i++;
          break;
        case '[':
        case ']':
          i++;
          break;
        case 'e':
          [out appendString:BashCharacterString(0x1b)];
          i++;
          break;
        case '0':
          if (i + 3 < length &&
              [raw characterAtIndex:i + 2] == '3' &&
              [raw characterAtIndex:i + 3] == '3') {
            [out appendString:BashCharacterString(0x1b)];
            i += 3;
          } else {
            [out appendString:@"\\"];
            [out appendString:BashCharacterString(next)];
            i++;
          }
          break;
        default:
          // Literal colors/escapes pass through unchanged.
          [out appendString:@"\\"];
          [out appendString:BashCharacterString(next)];
          i++;
          break;
      }
    } else {
      [out appendString:BashCharacterString(c)];
    }
  }
  return out;
}

- (void)loadInitialPromptSettings {
  _interactivePS1Loaded = YES;
  _interactiveCwd = [BlinkPaths homePath];
  _interactivePS1 = nil;
  // Resolution 3: PS1 is queried once after the rc script loaded. Dynamic
  // $(...) prompts are not re-evaluated on every prompt in v1.
  NSString *query = @"builtin printf '%s\\036%s' \"$PWD\" \"$PS1\"";
  NSString *result = [self captureCommand:query];
  if (result.length > 0) {
    NSString *separator = BashCharacterString(0x1e);
    NSRange range = [result rangeOfString:separator];
    if (range.location != NSNotFound) {
      _interactiveCwd = [result substringToIndex:range.location];
      _interactivePS1 = [result substringFromIndex:NSMaxRange(range)];
    } else {
      _interactivePS1 = result;
    }
  }
}

- (NSString *)currentPrompt {
  if (!_interactivePS1Loaded) {
    [self loadInitialPromptSettings];
  } else {
    // Refresh cwd for \w / \W, preserving the previous $? so a prompt
    // redraw does not clobber the user's last exit status.
    NSString *query = @"__blink_bash_prompt_status=$?; builtin printf '%s\\036%s' \"$PWD\" \"$__blink_bash_prompt_status\"; (exit \"$__blink_bash_prompt_status\")";
    NSString *result = [self captureCommand:query];
    if (result.length > 0) {
      NSString *separator = BashCharacterString(0x1e);
      NSRange range = [result rangeOfString:separator];
      NSString *cwd = (range.location != NSNotFound)
        ? [result substringToIndex:range.location]
        : result;
      if (cwd.length > 0) {
        _interactiveCwd = cwd;
      }
    }
  }
  return [self expandPrompt:_interactivePS1 cwd:_interactiveCwd];
}

#pragma mark - Interactive loop

- (BOOL)isExitCommand:(NSString *)line {
  NSString *trimmed = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if ([trimmed isEqualToString:@"exit"]) {
    return YES;
  }
  NSError *error = nil;
  NSRegularExpression *expression = [NSRegularExpression regularExpressionWithPattern:@"(^|[;&|]\\s*)exit(\\s+[0-9]+)?\\s*;?\\s*$"
                                                                            options:0
                                                                              error:&error];
  if (!expression) {
    return NO;
  }
  return [expression firstMatchInString:trimmed
                                options:0
                                  range:NSMakeRange(0, trimmed.length)] != nil;
}

- (BOOL)deviceInputHungUp {
  TermDevice *device = self.device;
  if (!device) {
    return YES;
  }
  FILE *in = device.stream.in;
  if (!in) {
    return NO;
  }
  int fd = fileno(in);
  if (fd < 0) {
    return NO;
  }
  struct pollfd descriptor = { .fd = fd, .events = 0, .revents = 0 };
  int result = poll(&descriptor, 1, 0);
  // POLLNVAL can appear briefly while Ctrl-C's _EOT swaps the stdin pipe;
  // only a genuine hangup (write end closed) ends the shell.
  return result > 0 && (descriptor.revents & POLLHUP) != 0;
}

- (BashLineResult)waitForLineWithPrompt:(NSString *)prompt line:(NSString **)outLine {
  dispatch_semaphore_t sema = dispatch_semaphore_create(0);
  BOOL terminated = NO;
  @synchronized(self) {
    _lineSema = sema;
    _waitingForLine = YES;
    _pendingLine = nil;
    _lineWasSubmitted = NO;
    _promptInterrupted = NO;
    _promptEof = NO;
    terminated = _terminated;
  }
  if (terminated) {
    @synchronized(self) {
      _waitingForLine = NO;
      if (_lineSema == sema) {
        _lineSema = nil;
      }
    }
    return BashLineResultEOF;
  }
  TermDevice *device = self.device;
  if (!device) {
    @synchronized(self) {
      _waitingForLine = NO;
      if (_lineSema == sema) {
        _lineSema = nil;
      }
    }
    return BashLineResultEOF;
  }
  [device prompt:prompt secure:NO shell:YES];

  BOOL hungUp = NO;
  for (;;) {
    long waitResult = dispatch_semaphore_wait(sema,
      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(200 * NSEC_PER_MSEC)));
    if (waitResult == 0) {
      break;
    }
    if ([self deviceInputHungUp]) {
      hungUp = YES;
      break;
    }
    @synchronized(self) {
      terminated = _terminated;
    }
    if (terminated) {
      break;
    }
  }

  BOOL submitted = NO;
  BOOL interrupted = NO;
  BOOL eofFlag = NO;
  NSString *line = nil;
  @synchronized(self) {
    _waitingForLine = NO;
    if (_lineSema == sema) {
      _lineSema = nil;
    }
    submitted = _lineWasSubmitted;
    line = _pendingLine;
    interrupted = _promptInterrupted;
    eofFlag = _promptEof;
    terminated = _terminated;
    _pendingLine = nil;
    _lineWasSubmitted = NO;
    _promptInterrupted = NO;
    _promptEof = NO;
  }
  if (submitted) {
    if (outLine) {
      *outLine = line ?: @"";
    }
    return BashLineResultLine;
  }
  if (eofFlag || terminated || hungUp) {
    return BashLineResultEOF;
  }
  if (interrupted) {
    return BashLineResultInterrupted;
  }
  return BashLineResultEOF;
}

- (void)runInteractive {
  _startupFailed = NO;
  TermDevice *device = self.device;
  if (!device) {
    _startupFailed = YES;
    return;
  }
  NSString *errorMessage = nil;
  if (![self ensureHandleWithInteractive:YES extraEnvironment:nil errorMessage:&errorMessage]) {
    [self writeErrorString:errorMessage ?: @"blink-bash: failed to start"];
    return;
  }

  [self beginListener];
  _running = YES;
  while (_running) {
    BOOL terminated = NO;
    @synchronized(self) {
      terminated = _terminated;
    }
    if (terminated || [self deviceInputHungUp]) {
      break;
    }
    NSString *prompt = [self currentPrompt];
    @synchronized(self) {
      terminated = _terminated;
    }
    if (terminated) {
      break;
    }
    NSString *line = nil;
    BashLineResult result = [self waitForLineWithPrompt:prompt line:&line];
    if (result == BashLineResultEOF) {
      break;
    }
    if (result == BashLineResultInterrupted) {
      continue;
    }
    if (line.length == 0) {
      continue;
    }
    BOOL shouldExit = [self isExitCommand:line];
    (void)[self executeScript:line];
    if (shouldExit) {
      break;
    }
  }
  _running = NO;
  [self endListener];
  [self cleanupHandle];
  void (^onExit)(void) = self.onExit;
  if (onExit) {
    onExit();
  }
}

- (void)terminate {
  dispatch_semaphore_t sema = nil;
  @synchronized(self) {
    _terminated = YES;
    sema = _lineSema;
  }
  blink_bash *handle = [self acquireHandle];
  if (handle) {
    blink_bash_cancel(handle);
    [self relinquishHandle];
  }
  [_bridge cancelActiveCommand];
  if (sema) {
    dispatch_semaphore_signal(sema);
  }
}

- (int)runScript:(NSString *)script arguments:(NSArray<NSString *> *)arguments {
  NSString *body = script ?: @"";
  NSDictionary<NSString *, NSString *> *extraEnvironment = nil;
  if (arguments.count > 0) {
    NSMutableArray<NSString *> *quoted = [NSMutableArray arrayWithCapacity:arguments.count];
    for (NSString *argument in arguments) {
      [quoted addObject:[BashHostBridge shellQuoteToken:argument ?: @""]];
    }
    NSString *argumentLine = [quoted componentsJoinedByString:@" "];
    body = [NSString stringWithFormat:@"set -- %@\n%@", argumentLine, body];
    extraEnvironment = @{ @"BLINK_BASH_ARGS": argumentLine };
  }

  NSString *errorMessage = nil;
  if (![self ensureHandleWithInteractive:NO extraEnvironment:extraEnvironment errorMessage:&errorMessage]) {
    [self writeErrorString:errorMessage ?: @"blink-bash: failed to start"];
    return 1;
  }
  [self beginListener];
  int exitCode = [self executeScript:body];
  [self endListener];
  [self cleanupHandle];
  return exitCode;
}

- (int)runScriptFile:(NSString *)path arguments:(NSArray<NSString *> *)arguments {
  NSString *expandedPath = [path stringByExpandingTildeInPath];
  NSError *error = nil;
  NSData *data = [NSData dataWithContentsOfFile:expandedPath options:0 error:&error];
  if (!data) {
    [self writeErrorString:[NSString stringWithFormat:@"bash: %@: %@",
                            path,
                            error.localizedDescription ?: @"No such file or directory"]];
    return 127;
  }
  NSString *script = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  if (!script) {
    [self writeErrorString:[NSString stringWithFormat:@"bash: %@: invalid UTF-8 script", path]];
    return 1;
  }
  return [self runScript:script arguments:arguments];
}

#pragma mark - TermDeviceReadlineListener

- (void)lineSubmitted:(NSString *)line {
  NSString *submitted = [line copy] ?: @"";
  dispatch_semaphore_t sema = nil;
  @synchronized(self) {
    if (_waitingForLine && _lineSema) {
      _pendingLine = submitted;
      _lineWasSubmitted = YES;
      sema = _lineSema;
    }
  }
  if (sema) {
    dispatch_semaphore_signal(sema);
  }
}

- (void)handleControl:(NSString *)control {
  if ([control isEqualToString:@"\x03"]) {
    BOOL executing = NO;
    @synchronized(self) {
      executing = _executing;
    }
    if (executing) {
      blink_bash *handle = [self acquireHandle];
      if (handle) {
        blink_bash_cancel(handle);
        [self relinquishHandle];
      }
      [_bridge cancelActiveCommand];
    } else {
      dispatch_semaphore_t sema = nil;
      @synchronized(self) {
        if (_waitingForLine) {
          _promptInterrupted = YES;
          sema = _lineSema;
        }
      }
      if (sema) {
        dispatch_semaphore_signal(sema);
      }
    }
    return;
  }
  if ([control isEqualToString:@"\x04"]) {
    BOOL executing = NO;
    @synchronized(self) {
      executing = _executing;
    }
    if (!executing) {
      dispatch_semaphore_t sema = nil;
      @synchronized(self) {
        if (_waitingForLine) {
          _promptEof = YES;
          sema = _lineSema;
        }
      }
      if (sema) {
        dispatch_semaphore_signal(sema);
      }
    }
    return;
  }
}

@end
