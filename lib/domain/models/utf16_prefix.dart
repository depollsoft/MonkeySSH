/// Returns the first [maxCodeUnits] UTF-16 code units of [value] without
/// splitting a surrogate pair at the end.
///
/// Flutter draws a string that holds half a pair as one replacement character.
String utf16Prefix(String value, int maxCodeUnits) {
  if (value.length <= maxCodeUnits) return value;
  var end = maxCodeUnits;
  if (end > 0 && (value.codeUnitAt(end - 1) & 0xFC00) == 0xD800) {
    end--;
  }
  return value.substring(0, end);
}
