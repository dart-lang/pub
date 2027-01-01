// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:async';

import 'package:analyzer/dart/ast/ast.dart';

import '../path.dart';
import '../validator.dart';

/// Validates that published Dart files do not import or export deprecated
/// `dart:*` libraries scheduled for removal in Dart 4.0.
class DeprecatedDartLibrariesValidator extends Validator {
  /// Deprecated `dart:*` libraries scheduled for removal in Dart 4.0.
  static const _deprecatedLibraries = {
    'dart:cli',
    'dart:html',
    'dart:html_common',
    'dart:indexed_db',
    'dart:js',
    'dart:js_util',
    'dart:mirrors',
    'dart:svg',
    'dart:web_audio',
    'dart:web_gl',
  };

  static const _maxFilesPerLibrary = 5;

  @override
  Future<void> validate() async {
    final dartFiles =
        Validator.publishedDartEntries
            .expand(
              (entry) => filesBeneath(
                entry,
                recursive: true,
              ).where((file) => p.extension(file) == '.dart'),
            )
            .toList();
    if (dartFiles.isEmpty) return;

    final usages = <String, Set<String>>{};
    for (final file in dartFiles) {
      final directives = context.parseImportsAndExports(file);
      if (directives == null) continue;

      final relPath = p.posix.joinAll(p.split(package.relative(file)));
      for (final uri in directives
          .expand(_directiveUris)
          .where(_deprecatedLibraries.contains)) {
        usages.putIfAbsent(uri, () => <String>{}).add(relPath);
      }
    }

    if (usages.isEmpty) return;

    final sortedLibraries = usages.keys.toList()..sort();
    final header =
        sortedLibraries.length == 1
            ? 'This package imports or exports a deprecated `dart:*` library '
                'scheduled for removal in Dart 4.0:'
            : 'This package imports or exports deprecated `dart:*` libraries '
                'scheduled for removal in Dart 4.0:';

    final buffer = StringBuffer('$header\n');
    for (final library in sortedLibraries) {
      final matchedFiles = usages[library]!.toList()..sort();
      final shown = matchedFiles.take(_maxFilesPerLibrary).join(', ');
      final extra =
          matchedFiles.length > _maxFilesPerLibrary
              ? ', and ${matchedFiles.length - _maxFilesPerLibrary} more'
              : '';
      buffer.writeln('- `$library` ($shown$extra)');
    }
    buffer.write(
      'See https://dart.dev/resources/dart-4-migration for migration guidance.',
    );
    warnings.add(buffer.toString());
  }

  Iterable<String> _directiveUris(UriBasedDirective directive) sync* {
    final primaryUri = directive.uri.stringValue;
    if (primaryUri != null) yield primaryUri;
    if (directive is! NamespaceDirective) return;
    for (final config in directive.configurations) {
      final configUri = config.uri.stringValue;
      if (configUri != null) yield configUri;
    }
  }
}
