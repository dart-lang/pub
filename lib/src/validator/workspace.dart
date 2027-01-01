// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:async';

import 'package:glob/glob.dart';
import 'package:yaml/yaml.dart';

import '../package.dart';
import '../path.dart';
import '../validator.dart';

/// Validates that each `workspace` entry in a published pubspec.yaml matches a
/// workspace package that is published.
///
/// When the package is used as a dependency, pub loads the workspace packages
/// listed in its pubspec.yaml. If an entry doesn't match any package in the
/// published archive, that fails, for example in `dart pub deps`.
class WorkspaceValidator extends Validator {
  @override
  Future<void> validate() async {
    final publishedFiles = {for (final file in files) p.canonicalize(file)};
    bool isPublished(Package member) =>
        publishedFiles.contains(p.canonicalize(member.pubspecPath));

    final stack = [package];
    while (stack.isNotEmpty) {
      final current = stack.removeLast();
      final publishedChildren =
          current.workspaceChildren.where(isPublished).toList();
      stack.addAll(publishedChildren);

      // Only the pubspec.yaml is published, not pubspec_overrides.yaml, so
      // look at the entries that a user of the package will see.
      final entries = current.pubspec.fields['workspace'];
      if (entries is! YamlList) continue;
      for (final entry in entries.whereType<String>()) {
        if (publishedChildren.any((child) => _matches(current, entry, child))) {
          continue;
        }
        final pubspecPath = p.relative(current.pubspecPath, from: package.dir);
        errors.add(
          'The `workspace` entry `$entry` in $pubspecPath '
          'does not match any package in the published archive.\n'
          'Pub will fail to resolve the workspace of this package when it is '
          'used as a dependency.\n'
          'Make sure the workspace package is not excluded by a `.pubignore` '
          'or `.gitignore` file, or remove the entry from `workspace`.',
        );
      }
    }
  }

  /// Whether the workspace [entry] of [parent] refers to [child].
  bool _matches(Package parent, String entry, Package child) {
    if (p.equals(p.join(parent.dir, entry), child.dir)) return true;
    if (!parent.pubspec.languageVersion.supportsWorkspaceGlobs) return false;
    try {
      return Glob(entry).matches(p.relative(child.dir, from: parent.dir));
    } on FormatException {
      return false;
    }
  }
}
