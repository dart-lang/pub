// Copyright (c) 2017, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'dart:async';

import 'package:async/async.dart';
import 'package:collection/collection.dart';
import 'package:pub_semver/pub_semver.dart';

import '../exceptions.dart';
import '../log.dart' as log;
import '../package.dart';
import '../package_name.dart';
import '../pubspec.dart';
import '../sdk.dart';
import '../source.dart';
import '../source/hosted.dart';
import '../source/root.dart';
import '../system_cache.dart';
import '../utils.dart';
import 'incompatibility.dart';
import 'incompatibility_cause.dart';
import 'term.dart';

/// A cache of all the versions of a single package that provides information
/// about those versions to the solver.
class PackageLister {
  /// The package that is being listed.
  final PackageRef _ref;

  /// Only used when _ref is root.
  final Package? _rootPackage;

  /// The [Policies] to apply to versions of this package, if any.
  ///
  /// Used by the version solver to reject versions that violate configured
  /// policies (such as [CooldownPolicy]) by generating incompatibility
  /// constraints.
  final Policies? _policies;

  /// The reference timestamp used for evaluating cooldown policies consistently
  /// across a single solve.
  final DateTime _now;

  /// Whether we have already checked whether all versions of this package are
  /// forbidden by the cooldown policy.
  var _checkedAllCooldownForbidden = false;

  /// Cached [PackageStatus] for all hosted versions of this package.
  ///
  /// Returns an empty map if the package listing cannot be found on the server
  /// (for example, a locked package that was removed from the server), letting
  /// [incompatibilitiesFor] fall through to standard `describe` /
  /// `bestVersion` error handling.
  Future<Map<Version, PackageStatus>> get _versionStatuses =>
      _versionStatusesMemo.runOnce(() async {
        final List<PackageId> versions;
        try {
          versions = await _versions;
        } on PackageNotFoundException {
          return const {};
        }
        final statusMap = <Version, PackageStatus>{};
        for (final v in versions) {
          if (v.description case ResolvedHostedDescription()) {
            statusMap[v.version] = await v.toRef().source.status(
              v.toRef(),
              v.version,
              _systemCache,
            );
          }
        }
        return statusMap;
      });
  final _versionStatusesMemo = AsyncMemoizer<Map<Version, PackageStatus>>();

  /// The version of this package in the lockfile.
  ///
  /// This is `null` if this package isn't locked or if the current version
  /// solve isn't a `pub get`.
  final PackageId? _locked;

  // The version of this package that, if retracted, is still allowed in the
  // current version solve.
  //
  // We don't allow a retracted version during solving unless it is already
  // present in `pubspec.lock` or pinned in `dependency_overrides`.
  //
  // This is `null` if there is no retracted version that can be allowed.
  final Version? _allowedRetractedVersion;

  final SystemCache _systemCache;

  /// The set of packages that were overridden by the root package.
  final Set<String> _overriddenPackages;

  /// Whether this is a downgrade, in which case the package priority should be
  /// reversed.
  final bool _isDowngrade;

  final Map<String, Version> sdkOverrides;

  /// A map from dependency names to constraints indicating which versions of
  /// [_ref] have already had their dependencies on the given versions returned
  /// by [incompatibilitiesFor].
  ///
  /// This allows us to avoid returning the same incompatibilities multiple
  /// times.
  final _alreadyListedDependencies = <String, VersionConstraint>{};

  /// A constraint indicating which versions of [_ref] are already known to be
  /// invalid for some reason.
  ///
  /// This allows us to avoid returning the same incompatibilities from
  /// [incompatibilitiesFor] multiple times.
  var _knownInvalidVersions = VersionConstraint.empty;

  /// Whether we've returned incompatibilities for [_locked].
  var _listedLockedVersion = false;

  /// The versions of [_ref] that have been downloaded and cached, or `null` if
  /// they haven't been downloaded yet.
  List<PackageId>? get cachedVersions => _cachedVersions;
  List<PackageId>? _cachedVersions;

  /// All versions of the package, sorted by [Version.compareTo].
  Future<List<PackageId>> get _versions => _versionsMemo.runOnce(() async {
    final cachedVersions =
        _ref.isRoot
              ? [
                PackageId(
                  _ref.name,
                  _rootPackage!.pubspec.version,
                  ResolvedRootDescription(_ref.description as RootDescription),
                ),
              ]
              : (await _systemCache.getVersions(
                _ref,
                allowedRetractedVersion: _allowedRetractedVersion,
              ))
          ..sort((id1, id2) => id1.version.compareTo(id2.version));
    _cachedVersions = cachedVersions;
    return cachedVersions;
  });
  final _versionsMemo = AsyncMemoizer<List<PackageId>>();

