// Copyright (c) 2017, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import '../package_name.dart';
import '../utils.dart';
import 'incompatibility_cause.dart';
import 'term.dart';

String _identity(String name) => name;

/// A set of mutually-incompatible terms.
///
/// See https://github.com/dart-lang/pub/tree/main/doc/solver.md#incompatibility.
class Incompatibility {
  /// The mutually-incompatible terms.
  final List<Term> terms;

  /// The reason [terms] are incompatible.
  final IncompatibilityCause cause;

  /// Whether this incompatibility indicates that version solving as a whole has
  /// failed.
  bool get isFailure =>
      terms.isEmpty || (terms.length == 1 && terms.first.package.isRoot);

  /// Returns all external incompatibilities in this incompatibility's
  /// derivation graph.
  Iterable<Incompatibility> get externalIncompatibilities sync* {
    if (cause is ConflictCause) {
      final cause = this.cause as ConflictCause;
      yield* cause.conflict.externalIncompatibilities;
      yield* cause.other.externalIncompatibilities;
    } else {
      yield this;
    }
  }

  /// Creates an incompatibility with [terms].
  ///
  /// This normalizes [terms] so that each package has at most one term
  /// referring to it.
  factory Incompatibility(List<Term> terms, IncompatibilityCause cause) {
    // Remove the root package from generated incompatibilities, since it will
    // always be satisfied. This makes error reporting clearer, and may also
    // make solving more efficient.
    if (terms.length != 1 &&
        cause is ConflictCause &&
        terms.any((term) => term.isPositive && term.package.isRoot)) {
      terms =
          terms
              .where((term) => !term.isPositive || !term.package.isRoot)
              .toList();
    }

    if (terms.length == 1 ||
        // Short-circuit in the common case of a two-term incompatibility with
        // two different packages (for example, a dependency).
        (terms.length == 2 &&
            terms.first.package.name != terms.last.package.name)) {
      return Incompatibility._(terms, cause);
    }

    // Coalesce multiple terms about the same package if possible.
    final byName = <String, Map<PackageRef, Term>>{};
    for (var term in terms) {
      final byRef = byName.putIfAbsent(term.package.name, () => {});
      final ref = term.package.toRef();
      if (byRef.containsKey(ref)) {
        // If we have two terms that refer to the same package but have a null
        // intersection, they're mutually exclusive, making this incompatibility
        // irrelevant, since we already know that mutually exclusive version
        // ranges are incompatible. We should never derive an irrelevant
        // incompatibility.
        byRef[ref] = byRef[ref]!.intersect(term)!;
      } else {
        byRef[ref] = term;
      }
    }

    return Incompatibility._(
      byName.values.expand((byRef) {
        // If there are any positive terms for a given package, we can discard
        // any negative terms.
        final positiveTerms =
            byRef.values.where((term) => term.isPositive).toList();
        if (positiveTerms.isNotEmpty) return positiveTerms;

        return byRef.values;
      }).toList(),
      cause,
    );
  }

  Incompatibility._(this.terms, this.cause);

  /// Returns a string representation of `this`.
  ///
  /// If [details] is passed, it controls the amount of detail that's written
  /// for packages with the given names.
  @override
  String toString([Map<String, PackageDetail>? details]) =>
      format(details: details);

