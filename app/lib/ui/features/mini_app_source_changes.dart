import 'dart:math' as math;
import 'dart:typed_data';

/// A context row has both numbers. A deletion has only [oldLine], an
/// insertion only [newLine]. Numbers refer to the original files, not the
/// subset currently on screen.
typedef MiniAppSourceRow = ({int? oldLine, int? newLine, String text});

/// Read-only comparison of one pair of immutable source strings. Never
/// evaluates a script or decodes an embedded asset. Created on file tap only.
class MiniAppSourceChanges {
  MiniAppSourceChanges(this.before, this.after) {
    if (before == after || isAsset(before) || isAsset(after)) return;
    final old = _lines(before);
    final next = _lines(after);
    if (old == null || next == null) return;
    _compare(old, next);
  }

  final String? before;
  final String? after;
  final _rows = <MiniAppSourceRow>[];
  final _ranges = <(int, int)>[];
  int _added = 0;
  int _removed = 0;
  int get added => _added;
  int get removed => _removed;
  int get hunkCount => _ranges.length;

  // Bound both the UI isolate's work and the amount of text laid out by
  // one row. Documents outside these limits remain fully inspectable by
  // page, starting where they first differ.
  static const _maxLines = 8192;
  static const _maxLength = 384 * 1024;
  static const _pageSize = 512;

  static bool isAsset(String? source) =>
      source != null &&
      source.startsWith('data:') &&
      source.contains(';base64,');

  static List<String>? _lines(String? s) {
    if (s == null || s.isEmpty) return const [];
    if (s.length > _maxLength) return null;
    final lines = <String>[];
    var start = 0;
    while (true) {
      final end = s.indexOf('\n', start);
      final stop = end < 0 ? s.length : end;
      if (stop - start > 768 || lines.length == _maxLines) return null;
      lines.add(s.substring(start, stop));
      if (end < 0) return lines;
      start = end + 1;
    }
  }

  /// Common edges make a single edit at the end of a large file cheap.
  /// For a small middle use a bounded longest common subsequence table.
  /// A wider rewrite falls back to original pages rather than inventing
  /// misleading add/delete counts or allocating a quadratic matrix.
  void _compare(List<String> a, List<String> b) {
    var first = 0;
    final shortest = math.min(a.length, b.length);
    while (first < shortest && a[first] == b[first]) {
      first++;
    }
    var x = a.length, y = b.length;
    while (x > first && y > first && a[x - 1] == b[y - 1]) {
      x--;
      y--;
    }
    final n = x - first, m = y - first, stride = m + 1;
    if ((n + 1) * stride > 256 * 1024) return;
    final lcs = Uint16List((n + 1) * stride);
    for (var i = n - 1; i >= 0; i--) {
      for (var j = m - 1; j >= 0; j--) {
        final k = i * stride + j;
        lcs[k] = a[i + first] == b[j + first]
            ? 1 + lcs[k + stride + 1]
            : math.max(lcs[k + stride], lcs[k + 1]);
      }
    }
    var i = math.max(0, first - 2), j = i;
    void context() {
      _rows.add((oldLine: i + 1, newLine: j + 1, text: a[i]));
      i++;
      j++;
    }

    while (i < first) {
      context();
    }
    while (i < x || j < y) {
      final k = (i - first) * stride + j - first;
      if (i < x && j < y && a[i] == b[j]) {
        context();
      } else if (j == y || (i < x && lcs[k + stride] >= lcs[k + 1])) {
        _rows.add((oldLine: i + 1, newLine: null, text: a[i++]));
        _removed++;
      } else {
        _rows.add((oldLine: null, newLine: j + 1, text: b[j++]));
        _added++;
      }
    }
    while (i < math.min(x + 2, a.length)) {
      context();
    }
    // Merge overlapping context windows; show two unchanged lines either side.
    for (var k = 0; k < _rows.length; k++) {
      if (_rows[k].oldLine != null && _rows[k].newLine != null) continue;
      var start = math.max(k - 2, 0);
      if (_ranges.isNotEmpty && _ranges.last.$2 >= start) {
        start = _ranges.removeLast().$1;
      }
      _ranges.add((start, math.min(_rows.length, k + 3)));
    }
  }

  List<MiniAppSourceRow> hunk(int index) {
    final (start, end) = _ranges[index];
    return _rows.sublist(start, end);
  }

  int _textLength(String? s) => isAsset(s) ? 0 : s?.length ?? 0;
  late final pageCount = math.max(
      1,
      (math.max(_textLength(before), _textLength(after)) + _pageSize - 1) ~/
          _pageSize);

  late final firstChangedPage = _firstPage();
  int _firstPage() {
    final n = math.min(_textLength(before), _textLength(after));
    var i = 0;
    while (i < n && before!.codeUnitAt(i) == after!.codeUnitAt(i)) {
      i++;
    }
    return math.min(i ~/ _pageSize, pageCount - 1);
  }

  /// Move a boundary left when it would cut a UTF-16 pair. Both adjacent
  /// pages call the same function, so concatenation exactly recovers the file.
  String? page(String? source, int index) {
    if (source == null) return null;
    if (isAsset(source)) {
      return index == 0 ? '二进制资源（未解析，编码长度：${source.length}）' : null;
    }
    int boundary(int pos) {
      if (pos >= source.length) return source.length;
      if (pos > 0 && (source.codeUnitAt(pos) & 0xfc00) == 0xdc00) {
        return pos - 1;
      }
      return pos;
    }

    final start = boundary(index * _pageSize);
    if (index != 0 && start == source.length) return null;
    return source.substring(start, boundary((index + 1) * _pageSize));
  }
}