  /// The most recent version of this package (or the oldest, if we're
  /// downgrading).
  Future<PackageId?> get latest =>
      _latestMemo.runOnce(() => bestVersion(VersionConstraint.any));
  final _latestMemo = AsyncMemoizer<PackageId?>();

  /// Creates a package lister for the dependency identified by [_ref].
  PackageLister(
    this._systemCache,
    this._ref,
    this._locked,
    this._overriddenPackages,
    this._allowedRetractedVersion, {
    bool downgrade = false,
    this.sdkOverrides = const {},
    Policies? policies,
    DateTime? now,
  }) : _isDowngrade = downgrade,
       _rootPackage = null,
       _policies = policies,
       _now = now ?? DateTime.now().toUtc();

  /// Creates a package lister for the root [package].
  PackageLister.root(
    Package package,
    this._systemCache, {
    required Set<String> overriddenPackages,
    required Map<String, Version>? sdkOverrides,
    Policies? policies,
    DateTime? now,
  }) : _ref = PackageRef.root(package),
       // Treat the package as locked so we avoid the logic for finding the
       // boundaries of various constraints, which is useless for the root
       // package.
       _locked = PackageId.root(package),
       _overriddenPackages = overriddenPackages,
       _isDowngrade = false,
       _allowedRetractedVersion = null,
       sdkOverrides = sdkOverrides ?? {},
       _rootPackage = package,
       _policies = policies ?? package.pubspec.policies,
       _now = now ?? DateTime.now().toUtc();

  /// Returns the number of versions of this package that match [constraint].
  Future<int> countVersions(VersionConstraint constraint) async {
    if (_locked != null && constraint.allows(_locked.version)) return 1;
    try {
      return (await _versions)
          .where((id) => constraint.allows(id.version))
          .length;
    } on PackageNotFoundException {
      // If it fails for any reason, just treat that as no versions. This will
      // sort this reference higher so that we can traverse into it and report
      // the error in a user-friendly way.
      return 0;
    }
  }

  /// Returns the best version of this package that matches [constraint]
  /// according to the solver's prioritization scheme, or `null` if no versions
  /// match.
  ///
  /// Throws a [PackageNotFoundException] if this lister's package doesn't
  /// exist.
  Future<PackageId?> bestVersion(VersionConstraint constraint) async {
    final locked = _locked;
    if (locked != null && constraint.allows(locked.version)) return locked;

    final versions = await _versions;

    // If [constraint] has a minimum (or a maximum in downgrade mode), we can
    // bail early once we're past it.
    var isPastLimit = (Version _) => false;
    if (constraint is VersionRange) {
      if (_isDowngrade) {
        final max = constraint.max;
        if (max != null) isPastLimit = (version) => version > max;
      } else {
        final min = constraint.min;
        if (min != null) isPastLimit = (version) => version < min;
      }
    }

    // Return the most preferable version that matches [constraint]: the latest
    // non-prerelease version if one exists, or the latest prerelease version
    // otherwise.
    PackageId? bestPrerelease;
    for (var id in _isDowngrade ? versions : versions.reversed) {
      if (isPastLimit(id.version)) break;

      if (!constraint.allows(id.version)) continue;
      if (!id.version.isPreRelease) {
        return id;
      }
      bestPrerelease ??= id;
    }

    return bestPrerelease;
  }