  /// Returns a string representation of `this`, optionally applying
  /// [formatName] to package names.
  ///
  /// If [details] is passed, it controls the amount of detail that's written
  /// for packages with the given names.
  String format({
    Map<String, PackageDetail>? details,
    String Function(String) formatName = _identity,
  }) {
    if (cause is DependencyIncompatibilityCause) {
      assert(terms.length == 2);

      final depender = terms.first;
      final dependee = terms.last;
      assert(depender.isPositive);
      assert(!dependee.isPositive);

      final dependerString = _terse(
        depender,
        details,
        allowEvery: true,
        formatName: formatName,
      );
      final dependeeString = _terse(dependee, details, formatName: formatName);
      return '$dependerString depends on $dependeeString';
    } else if (cause is SdkIncompatibilityCause) {
      assert(terms.length == 1);
      assert(terms.first.isPositive);

      final cause = this.cause as SdkIncompatibilityCause;
      final buffer = StringBuffer(
        _terse(terms.first, details, allowEvery: true, formatName: formatName),
      );
      if (cause.noNullSafetyCause) {
        buffer.write(' doesn\'t support null safety');
      } else {
        buffer.write(' requires ');
        if (!cause.sdk.isAvailable) {
          buffer.write('the ${cause.sdk.name} SDK');
        } else {
          if (cause.sdk.name != 'Dart') buffer.write('${cause.sdk.name} ');
          buffer.write('SDK version ${cause.constraint}');
          if (cause.preDart3Cause) {
            buffer.write(' (pre-3.0 language version)');
          }
        }
      }
      return buffer.toString();
    } else if (cause is NoVersionsIncompatibilityCause) {
      assert(terms.length == 1);
      assert(terms.first.isPositive);
      return 'no versions of ${_terseRef(terms.first, details, formatName)} '
          'match ${terms.first.constraint.asCompatibleWithIfPossible()}';
    } else if (cause is PackageNotFoundIncompatibilityCause) {
      assert(terms.length == 1);
      assert(terms.first.isPositive);

      final cause = this.cause as PackageNotFoundIncompatibilityCause;
      return "${_terseRef(terms.first, details, formatName)} doesn't exist "
          '(${cause.exception.message})';
    } else if (cause is UnknownSourceIncompatibilityCause) {
      assert(terms.length == 1);
      assert(terms.first.isPositive);
      return '${formatName(terms.first.package.name)} comes from unknown '
          'source "${terms.first.package.source}"';
    } else if (cause is RootIncompatibilityCause) {
      // [RootIncompatibilityCause] is only used when a package depends on the
      // entrypoint with an incompatible version, so we want to print the
      // entrypoint's actual version to make it clear why this failed.
      assert(terms.length == 1);
      assert(!terms.first.isPositive);
      assert(terms.first.package.isRoot);
      return '${formatName(terms.first.package.name)} is '
          '${terms.first.constraint}';
    } else if (isFailure) {
      return 'version solving failed';
    }

    if (terms.length == 1) {
      final term = terms.single;
      if (term.constraint.isAny) {
        return '${_terseRef(term, details, formatName)} is '
            "${term.isPositive ? 'forbidden' : 'required'}";
      } else {
        return '${_terse(term, details, formatName: formatName)} is '
            "${term.isPositive ? 'forbidden' : 'required'}";
      }
    }

    if (terms.length == 2) {
      final term1 = terms.first;
      final term2 = terms.last;
      if (term1.isPositive == term2.isPositive) {
        if (term1.isPositive) {
          final package1 =
              term1.constraint.isAny
                  ? _terseRef(term1, details, formatName)
                  : _terse(term1, details, formatName: formatName);
          final package2 =
              term2.constraint.isAny
                  ? _terseRef(term2, details, formatName)
                  : _terse(term2, details, formatName: formatName);
          return '$package1 is incompatible with $package2';
        } else {
          return 'either ${_terse(term1, details, formatName: formatName)} or '
              '${_terse(term2, details, formatName: formatName)}';
        }
      }
    }

    final positive = <String>[];
    final negative = <String>[];
    for (var term in terms) {
      (term.isPositive ? positive : negative).add(
        _terse(term, details, formatName: formatName),
      );
    }

    if (positive.isNotEmpty && negative.isNotEmpty) {
      if (positive.length == 1) {
        final positiveTerm = terms.firstWhere((term) => term.isPositive);
        final positiveString = _terse(
          positiveTerm,
          details,
          allowEvery: true,
          formatName: formatName,
        );
        return "$positiveString requires ${negative.join(' or ')}";
      } else {
        return "if ${positive.join(' and ')} then ${negative.join(' or ')}";
      }
    } else if (positive.isNotEmpty) {
      return "one of ${positive.join(' or ')} must be false";
    } else {
      return "one of ${negative.join(' or ')} must be true";
    }
  }

