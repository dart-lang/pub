// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

@TestOn('vm')
library;

import 'package:pub/src/sigstore/verifier.dart';
import 'package:pub_semver/pub_semver.dart';
import 'package:test/test.dart';

const _repository = 'https://github.com/mosuem/helpful';

final _pubspecExpectation = PubspecProvenance(repository: _repository);
final _previousLockExpectation = PreviousLockfileProvenance(
  previousVersion: Version(0, 1, 3),
  repository: _repository,
);

void check({
  required ProvenanceInfo? verified,
  required AttestationExpectation? expectation,
  bool fatalOnRepositoryChange = false,
  void Function(String message)? onRepositoryChange,
}) {
  ProvenancePolicy.check(
    package: 'helpful',
    version: Version(0, 1, 4),
    verified: verified,
    expectation: expectation,
    repositoryUrl: 'https://pub.dev',
    fatalOnRepositoryChange: fatalOnRepositoryChange,
    onRepositoryChange: onRepositoryChange,
  );
}

void main() {
  test('accepts an unattested package when none is expected', () {
    expect(() => check(verified: null, expectation: null), returnsNormally);
  });

  test('accepts an attested package when none is expected', () {
    expect(
      () => check(
        verified: ProvenanceInfo(repository: _repository),
        expectation: null,
      ),
      returnsNormally,
    );
  });

  test('accepts an attested package from the expected repository', () {
    for (final expectation in [_pubspecExpectation, _previousLockExpectation]) {
      expect(
        () => check(
          verified: ProvenanceInfo(repository: _repository),
          expectation: expectation,
        ),
        returnsNormally,
      );
    }
  });

  test('rejects an unattested package whose pubspec declares provenance', () {
    expect(
      () => check(verified: null, expectation: _pubspecExpectation),
      throwsA(
        isA<PackageProvenanceException>().having(
          (e) => e.message,
          'message',
          allOf(
            contains(
              'helpful 0.1.4 is not attested, but an attestation is '
              'expected',
            ),
            contains('helpful 0.1.4 declares `provenance: true`'),
            contains('`https://pub.dev` served no attestation'),
          ),
        ),
      ),
    );
  });

  test(
    'rejects an unattested upgrade from a previously attested locked version',
    () {
      expect(
        () => check(verified: null, expectation: _previousLockExpectation),
        throwsA(
          isA<PackageProvenanceException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains(
                'previously locked version helpful 0.1.3 declared '
                '`provenance: true`',
              ),
              contains('remove the helpful entry from pubspec.lock'),
            ),
          ),
        ),
      );
    },
  );

  test('reports a package built from another repository', () {
    final messages = <String>[];
    check(
      verified: ProvenanceInfo(repository: 'https://github.com/evil/helpful'),
      expectation: _previousLockExpectation,
      onRepositoryChange: messages.add,
    );
    expect(messages, hasLength(1));
    expect(
      messages.single,
      allOf(
        contains('attested as built from https://github.com/evil/helpful'),
        contains('previously locked version helpful 0.1.3'),
        contains(_repository),
      ),
    );
  });

  test('rejects a package built from another repository when fatal', () {
    expect(
      () => check(
        verified: ProvenanceInfo(repository: 'https://github.com/evil/helpful'),
        expectation: _previousLockExpectation,
        fatalOnRepositoryChange: true,
      ),
      throwsA(isA<PackageProvenanceException>()),
    );
  });

  test('compares GitHub repositories by owner and name', () {
    expect(
      ProvenancePolicy.repositoriesMatch(
        'https://github.com/Mosuem/Helpful.git',
        'https://github.com/mosuem/helpful',
      ),
      isTrue,
    );
    expect(
      ProvenancePolicy.repositoriesMatch(
        'https://github.com/evil-mosuem/helpful',
        'https://github.com/mosuem/helpful',
      ),
      isFalse,
    );
    expect(
      ProvenancePolicy.repositoriesMatch(
        'https://gitlab.com/mosuem/helpful',
        'https://gitlab.com/mosuem/helpful',
      ),
      isTrue,
    );
  });
}