  /// Returns incompatibilities that encapsulate [id]'s dependencies, or that
  /// indicate that it can't be safely selected.
  ///
  /// If multiple subsequent versions of this package have the same
  /// dependencies, this will return incompatibilities that reflect that. It
  /// won't return incompatibilities that have already been returned by a
  /// previous call to [incompatibilitiesFor].
  ///
  /// For a root package, incompatibilities for its dev-dependencies and
  /// workspace-children are also added.
  Future<List<Incompatibility>> incompatibilitiesFor(PackageId id) async {
    if (_knownInvalidVersions.allows(id.version)) return const [];

    final policiesWrapper = _policies;

    if ((id.description, policiesWrapper?.cooldown)
        case (ResolvedHostedDescription(), final CooldownPolicy policy)
        when !id.isRoot &&
            !_checkedAllCooldownForbidden &&
            policy.exclude[id.name] != VersionConstraint.any) {
      _checkedAllCooldownForbidden = true;
      final statusMap = await _versionStatuses;
      final lockedOutsideListing =
          _locked != null && !statusMap.containsKey(_locked.version);

      // Check whether ALL versions of this package violate the cooldown policy.
      // If so, emit a single general incompatibility for
      // `PackageRange(id.toRef(), VersionConstraint.any)` right away. This
      // allows the version solver to fail fast and produce an actionable
      // suggestion (such as suggesting excluding the package from the cooldown
      // policy) rather than exploring every version individually.
      if (statusMap.isNotEmpty && !lockedOutsideListing) {
        final reasons = <CooldownBlockReason>{};
        var allForbidden = true;
        for (final MapEntry(key: version, value: status) in statusMap.entries) {
          final reason = policy.blockReason(
            id.name,
            version,
            status.published,
            now: _now,
          );
          if (reason == null) {
            allForbidden = false;
            break;
          }
          reasons.add(reason);
        }
        if (allForbidden) {
          _knownInvalidVersions = VersionConstraint.any;
          final summary = switch (reasons.length == 1 ? reasons.single : null) {
            CooldownBlockReason.tooNew =>
              'all versions of ${id.name} are too new for the cooldown policy',
            CooldownBlockReason.missingPublishedDate =>
              'all versions of ${id.name} lack publication dates required by '
                  'the cooldown policy',
            _ =>
              'all versions of ${id.name} are blocked by the cooldown policy',
          };
          final policyPath =
              policiesWrapper!.span.sourceUrl?.path ?? 'pubspec.yaml';
          final policyLine = policiesWrapper.span.start.line + 1;
          return [
            Incompatibility(
              [Term(PackageRange(id.toRef(), VersionConstraint.any), true)],
              CooldownIncompatibilityCause(
                reason:
                    '$summary\n'
                    'The cooldown policy is defined at '
                    '$policyPath:$policyLine',
              ),
            ),
          ];
        }
      }
    }

    Pubspec pubspec;
    if (id.isRoot) {
      pubspec = _rootPackage!.pubspec;
    } else {
      try {
        pubspec = await _systemCache.describe(id);
      } on SourceSpanApplicationException catch (error) {
        // The lockfile for the pubspec couldn't be parsed,
        log.fine('Failed to parse pubspec for $id:\n$error');
        _knownInvalidVersions = _knownInvalidVersions.union(id.version);
        return [
          Incompatibility([
            Term(id.toRange(), true),
          ], NoVersionsIncompatibilityCause()),
        ];
      } on PackageNotFoundException catch (error) {
        // We can only get here if the lockfile refers to a specific package
        // version that doesn't exist (probably because it was yanked), or,
        // when offline, that is not in the system cache.
        _knownInvalidVersions = _knownInvalidVersions.union(id.version);
        if (_systemCache.isOffline &&
            !id.description.description.hasMultipleVersions) {
          // The other version of the package (such as the cached revision of a
          // git ref) can have the same version number, so marking the locked
          // version as invalid would report no matching versions. Report the
          // missing package instead, with its hint.
          return [
            Incompatibility([
              Term(id.toRef().withConstraint(VersionConstraint.any), true),
            ], PackageNotFoundIncompatibilityCause(error)),
          ];
        }
        return [
          Incompatibility([
            Term(id.toRange(), true),
          ], NoVersionsIncompatibilityCause()),
        ];
      }
    }

    // If a cooldown policy is defined, check if this specific version is
    // blocked by minimum age or absolute cutoff date. If so, mark it as
    // forbidden with a detailed reason explaining the policy constraint.
    if ((id.description, policiesWrapper?.cooldown)
        case (ResolvedHostedDescription(), final CooldownPolicy policy)
        when !id.isRoot &&
            !(policy.exclude[id.name]?.allows(id.version) ?? false)) {
      final statusMap = await _versionStatuses;
      final status =
          statusMap[id.version] ??
          await id.toRef().source.status(id.toRef(), id.version, _systemCache);
      final published = status.published;
      if (policy.blockReason(id.name, id.version, published, now: _now)
          case final blockReason?) {
        _knownInvalidVersions = _knownInvalidVersions.union(id.version);
        final reasonPrefix = switch (blockReason) {
          CooldownBlockReason.tooNew =>
            policy.minAge != null
                ? 'version ${id.version} of ${id.name} is too new '
                    '(released less than ${policy.minAge!.inDays} days ago)\n'
                : 'version ${id.version} of ${id.name} is too new '
                    '(released after ${policy.before})\n',
          CooldownBlockReason.missingPublishedDate =>
            'version ${id.version} of ${id.name} lacks publication date '
                'required by the cooldown policy\n',
        };
        final reason =
            '$reasonPrefix'
            'The cooldown policy is defined at '
            '${policiesWrapper!.span.sourceUrl?.path ?? 'pubspec.yaml'}:'
            '${policiesWrapper.span.start.line + 1}';
        return [
          Incompatibility([
            Term(id.toRange(), true),
          ], CooldownIncompatibilityCause(reason: reason)),
        ];
      }
    }

    // Avoid fetching the version listing just to describe the locked version:
    // emit incompatibilities for exactly this version. Once the listing has
    // been fetched, the solver asks again (see
    // [VersionSolver._choosePackageVersion]) and the incompatibilities are
    // generalized across neighboring versions below.
    //
    // The narrow incompatibilities are also all we can emit if the listing has
    // been fetched but does not contain the locked version (for example,
    // because it was removed from the server but is still in the system cache).
    // Either way, they are emitted only once.
    final cachedVersions = _cachedVersions;
    if (_locked != null &&
        id.version == _locked.version &&
        (cachedVersions == null ||
            !cachedVersions.any((version) => version.version == id.version))) {
      if (_listedLockedVersion) return const [];

      final depender = id.toRange();
      _listedLockedVersion = true;
      for (var sdk in sdks.values) {
        if (!_matchesSdkConstraint(pubspec, sdk)) {
          return [
            Incompatibility(
              [Term(depender, true)],
              SdkIncompatibilityCause(
                pubspec.sdkConstraints[sdk.identifier]?.effectiveConstraint,
                sdk,
              ),
            ),
          ];
        }
      }

      final entries = [
        ...pubspec.dependencies.values.where(
          (range) => !_overriddenPackages.contains(range.name),
        ),
        if (id.isRoot)
          ...pubspec.devDependencies.values.where(
            (range) => !_overriddenPackages.contains(range.name),
          ),
        if (id.isRoot) ...[
          ..._rootPackage!.workspaceChildren.map((p) {
            return PackageRange(
              PackageRef(p.name, RootDescription(p.dir)),
              p.version,
            );
          }),
          ...pubspec.dependencyOverrides.values,
        ],
      ];
      return entries.map((range) => _dependency(depender, range)).toList();
    }

    final versions = await _versions;
    final index = lowerBound(
      versions,
      id,
      compare:
          (PackageId id1, PackageId id2) => id1.version.compareTo(id2.version),
    );
    assert(index < versions.length);
    assert(versions[index].version == id.version);

    for (var sdk in sdks.values) {
      final sdkIncompatibility = await _checkSdkConstraint(index, sdk);
      if (sdkIncompatibility != null) return [sdkIncompatibility];
    }

    // Don't recompute dependencies that have already been emitted.
    final dependencies = Map<String, PackageRange>.from(pubspec.dependencies);
    for (var package in dependencies.keys.toList()) {
      if (_overriddenPackages.contains(package)) {
        dependencies.remove(package);
        continue;
      }

      final constraint = _alreadyListedDependencies[package];
      if (constraint != null && constraint.allows(id.version)) {
        dependencies.remove(package);
      }
    }

    final lower = await _dependencyBounds(dependencies, index, upper: false);
    final upper = await _dependencyBounds(dependencies, index);

    return dependencies.keys.sorted().map((package) {
      final constraint = VersionRange(
        min: lower[package],
        includeMin: true,
        max: upper[package],
        alwaysIncludeMaxPreRelease: true,
      );

      _alreadyListedDependencies[package] = constraint.union(
        _alreadyListedDependencies[package] ?? VersionConstraint.empty,
      );

      return _dependency(
        _ref.withConstraint(constraint),
        dependencies[package]!,
      );
    }).toList();
  }

