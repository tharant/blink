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

#import "BashSessionController.h"
#import "MCPSession.h"

#include <stdio.h>
#include <string.h>

#include <ios_system/ios_system.h>

#import "blink_bashkit.h"

static FILE *BashCommandStdout(void) {
  return thread_stdout ? thread_stdout : stdout;
}

static FILE *BashCommandStderr(void) {
  return thread_stderr ? thread_stderr : stderr;
}

static TermDevice *BashCommandDevice(void) {
  if (!thread_context) {
    return nil;
  }
  MCPSession *session = (__bridge MCPSession *)thread_context;
  if (![session isKindOfClass:[MCPSession class]]) {
    return nil;
  }
  return session.device;
}

static NSArray<NSString *> *BashCommandArguments(int argc, char *argv[], int start) {
  NSMutableArray<NSString *> *arguments = [NSMutableArray array];
  for (int i = start; i < argc; i++) {
    NSString *argument = [NSString stringWithUTF8String:argv[i]];
    [arguments addObject:argument ?: @""];
  }
  return arguments;
}

static void BashCommandPrintUsage(FILE *out) {
  fprintf(out,
          "usage: bash [-c command [args...]] [--version] [script [args...]]\n"
          "\n"
          "  bash            start an interactive bash-compatible shell\n"
          "  bash -c SCRIPT  run SCRIPT non-interactively\n"
          "  bash SCRIPT     run a script file from Blink's filesystem\n"
          "  bash --version  print the bashkit version\n"
          "\n"
          "Interactive shell features: pipelines, $(), subshells, redirections,\n"
          "functions, arrays, aliases and ~/.bashrc. Blink host commands not\n"
          "implemented by bashkit (curl, geo, ...) are bridged; interactive\n"
          "commands (ssh, mosh, vim, telnet, scp, sftp, rlogin) are not\n"
          "supported inside bash.\n"
          "v1 limits: one line per prompt (no multi-line continuation), no\n"
          "interactive stdin for read/cat, and no nested interactive bash.\n");
}

__attribute__ ((visibility("default")))
int blink_bash_main(int argc, char *argv[]) {
  @autoreleasepool {
    FILE *out = BashCommandStdout();
    FILE *err = BashCommandStderr();
    TermDevice *device = BashCommandDevice();

    if (argc >= 2 && (strcmp(argv[1], "--version") == 0 || strcmp(argv[1], "-v") == 0)) {
      const char *version = blink_bash_version();
      fprintf(out, "%s\n", version ? version : "bashkit");
      fprintf(out, "bash-compatible shell: bashkit builtins, Blink host-command bridge, home/tmp mounts\n");
      return 0;
    }

    if (argc >= 2 && (strcmp(argv[1], "--help") == 0 || strcmp(argv[1], "-h") == 0)) {
      const char *version = blink_bash_version();
      fprintf(out, "%s\n\n", version ? version : "bashkit");
      BashCommandPrintUsage(out);
      return 0;
    }

    if (argc >= 2 && strcmp(argv[1], "-c") == 0) {
      if (argc < 3) {
        fprintf(err, "bash: -c requires a command argument\n");
        BashCommandPrintUsage(err);
        return 2;
      }
      NSString *script = [NSString stringWithUTF8String:argv[2]] ?: @"";
      NSArray<NSString *> *arguments = BashCommandArguments(argc, argv, 3);
      BashSessionController *controller = [[BashSessionController alloc] initWithDevice:device
                                                                            interactive:NO];
      return [controller runScript:script arguments:arguments];
    }

    if (argc >= 2 && argv[1][0] != '-') {
      NSString *path = [NSString stringWithUTF8String:argv[1]] ?: @"";
      NSArray<NSString *> *arguments = BashCommandArguments(argc, argv, 2);
      BashSessionController *controller = [[BashSessionController alloc] initWithDevice:device
                                                                            interactive:NO];
      return [controller runScriptFile:path arguments:arguments];
    }

    if (argc >= 2) {
      fprintf(err, "bash: %s: unknown option\n", argv[1]);
      BashCommandPrintUsage(err);
      return 2;
    }

    if (!device) {
      fprintf(err, "bash: interactive shell requires a session device\n");
      return 1;
    }

    BashSessionController *controller = [[BashSessionController alloc] initWithDevice:device];
    [controller runInteractive];
    return controller.startupFailed ? 1 : 0;
  }
}