  /// Returns the equivalent of `"$this and $other"`, with more intelligent
  /// phrasing for specific patterns.
  ///
  /// If [details] is passed, it controls the amount of detail that's written
  /// for packages with the given names.
  ///
  /// If [thisLine] and/or [otherLine] are passed, they indicate line numbers
  /// that should be associated with `this` and [other], respectively.
  ///
  /// If [formatName] is passed, it is applied to package names.
  String andToString(
    Incompatibility other, {
    Map<String, PackageDetail>? details,
    int? thisLine,
    int? otherLine,
    String Function(String) formatName = _identity,
  }) {
    final requiresBoth = _tryRequiresBoth(
      other,
      details: details,
      thisLine: thisLine,
      otherLine: otherLine,
      formatName: formatName,
    );
    if (requiresBoth != null) return requiresBoth;

    final requiresThrough = _tryRequiresThrough(
      other,
      details: details,
      thisLine: thisLine,
      otherLine: otherLine,
      formatName: formatName,
    );
    if (requiresThrough != null) return requiresThrough;

    final requiresForbidden = _tryRequiresForbidden(
      other,
      details: details,
      thisLine: thisLine,
      otherLine: otherLine,
      formatName: formatName,
    );
    if (requiresForbidden != null) return requiresForbidden;

    final buffer = StringBuffer(
      format(details: details, formatName: formatName),
    );
    if (thisLine != null) buffer.write(' ($thisLine)');
    buffer.write(
      ' and ${other.format(details: details, formatName: formatName)}',
    );
    if (otherLine != null) buffer.write(' ($otherLine)');
    return buffer.toString();
  }

  /// If "`this` and [other]" can be expressed as "some package requires both X
  /// and Y", this returns that expression.
  ///
  /// Otherwise, this returns `null`.
  String? _tryRequiresBoth(
    Incompatibility other, {
    Map<String, PackageDetail>? details,
    int? thisLine,
    int? otherLine,
    required String Function(String) formatName,
  }) {
    if (terms.length == 1 || other.terms.length == 1) return null;

    final thisPositive = _singleTermWhere((term) => term.isPositive);
    if (thisPositive == null) return null;
    final otherPositive = other._singleTermWhere((term) => term.isPositive);
    if (otherPositive == null) return null;
    if (thisPositive.package != otherPositive.package) return null;

    final thisNegatives = terms
        .where((term) => !term.isPositive)
        .map((term) => _terse(term, details, formatName: formatName))
        .join(' or ');
    final otherNegatives = other.terms
        .where((term) => !term.isPositive)
        .map((term) => _terse(term, details, formatName: formatName))
        .join(' or ');

    final positiveString = _terse(
      thisPositive,
      details,
      allowEvery: true,
      formatName: formatName,
    );
    final buffer = StringBuffer('$positiveString ');
    final isDependency =
        cause is DependencyIncompatibilityCause &&
        other.cause is DependencyIncompatibilityCause;
    buffer.write(isDependency ? 'depends on' : 'requires');
    buffer.write(' both $thisNegatives');
    if (thisLine != null) buffer.write(' ($thisLine)');
    buffer.write(' and $otherNegatives');
    if (otherLine != null) buffer.write(' ($otherLine)');
    return buffer.toString();
  }