  /// Returns an [Incompatibility] that represents a dependency from [depender]
  /// onto [target].
  Incompatibility _dependency(PackageRange depender, PackageRange target) {
    return Incompatibility([
      Term(depender, true),
      Term(target, false),
    ], DependencyIncompatibilityCause(depender, target));
  }

  /// If the version at [index] in [_versions] isn't compatible with the current
  /// version of [sdk], returns an [Incompatibility] indicating that.
  ///
  /// Otherwise, returns `null`.
  Future<Incompatibility?> _checkSdkConstraint(int index, Sdk sdk) async {
    final versions = await _versions;

    bool allowsSdk(Pubspec pubspec) => _matchesSdkConstraint(pubspec, sdk);

    if (allowsSdk(await _describeSafe(versions[index]))) return null;

    final (boundsFirstIndex, boundsLastIndex) = await _findBounds(
      index,
      (pubspec) => !allowsSdk(pubspec),
    );
    final incompatibleVersions = VersionRange(
      min: boundsFirstIndex == 0 ? null : versions[boundsFirstIndex].version,
      includeMin: true,
      max:
          boundsLastIndex == versions.length - 1
              ? null
              : versions[boundsLastIndex + 1].version,
      alwaysIncludeMaxPreRelease: true,
    );
    _knownInvalidVersions = incompatibleVersions.union(_knownInvalidVersions);

    final sdkConstraint = await foldAsync<VersionConstraint, PackageId>(
      slice(versions, boundsFirstIndex, boundsLastIndex + 1),
      VersionConstraint.empty,
      (previous, version) async {
        final pubspec = await _describeSafe(version);
        return previous.union(
          pubspec.sdkConstraints[sdk.identifier]?.effectiveConstraint ??
              VersionConstraint.any,
        );
      },
    );

    return Incompatibility([
      Term(_ref.withConstraint(incompatibleVersions), true),
    ], SdkIncompatibilityCause(sdkConstraint, sdk));
  }

