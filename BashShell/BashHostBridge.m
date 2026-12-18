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

#import "BashHostBridge.h"
#import "BlinkPaths.h"
#import "TermDevice.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <ios_system/ios_system.h>

static __thread void *BashActiveBridge = NULL;

static NSString *BashCString(const char *s) {
  if (!s) {
    return @"";
  }
  NSString *result = [NSString stringWithUTF8String:s];
  if (!result) {
    result = [[NSString alloc] initWithBytes:s
                                       length:strlen(s)
                                     encoding:NSISOLatin1StringEncoding];
  }
  return result ?: @"";
}

static void BashAssignBuffer(char * _Nullable * _Nullable out,
                             size_t * _Nullable outLen,
                             NSData *data) {
  size_t len = data.length;
  char *buffer = (char *)malloc(len > 0 ? len : 1);
  if (buffer && len > 0) {
    memcpy(buffer, data.bytes, len);
  }
  if (out) {
    *out = buffer;
  }
  if (outLen) {
    *outLen = len;
  }
}

/// Core-utility names that bashkit implements natively (bashkit 0.24.0
/// builtins) and that must not be shadowed by Blink's ios_system commands.
/// Includes the plan's pinned list plus the remaining bashkit builtins found
/// in Blink's command dictionaries. `curl` is intentionally absent: Blink's
/// real curl deliberately shadows bashkit's virtual curl (spec resolution 1).
static NSSet<NSString *> *BashCoreUtilityDenylist(void) {
  static NSSet<NSString *> *denylist = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    denylist = [NSSet setWithArray:@[
      // Pinned list (plan Task 2 step 2)
      @"ls", @"cat", @"echo", @"printf", @"grep", @"sed", @"awk", @"find",
      @"sort", @"tr", @"wc", @"head", @"tail", @"cp", @"mv", @"rm", @"mkdir",
      @"touch", @"cut", @"uniq", @"tee", @"xargs", @"seq", @"basename",
      @"dirname", @"readlink", @"realpath", @"chmod", @"stat", @"date",
      @"sleep", @"true", @"false", @"test", @"env", @"export", @"pwd", @"cd",
      // Other bashkit builtins present in Blink's command dictionaries
      @"bc", @"clear", @"diff", @"du", @"gunzip", @"gzip", @"help", @"history",
      @"less", @"ln", @"printenv", @"rmdir", @"sum", @"tar", @"uname",
    ]];
  });
  return denylist;
}

/// Commands that need a live terminal; they are never host-bridge callables.
static NSSet<NSString *> *BashExcludedCommands(void) {
  static NSSet<NSString *> *excluded = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    excluded = [NSSet setWithArray:@[@"ssh", @"mosh", @"bash"]];
  });
  return excluded;
}

@interface BashHostBridge ()
@property (nonatomic, weak) TermDevice *device;
- (int)handleHostCallback:(void *)userData
                     name:(const char *)name
                     argv:(const char *const *)argv
                     argc:(int)argc
               stdinBytes:(const char *)stdinBytes
                 stdinLen:(size_t)stdinLen
                      cwd:(const char *)cwd
                outStdout:(char **)outStdout
             outStdoutLen:(size_t *)outStdoutLen
                outStderr:(char **)outStderr
             outStderrLen:(size_t *)outStderrLen
              outExitCode:(int *)outExitCode;
@end

@implementation BashHostBridge

- (instancetype)initWithDevice:(TermDevice *)device {
  if (self = [super init]) {
    _device = device;
  }
  return self;
}

+ (void)setActiveBridge:(BashHostBridge *)bridge {
  BashActiveBridge = (__bridge void *)bridge;
}

+ (BashHostBridge *)activeBridge {
  return (__bridge BashHostBridge *)BashActiveBridge;
}