  /// If "`this` and [other]" can be expressed as "X requires Y which requires
  /// Z", this returns that expression.
  ///
  /// Otherwise, this returns `null`.
  String? _tryRequiresThrough(
    Incompatibility other, {
    Map<String, PackageDetail>? details,
    int? thisLine,
    int? otherLine,
    required String Function(String) formatName,
  }) {
    if (terms.length == 1 || other.terms.length == 1) return null;

    final thisNegative = _singleTermWhere((term) => !term.isPositive);
    final otherNegative = other._singleTermWhere((term) => !term.isPositive);
    if (thisNegative == null && otherNegative == null) return null;

    final thisPositive = _singleTermWhere((term) => term.isPositive);
    final otherPositive = other._singleTermWhere((term) => term.isPositive);

    Incompatibility prior;
    Term priorNegative;
    int? priorLine;
    Incompatibility latter;
    int? latterLine;
    if (thisNegative != null &&
        otherPositive != null &&
        thisNegative.package.name == otherPositive.package.name &&
        thisNegative.inverse.satisfies(otherPositive)) {
      prior = this;
      priorNegative = thisNegative;
      priorLine = thisLine;
      latter = other;
      latterLine = otherLine;
    } else if (otherNegative != null &&
        thisPositive != null &&
        otherNegative.package.name == thisPositive.package.name &&
        otherNegative.inverse.satisfies(thisPositive)) {
      prior = other;
      priorNegative = otherNegative;
      priorLine = otherLine;
      latter = this;
      latterLine = thisLine;
    } else {
      return null;
    }

    final priorPositives = prior.terms.where((term) => term.isPositive);

    final buffer = StringBuffer();
    if (priorPositives.length > 1) {
      final priorString = priorPositives
          .map((term) => _terse(term, details, formatName: formatName))
          .join(' or ');
      buffer.write('if $priorString then ');
    } else {
      final verb =
          prior.cause is DependencyIncompatibilityCause
              ? 'depends on'
              : 'requires';
      final positiveString = _terse(
        priorPositives.first,
        details,
        allowEvery: true,
        formatName: formatName,
      );
      buffer.write('$positiveString $verb ');
    }

    buffer.write(_terse(priorNegative, details, formatName: formatName));
    if (priorLine != null) buffer.write(' ($priorLine)');
    buffer.write(' which ');

    if (latter.cause is DependencyIncompatibilityCause) {
      buffer.write('depends on ');
    } else {
      buffer.write('requires ');
    }

    buffer.write(
      latter.terms
          .where((term) => !term.isPositive)
          .map((term) => _terse(term, details, formatName: formatName))
          .join(' or '),
    );

    if (latterLine != null) buffer.write(' ($latterLine)');

    return buffer.toString();
  }

