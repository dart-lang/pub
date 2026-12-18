// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

@TestOn('vm')
library;

import 'package:pub/src/io.dart';
import 'package:pub/src/package_name.dart';
import 'package:pub/src/path.dart';
import 'package:pub/src/source/git.dart';
import 'package:pub/src/source/hosted.dart';
import 'package:pub/src/source/path.dart';
import 'package:pub/src/source/sdk.dart';
import 'package:pub_semver/pub_semver.dart';
import 'package:test/test.dart';

void main() {
  group('HostedSource.isCanonicalPubDevUrl (production mode)', () {
    test('runs without _PUB_TESTING override active', () {
      expect(runningFromTest, isFalse);
    });

    test('accepts canonical https://pub.dev and legacy pub.dartlang.org', () {
      for (final url in [
        'https://pub.dev',
        'https://pub.dev/',
        'https://PUB.DEV',
        'https://PUB.DEV/',
        'https://pub.dev:443',
        'https://pub.dev:443/',
        'https://pub.dartlang.org',
        'https://pub.dartlang.org/',
        'https://pub.dartlang.org:443',
      ]) {
        expect(
          HostedSource.isCanonicalPubDevUrl(url),
          isTrue,
          reason: 'Expected canonical pub.dev URL: $url',
        );
      }
    });

    test('rejects subpaths, non-HTTPS, custom ports, and non-pub.dev URLs', () {
      for (final url in [
        'https://pub.dev/subpath',
        'https://pub.dev/subpath/',
        'https://pub.dartlang.org/subpath',
        'http://pub.dev',
        'http://pub.dartlang.org',
        'https://pub.dev:8443',
        'https://pub.dev.evil.com',
        'https://evil-pub.dev',
        'https://private.corp.example',
        'https://user@pub.dev',
        'https://pub.dev?foo=bar',
        'https://pub.dev#frag',
        'pub.dev',
        '',
        'not a url',
      ]) {
        expect(
          HostedSource.isCanonicalPubDevUrl(url),
          isFalse,
          reason: 'Expected non-canonical URL to be rejected: $url',
        );
      }
    });
  });

  group('HostedSource.isCanonicalPubDevPackage', () {
    final v1 = Version(1, 0, 0);

    PackageId hostedId(String name, String url, {String? descriptionName}) =>
        PackageId(
          name,
          v1,
          ResolvedHostedDescription(
            HostedDescription.raw(descriptionName ?? name, url),
            sha256: null,
          ),
        );

    test('accepts hosted packages from canonical pub.dev URLs', () {
      for (final url in [
        'https://pub.dev',
        'https://pub.dev/',
        'https://pub.dartlang.org',
      ]) {
        expect(
          HostedSource.isCanonicalPubDevPackage(hostedId('foo', url)),
          isTrue,
          reason: 'Expected canonical pub.dev package for $url',
        );
      }
    });

    test('rejects non-canonical hosted URLs and mismatched package names', () {
      for (final id in [
        hostedId('foo', 'https://pub.dev/subpath'),
        hostedId('foo', 'http://pub.dev'),
        hostedId('foo', 'https://private.corp.example'),
        hostedId('foo', 'not-a-url'),
        hostedId('foo', 'https://pub.dev', descriptionName: 'bar'),
      ]) {
        expect(HostedSource.isCanonicalPubDevPackage(id), isFalse);
      }
    });

    test('rejects git, path, and sdk package sources', () {
      final gitId = PackageId(
        'foo',
        v1,
        ResolvedGitDescription(
          GitDescription(
            url: 'https://github.com/dart-lang/foo.git',
            ref: null,
            path: null,
            containingDir: null,
            tagPattern: null,
          ),
          '0123456789abcdef0123456789abcdef01234567',
        ),
      );
      final pathId = PackageId(
        'foo',
        v1,
        ResolvedPathDescription(
          PathDescription(p.absolute('local_foo'), false),
        ),
      );
      final sdkId = PackageId(
        'foo',
        v1,
        ResolvedSdkDescription(SdkDescription('flutter')),
      );

      expect(HostedSource.isCanonicalPubDevPackage(gitId), isFalse);
      expect(HostedSource.isCanonicalPubDevPackage(pathId), isFalse);
      expect(HostedSource.isCanonicalPubDevPackage(sdkId), isFalse);
    });
  });
}
