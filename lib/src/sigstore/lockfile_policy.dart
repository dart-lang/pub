// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'package:pub_semver/pub_semver.dart';
import 'package:sigstore/provenance.dart';

import '../exceptions.dart';

/// Exception thrown when package integrity or provenance policies fail.
class PackageProvenanceException extends DataException {
  PackageProvenanceException(super.message);
}

/// Compact provenance summary stored in memory.
class ProvenanceInfo {
  final String repository;
  final String? ref;
  final String? commitSha;
  final String? workflowPath;

  ProvenanceInfo({
    required this.repository,
    this.ref,
    this.commitSha,
    this.workflowPath,
  });

  Map<String, dynamic> toJson() => {
    'repository': repository,
    if (ref != null) 'ref': ref,
    if (commitSha != null) 'commitSha': commitSha,
    if (workflowPath != null) 'workflowPath': workflowPath,
  };

  factory ProvenanceInfo.fromJson(Map<String, dynamic> json) {
    return ProvenanceInfo(
      repository: json['repository'] as String? ?? '',
      ref: json['ref'] as String?,
      commitSha: json['commitSha'] as String?,
      workflowPath: json['workflowPath'] as String?,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ProvenanceInfo &&
      repository == other.repository &&
      ref == other.ref &&
      commitSha == other.commitSha &&
      workflowPath == other.workflowPath;

  @override
  int get hashCode => Object.hash(repository, ref, commitSha, workflowPath);
}

/// Why an attestation is expected for a version of a package, and from which
/// repository the package is expected to have been built.
///
/// The package repository says which versions are attested (`slsa_level` in
/// the version listing), but must not be the only one to say so: a compromised
/// repository could simply stop reporting it. Instead, attested packages
/// declare `provenance: true` in their `pubspec.yaml`, which is bound by the
/// archive's `sha256` in `pubspec.lock`.
sealed class AttestationExpectation {
  /// The repository the package is expected to have been built from, if known.
  String? get repository;

  /// Where the expectation comes from, as a sentence for a message about
  /// [package] [version].
  String describe(String package, Version version);

  /// What to do if [package] is not attested on purpose, as a sentence.
  String howToDrop(String package);
}

/// The archive's own `pubspec.yaml` declares `provenance: true`.
///
/// Because `sha256` in `pubspec.lock` binds the archive, it binds both
/// `provenance: true` and `repository:` in `pubspec.yaml`, even on a cold
/// cache or when a compromised server omits `slsa_level`.
final class PubspecProvenance extends AttestationExpectation {
  @override
  final String? repository;

  PubspecProvenance({this.repository});

  @override
  String describe(String package, Version version) =>
      repository == null
          ? '$package $version declares `provenance: true` in its pubspec.yaml.'
          : '$package $version declares `provenance: true` (repository '
              '$repository) in its pubspec.yaml.';

  @override
  String howToDrop(String package) =>
      'Check that the package repository serves attestations, or publish a '
      'version of $package without `provenance: true` if it is intentionally '
      'unattested.';
}

/// A previously locked version of this package in `pubspec.lock` declared
/// `provenance: true` in its `pubspec.yaml`.
///
/// Used when upgrading to a newer version to catch signed -> unsigned
/// downgrades and repository changes without storing extra fields in
/// `pubspec.lock`.
final class PreviousLockfileProvenance extends AttestationExpectation {
  /// The previously locked version whose `pubspec.yaml` declared provenance.
  final Version previousVersion;

  @override
  final String? repository;

  PreviousLockfileProvenance({required this.previousVersion, this.repository});

  @override
  String describe(String package, Version version) =>
      repository == null
          ? 'the previously locked version $package $previousVersion declared '
              '`provenance: true` in its pubspec.yaml.'
          : 'the previously locked version $package $previousVersion declared '
              '`provenance: true` (repository $repository) in its '
              'pubspec.yaml.';

  @override
  String howToDrop(String package) =>
      'If $package is no longer attested on purpose, remove the $package '
      'entry from pubspec.lock before upgrading to accept it unverified.';
}

/// The client-side policy for the provenance of downloaded packages.
///
/// What a verified attestation proves is that the archive was built by a
/// trusted publishing workflow from the GitHub repository the archive's own
/// pubspec names. Whether that repository is the one authorized to publish the
/// package is established by the package repository at publish time, not here:
/// the client checks that an attestation is present when expected, and notices
/// when the repository changes across upgrades.
class ProvenancePolicy {
  /// Checks [verified], the provenance established by verifying the attestation
  /// of [package] [version] (`null` if it was not attested), against
  /// [expectation] (`null` if no attestation was expected).
  ///
  /// Throws a [PackageProvenanceException] if an attestation was expected and
  /// there is none, naming [repositoryUrl], the package repository, and what to
  /// do about it. Reports a package built from another repository than
  /// expected to [onRepositoryChange], or throws if [fatalOnRepositoryChange].
  static void check({
    required String package,
    required Version version,
    required ProvenanceInfo? verified,
    required AttestationExpectation? expectation,
    required String repositoryUrl,
    bool fatalOnRepositoryChange = false,
    void Function(String message)? onRepositoryChange,
  }) {
    if (expectation == null) return;

    if (verified == null) {
      throw PackageProvenanceException('''
Package $package $version is not attested, but an attestation is expected:
${expectation.describe(package, version)}

The package repository `$repositoryUrl` served no attestation for it.
${expectation.howToDrop(package)}
''');
    }

    final expectedRepository = expectation.repository;
    if (expectedRepository != null &&
        !repositoriesMatch(expectedRepository, verified.repository)) {
      final message =
          'Package $package $version is attested as built from '
          '${verified.repository}, but '
          '${expectation.describe(package, version)}';
      if (fatalOnRepositoryChange) {
        throw PackageProvenanceException(message);
      }
      onRepositoryChange?.call(message);
    }
  }

  /// Whether [a] and [b] name the same repository.
  ///
  /// GitHub repositories compare by owner and name, case-insensitively and
  /// regardless of the URL form (see [GitHubRepository.tryParse]); anything
  /// else compares as a string.
  static bool repositoriesMatch(String a, String b) {
    final repoA = GitHubRepository.tryParse(a);
    final repoB = GitHubRepository.tryParse(b);
    if (repoA != null && repoB != null) return repoA == repoB;
    return a.trim().toLowerCase() == b.trim().toLowerCase();
  }
}
