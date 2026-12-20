/// Shared POSIX `awk` helpers embedded in remote shell scripts.
library;

/// Portable POSIX `awk` `json_string(line, key)` function definition.
///
/// Uses `sprintf("%c", 34)` and `sprintf("%c", 92)` instead of backslash
/// escapes for double quotes and backslashes so the function behaves
/// identically across awk implementations and Dart string contexts.
const String awkJsonStringFunctionSource = '''
function json_string(line, key,    quote, slash, marker, pos, rest, value, escaped, i, ch, unicode) {
  quote = sprintf("%c", 34)
  slash = sprintf("%c", 92)
  marker = quote key quote
  pos = index(line, marker)
  if (!pos) return ""
  rest = substr(line, pos + length(marker))
  sub(/^[[:space:]]*:[[:space:]]*"/, "", rest)
  value = ""
  escaped = 0
  for (i = 1; i <= length(rest); i++) {
    ch = substr(rest, i, 1)
    if (escaped) {
      if (ch == "t" || ch == "n" || ch == "r" || ch == "b" || ch == "f") {
        value = value " "
      } else if (ch == "u" && i + 4 <= length(rest)) {
        unicode = tolower(substr(rest, i + 1, 4))
        if (unicode == "002f") {
          value = value "/"
        } else if (unicode == "0009" || unicode == "000a" ||
                   unicode == "000b" || unicode == "000c" ||
                   unicode == "000d" || unicode == "0020" ||
                   unicode == "0085" || unicode == "00a0" ||
                   unicode == "1680" || unicode == "2000" ||
                   unicode == "2001" || unicode == "2002" ||
                   unicode == "2003" || unicode == "2004" ||
                   unicode == "2005" || unicode == "2006" ||
                   unicode == "2007" || unicode == "2008" ||
                   unicode == "2009" || unicode == "200a" ||
                   unicode == "2028" || unicode == "2029" ||
                   unicode == "202f" || unicode == "205f" ||
                   unicode == "3000") {
          value = value " "
        } else {
          value = value "u" unicode
        }
        i += 4
      } else {
        value = value ch
      }
      escaped = 0
    } else if (ch == slash) {
      escaped = 1
    } else if (ch == quote) {
      return value
    } else {
      value = value ch
    }
  }
  return ""
}''';
