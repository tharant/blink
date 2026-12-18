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
#import "BashSessionController.h"
#import "BlinkPaths.h"
#import "TermDevice.h"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include <ios_system/ios_system.h>

static __thread void *BashActiveBridge = NULL;
static NSMutableArray<BashHostBridge *> *BashRegisteredBridges = nil;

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

static int BashWriteAll(int fd, const void *bytes, size_t len) {
  const uint8_t *cursor = (const uint8_t *)bytes;
  size_t written = 0;
  while (written < len) {
    ssize_t n = write(fd, cursor + written, len - written);
    if (n < 0) {
      if (errno == EINTR) {
        continue;
      }
      return -1;
    }
    if (n == 0) {
      return -1;
    }
    written += (size_t)n;
  }
  return 0;
}

static FILE *BashOpenPrivateStream(NSString *path, const char *mode) {
  int fd = open(path.fileSystemRepresentation,
                O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC,
                S_IRUSR | S_IWUSR);
  if (fd < 0) {
    return NULL;
  }
  FILE *file = fdopen(fd, mode);
  if (!file) {
    close(fd);
  }
  return file;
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
      @"bc", @"clear", @"diff", @"du", @"egrep", @"fgrep", @"gunzip", @"gzip",
      @"help", @"history", @"less", @"link", @"ln", @"printenv", @"rmdir",
      @"sum", @"tar", @"uname", @"unlink", @"uptime", @"whoami",
    ]];
  });
  return denylist;
}

