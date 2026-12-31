// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:async';

import 'package:analyzer/dart/ast/ast.dart';
import 'package:stack_trace/stack_trace.dart';

import '../dart.dart';
import '../log.dart' as log;
import '../path.dart';
import '../utils.dart';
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

  /// Published directories and hook entrypoints to scan (matching
  /// `AnalyzeValidator`).
  static const _entriesToCheck = [
    'bin',
    'hook/build.dart',
    'hook/link.dart',
    'lib',
  ];

  static const _maxFilesPerLibrary = 5;

  @override
  Future<void> validate() async {
    final dartFiles =
        _entriesToCheck
            .expand(
              (entry) => filesBeneath(
                entry,
                recursive: true,
              ).where((file) => p.extension(file) == '.dart'),
            )
            .toList();
    if (dartFiles.isEmpty) return;

    final packagePath = p.normalize(p.absolute(package.dir));
    final analysisContextManager = AnalysisContextManager(packagePath);

    final usages = <String, Set<String>>{};
    for (final file in dartFiles) {
      List<UriBasedDirective> directives;
      try {
        directives = analysisContextManager.parseImportsAndExports(file);
      } on AnalyzerErrorGroup catch (e, s) {
        // Ignore files that do not parse.
        log.fine(getErrorMessage(e));
        log.fine(Chain.forTrace(s).terse.toString());
        continue;
      }

      final relPath = p.posix.joinAll(p.split(package.relative(file)));
      for (final directive in directives) {
        for (final uri in _directiveUris(directive)) {
          if (_deprecatedLibraries.contains(uri)) {
            usages.putIfAbsent(uri, () => <String>{}).add(relPath);
          }
        }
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
    if (directive is NamespaceDirective) {
      for (final config in directive.configurations) {
        final configUri = config.uri.stringValue;
        if (configUri != null) yield configUri;
      }
    }
  }
}
