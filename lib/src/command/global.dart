// Copyright (c) 2014, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import '../command.dart';
import '../command_runner.dart';
import '../log.dart' as log;
import 'global_activate.dart';
import 'global_deactivate.dart';
import 'global_list.dart';
import 'global_run.dart';

/// Handles the `global` pub command.
class GlobalCommand extends PubCommand {
  @override
  String get name => 'global';
  @override
  String get summary =>
      '(Deprecated) Work with global packages. '
      'Use `dart install` or `dart run <package>@` instead.';
  @override
  String get description =>
      'Work with global packages.\n\n'
      'Deprecated: `$topLevelProgram pub global` is deprecated and will be '
      'removed in Dart 4.0.\n'
      'Use `dart install`, `dart installed`, `dart uninstall`, or '
      '`dart run <package>@` instead.\n'
      'Learn more: https://dart.dev/go/pub-global-migration';
  @override
  String get docUrl => 'https://dart.dev/tools/pub/cmd/pub-global';

  GlobalCommand({bool alwaysUseSubprocess = false}) {
    addSubcommand(GlobalActivateCommand());
    addSubcommand(GlobalDeactivateCommand());
    addSubcommand(GlobalListCommand());
    addSubcommand(GlobalRunCommand(alwaysUseSubprocess: alwaysUseSubprocess));
  }
}

/// Emits a deprecation warning on stderr for `pub global` subcommands.
void warnGlobalDeprecated(String subcommand, String replacement) {
  log.warning(
    "${log.yellow('Warning:')} "
    '`$topLevelProgram pub global $subcommand` is deprecated and will be '
    'removed in Dart 4.0.\n'
    'Use $replacement instead.\n'
    'Learn more: https://dart.dev/go/pub-global-migration',
  );
}