+ (NSArray<NSString *> *)hostCommands {
  NSMutableSet<NSString *> *commands = [NSMutableSet set];
  NSBundle *bundle = [NSBundle mainBundle];
  for (NSString *resource in @[@"commandDictionary", @"blinkCommandsDictionary"]) {
    NSString *path = [bundle pathForResource:resource ofType:@"plist"];
    if (!path) {
      continue;
    }
    NSDictionary *dictionary = [NSDictionary dictionaryWithContentsOfFile:path];
    if ([dictionary isKindOfClass:[NSDictionary class]]) {
      [commands addObjectsFromArray:dictionary.allKeys];
    }
  }
  [commands minusSet:BashCoreUtilityDenylist()];
  [commands minusSet:BashExcludedCommands()];
  return [[commands allObjects] sortedArrayUsingSelector:@selector(compare:)];
}

+ (NSString *)shellQuoteToken:(NSString *)token {
  if (token.length == 0) {
    return @"''";
  }
  NSString *escaped = [token stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"];
  return [NSString stringWithFormat:@"'%@'", escaped];
}

+ (NSString *)configJSONWithInteractive:(BOOL)interactive
                     extraEnvironment:(NSDictionary<NSString *, NSString *> *)extraEnvironment {
  NSString *home = [BlinkPaths homePath] ?: NSHomeDirectory();

  NSMutableDictionary<NSString *, NSString *> *env = [NSMutableDictionary dictionary];
  NSDictionary<NSString *, NSString *> *processEnv = [[NSProcessInfo processInfo] environment];
  [processEnv enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
    if (key.length > 0 && value.length > 0) {
      env[key] = value;
    }
  }];

  env[@"HOME"] = home;
  if (env[@"PATH"].length == 0) {
    env[@"PATH"] = @"/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
  }
  if (env[@"LANG"].length == 0) {
    env[@"LANG"] = @"en_US.UTF-8";
  }
  if (env[@"LC_ALL"].length == 0) {
    env[@"LC_ALL"] = @"UTF-8";
  }
  if (env[@"LC_CTYPE"].length == 0) {
    env[@"LC_CTYPE"] = @"UTF-8";
  }
  if (env[@"LC_MESSAGES"].length == 0) {
    env[@"LC_MESSAGES"] = env[@"LANG"];
  }
  if (env[@"TERM"].length == 0) {
    env[@"TERM"] = @"xterm-256color";
  }
  if (env[@"TZ"].length == 0) {
    env[@"TZ"] = [[NSTimeZone localTimeZone] name] ?: @"UTC";
  }
  // Spec D6: username/hostname are "blink".
  env[@"USER"] = @"blink";
  env[@"HOSTNAME"] = @"blink";
  env[@"BLINK_BASH"] = @"1";
  if (extraEnvironment.count > 0) {
    [env addEntriesFromDictionary:extraEnvironment];
  }

  NSString *rcPath = @"";
  if (interactive) {
    const char *rcOverride = getenv("BLINK_BASH_RC");
    NSString *candidate = (rcOverride && rcOverride[0])
      ? [NSString stringWithUTF8String:rcOverride]
      : [home stringByAppendingPathComponent:@".bashrc"];
    BOOL isDirectory = NO;
    if (candidate.length > 0 &&
        [[NSFileManager defaultManager] fileExistsAtPath:candidate isDirectory:&isDirectory] &&
        !isDirectory) {
      rcPath = candidate;
    }
  }

  NSDictionary *config = @{
    @"cwd": home,
    @"home": home,
    @"env": env,
    @"rc_path": rcPath,
    @"host_commands": [self hostCommands],
    @"excluded_interactive": @[@"ssh", @"mosh"],
    @"limits": @{
      @"max_commands": @(100000),
      @"exec_timeout_ms": @(interactive ? 3600000 : 15000),
    },
  };

  NSError *error = nil;
  NSData *data = [NSJSONSerialization dataWithJSONObject:config
                                                 options:NSJSONWritingSortedKeys
                                                   error:&error];
  if (!data) {
    return @"{}";
  }
  return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"{}";
}

