part of 'remote_text_editor_screen.dart';

// TextField lays out the entire buffer on each edit. Keep the original
// single-field experience for small files and bound the layout for larger
// ones. Pages retain their delimiters so saving is a lossless join.
const _editorPageLength = 128 * 1024;

List<String> _splitEditorText(String text) {
  if (text.length <= maxSftpWholeTextBytes ~/ 3 ||
      (text.length <= maxSftpWholeTextBytes &&
          utf8.encode(text).length <= maxSftpWholeTextBytes)) {
    return [text];
  }
  final pages = <String>[];
  var start = 0;
  while (text.length - start > _editorPageLength) {
    var end = start + _editorPageLength;
    // Bound the backwards scan to this page even on a minified document.
    var split = end;
    while (split > start && text.codeUnitAt(split - 1) != 10) {
      split--;
    }
    if (split > start) {
      end = split;
    } else {
      // A single very long line may span pages. Never split a surrogate
      // pair or a CRLF, even if the boundary falls in the middle of one.
      final last = text.codeUnitAt(end - 1);
      if ((last >= 0xd800 && last <= 0xdbff) ||
          (last == 13 && text.codeUnitAt(end) == 10)) {
        end--;
      }
    }
    pages.add(text.substring(start, end));
    start = end;
  }
  return pages..add(text.substring(start));
}

// Count only on navigation. Earlier edits can move the first line and
// column of the next page, including when a line spans several pages.
({int line, int column}) _editorPageStart(List<String> pages, int index) {
  var line = 0;
  var column = 0;
  for (var i = 0; i < index; i++) {
    final text = pages[i];
    for (var j = 0; j < text.length; j++) {
      if (text.codeUnitAt(j) == 10) {
        line++;
        column = 0;
      } else {
        column++;
      }
    }
  }
  return (line: line, column: column);
}

class _EditorPageControls extends StatelessWidget {
  const _EditorPageControls({
    required this.index,
    required this.count,
    required this.foreground,
    required this.onChanged,
  });

  final int index;
  final int count;
  final Color foreground;
  final ValueChanged<int>? onChanged;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      IconButton(
        color: foreground,
        tooltip: 'Previous page',
        icon: const Icon(Icons.chevron_left),
        onPressed: index > 0 && onChanged != null
            ? () => onChanged!(index - 1)
            : null,
      ),
      Flexible(
        child: PopupMenuButton<int>(
          tooltip: 'Go to page',
          enabled: onChanged != null,
          initialValue: index,
          onSelected: onChanged,
          itemBuilder: (context) => [
            for (var i = 0; i < count; i++)
              PopupMenuItem(value: i, child: Text('Page ${i + 1}')),
          ],
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(
              'Page ${index + 1} of $count',
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: foreground),
              textAlign: TextAlign.center,
            ),
          ),
        ),
      ),
      IconButton(
        color: foreground,
        tooltip: 'Next page',
        icon: const Icon(Icons.chevron_right),
        onPressed: index + 1 < count && onChanged != null
            ? () => onChanged!(index + 1)
            : null,
      ),
    ],
  );
}
