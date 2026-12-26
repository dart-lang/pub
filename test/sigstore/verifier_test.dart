// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

@TestOn('vm')
library;

import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pub/src/sigstore/verifier.dart';
import 'package:pub_semver/pub_semver.dart';
import 'package:test/test.dart';

import 'test_fixtures.dart';

void main() {
  test('verifies a real signed package attestation (helpful 0.1.5)', () {
    final verifier = PubAttestationVerifier();

    final result = verifier.verify(
      packageName: 'helpful',
      packageVersion: Version(0, 1, 5),
      archiveSha256: sha256.convert(helpfulArchiveBytes).bytes,
      bundleJson: helpfulBundleJson,
      declaredPackageName: 'helpful',
      declaredPackageVersion: Version(0, 1, 5),
      expectedRepository: 'https://github.com/mosuem/helpful',
    );

    expect(result.errors, isEmpty);
    expect(result.isValid, isTrue);
    expect(result.repository, 'https://github.com/mosuem/helpful');
    expect(
      result.provenance?.commitSha,
      '63216a3022ed606538399634cd1c525f8bd4657f',
    );
  });

  test('rejects a real attestation when served for another package', () {
    final verifier = PubAttestationVerifier();

    final result = verifier.verify(
      packageName: 'evil',
      packageVersion: Version(0, 1, 5),
      archiveSha256: sha256.convert(helpfulArchiveBytes).bytes,
      bundleJson: helpfulBundleJson,
      declaredPackageName: 'helpful',
      declaredPackageVersion: Version(0, 1, 5),
      expectedRepository: 'https://github.com/mosuem/helpful',
    );

    expect(result.isValid, isFalse);
    expect(
      result.errors.single,
      contains('declares `name: helpful`, expected `evil`'),
    );
  });

  test(
    'rejects a real attestation when pubspec declares another repository',
    () {
      final verifier = PubAttestationVerifier();

      final result = verifier.verify(
        packageName: 'helpful',
        packageVersion: Version(0, 1, 5),
        archiveSha256: sha256.convert(helpfulArchiveBytes).bytes,
        bundleJson: helpfulBundleJson,
        declaredPackageName: 'helpful',
        declaredPackageVersion: Version(0, 1, 5),
        expectedRepository: 'https://github.com/evil/helpful',
      );

      expect(result.isValid, isFalse);
      expect(result.errors.single, contains('was built from'));
    },
  );

  test('rejects a bundle that carries no build provenance', () {
    // This bundle is cryptographically valid, and was produced by a GitHub
    // Actions workflow - but it is a plain artifact signature over some other
    // file, made by an unrelated repository. Accepting it would mean accepting
    // any valid bundle from any workflow as the attestation of any package.
    final verifier = PubAttestationVerifier();

    final result = verifier.verify(
      packageName: 'sample',
      packageVersion: Version(1, 0, 0),
      archiveSha256: sha256.convert(sampleArtifactBytes).bytes,
      bundleJson: sampleBundleJson,
      expectedRepository:
          'https://github.com/sigstore-conformance/'
          'extremely-dangerous-public-oidc-beacon',
    );

    expect(result.isValid, isFalse);
    expect(result.errors.single, contains('carries no build provenance'));
  });

  test('fails when archive bytes do not match attestation', () {
    final verifier = PubAttestationVerifier();

    final tamperedBytes = Uint8List.fromList([1, 2, 3, 4, 5]);

    final result = verifier.verify(
      packageName: 'sample',
      packageVersion: Version(1, 0, 0),
      archiveSha256: sha256.convert(tamperedBytes).bytes,
      bundleJson: sampleBundleJson,
    );

    expect(result.isValid, isFalse);
    expect(result.errors, isNotEmpty);
  });

  test('fails when the attestation is not a Sigstore bundle', () {
    final verifier = PubAttestationVerifier();

    final result = verifier.verify(
      packageName: 'sample',
      packageVersion: Version(1, 0, 0),
      archiveSha256: sha256.convert(sampleArtifactBytes).bytes,
      bundleJson: '{"not": "a bundle"}',
    );

    expect(result.isValid, isFalse);
    expect(result.errors, isNotEmpty);
  });

  test('fails on an unsigned provenance statement', () {
    // `buildProvenanceBundleJson` produces a well-formed statement with a
    // bogus signature: the policy must never be reached.
    final verifier = PubAttestationVerifier();

    final result = verifier.verify(
      packageName: 'helpful',
      packageVersion: Version(1, 0, 0),
      archiveSha256: sha256.convert(sampleArtifactBytes).bytes,
      bundleJson: buildProvenanceBundleJson(
        subjectName: 'helpful-1.0.0.tar.gz',
      ),
      expectedRepository: 'https://github.com/dieter/helpful',
    );

    expect(result.isValid, isFalse);
  });

  test('cryptographically verifies a real Rekor v2 DSSE bundle', () {
    // The `rekor2-dsse-happy-path` conformance fixture uses Rekor v2
    // (`hashedrekord/0.0.2`, Ed25519 C2SP checkpoint, RFC 3161 TSA timestamp,
    // no `integratedTime`). Its DSSE payload is a minimal SLSA stub rather than
    // a GitHub Actions workflow provenance statement, so cryptographic
    // verification succeeds (populating signerIdentity and oidcIssuer) before
    // provenance parsing rejects the missing `externalParameters`.
    final verifier = PubAttestationVerifier(
      overrideTrustedRootJson: rekor2StagingTrustedRootJson,
    );

    final result = verifier.verify(
      packageName: 'sample',
      packageVersion: Version(1, 0, 0),
      archiveSha256: sha256.convert(sampleArtifactBytes).bytes,
      bundleJson: rekor2DsseBundleJson,
      expectedRepository:
          'https://github.com/sigstore-conformance/'
          'extremely-dangerous-public-oidc-beacon',
    );

    expect(result.isValid, isFalse);
    expect(
      result.signerIdentity,
      'https://github.com/sigstore-conformance/'
      'extremely-dangerous-public-oidc-beacon/.github/workflows/'
      'extremely-dangerous-oidc-beacon.yml@refs/heads/main',
    );
    expect(result.oidcIssuer, githubActionsOidcIssuer);
    expect(result.errors.single, contains('externalParameters'));

    // Tampering with the archive digest must fail during Rekor v2 signature
    // verification, before any identity is returned.
    final tampered = verifier.verify(
      packageName: 'sample',
      packageVersion: Version(1, 0, 0),
      archiveSha256: sha256.convert(Uint8List.fromList([1, 2, 3])).bytes,
      bundleJson: rekor2DsseBundleJson,
      expectedRepository:
          'https://github.com/sigstore-conformance/'
          'extremely-dangerous-public-oidc-beacon',
    );

    expect(tampered.isValid, isFalse);
    expect(tampered.signerIdentity, isNull);
    expect(
      tampered.errors.single,
      'Attestation signature verification failed.',
    );
  });
}