- (int)handleHostCallback:(void *)userData
                     name:(const char *)name
                     argv:(const char *const *)argv
                     argc:(int)argc
               stdinBytes:(const char *)stdinBytes
                 stdinLen:(size_t)stdinLen
                      cwd:(const char *)cwd
                outStdout:(char **)outStdout
             outStdoutLen:(size_t *)outStdoutLen
                outStderr:(char **)outStderr
             outStderrLen:(size_t *)outStderrLen
              outExitCode:(int *)outExitCode {
  (void)userData;

  NSString *commandName = BashCString(name);
  NSData *empty = [NSData data];
  NSData *outData = empty;
  NSData *errData = empty;
  int exitCode = 1;

  if ([commandName isEqualToString:@"ssh"] || [commandName isEqualToString:@"mosh"]) {
    NSString *message = [NSString stringWithFormat:
      @"%@: interactive command not supported inside bash; run it from blink> or a host tab\n",
      commandName];
    errData = [message dataUsingEncoding:NSUTF8StringEncoding] ?: empty;
    BashAssignBuffer(outStdout, outStdoutLen, outData);
    BashAssignBuffer(outStderr, outStderrLen, errData);
    if (outExitCode) *outExitCode = 126;
    return 0;
  }

  NSMutableArray<NSString *> *tokens = [NSMutableArray array];
  if (argv && argc > 0) {
    for (int i = 0; i < argc; i++) {
      [tokens addObject:[BashHostBridge shellQuoteToken:BashCString(argv[i])]];
    }
  } else if (commandName.length > 0) {
    [tokens addObject:[BashHostBridge shellQuoteToken:commandName]];
  }
  if (tokens.count == 0) {
    errData = [@"blink-bash: empty host command\n" dataUsingEncoding:NSUTF8StringEncoding] ?: empty;
    BashAssignBuffer(outStdout, outStdoutLen, outData);
    BashAssignBuffer(outStderr, outStderrLen, errData);
    if (outExitCode) *outExitCode = 1;
    return 0;
  }
  NSString *commandLine = [tokens componentsJoinedByString:@" "];

  NSString *basePath = [NSTemporaryDirectory() stringByAppendingPathComponent:
    [NSString stringWithFormat:@"blink-bash-host-%@", [NSUUID UUID].UUIDString]];
  NSString *inPath = [basePath stringByAppendingPathExtension:@"in"];
  NSString *outPath = [basePath stringByAppendingPathExtension:@"out"];
  NSString *errPath = [basePath stringByAppendingPathExtension:@"err"];

  NSFileManager *fileManager = [NSFileManager defaultManager];
  void (^cleanupFiles)(void) = ^{
    [fileManager removeItemAtPath:inPath error:nil];
    [fileManager removeItemAtPath:outPath error:nil];
    [fileManager removeItemAtPath:errPath error:nil];
  };

  NSData *stdinData = (stdinBytes && stdinLen > 0)
    ? [NSData dataWithBytes:stdinBytes length:stdinLen]
    : empty;
  if (![stdinData writeToFile:inPath atomically:NO]) {
    NSString *message = [NSString stringWithFormat:@"blink-bash: cannot create stdin temp file for %@\n", commandName];
    errData = [message dataUsingEncoding:NSUTF8StringEncoding] ?: empty;
    cleanupFiles();
    BashAssignBuffer(outStdout, outStdoutLen, outData);
    BashAssignBuffer(outStderr, outStderrLen, errData);
    if (outExitCode) *outExitCode = 1;
    return 0;
  }

  FILE *inFile = fopen(inPath.fileSystemRepresentation, "rb");
  FILE *outFile = fopen(outPath.fileSystemRepresentation, "wb+");
  FILE *errFile = fopen(errPath.fileSystemRepresentation, "wb+");
  if (!inFile || !outFile || !errFile) {
    NSString *message = [NSString stringWithFormat:@"blink-bash: cannot open temp files for %@\n", commandName];
    errData = [message dataUsingEncoding:NSUTF8StringEncoding] ?: empty;
    if (inFile) fclose(inFile);
    if (outFile) fclose(outFile);
    if (errFile) fclose(errFile);
    cleanupFiles();
    BashAssignBuffer(outStdout, outStdoutLen, outData);
    BashAssignBuffer(outStderr, outStderrLen, errData);
    if (outExitCode) *outExitCode = 1;
    return 0;
  }
  setvbuf(outFile, NULL, _IONBF, 0);
  setvbuf(errFile, NULL, _IONBF, 0);

  FILE *tty = fdopen(dup(fileno(inFile)), "rb");

  // Save the caller's thread-local streams; nested bash (the `bash` command
  // itself) runs inside an ios_system command thread whose streams point at
  // the terminal.
  FILE *savedIn = thread_stdin;
  FILE *savedOut = thread_stdout;
  FILE *savedErr = thread_stderr;

  NSString *originalCwd = [fileManager currentDirectoryPath];
  NSString *targetCwd = cwd ? BashCString(cwd) : @"";
  BOOL isDir = NO;
  if (targetCwd.length > 0 && [fileManager fileExistsAtPath:targetCwd isDirectory:&isDir] && isDir) {
    ios_setDirectoryURL([NSURL fileURLWithPath:targetCwd]);
  }

  ios_setStreams(inFile, outFile, errFile);
  thread_stdin = inFile;
  thread_stdout = outFile;
  thread_stderr = errFile;
  if (tty) {
    ios_settty(tty);
  }

  pid_t pid = ios_fork();
  int rc = ios_system(commandLine.UTF8String);
  ios_waitpid(pid);
  exitCode = ios_getCommandStatus();
  ios_releaseThreadId(pid);
  if (rc != 0 && exitCode == 0) {
    exitCode = rc;
  }
  fflush(outFile);
  fflush(errFile);

  if (tty) {
    ios_settty(NULL);
    fclose(tty);
    tty = NULL;
  }

  TermDevice *device = self.device;
  FILE *deviceIn = device.stream.in;
  FILE *deviceOut = device.stream.out;
  FILE *restoreIn = savedIn ? savedIn : deviceIn;
  FILE *restoreOut = savedOut ? savedOut : deviceOut;
  FILE *restoreErr = savedErr ? savedErr : deviceOut;
  if (restoreOut) {
    ios_setStreams(restoreIn, restoreOut, restoreErr ? restoreErr : restoreOut);
  }
  thread_stdin = savedIn;
  thread_stdout = savedOut;
  thread_stderr = savedErr;

  if (originalCwd.length > 0 && ![originalCwd isEqualToString:targetCwd]) {
    ios_setDirectoryURL([NSURL fileURLWithPath:originalCwd]);
  }

  fclose(inFile);
  fclose(outFile);
  fclose(errFile);

  outData = [NSData dataWithContentsOfFile:outPath] ?: empty;
  errData = [NSData dataWithContentsOfFile:errPath] ?: empty;
  cleanupFiles();

  BashAssignBuffer(outStdout, outStdoutLen, outData);
  BashAssignBuffer(outStderr, outStderrLen, errData);
  if (outExitCode) *outExitCode = exitCode;
  return 0;
}

@end

int BashHostBridgeCallback(void * _Nullable user_data,
                           const char *name,
                           const char *const *argv, int argc,
                           const char *stdin_bytes, size_t stdin_len,
                           const char *cwd,
                           char **out_stdout, size_t *out_stdout_len,
                           char **out_stderr, size_t *out_stderr_len,
                           int *out_exit_code) {
  BashHostBridge *bridge = [BashHostBridge activeBridge];
  if (!bridge) {
    NSData *message = [@"blink-bash: host bridge is not active\n" dataUsingEncoding:NSUTF8StringEncoding];
    BashAssignBuffer(out_stdout, out_stdout_len, [NSData data]);
    BashAssignBuffer(out_stderr, out_stderr_len, message);
    if (out_exit_code) *out_exit_code = 1;
    return 0;
  }
  return [bridge handleHostCallback:user_data
                               name:name
                               argv:argv
                               argc:argc
                         stdinBytes:stdin_bytes
                           stdinLen:stdin_len
                                cwd:cwd
                          outStdout:out_stdout
                       outStdoutLen:out_stdout_len
                          outStderr:out_stderr
                       outStderrLen:out_stderr_len
                        outExitCode:out_exit_code];
}