/// Commands that need a live terminal; they are never host-bridge callables
/// and are registered as rejected interactive builtins in the shim. Single
/// shared source for host_commands removal, config excluded_interactive, and
/// the bridge-side rejection guard.
static NSSet<NSString *> *BashInteractiveExcludedCommands(void) {
  static NSSet<NSString *> *excluded = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    excluded = [NSSet setWithArray:@[
      @"ssh", @"mosh", @"vim", @"telnet", @"rlogin", @"scp", @"sftp"
    ]];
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
- (void)prepareHostSession;
- (BOOL)isCancelRequested;
- (BOOL)terminateIosPid:(pid_t)pid;
- (int)performHostCallback:(void *)userData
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
               outExitCode:(int *)outExitCode
               commandName:(NSString *)commandName;
@end

@implementation BashHostBridge {
  NSCondition *_callbackCondition;
  NSLock *_hostExecutionLock;
  NSUInteger _activeCallbackCount;
  BOOL _cancelRequested;
  pid_t _activeHostPid;
  void *_sessionContext;
  char *_hostSessionKey;
}

- (instancetype)initWithDevice:(TermDevice *)device {
  if (self = [super init]) {
    _device = device;
    _callbackCondition = [[NSCondition alloc] init];
    _hostExecutionLock = [[NSLock alloc] init];
    _activeCallbackCount = 0;
    _cancelRequested = NO;
    _activeHostPid = 0;
    [self captureCurrentContext];
    NSString *key = [NSString stringWithFormat:@"blink-bash-host-%@", [NSUUID UUID].UUIDString];
    _hostSessionKey = strdup(key.UTF8String);
  }
  return self;
}

- (void)dealloc {
  // The per-bridge ios_system session record (_hostSessionKey) is
  // intentionally retained: ios_closeSession() clears the calling thread's
  // TLS currentSession unconditionally (and does not free the record), which
  // would clobber the session of whatever thread tears the bridge down. The
  // record is small and bounded by the number of bash shells created.
  if (_hostSessionKey) {
    free(_hostSessionKey);
    _hostSessionKey = NULL;
  }
}

- (void)captureCurrentContext {
  void *context = ios_getContext();
  if (!context) {
    context = thread_context;
  }
  _sessionContext = context;
}

+ (void)setActiveBridge:(BashHostBridge *)bridge {
  BashActiveBridge = (__bridge void *)bridge;
}

+ (void)registerBridge:(BashHostBridge *)bridge {
  if (!bridge) {
    return;
  }
  @synchronized([BashHostBridge class]) {
    if (!BashRegisteredBridges) {
      BashRegisteredBridges = [NSMutableArray array];
    }
    if (![BashRegisteredBridges containsObject:bridge]) {
      [BashRegisteredBridges addObject:bridge];
    }
  }
}

+ (void)unregisterBridge:(BashHostBridge *)bridge {
  if (!bridge) {
    return;
  }
  @synchronized([BashHostBridge class]) {
    [BashRegisteredBridges removeObject:bridge];
  }
}

+ (BashHostBridge *)activeBridge {
  if (BashActiveBridge) {
    return (__bridge BashHostBridge *)BashActiveBridge;
  }
  @synchronized([BashHostBridge class]) {
    return BashRegisteredBridges.lastObject;
  }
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
  [commands minusSet:BashInteractiveExcludedCommands()];
  // `bash` stays out of host_commands (bashkit owns its virtual `bash -c` /
  // script builtin) but is NOT in the interactive rejection list.
  [commands removeObject:@"bash"];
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

  NSString *tmpDir = [NSTemporaryDirectory() stringByStandardizingPath] ?: @"";
  if (tmpDir.length > 0) {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    [fileManager createDirectoryAtPath:tmpDir
           withIntermediateDirectories:YES
                            attributes:nil
                                 error:nil];
    tmpDir = [tmpDir stringByResolvingSymlinksInPath] ?: tmpDir;
  }
  NSArray<NSString *> *excludedInteractive =
    [[BashInteractiveExcludedCommands() allObjects] sortedArrayUsingSelector:@selector(compare:)];

  NSDictionary *config = @{
    @"cwd": home,
    @"home": home,
    @"tmp": tmpDir,
    @"env": env,
    @"rc_path": rcPath,
    @"host_commands": [self hostCommands],
    @"excluded_interactive": excludedInteractive,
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

#pragma mark - Host callback lifecycle / cancellation

- (BOOL)isCancelRequested {
  [_callbackCondition lock];
  BOOL cancelled = _cancelRequested;
  [_callbackCondition unlock];
  return cancelled;
}

- (void)beginExecute {
  [self waitForActiveCallbacks];
  [_callbackCondition lock];
  _cancelRequested = NO;
  _activeHostPid = 0;
  [_callbackCondition unlock];
}

- (void)cancelActiveCommand {
  pid_t pid = 0;
  [_callbackCondition lock];
  _cancelRequested = YES;
  pid = _activeHostPid;
  [_callbackCondition unlock];
  if (pid > 0) {
    [self terminateIosPid:pid];
  }
}

- (void)waitForActiveCallbacks {
  [_callbackCondition lock];
  while (_activeCallbackCount > 0) {
    [_callbackCondition wait];
  }
  [_callbackCondition unlock];
}

- (BOOL)terminateIosPid:(pid_t)pid {
  if (pid <= 0) {
    return NO;
  }
  pthread_t thread = 0;
  // Bounded retry across the ios_fork -> ios_system start window: the command
  // thread stores its id in ios_storeThreadId() once it starts; until then
  // ios_getThreadId() returns -1 ("not yet started").
  for (int attempt = 0; attempt < 1000; attempt++) {
    thread = ios_getThreadId(pid);
    if ((intptr_t)thread > 0) {
      break;
    }
    if ((intptr_t)thread == 0) {
      return NO; // already finished
    }
    usleep(1000);
  }
  if ((intptr_t)thread <= 0) {
    return NO;
  }
  struct sigaction action;
  if (sigaction(SIGINT, NULL, &action) == 0 &&
      action.sa_handler != SIG_DFL &&
      action.sa_handler != SIG_IGN) {
    // Mirror ios_kill(): deliver SIGINT when the command installed a handler.
    ios_killpid(pid, SIGINT);
  } else {
    pthread_cancel(thread);
  }
  return YES;
}

- (void)prepareHostSession {
  void *context = _sessionContext;
  if (!context || !_hostSessionKey) {
    return;
  }
  void *current = ios_getContext();
  if (current == context) {
    return;
  }
  @synchronized([BashHostBridge class]) {
    current = ios_getContext();
    if (current != context) {
      if (current == NULL) {
        ios_switchSession(_hostSessionKey);
        ios_setContext(context);
        TermDevice *device = self.device;
        if (device) {
          ios_setWindowSize((int)device.cols, (int)device.rows, _hostSessionKey);
        }
      } else {
        ios_setContext(context);
      }
    }
  }
}

#pragma mark - Host callback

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
  NSString *commandName = BashCString(name);
  [_callbackCondition lock];
  _activeCallbackCount += 1;
  BOOL cancelled = _cancelRequested;
  [_callbackCondition unlock];

  int result = 0;
  if (cancelled) {
    NSData *empty = [NSData data];
    NSString *message = [NSString stringWithFormat:@"%@: cancelled\n",
                         commandName.length > 0 ? commandName : @"bash"];
    NSData *errorData = [message dataUsingEncoding:NSUTF8StringEncoding] ?: empty;
    BashAssignBuffer(outStdout, outStdoutLen, empty);
    BashAssignBuffer(outStderr, outStderrLen, errorData);
    if (outExitCode) {
      *outExitCode = 130;
    }
  } else {
    result = [self performHostCallback:userData
                                  name:name
                                  argv:argv
                                  argc:argc
                            stdinBytes:stdinBytes
                              stdinLen:stdinLen
                                   cwd:cwd
                             outStdout:outStdout
                          outStdoutLen:outStdoutLen
                             outStderr:outStderr
                          outStderrLen:outStderrLen
                           outExitCode:outExitCode
                           commandName:commandName];
  }

  // _activeHostPid is cleared by the callback that owns the pid in
  // performHostCallback; clearing it here could clobber a concurrent callback.
  [_callbackCondition lock];
  _activeCallbackCount -= 1;
  [_callbackCondition broadcast];
  [_callbackCondition unlock];
  return result;
}

- (int)performHostCallback:(void *)userData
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
               outExitCode:(int *)outExitCode
               commandName:(NSString *)commandName {
  (void)userData;

  NSData *empty = [NSData data];
  NSData *outData = empty;
  NSData *errData = empty;
  int exitCode = 1;

  if ([BashInteractiveExcludedCommands() containsObject:commandName]) {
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
  FILE *inFile = NULL;
  int inFd = open(inPath.fileSystemRepresentation,
                  O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC,
                  S_IRUSR | S_IWUSR);
  if (inFd >= 0) {
    BOOL ok = (BashWriteAll(inFd, stdinData.bytes, stdinData.length) == 0) &&
              (lseek(inFd, 0, SEEK_SET) >= 0);
    if (ok) {
      inFile = fdopen(inFd, "rb");
    }
    if (!inFile) {
      close(inFd);
    }
  }
  FILE *outFile = BashOpenPrivateStream(outPath, "wb+");
  FILE *errFile = BashOpenPrivateStream(errPath, "wb+");

  if (!inFile || !outFile || !errFile) {
    NSString *message = [NSString stringWithFormat:@"blink-bash: cannot create temp files for %@\n", commandName];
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

  int ttyFd = dup(fileno(inFile));
  FILE *tty = NULL;
  if (ttyFd >= 0) {
    tty = fdopen(ttyFd, "rb");
    if (!tty) {
      close(ttyFd);
    }
  }

  // Serialize the ios_system bracket per bridge: bashkit can invoke host
  // builtins concurrently (e.g. `host-a & host-b &`), but ios_system's active
  // session/pid bookkeeping is per bridge. cancelActiveCommand never takes
  // this lock, so cancellation stays responsive.
  [_hostExecutionLock lock];

  // Save the caller's thread-local streams/context; on a shim blocking task
  // thread they are NULL and the host session below supplies the MCP context.
  FILE *savedIn = thread_stdin;
  FILE *savedOut = thread_stdout;
  FILE *savedErr = thread_stderr;
  void *savedContext = thread_context;
  void *savedSessionContext = ios_getContext();

  NSString *originalCwd = [fileManager currentDirectoryPath];
  NSString *targetCwd = cwd ? BashCString(cwd) : @"";
  BOOL isDir = NO;
  [self prepareHostSession];
  if (targetCwd.length > 0 && [fileManager fileExistsAtPath:targetCwd isDirectory:&isDir] && isDir) {
    ios_setDirectoryURL([NSURL fileURLWithPath:targetCwd]);
  }

  thread_context = _sessionContext;
  ios_setStreams(inFile, outFile, errFile);
  thread_stdin = inFile;
  thread_stdout = outFile;
  thread_stderr = errFile;
  if (tty) {
    ios_settty(tty);
  }

  BOOL cancelled = NO;
  pid_t pid = 0;
  BOOL forked = NO;
  int rc = 0;

  // Critical section: cancellation check, ios_fork() and active-pid
  // registration are atomic with respect to cancelActiveCommand. Once
  // ios_fork() has locked ios_system's pid_mtx we MUST enter ios_system so
  // the spawned command thread runs ios_storeThreadId() and unlocks it;
  // never leave a forked pid unstarted.
  [_callbackCondition lock];
  cancelled = _cancelRequested;
  if (!cancelled) {
    pid = ios_fork();
    _activeHostPid = pid;
    forked = YES;
  }
  [_callbackCondition unlock];

  if (!forked) {
    exitCode = 130;
  } else {
    rc = ios_system(commandLine.UTF8String);
    BOOL cancelSent = NO;
    for (;;) {
      pthread_t thread = ios_getThreadId(pid);
      if ((intptr_t)thread == 0) {
        break;
      }
      if (!cancelSent && [self isCancelRequested]) {
        if ((intptr_t)thread > 0 && [self terminateIosPid:pid]) {
          cancelSent = YES;
        }
      }
      usleep(1000);
    }
    cancelled = [self isCancelRequested];
    exitCode = ios_getCommandStatus();
    if (cancelled) {
      exitCode = 130;
    }
    if (rc != 0 && exitCode == 0) {
      exitCode = rc;
    }
    ios_releaseThreadId(pid);
    [_callbackCondition lock];
    if (_activeHostPid == pid) {
      _activeHostPid = 0;
    }
    [_callbackCondition unlock];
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
  thread_context = savedContext;

  if (originalCwd.length > 0 && ![originalCwd isEqualToString:targetCwd]) {
    ios_setDirectoryURL([NSURL fileURLWithPath:originalCwd]);
  }
  if (savedSessionContext != _sessionContext && ios_getContext() == _sessionContext) {
    ios_setContext(savedSessionContext);
  }

  fclose(inFile);
  fclose(outFile);
  fclose(errFile);

  outData = [NSData dataWithContentsOfFile:outPath] ?: empty;
  errData = [NSData dataWithContentsOfFile:errPath] ?: empty;
  cleanupFiles();

  if (cancelled) {
    NSMutableData *combined = [NSMutableData dataWithData:errData];
    NSString *message = [NSString stringWithFormat:@"%@: cancelled\n",
                         commandName.length > 0 ? commandName : @"bash"];
    NSData *messageData = [message dataUsingEncoding:NSUTF8StringEncoding];
    if (messageData) {
      [combined appendData:messageData];
    }
    errData = combined;
  }

  BashAssignBuffer(outStdout, outStdoutLen, outData);
  BashAssignBuffer(outStderr, outStderrLen, errData);
  if (outExitCode) *outExitCode = cancelled ? 130 : exitCode;
  [_hostExecutionLock unlock];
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
  int result = 0;
  @autoreleasepool {
    BashHostBridge *bridge = nil;
    if (user_data) {
      id object = (__bridge id)user_data;
      if ([object isKindOfClass:[BashSessionController class]]) {
        bridge = [(BashSessionController *)object hostBridge];
      }
    }
    if (!bridge) {
      bridge = [BashHostBridge activeBridge];
    }
    if (!bridge) {
      NSData *message = [@"blink-bash: host bridge is not active\n" dataUsingEncoding:NSUTF8StringEncoding];
      BashAssignBuffer(out_stdout, out_stdout_len, [NSData data]);
      BashAssignBuffer(out_stderr, out_stderr_len, message);
      if (out_exit_code) *out_exit_code = 1;
    } else {
      result = [bridge handleHostCallback:user_data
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
  }
  return result;
}
