// Copyright (c) 2014, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import '../command.dart';
import '../command_runner.dart';
import '../log.dart' as log;
import '../utils.dart';

/// Handles the `global deactivate` pub command.
class GlobalDeactivateCommand extends PubCommand {
  @override
  String get name => 'deactivate';
  @override
  String get summary =>
      '(Deprecated) Remove a previously activated package. '
      'Use `dart uninstall <package>` for packages installed with '
      '`dart install`.';
  @override
  String get description =>
      'Remove a previously activated package.\n\n'
      'Deprecated: `$topLevelProgram pub global` will be removed in Dart 4.0. '
      'Use `dart uninstall <package>` for packages installed with '
      '`dart install`.';
  @override
  String get argumentsDescription => '<package>';

  @override
  Future<void> runProtected() async {
    // Make sure there is a package.
    if (argResults.rest.isEmpty) {
      usageException('No package to deactivate given.');
    }

    // Don't allow extra arguments.
    if (argResults.rest.length > 1) {
      final unexpected = argResults.rest.skip(1).map((arg) => '"$arg"');
      final arguments = pluralize('argument', unexpected.length);
      usageException('Unexpected $arguments ${toSentence(unexpected)}.');
    }

    if (!globals.deactivate(argResults.rest.first)) {
      dataError('No active package ${log.bold(argResults.rest.first)}.');
    }
  }
}
