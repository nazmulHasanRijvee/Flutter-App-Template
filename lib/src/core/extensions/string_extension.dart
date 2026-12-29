
extension StringEx on String {
  String showUntil(int end, [int start = 0]) {
    return length >= end ? '${substring(start, end)}...' : this;
  }

  String ifEmpty([String onEmpty = 'EMPTY']) {
    return isEmpty ? onEmpty : this;
  }

  bool get isValidEmail {
    final reg = RegExp(
      r"^[a-zA-Z0-9.a-zA-Z0-9.!#$%&'*+-/=?^_`{|}~]+@[a-zA-Z0-9]+\.[a-zA-Z]+",
    );

    return reg.hasMatch(this);
  }

  String get low => toLowerCase();
  String get up => toUpperCase();

  String decodeUri() => Uri.decodeFull(this);
  String encodeUri() => Uri.encodeFull(this);
}

extension NullableStringEx on String? {
  /// true if null or empty
  bool get isNullOrEmpty => this?.isEmpty ?? true;

  /// true if null, empty, or only whitespace
  bool get isNullOrBlank => this?.trim().isEmpty ?? true;

  /// trimmed value or null
  String? get trimmedOrNull {
    final value = this?.trim();

    return (value?.isEmpty == true) ? null : value;
  }
}
