/// Convert cumulative processor counters to a stable cap. Never raise a
/// user-selected ceiling. Separate enter/exit thresholds prevent oscillation.
class CpuLoad {
  int? _busy, _total;
  int _high = 0, _cool = 0;
  int limit = 60;
  int? percent;
  bool criticalHeat = false;

  void reset() {
    criticalHeat = false;
    _busy = _total = percent = null;
    _high = _cool = 0;
    limit = 60;
  }

  void counters(int busy, int total, {int heat = 0}) {
    final priorBusy = _busy, priorTotal = _total;
    _busy = busy;
    _total = total;
    int? usage;
    if (priorBusy != null && priorTotal != null) {
      final work = busy - priorBusy, interval = total - priorTotal;
      if (interval > 0 && work >= 0 && work <= interval) {
        usage = (100 * work / interval).round();
      }
    }
    percent = usage;
    criticalHeat = heat >= 3;
    if (heat >= 3 || (usage ?? 0) >= 93) {
      limit = 15;
      _high = _cool = 0;
    } else if (heat >= 2 || (usage ?? 0) >= 80) {
      _cool = 0;
      if ((heat >= 2 || ++_high >= 2) && limit > 30) limit = 30;
    } else if (usage != null) {
      _high = 0;
      if (usage > 68 || limit == 60) {
        _cool = 0;
      } else if (++_cool >= 3) {
        _cool = 0;
        limit += 15;
      }
    }
  }

  static (int, int) linux(String line) {
    final numbers = line
        .trim()
        .split(RegExp(r'\s+'))
        .skip(1)
        .take(8)
        .map(int.parse)
        .toList();
    // Guest ticks are included in user/nice. I/O wait is not busy CPU.
    final idle = numbers[3] + numbers[4];
    final total = numbers.fold<int>(0, (a, b) => a + b);
    return (total - idle, total);
  }
}
