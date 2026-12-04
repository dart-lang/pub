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

import '../descriptor.dart' as d;
import '../sigstore/test_fixtures.dart';
import '../test_pub.dart';

String _hostedLockfile({
  required String name,
  required String version,
  required String url,
  required String sha256,
}) => '''
packages:
  $name:
    dependency: "direct main"
    description:
      name: $name
      sha256: "$sha256"
      url: "$url"
    source: hosted
    version: "$version"
sdks:
  dart: ">=3.0.0 <4.0.0"
''';

void main() {
  test('pub upgrade rejects signed -> unsigned downgrade from warm cache '
      'when previously locked pubspec declared provenance: true', () async {
    final server = await servePackages();
    server.serve(
      'foo',
      '1.0.0',
      pubspec: {
        'repository': 'https://github.com/dieter/foo',
        'provenance': true,
      },
    );
    final lockedSha = await server.peekArchiveSha256('foo', '1.0.0');

    // Seed warm PUB_CACHE with foo 1.0.0 and its matching sha256.
    await d.dir(server.pathInCache('foo', '1.0.0'), [
      d.pubspec({
        'name': 'foo',
        'version': '1.0.0',
        'repository': 'https://github.com/dieter/foo',
        'provenance': true,
      }),
    ]).create();
    final hashFile = File(p.join(server.hashesCachingPath, 'foo-1.0.0.sha256'));
    hashFile.parent.createSync(recursive: true);
    hashFile.writeAsStringSync(lockedSha);

    // Serve an unattested newer version 2.0.0.
    server.serve('foo', '2.0.0');

    await d.dir(appPath, [
      d.appPubspec(
        dependencies: {
          'foo': {'hosted': server.url, 'version': 'any'},
        },
      ),
      d.file(
        'pubspec.lock',
        _hostedLockfile(
          name: 'foo',
          version: '1.0.0',
          url: server.url,
          sha256: lockedSha,
        ),
      ),
    ]).create();

    server.requestedPaths.clear();

    await pubUpgrade(
      error: allOf(
        contains('foo 2.0.0 is not attested, but an attestation is expected'),
        contains(
          'the previously locked version foo 1.0.0 declared '
          '`provenance: true`',
        ),
      ),
      exitCode: DATA,
    );

    // Warm cache was used; the old 1.0.0 archive was not re-downloaded.
    expect(
      server.requestedPaths.where((path) => path.endsWith('foo-1.0.0.tar.gz')),
      isEmpty,
    );

    // pubspec.lock was not overwritten with the unattested version.
    final lockContent =
        File(p.join(d.sandbox, appPath, 'pubspec.lock')).readAsStringSync();
    expect(lockContent, contains('version: "1.0.0"'));
    expect(lockContent, isNot(contains('version: "2.0.0"')));
  });

  test('pub upgrade rejects signed -> unsigned downgrade on a cold cache '
      'by downloading and verifying the previously locked archive', () async {
    final server = await servePackages();
    server.serve(
      'foo',
      '1.0.0',
      pubspec: {
        'repository': 'https://github.com/dieter/foo',
        'provenance': true,
      },
    );
    final lockedSha = await server.peekArchiveSha256('foo', '1.0.0');
    server.serve('foo', '2.0.0');

    // Cold cache: foo 1.0.0 is NOT in PUB_CACHE, only referenced in
    // pubspec.lock by version and sha256.
    await d.dir(appPath, [
      d.appPubspec(
        dependencies: {
          'foo': {'hosted': server.url, 'version': 'any'},
        },
      ),
      d.file(
        'pubspec.lock',
        _hostedLockfile(
          name: 'foo',
          version: '1.0.0',
          url: server.url,
          sha256: lockedSha,
        ),
      ),
    ]).create();

    await pubUpgrade(
      error: allOf(
        contains('foo 2.0.0 is not attested, but an attestation is expected'),
        contains(
          'the previously locked version foo 1.0.0 declared '
          '`provenance: true`',
        ),
      ),
      exitCode: DATA,
    );

    // pubspec.lock remains at 1.0.0.
    final lockContent =
        File(p.join(d.sandbox, appPath, 'pubspec.lock')).readAsStringSync();
    expect(lockContent, contains('version: "1.0.0"'));
    expect(lockContent, isNot(contains('version: "2.0.0"')));
  });

  test('pub upgrade fails on a cold cache if the server serves a tampered '
      'archive for the previously locked version', () async {
    final server = await servePackages();
    server.serve(
      'foo',
      '1.0.0',
      pubspec: {
        'repository': 'https://github.com/dieter/foo',
        'provenance': true,
      },
    );
    final originalSha = await server.peekArchiveSha256('foo', '1.0.0');

    // Compromised server replaces 1.0.0 with an archive that strips
    // `provenance: true`, alongside an unattested 2.0.0.
    server.serve('foo', '1.0.0');
    server.serve('foo', '2.0.0');

    await d.dir(appPath, [
      d.appPubspec(
        dependencies: {
          'foo': {'hosted': server.url, 'version': 'any'},
        },
      ),
      d.file(
        'pubspec.lock',
        _hostedLockfile(
          name: 'foo',
          version: '1.0.0',
          url: server.url,
          sha256: originalSha,
        ),
      ),
    ]).create();

    await pubUpgrade(
      error: contains(
        'Downloaded archive for previously locked foo-1.0.0 did not match '
        'the sha256 recorded in pubspec.lock.',
      ),
      exitCode: DATA,
    );
  });

  test('pub upgrade rejects signed -> unsigned downgrade when previously '
      'locked version was attested in local cache', () async {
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

    // Publish an unattested 0.1.6 and attempt to upgrade.
    server.serve('helpful', '0.1.6');
    await pubUpgrade(
      error: allOf(
        contains(
          'helpful 0.1.6 is not attested, but an attestation is expected',
        ),
        contains('previously locked version helpful 0.1.5'),
      ),
      exitCode: DATA,
    );
  });

  test('pub upgrade warns when provenance repository changes across '
      'versions', () async {
    final server = await servePackages();
    server.serve(
      'helpful',
      '0.1.4',
      pubspec: {
        'repository': 'https://github.com/other/helpful',
        'provenance': true,
      },
    );
    final lockedSha = await server.peekArchiveSha256('helpful', '0.1.4');

    // Seed warm cache for 0.1.4 built from `other/helpful`.
    await d.dir(server.pathInCache('helpful', '0.1.4'), [
      d.pubspec({
        'name': 'helpful',
        'version': '0.1.4',
        'repository': 'https://github.com/other/helpful',
        'provenance': true,
      }),
    ]).create();
    final hashFile = File(
      p.join(server.hashesCachingPath, 'helpful-0.1.4.sha256'),
    );
    hashFile.parent.createSync(recursive: true);
    hashFile.writeAsStringSync(lockedSha);

    // Serve real attested 0.1.5 built from `mosuem/helpful`.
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

    await d.dir(appPath, [
      d.appPubspec(
        dependencies: {
          'helpful': {'hosted': server.url, 'version': '^0.1.0'},
        },
      ),
      d.file(
        'pubspec.lock',
        _hostedLockfile(
          name: 'helpful',
          version: '0.1.4',
          url: server.url,
          sha256: lockedSha,
        ),
      ),
    ]).create();

    await pubUpgrade(
      warning: allOf(
        contains('is attested as built from https://github.com/mosuem/helpful'),
        contains('https://github.com/other/helpful'),
      ),
    );
  });

  test('pub downgrade allows downgrading from provenance: true version to an '
      'older unattested version', () async {
    final server = await servePackages();
    server.serve('foo', '0.9.0');
    server.serve(
      'foo',
      '1.0.0',
      pubspec: {
        'repository': 'https://github.com/dieter/foo',
        'provenance': true,
      },
    );
    final lockedSha = await server.peekArchiveSha256('foo', '1.0.0');

    await d.dir(server.pathInCache('foo', '1.0.0'), [
      d.pubspec({
        'name': 'foo',
        'version': '1.0.0',
        'repository': 'https://github.com/dieter/foo',
        'provenance': true,
      }),
    ]).create();
    final hashFile = File(p.join(server.hashesCachingPath, 'foo-1.0.0.sha256'));
    hashFile.parent.createSync(recursive: true);
    hashFile.writeAsStringSync(lockedSha);

    await d.dir(appPath, [
      d.appPubspec(
        dependencies: {
          'foo': {'hosted': server.url, 'version': 'any'},
        },
      ),
      d.file(
        'pubspec.lock',
        _hostedLockfile(
          name: 'foo',
          version: '1.0.0',
          url: server.url,
          sha256: lockedSha,
        ),
      ),
    ]).create();

    await pubDowngrade();

    final lockContent =
        File(p.join(d.sandbox, appPath, 'pubspec.lock')).readAsStringSync();
    expect(lockContent, contains('version: "0.9.0"'));
  });
}
