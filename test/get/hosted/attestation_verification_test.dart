// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

@TestOn('vm')
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub/src/exit_codes.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../../descriptor.dart' as d;
import '../../sigstore/test_fixtures.dart';
import '../../test_pub.dart';

void main() {
  test('verifies a real signed package attestation and caches per-version '
      'provenance without modifying pubspec.lock (helpful 0.1.5)', () async {
    final server = await servePackages();
    server.serve(
      'helpful',
      '0.1.5',
      slsaLevel: 2,
      archiveBytes: helpfulArchiveBytes,
      pubspec: {'repository': 'https://github.com/mosuem/helpful'},
    );
    server.handle('/api/packages/helpful/versions/0.1.5/attestation', (
      request,
    ) {
      return Response.ok(
        helpfulBundleJson,
        headers: {'content-type': 'application/json; charset="utf-8"'},
      );
    });

    await d
        .appDir(
          dependencies: {
            'helpful': {'hosted': server.url, 'version': '^0.1.0'},
          },
        )
        .create();

    await pubGet();

    final cacheDir = server.pathInCache('helpful', '0.1.5');
    expect(Directory(cacheDir).existsSync(), isTrue);

    final versionProvenance = File(
      p.join(server.provenanceCachingPath, 'helpful-0.1.5.provenance'),
    );
    final packageProvenance = File(
      p.join(server.provenanceCachingPath, 'helpful.provenance'),
    );
    expect(
      versionProvenance.readAsStringSync(),
      'https://github.com/mosuem/helpful',
    );
    expect(packageProvenance.existsSync(), isFalse);

    // `pubspec.lock` stays unchanged: no extra `provenance:` field is added.
    final lockfilePath = p.join(d.sandbox, appPath, 'pubspec.lock');
    expect(
      File(lockfilePath).readAsStringSync(),
      isNot(contains('provenance')),
    );

    // An older unattested version stays installable (`dart pub downgrade`).
    server.serve('helpful', '0.1.4');
    await pubDowngrade();
    expect(
      Directory(server.pathInCache('helpful', '0.1.4')).existsSync(),
      isTrue,
    );
  });

  test('pub get fails when archive pubspec declares provenance: true even if '
      'server strips slsa_level', () async {
    final server = await servePackages();
    server.serve(
      'foo',
      '1.0.0',
      pubspec: {
        'repository': 'https://github.com/dieter/foo',
        'provenance': true,
      },
    );

    await d
        .appDir(
          dependencies: {
            'foo': {'hosted': server.url, 'version': '^1.0.0'},
          },
        )
        .create();

    await pubGet(
      error: allOf(
        contains('foo 1.0.0 is not attested, but an attestation is expected'),
        contains('foo 1.0.0 declares `provenance: true`'),
        contains('served no attestation'),
      ),
      exitCode: DATA,
    );
    expect(Directory(server.pathInCache('foo', '1.0.0')).existsSync(), isFalse);
  });

  test('verifies cached package populated by an older client without '
      're-downloading the archive', () async {
    final server = await servePackages();
    server.serve(
      'helpful',
      '0.1.5',
      slsaLevel: 2,
      archiveBytes: helpfulArchiveBytes,
      pubspec: {'repository': 'https://github.com/mosuem/helpful'},
    );
    const attestationPath = '/api/packages/helpful/versions/0.1.5/attestation';
    server.handle(attestationPath, (request) {
      return Response.ok(
        helpfulBundleJson,
        headers: {'content-type': 'application/json; charset="utf-8"'},
      );
    });

    await d
        .appDir(
          dependencies: {
            'helpful': {'hosted': server.url, 'version': '^0.1.0'},
          },
        )
        .create();

    // Populate cache and lockfile first, then remove only the provenance
    // marker to simulate a cache entry populated by a pre-attestation client.
    await pubGet();
    final versionProvenance = File(
      p.join(server.provenanceCachingPath, 'helpful-0.1.5.provenance'),
    );
    expect(versionProvenance.existsSync(), isTrue);
    versionProvenance.deleteSync();
    server.requestedPaths.clear();

    // Online `pub get` must verify the attestation against the cached archive
    // hash without re-downloading the archive, and recreate the marker.
    await pubGet();
    expect(
      server.requestedPaths.where((path) => path.endsWith('.tar.gz')),
      isEmpty,
    );
    expect(
      server.requestedPaths.where((path) => path.endsWith('/attestation')),
      hasLength(1),
    );
    expect(
      versionProvenance.readAsStringSync(),
      'https://github.com/mosuem/helpful',
    );

    // Subsequent `pub get` sees the per-version marker and does not re-fetch
    // the attestation.
    server.requestedPaths.clear();
    await pubGet();
    expect(
      server.requestedPaths.where((path) => path.endsWith('/attestation')),
      isEmpty,
    );
  });

  test('fails when a pre-attestation cached package has provenance: true and '
      'server serves no attestation', () async {
    final server = await servePackages();
    server.serve(
      'foo',
      '1.0.0',
      pubspec: {
        'repository': 'https://github.com/dieter/foo',
        'provenance': true,
      },
    );
    // Pre-populate PUB_CACHE as an older client would (extracted dir + hash,
    // no provenance marker).
    await d.hostedCache([
      d.dir('foo-1.0.0', [
        d.pubspec({
          'name': 'foo',
          'version': '1.0.0',
          'repository': 'https://github.com/dieter/foo',
          'provenance': true,
        }),
      ]),
    ], port: server.port).create();
    final hashFile = File(p.join(server.hashesCachingPath, 'foo-1.0.0.sha256'));
    hashFile.parent.createSync(recursive: true);
    hashFile.writeAsStringSync(await server.peekArchiveSha256('foo', '1.0.0'));

    await d
        .appDir(
          dependencies: {
            'foo': {'hosted': server.url, 'version': '^1.0.0'},
          },
        )
        .create();

    await pubGet(
      error: allOf(
        contains('foo 1.0.0 is not attested, but an attestation is expected'),
        contains('foo 1.0.0 declares `provenance: true`'),
      ),
      exitCode: DATA,
    );
  });

  test('proceeds when no attestation is served by repository', () async {
    final server = await servePackages();
    server.serve('foo', '1.0.0');

    await d
        .appDir(
          dependencies: {
            'foo': {'hosted': server.url, 'version': '^1.0.0'},
          },
        )
        .create();

    await pubGet();
    final cacheDir = server.pathInCache('foo', '1.0.0');
    expect(Directory(cacheDir).existsSync(), isTrue);
  });

  test(
    'pub get fails when attestation does not match package archive',
    () async {
      final server = await servePackages();
      server.serve('foo', '1.0.0', slsaLevel: 2);

      server.handle('/api/packages/foo/versions/1.0.0/attestation', (request) {
        return Response.ok(
          sampleBundleJson,
          headers: {'content-type': 'application/json; charset="utf-8"'},
        );
      });

      await d
          .appDir(
            dependencies: {
              'foo': {'hosted': server.url, 'version': '^1.0.0'},
            },
          )
          .create();

      await pubGet(
        error: contains('failed Sigstore attestation verification'),
        exitCode: TEMP_FAIL,
      );
    },
  );

  test('pub get fails with a clear message when the attestation endpoint '
      'fails', () async {
    // A failing attestation endpoint (or a proxy that does not forward it)
    // must be reported as such, not as a failure to find the package, and
    // must not re-download the archive on every attempt.
    final server = await servePackages();
    server.serve('foo', '1.0.0', slsaLevel: 2);
    server.handle('/api/packages/foo/versions/1.0.0/attestation', (request) {
      return Response.forbidden('nope');
    });

    await d
        .appDir(
          dependencies: {
            'foo': {'hosted': server.url, 'version': '^1.0.0'},
          },
        )
        .create();

    await pubGet(
      error: allOf(
        contains('Failed to fetch the attestation of foo-1.0.0 from'),
        contains('/api/packages/foo/versions/1.0.0/attestation'),
        contains('proxy'),
      ),
      exitCode: TEMP_FAIL,
    );
    expect(
      server.requestedPaths.where((path) => path.endsWith('1.0.0.tar.gz')),
      hasLength(1),
    );
  });

  test('pub get fails when an attestation is claimed but not served', () async {
    // Reporting `slsa_level` and then not serving an attestation must not
    // silently downgrade to an unverified install.
    final server = await servePackages();
    server.serve('foo', '1.0.0', slsaLevel: 2);

    await d
        .appDir(
          dependencies: {
            'foo': {'hosted': server.url, 'version': '^1.0.0'},
          },
        )
        .create();

    await pubGet(error: contains('served no attestation'), exitCode: TEMP_FAIL);
  });
}