  /// Returns the first and last indices in [_versions] of the contiguous set of
  /// versions whose pubspecs match [match].
  ///
  /// Assumes [match] returns true for the pubspec whose version is at [start].
  Future<(int firstIndex, int lastIndex)> _findBounds(
    int start,
    bool Function(Pubspec) match,
  ) async {
    final versions = await _versions;

    var first = start - 1;
    while (first > 0) {
      if (!match(await _describeSafe(versions[first]))) break;
      first--;
    }

    var last = start + 1;
    while (last < versions.length) {
      if (!match(await _describeSafe(versions[last]))) break;
      last++;
    }

    return (first + 1, last - 1);
  }

  /// Returns a map where each key is a package name and each value is the upper
  /// or lower (according to [upper]) bound of the range of versions with an
  /// identical dependency to that in [dependencies], around the version at
  /// [index].
  ///
  /// If a package is absent from the return value, that indicates indicate that
  /// all versions above or below [index] (according to [upper]) have the same
  /// dependency.
  Future<Map<String, Version?>> _dependencyBounds(
    Map<String, PackageRange> dependencies,
    int index, {
    bool upper = true,
  }) async {
    final versions = await _versions;
    final bounds = <String, Version>{};
    var previous = versions[index];
    outer:
    for (var id
        in upper
            ? versions.skip(index + 1)
            : versions.reversed.skip(versions.length - index)) {
      final pubspec = await _describeSafe(id);

      // The upper bound is exclusive and so is the first package with a
      // different dependency. The lower bound is inclusive, and so is the last
      // package with the same dependency.
      final boundary = (upper ? id : previous).version;

      // Once we hit an incompatible version, it doesn't matter whether it has
      // the same dependencies.
      for (var sdk in sdks.values) {
        if (_matchesSdkConstraint(pubspec, sdk)) continue;
        for (var name in dependencies.keys) {
          bounds.putIfAbsent(name, () => boundary);
        }
        break outer;
      }

      for (var range in dependencies.values) {
        if (bounds.containsKey(range.name)) continue;
        if (pubspec.dependencies[range.name] != range) {
          bounds[range.name] = boundary;
        }
      }

      if (bounds.length == dependencies.length) break;
      previous = id;
    }

    return bounds;
  }

  /// Returns the pubspec for [id], or an empty pubspec matching [id] if the
  /// real pubspec for [id] fails to load for any reason.
  ///
  /// This makes the bounds-finding logic resilient to broken pubspecs while
  /// keeping the actual error handling in a central location.
  Future<Pubspec> _describeSafe(PackageId id) async {
    try {
      return await _systemCache.describe(id);
    } catch (_) {
      return Pubspec(id.name, version: id.version);
    }
  }

  /// Returns whether [pubspec]'s constraint on [sdk] matches the current
  /// version.
  bool _matchesSdkConstraint(Pubspec pubspec, Sdk sdk) {
    if (_overriddenPackages.contains(pubspec.name)) return true;

    final constraint = pubspec.sdkConstraints[sdk.identifier];
    if (constraint == null) return true;

    if (!sdk.isAvailable) return false;
    final sdkVersion = sdkOverrides[sdk.identifier] ?? sdk.version!;
    if (!constraint.effectiveConstraint.isAny &&
        sdk.isDartSdk &&
        sdkVersion.major >= 4 &&
        !constraint.languageVersion.isSupportedByDart4) {
      return false;
    }
    return constraint.effectiveConstraint.allows(sdkVersion);
  }
}