  /// If "`this` and [other]" can be expressed as "X requires Y which is
  /// forbidden", this returns that expression.
  ///
  /// Otherwise, this returns `null`.
  String? _tryRequiresForbidden(
    Incompatibility other, {
    Map<String, PackageDetail>? details,
    int? thisLine,
    int? otherLine,
    required String Function(String) formatName,
  }) {
    if (terms.length != 1 && other.terms.length != 1) return null;

    Incompatibility prior;
    Incompatibility latter;
    int? priorLine;
    int? latterLine;
    if (terms.length == 1) {
      prior = other;
      latter = this;
      priorLine = otherLine;
      latterLine = thisLine;
    } else {
      prior = this;
      latter = other;
      priorLine = thisLine;
      latterLine = otherLine;
    }

    final negative = prior._singleTermWhere((term) => !term.isPositive);
    if (negative == null) return null;
    // [latter] must represent forbidden versions (a positive 1-term
    // incompatibility), not `{not root}` ([RootIncompatibilityCause]), which
    // states that the root package is required.
    if (!latter.terms.first.isPositive) return null;
    if (!negative.inverse.satisfies(latter.terms.first)) return null;

    final positives = prior.terms.where((term) => term.isPositive);
    // A "requires" clause needs something that does the requiring. If [prior]
    // consists of a single negative term there is nothing to report in that
    // form.
    if (positives.isEmpty) return null;

    final buffer = StringBuffer();
    if (positives.length > 1) {
      final priorString = positives
          .map((term) => _terse(term, details, formatName: formatName))
          .join(' or ');
      buffer.write('if $priorString then ');
    } else {
      buffer.write(
        _terse(
          positives.first,
          details,
          allowEvery: true,
          formatName: formatName,
        ),
      );
      buffer.write(
        prior.cause is DependencyIncompatibilityCause
            ? ' depends on '
            : ' requires ',
      );
    }

    if (latter.cause is UnknownSourceIncompatibilityCause) {
      final package = latter.terms.first.package;
      buffer.write('${formatName(package.name)} ');
      if (priorLine != null) buffer.write('($priorLine) ');
      buffer.write('from unknown source "${package.source}"');
      if (latterLine != null) buffer.write(' ($latterLine)');
      return buffer.toString();
    }

    // For [PackageVersionForbiddenCause], [latter.terms.first] is the entire
    // forbidden complement of the allowed constraint (for example,
    // `bar <2.0.0-0 or >2.0.0` when `bar@2.0.0` was requested), whereas
    // [negative] has the range that [prior] actually depends on (for example,
    // `bar ^1.0.0`). Format [negative] so we report
    // `foo depends on bar ^1.0.0 which is forbidden`.
    final targetTerm =
        latter.cause is PackageVersionForbiddenCause
            ? negative
            : latter.terms.first;
    buffer.write('${_terse(targetTerm, details, formatName: formatName)} ');
    if (priorLine != null) buffer.write('($priorLine) ');

    final latterCause = latter.cause;
    if (latterCause is SdkIncompatibilityCause) {
      final cause = latter.cause as SdkIncompatibilityCause;
      if (cause.noNullSafetyCause) {
        buffer.write('which doesn\'t support null safety');
      } else {
        buffer.write('which requires ');
        if (!cause.sdk.isAvailable) {
          buffer.write('the ${cause.sdk.name} SDK');
        } else {
          if (cause.sdk.name != 'Dart') buffer.write('${cause.sdk.name} ');
          buffer.write('SDK version ${cause.constraint}');
          if (cause.preDart3Cause) {
            buffer.write(' (pre-3.0 language version)');
          }
        }
      }
    } else if (latterCause is NoVersionsIncompatibilityCause) {
      buffer.write("which doesn't match any versions");
    } else if (latterCause is PackageNotFoundIncompatibilityCause) {
      final exceptionMessage = latterCause.exception.message;
      buffer.write(
        "which doesn't exist "
        '($exceptionMessage)',
      );
    } else {
      buffer.write('which is forbidden');
    }

    if (latterLine != null) buffer.write(' ($latterLine)');

    return buffer.toString();
  }

  /// If exactly one term in this incompatibility matches [filter], returns that
  /// term.
  ///
  /// Otherwise, returns `null`.
  Term? _singleTermWhere(bool Function(Term) filter) {
    Term? found;
    for (var term in terms) {
      if (!filter(term)) continue;
      if (found != null) return null;
      found = term;
    }
    return found;
  }

  /// Returns a terse representation of [term]'s package ref.
  String _terseRef(
    Term term,
    Map<String, PackageDetail>? details,
    String Function(String) formatName,
  ) => term.package.toRef().format(
    detail: details?[term.package.name],
    formatName: formatName,
  );

  /// Returns a terse representation of [term]'s package.
  ///
  /// If [allowEvery] is `true`, this will return "every version of foo" instead
  /// of "foo any".
  String _terse(
    Term term,
    Map<String, PackageDetail>? details, {
    bool allowEvery = false,
    required String Function(String) formatName,
  }) {
    if (allowEvery && term.constraint.isAny) {
      return 'every version of ${_terseRef(term, details, formatName)}';
    } else {
      return term.package.format(
        detail: details?[term.package.name],
        formatName: formatName,
      );
    }
  }
}
